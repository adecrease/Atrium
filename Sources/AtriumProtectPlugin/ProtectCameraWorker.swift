import AtriumMedia
import AtriumSDK
import Foundation

/// Preferred RTSPS quality tier for a UniFi Protect camera.
public enum ProtectChannelPreference: String, Sendable, Codable, Equatable, CaseIterable {
    case auto
    case high
    case medium
    case low

    public var label: String {
        switch self {
        case .auto: return "Auto (≤1080p)"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        }
    }
}

/// Controls whether a UniFi Protect camera maintains an always-on RTSPS stream (required for HKSV)
/// or connects on-demand only while Apple Home Live View is open (0% idle CPU & zero idle LAN bandwidth).
public enum ProtectStreamMode: String, Sendable, Codable, Equatable, CaseIterable {
    case alwaysOn
    case onDemand

    public var label: String {
        switch self {
        case .alwaysOn: return "Always-On (HKSV)"
        case .onDemand: return "On-Demand (Low CPU)"
        }
    }
}

/// Persisted per-camera settings inside `AtriumProtectPlugin`'s config dictionary.
public struct ProtectCameraPreference: Sendable, Codable, Equatable {
    public var displayName: String
    public var isEnabled: Bool
    public var channel: ProtectChannelPreference
    public var streamMode: ProtectStreamMode
    public var exposeSmartDetectSensors: Bool

    public init(
        displayName: String,
        isEnabled: Bool = false,
        channel: ProtectChannelPreference = .auto,
        streamMode: ProtectStreamMode = .alwaysOn,
        exposeSmartDetectSensors: Bool = false
    ) {
        self.displayName = displayName
        self.isEnabled = isEnabled
        self.channel = channel
        self.streamMode = streamMode
        self.exposeSmartDetectSensors = exposeSmartDetectSensors
    }

    public func toJSONValue() -> JSONValue {
        .object([
            "displayName": .string(displayName),
            "isEnabled": .bool(isEnabled),
            "channel": .string(channel.rawValue),
            "streamMode": .string(streamMode.rawValue),
            "exposeSmartDetectSensors": .bool(exposeSmartDetectSensors),
        ])
    }

    public static func fromJSONValue(_ value: JSONValue, fallbackName: String) -> ProtectCameraPreference {
        let name = value["displayName"]?.stringValue ?? fallbackName
        let enabled = value["isEnabled"]?.boolValue ?? false
        let channelRaw = value["channel"]?.stringValue ?? "auto"
        let channel = ProtectChannelPreference(rawValue: channelRaw) ?? .auto
        let modeRaw = value["streamMode"]?.stringValue ?? "alwaysOn"
        let streamMode = ProtectStreamMode(rawValue: modeRaw) ?? .alwaysOn
        let smartSensors = value["exposeSmartDetectSensors"]?.boolValue ?? false
        return ProtectCameraPreference(
            displayName: name,
            isEnabled: enabled,
            channel: channel,
            streamMode: streamMode,
            exposeSmartDetectSensors: smartSensors
        )
    }
}

/// Live worker state of a single UniFi Protect camera managed by `AtriumProtectPlugin`.
public enum ProtectCameraWorkerState: String, Sendable, Equatable {
    case disabled
    case stopped
    case starting
    case streaming
    case standby
    case offline
    case reconnecting
    case needsStreams
    case error

    public var label: String {
        switch self {
        case .disabled: return "Disabled"
        case .stopped: return "Stopped"
        case .starting: return "Starting"
        case .streaming: return "Streaming"
        case .standby: return "Standby"
        case .offline: return "Offline"
        case .reconnecting: return "Reconnecting"
        case .needsStreams: return "Enable RTSPS"
        case .error: return "Error"
        }
    }
}

