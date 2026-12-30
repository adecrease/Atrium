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

/// Persisted per-camera settings inside `AtriumProtectPlugin`'s config dictionary.
public struct ProtectCameraPreference: Sendable, Codable, Equatable {
    public var displayName: String
    public var isEnabled: Bool
    public var channel: ProtectChannelPreference

    public init(displayName: String, isEnabled: Bool = false, channel: ProtectChannelPreference = .auto) {
        self.displayName = displayName
        self.isEnabled = isEnabled
        self.channel = channel
    }

    public func toJSONValue() -> JSONValue {
        .object([
            "displayName": .string(displayName),
            "isEnabled": .bool(isEnabled),
            "channel": .string(channel.rawValue),
        ])
    }

    public static func fromJSONValue(_ value: JSONValue, fallbackName: String) -> ProtectCameraPreference {
        let name = value["displayName"]?.stringValue ?? fallbackName
        let enabled = value["isEnabled"]?.boolValue ?? false
        let channelRaw = value["channel"]?.stringValue ?? "auto"
        let channel = ProtectChannelPreference(rawValue: channelRaw) ?? .auto
        return ProtectCameraPreference(displayName: name, isEnabled: enabled, channel: channel)
    }
}

/// Live worker state of a single UniFi Protect camera managed by `AtriumProtectPlugin`.
public enum ProtectCameraWorkerState: String, Sendable, Equatable {
    case disabled
    case stopped
    case starting
    case streaming
    case reconnecting
    case needsStreams
    case error

    public var label: String {
        switch self {
        case .disabled: return "Disabled"
        case .stopped: return "Stopped"
        case .starting: return "Starting"
        case .streaming: return "Streaming"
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
    private var cameraHandle: (any CameraAccessoryHandle)?
    private var watchdogTask: Task<Void, Never>?

    private var state: ProtectCameraWorkerState = .disabled
    private var lastError: String?
    private var isMotionActive = false
    private var lastMotionAt: Date?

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
        self.state = preference.isEnabled ? .stopped : .disabled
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
        state = .starting
        lastError = nil

        // 1. Connect RTSPS ingest (best-effort short warmup so SPS reports exact native resolution)
        do {
            try await connectRTSP(rawURL: rawURL)
            try? await Task.sleep(for: .milliseconds(700))
        } catch {
            await context.log(.warning, "Initial RTSPS connect failed for \(camera.name): \(error.localizedDescription)")
            lastError = error.localizedDescription
            state = .reconnecting
        }

        // 2. Register standalone HomeKit Camera accessory via AtriumSDK
        do {
            try await registerCameraIfNeeded()
            if state == .starting {
                state = .streaming
            }
        } catch {
            await context.log(.error, "Failed to register HomeKit camera '\(camera.name)': \(error.localizedDescription)")
            lastError = error.localizedDescription
            state = .error
            return
        }

        // 3. Start stall watchdog + exponential-backoff reconnect
        startWatchdog(rawURL: rawURL)
    }

    public func stop() async {
        watchdogTask?.cancel()
        watchdogTask = nil

        if cameraHandle != nil {
            await context.unregisterAccessory(id: camera.id)
            cameraHandle = nil
        }

        await rtspClient?.stopGracefully()
        rtspClient = nil

        state = preference.isEnabled ? .stopped : .disabled
    }

    public func applyPreference(_ newPref: ProtectCameraPreference) async {
        let wasEnabled = preference.isEnabled
        let oldChannel = preference.channel
        preference = newPref

        if !newPref.isEnabled {
            await stop()
            state = .disabled
            return
        }

        if !wasEnabled || oldChannel != newPref.channel || state == .stopped || state == .needsStreams || state == .error {
            await stop()
            await start()
        }
    }

    public func reconnectRTSP() async {
        guard preference.isEnabled,
              let (_, rawURL) = selectStream(preference: preference.channel)
        else { return }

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

    public func handleProtectEvent(_ event: ProtectEvent) async {
        switch event {
        case .motionChanged(_, let active, let ts):
            isMotionActive = active
            if active { lastMotionAt = ts }
            await cameraHandle?.setMotionDetected(active)

        case .doorbellRing(_, let ts):
            lastMotionAt = ts
            await cameraHandle?.triggerDoorbellRing()

        default:
            break
        }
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
        if !camera.isConnected { tags.append("Offline in Protect") }

        return PluginDeviceSummary(
            id: camera.id,
            name: preference.displayName,
            subtitle: tags.joined(separator: " • "),
            iconSymbol: camera.isDoorbell ? "bell.and.waves.left.and.right" : "video",
            statusLabel: state.label,
            isHealthy: state == .streaming || state == .disabled,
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
            enableHKSV: true,
            nativeWidth: width,
            nativeHeight: height,
            maxFPS: 30,
            audioSampleRateHz: track?.audioSampleRate,
            streamCount: 4,
            standalonePort: nil,
            ringBuffer: ringBuffer,
            fetchSnapshot: {
                try await pClient.fetchSnapshot(cameraID: camID, highQuality: false)
            },
            createTalkbackEndpoint: talkbackBuilder
        )

        self.cameraHandle = try await context.registerCameraAccessory(descriptor)
    }

    private func startWatchdog(rawURL: String) {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            var lastVideoFrames: UInt64 = 0
            var stalledChecks = 0
            var backoffSeconds: Double = 2.0

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self else { break }

                let stats = await self.ringBuffer.stats()
                if stats.totalVideoFrames > lastVideoFrames {
                    lastVideoFrames = stats.totalVideoFrames
                    stalledChecks = 0
                    backoffSeconds = 2.0
                    await self.markStreamingHealthy()
                } else {
                    stalledChecks += 1
                    if stalledChecks >= 2 {
                        await self.attemptWatchdogReconnect(rawURL: rawURL)
                        try? await Task.sleep(for: .seconds(backoffSeconds))
                        backoffSeconds = min(backoffSeconds * 2.0, 30.0)
                    }
                }
            }
        }
    }

    private func markStreamingHealthy() {
        if state != .streaming {
            state = .streaming
            lastError = nil
        }
    }

    private func attemptWatchdogReconnect(rawURL: String) async {
        state = .reconnecting
        await context.log(.warning, "RTSPS stream stalled on '\(camera.name)'; reconnecting...")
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