/// Per-camera actor connecting UniFi Protect RTSPS ingest -> `GOPRingBuffer` -> `AtriumSDK`'s
/// `PluginContext.registerCameraAccessory(...)` (with zero direct dependency on `AtriumHAP`).
public actor ProtectCameraWorker {
    public let camera: ProtectCamera
    private let protectClient: ProtectClient
    private let rtspTLSPolicy: RTSPTLSPolicy
    private let context: any PluginContext

    private var preference: ProtectCameraPreference
    private var availableStreams: ProtectRTSPSStreams
    private var activeQuality: ProtectStreamQuality?

    private let ringBuffer = GOPRingBuffer(maxDurationSeconds: 8.0)
    private var rtspClient: RTSPSClient?
    private var activeRawURL: String?
    private var cameraHandle: (any CameraAccessoryHandle)?
    private var watchdogTask: Task<Void, Never>?
    private var idleDisconnectTask: Task<Void, Never>?
    private var activeLiveViewers = 0

    private var state: ProtectCameraWorkerState = .disabled
    private var lastError: String?
    private var isMotionActive = false
    private var lastMotionAt: Date?
    private var isCameraConnectedInProtect: Bool
    private var statusLightEnabled: Bool
    private var activeSmartDetections: Set<String> = []
    private var smartDetectResetTasks: [String: Task<Void, Never>] = [:]

    private static let supportedHomeKitSmartTypes = ["person", "vehicle", "animal", "package"]

    public init(
        camera: ProtectCamera,
        preference: ProtectCameraPreference,
        availableStreams: ProtectRTSPSStreams,
        protectClient: ProtectClient,
        rtspTLSPolicy: RTSPTLSPolicy,
        context: any PluginContext
    ) {
        self.camera = camera
        self.preference = preference
        self.availableStreams = availableStreams
        self.protectClient = protectClient
        self.rtspTLSPolicy = rtspTLSPolicy
        self.context = context
        self.isCameraConnectedInProtect = camera.isConnected
        self.statusLightEnabled = camera.statusLightEnabled ?? true
        self.state = preference.isEnabled ? .stopped : .disabled
    }

    /// Toggles the camera's physical status LED via UniFi Protect Integration API (`PATCH /v1/cameras/{id}`)
    /// and syncs the updated state to Apple Home (`CameraOperatingModeIndicator`).
    @discardableResult
    public func setStatusLight(_ enabled: Bool) async throws -> Bool {
        let updated = try await protectClient.setStatusLight(cameraID: camera.id, enabled: enabled)
        let confirmed = updated.statusLightEnabled ?? enabled
        statusLightEnabled = confirmed
        await cameraHandle?.setStatusLight(confirmed)
        await context.log(.info, "Set status light on '\(preference.displayName)' -> \(confirmed ? "ON" : "OFF")")
        return confirmed
    }

    public func updateAvailableStreams(_ streams: ProtectRTSPSStreams) {
        self.availableStreams = streams
    }

    public func start() async {
        guard preference.isEnabled else {
            state = .disabled
            return
        }

        guard let (quality, rawURL) = selectStream(preference: preference.channel) else {
            state = .needsStreams
            lastError = "No RTSPS streams enabled in UniFi Protect."
            return
        }

        activeQuality = quality
        activeRawURL = rawURL
        state = .starting
        lastError = nil

        if !isCameraConnectedInProtect {
            await context.log(.info, "Camera '\(preference.displayName)' is currently offline in UniFi Protect; deferring RTSPS ingest and pausing HomeKit HAP until online.")
            lastError = "Offline in UniFi Protect"
            state = .offline
        } else if preference.streamMode == .alwaysOn {
            // 1. Connect RTSPS ingest (best-effort short warmup so SPS reports exact native resolution)
            do {
                try await connectRTSP(rawURL: rawURL)
                try? await Task.sleep(for: .milliseconds(700))
            } catch {
                await context.log(.warning, "Initial RTSPS connect failed for \(camera.name): \(error.localizedDescription)")
                lastError = error.localizedDescription
                state = .reconnecting
            }
        }

        // 2. Register standalone HomeKit Camera accessory via AtriumSDK
        do {
            try await registerCameraIfNeeded()
            if !isCameraConnectedInProtect {
                state = .offline
            } else if preference.streamMode == .onDemand {
                state = .standby
            } else if state == .starting {
                state = .streaming
            }
        } catch {
            await context.log(.error, "Failed to register HomeKit camera '\(camera.name)': \(error.localizedDescription)")
            lastError = error.localizedDescription
            state = .error
            return
        }

        // 3. Start stall watchdog + exponential-backoff reconnect for always-on cameras
        if preference.streamMode == .alwaysOn {
            startWatchdog(rawURL: rawURL)
        }
    }

    public func stop() async {
        watchdogTask?.cancel()
        watchdogTask = nil
        idleDisconnectTask?.cancel()
        idleDisconnectTask = nil
        for task in smartDetectResetTasks.values {
            task.cancel()
        }
        smartDetectResetTasks.removeAll()
        activeSmartDetections.removeAll()
        activeLiveViewers = 0

        if cameraHandle != nil {
            await context.unregisterAccessory(id: camera.id)
            cameraHandle = nil
        }

        await rtspClient?.stopGracefully()
        rtspClient = nil
        activeRawURL = nil

        state = preference.isEnabled ? .stopped : .disabled
    }

    public func applyPreference(_ newPref: ProtectCameraPreference) async {
        let wasEnabled = preference.isEnabled
        let oldChannel = preference.channel
        let oldMode = preference.streamMode
        let oldSmart = preference.exposeSmartDetectSensors
        preference = newPref

        if !newPref.isEnabled {
            await stop()
            state = .disabled
            return
        }

        let needsFullRestart = !wasEnabled
            || oldChannel != newPref.channel
            || oldMode != newPref.streamMode
            || oldSmart != newPref.exposeSmartDetectSensors
            || state == .stopped
            || state == .needsStreams
            || state == .error

        if needsFullRestart {
            await stop()
            await start()
        }
    }

    public func reconnectRTSP() async {
        guard preference.isEnabled,
              let (_, rawURL) = selectStream(preference: preference.channel)
        else { return }
        if preference.streamMode == .onDemand && activeLiveViewers == 0 {
            return
        }

        state = .reconnecting
        rtspClient?.stop()
        rtspClient = nil
        do {
            try await connectRTSP(rawURL: rawURL)
            state = .streaming
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Invoked by `HAPLiveStreamManager` whenever Apple Home opens or closes Live View on this camera.
    public func handleLiveStreamActiveChanged(_ viewerCount: Int) async {
        activeLiveViewers = max(0, viewerCount)
        guard preference.isEnabled, preference.streamMode == .onDemand else { return }

        if activeLiveViewers > 0 {
            idleDisconnectTask?.cancel()
            idleDisconnectTask = nil
            if rtspClient == nil, let rawURL = activeRawURL ?? selectStream(preference: preference.channel)?.1 {
                state = .starting
                do {
                    try await connectRTSP(rawURL: rawURL)
                    state = .streaming
                    lastError = nil
                    startWatchdog(rawURL: rawURL)
                } catch {
                    await context.log(.warning, "On-demand RTSPS start failed for '\(camera.name)': \(error.localizedDescription)")
                    lastError = error.localizedDescription
                    state = .error
                }
            }
        } else {
            // Keep stream warm briefly in case user re-opens Live View within 20s, then disconnect to save CPU.
            idleDisconnectTask?.cancel()
            idleDisconnectTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self else { return }
                await self.disconnectOnDemandIfIdle()
            }
        }
    }

    private func disconnectOnDemandIfIdle() async {
        guard preference.streamMode == .onDemand, activeLiveViewers == 0 else { return }
        watchdogTask?.cancel()
        watchdogTask = nil
        await rtspClient?.stopGracefully()
        rtspClient = nil
        if preference.isEnabled {
            state = .standby
        }
    }

    public func handleProtectEvent(_ event: ProtectEvent) async {
        switch event {
        case .motionChanged(_, let active, let ts):
            isMotionActive = active
            if active { lastMotionAt = ts }
            await cameraHandle?.setMotionDetected(active)
            if !active && !activeSmartDetections.isEmpty {
                await clearAllSmartDetections()
            }

        case .doorbellRing(_, let ts):
            lastMotionAt = ts
            await cameraHandle?.triggerDoorbellRing()

        case .smartDetection(_, let types, let ts):
            lastMotionAt = ts
            let normalized = types.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            let enabledTypes = Set(resolvedSmartDetectSensorTypes())
            for kind in normalized where enabledTypes.contains(kind) {
                activeSmartDetections.insert(kind)
                await cameraHandle?.setSmartDetection(kind, isActive: true)
                smartDetectResetTasks[kind]?.cancel()
                smartDetectResetTasks[kind] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(15))
                    guard !Task.isCancelled, let self else { return }
                    await self.clearSmartDetection(kind)
                }
            }

        case .statusLightChanged(_, let enabled, _):
            statusLightEnabled = enabled
            await cameraHandle?.setStatusLight(enabled)

        case .cameraConnectivityChanged(_, let connected, _):
            let wasConnected = isCameraConnectedInProtect
            isCameraConnectedInProtect = connected
            if connected && !wasConnected {
                await context.log(.info, "Camera '\(preference.displayName)' is back online in UniFi Protect; resuming HomeKit and RTSPS...")
                if preference.isEnabled {
                    if preference.streamMode == .alwaysOn {
                        await reconnectRTSP()
                    } else {
                        state = .standby
                        lastError = nil
                    }
                    await cameraHandle?.setReachable(true)
                }
            } else if !connected && wasConnected {
                await context.log(.warning, "Camera '\(preference.displayName)' went offline in UniFi Protect; pausing RTSPS and HomeKit HAP until online.")
                rtspClient?.stop()
                rtspClient = nil
                if preference.isEnabled {
                    state = .offline
                    lastError = "Offline in UniFi Protect"
                    await cameraHandle?.setReachable(false)
                }
            }

        default:
            break
        }
    }

    private func clearSmartDetection(_ kind: String) async {
        smartDetectResetTasks.removeValue(forKey: kind)
        guard activeSmartDetections.remove(kind) != nil else { return }
        await cameraHandle?.setSmartDetection(kind, isActive: false)
    }

    private func clearAllSmartDetections() async {
        for task in smartDetectResetTasks.values {
            task.cancel()
        }
        smartDetectResetTasks.removeAll()
        let active = activeSmartDetections
        activeSmartDetections.removeAll()
        for kind in active {
            await cameraHandle?.setSmartDetection(kind, isActive: false)
        }
    }

    private func resolvedSmartDetectSensorTypes() -> [String] {
        guard preference.exposeSmartDetectSensors else { return [] }
        let camTypes = (camera.featureFlags?.smartDetectTypes ?? []).map { $0.lowercased() }
        let matched = Self.supportedHomeKitSmartTypes.filter { camTypes.contains($0) }
        return matched.isEmpty ? Self.supportedHomeKitSmartTypes : matched
    }

    /// Produces a generic `PluginDeviceSummary` rendered automatically by the Atrium Dashboard.
    public func deviceSummary() async -> PluginDeviceSummary {
        let stats = await ringBuffer.stats()
        let track = await ringBuffer.currentTrackConfig()

        var metrics: [String: String] = [:]
        if let w = track?.width, let h = track?.height, w > 0, h > 0 {
            metrics["Resolution"] = "\(w)×\(h)"
        }
        if let q = activeQuality {
            metrics["Stream"] = q.rawValue.capitalized
        }
        if state == .streaming {
            metrics["FPS"] = String(format: "%.0f", stats.measuredFPS)
            metrics["Bitrate"] = String(format: "%.0f kbps", stats.measuredBitrateKbps)
            metrics["Prebuffer"] = String(format: "%.0f KB", Double(stats.bufferedBytes) / 1024.0)
        }
        if isMotionActive {
            metrics["Motion"] = "Active"
        }
        if !activeSmartDetections.isEmpty {
            metrics["AI"] = activeSmartDetections.sorted().map { $0.capitalized }.joined(separator: ", ")
        }

        var controls: [PluginDeviceControl] = [
            .toggle(
                id: "enable-\(camera.id)",
                label: "Enable",
                isOn: preference.isEnabled,
                actionID: "setCameraEnabled",
                payloadKey: "enabled"
            ),
            .picker(
                id: "channel-\(camera.id)",
                label: "Quality",
                selection: preference.channel.rawValue,
                options: ProtectChannelPreference.allCases.map {
                    ConfigSelectOption(value: $0.rawValue, label: $0.label)
                },
                actionID: "setCameraChannel",
                payloadKey: "channel"
            ),
            .picker(
                id: "mode-\(camera.id)",
                label: "Stream",
                selection: preference.streamMode.rawValue,
                options: ProtectStreamMode.allCases.map {
                    ConfigSelectOption(value: $0.rawValue, label: $0.label)
                },
                actionID: "setCameraStreamMode",
                payloadKey: "streamMode"
            ),
            .toggle(
                id: "smart-\(camera.id)",
                label: "Smart AI Sensors",
                isOn: preference.exposeSmartDetectSensors,
                actionID: "setCameraSmartSensors",
                payloadKey: "enabled"
            ),
            .toggle(
                id: "led-\(camera.id)",
                label: "Status Light",
                isOn: statusLightEnabled,
                actionID: "setCameraStatusLight",
                payloadKey: "enabled"
            ),
        ]

        if availableStreams.availableStreams.isEmpty {
            controls.append(
                .button(
                    id: "enable-rtsp-\(camera.id)",
                    label: "Enable RTSPS",
                    symbol: "antenna.radiowaves.left.and.right",
                    actionID: "enableRTSPSStreams"
                )
            )
        }

        let hasSpeaker = camera.featureFlags?.hasSpeaker ?? camera.isDoorbell
        var tags: [String] = [camera.model]
        if camera.isDoorbell { tags.append("Doorbell") }
        if hasSpeaker { tags.append("2-Way Audio") }
        if preference.streamMode == .onDemand { tags.append("On-Demand") }
        if preference.exposeSmartDetectSensors { tags.append("Smart AI") }
        if !isCameraConnectedInProtect { tags.append("Offline in Protect") }

        return PluginDeviceSummary(
            id: camera.id,
            name: preference.displayName,
            subtitle: tags.joined(separator: " • "),
            iconSymbol: camera.isDoorbell ? "bell.and.waves.left.and.right" : "video",
            statusLabel: state.label,
            isHealthy: state == .streaming || state == .standby || state == .disabled,
            isExposedToHomeKit: cameraHandle != nil,
            metrics: metrics,
            controls: controls,
            lastError: lastError
        )
    }

    // MARK: - Internals

    private func connectRTSP(rawURL: String) async throws {
        rtspClient?.stop()
        let rtspURL = try RTSPURL(parsing: rawURL)
        let client = RTSPSClient(url: rtspURL, tlsPolicy: rtspTLSPolicy, ringBuffer: ringBuffer)
        _ = try await client.start(timeoutSeconds: 10.0)
        self.rtspClient = client
    }

    private func registerCameraIfNeeded() async throws {
        guard cameraHandle == nil else { return }

        let track = await ringBuffer.currentTrackConfig()
        let width = (track?.width ?? 0) > 0 ? track!.width : (camera.isDoorbell ? 1600 : 1280)
        let height = (track?.height ?? 0) > 0 ? track!.height : (camera.isDoorbell ? 1200 : 720)
        let hasSpeaker = camera.featureFlags?.hasSpeaker ?? camera.isDoorbell

        let camID = camera.id
        let pClient = protectClient
        let localRingBuffer = ringBuffer

        let talkbackBuilder: (@Sendable () async throws -> CameraTalkbackEndpoint)?
        if hasSpeaker {
            talkbackBuilder = { @Sendable in
                let session = try await pClient.createTalkbackSession(cameraID: camID)
                guard let endpoint = session.rtpEndpoint else {
                    throw ProtectError.invalidURL(session.url)
                }
                let codec: CameraTalkbackEndpoint.Codec =
                    session.codec.lowercased().contains("aac") ? .aac : .opus
                return CameraTalkbackEndpoint(
                    host: endpoint.host,
                    port: endpoint.port,
                    codec: codec,
                    samplingRate: session.samplingRate
                )
            }
        } else {
            talkbackBuilder = nil
        }

        let descriptor = CameraAccessoryDescriptor(
            id: camera.id,
            name: preference.displayName,
            manufacturer: "Ubiquiti / Atrium",
            model: camera.model,
            serialNumber: camera.macAddress ?? camera.id,
            firmwareRevision: "1.0.0",
            isDoorbell: camera.isDoorbell,
            hasSpeaker: hasSpeaker,
            enableHKSV: preference.streamMode == .alwaysOn,
            nativeWidth: width,
            nativeHeight: height,
            maxFPS: 30,
            audioSampleRateHz: track?.audioSampleRate,
            streamCount: 4,
            standalonePort: nil,
            ringBuffer: ringBuffer,
            fetchSnapshot: {
                if let keyframeJPEG = await H264KeyframeSnapshotDecoder.decodeLatestKeyframeJPEG(
                    from: localRingBuffer,
                    maxAgeSeconds: 15.0
                ) {
                    return keyframeJPEG
                }
                return try await pClient.fetchSnapshot(cameraID: camID, highQuality: false)
            },
            createTalkbackEndpoint: talkbackBuilder,
            smartDetectSensorTypes: resolvedSmartDetectSensorTypes(),
            onLiveStreamActiveChanged: { [weak self] count in
                await self?.handleLiveStreamActiveChanged(count)
            },
            initialStatusLightOn: statusLightEnabled,
            onStatusLightChanged: { [weak self] isOn in
                guard let self else { return nil }
                do {
                    return try await self.setStatusLight(isOn)
                } catch {
                    await self.context.log(.warning, "Failed to set status light on '\(self.preference.displayName)': \(error.localizedDescription)")
                    return await self.currentStatusLightState()
                }
            },
            isInitiallyReachable: isCameraConnectedInProtect
        )

        self.cameraHandle = try await context.registerCameraAccessory(descriptor)
    }

    private func currentStatusLightState() -> Bool {
        statusLightEnabled
    }

    private func startWatchdog(rawURL: String) {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            var lastVideoFrames: UInt64 = 0
            var stalledChecks = 0
            var backoffSeconds: Double = 2.0
            var offlineTicks = 0

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self else { break }

                let connectedInProtect = await self.isCameraConnectedInProtect
                if !connectedInProtect {
                    // Camera is offline in UniFi Protect: avoid hammering RTSP DESCRIBE every few seconds.
                    // Silently probe every ~2 minutes in case a reconnect WebSocket event was missed.
                    offlineTicks += 1
                    if offlineTicks >= 15 {
                        offlineTicks = 0
                        await self.attemptQuietOfflineProbe(rawURL: rawURL)
                    }
                    continue
                }
                offlineTicks = 0

                let stats = await self.ringBuffer.stats()
                if stats.totalVideoFrames > lastVideoFrames {
                    lastVideoFrames = stats.totalVideoFrames
                    stalledChecks = 0
                    backoffSeconds = 2.0
                    await self.markStreamingHealthy()
                } else {
                    stalledChecks += 1
                    if stalledChecks >= 2 {
                        await self.attemptWatchdogReconnect(rawURL: rawURL, logWarning: backoffSeconds <= 4.0)
                        try? await Task.sleep(for: .seconds(backoffSeconds))
                        backoffSeconds = min(backoffSeconds * 2.0, 60.0)
                    }
                }
            }
        }
    }

    private func markStreamingHealthy() {
        isCameraConnectedInProtect = true
        if state != .streaming {
            state = .streaming
            lastError = nil
        }
    }

    private func attemptQuietOfflineProbe(rawURL: String) async {
        do {
            try await connectRTSP(rawURL: rawURL)
            isCameraConnectedInProtect = true
            state = .streaming
            lastError = nil
            await cameraHandle?.setReachable(true)
            await context.log(.info, "Camera '\(preference.displayName)' RTSPS stream recovered; resumed HomeKit HAP.")
        } catch {
            lastError = "Offline in UniFi Protect"
            state = .offline
        }
    }

    private func attemptWatchdogReconnect(rawURL: String, logWarning: Bool) async {
        state = .reconnecting
        if logWarning {
            await context.log(.warning, "RTSPS stream stalled on '\(camera.name)'; reconnecting...")
        }
        do {
            try await connectRTSP(rawURL: rawURL)
            state = .streaming
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func selectStream(preference: ProtectChannelPreference) -> (ProtectStreamQuality, String)? {
        switch preference {
        case .high:
            if let u = availableStreams.high { return (.high, u) }
        case .medium:
            if let u = availableStreams.medium { return (.medium, u) }
        case .low:
            if let u = availableStreams.low { return (.low, u) }
        case .auto:
            let over1080pModel = camera.model.localizedCaseInsensitiveContains("G4 Pro")
                || camera.model.localizedCaseInsensitiveContains("G4 Instant")
                || camera.model.localizedCaseInsensitiveContains("G4 Dome")
            if over1080pModel, let u = availableStreams.medium { return (.medium, u) }
            if let u = availableStreams.high { return (.high, u) }
            if let u = availableStreams.medium { return (.medium, u) }
            if let u = availableStreams.low { return (.low, u) }
        }
        return availableStreams.availableStreams.first.map { ($0.quality, $0.url) }
    }
}
