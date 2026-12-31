import AtriumMedia
import AtriumSDK
import Foundation

/// Flagship first-party Atrium plugin bridging UniFi Protect cameras, doorbells, HKSV,
/// snapshots, motion events, and two-way audio talkback into Apple Home through `AtriumSDK`.
public actor AtriumProtectPlugin: AtriumPlugin {
    public static let pluginID = "dev.atrium.unifi-protect"

    public nonisolated let manifest = PluginManifest(
        id: AtriumProtectPlugin.pluginID,
        name: "UniFi Protect",
        version: "1.0.0",
        summary: "Native UniFi Protect cameras, doorbells, HKSV recording, and two-way audio with zero transcoding.",
        author: "Atrium",
        iconSymbol: "video.badge.waveform",
        runtimeKind: .inProcess,
        configSchema: PluginConfigSchema(fields: [
            ConfigField(
                key: "host",
                label: "Console Host / IP",
                kind: .host,
                placeholder: "192.168.1.1",
                helpText: "Local IP address or hostname of your UniFi OS / Protect console (UDM Pro, UNVR, Cloud Key).",
                isRequired: true
            ),
            ConfigField(
                key: "port",
                label: "HTTPS Port",
                kind: .integer(min: 1, max: 65_535),
                placeholder: "443",
                isRequired: false,
                defaultValue: 443
            ),
            ConfigField(
                key: "apiKey",
                label: "Integration API Key",
                kind: .secret,
                placeholder: "Paste Protect API key",
                helpText: "Generated in UniFi Protect → Settings → Control Plane → Integrations.",
                isRequired: true
            ),
            ConfigField(
                key: "pinnedSHA256",
                label: "Pinned TLS SHA-256",
                kind: .string,
                placeholder: "Captured automatically on first connect (TOFU)",
                helpText: "Leaf certificate SHA-256 fingerprint pinned automatically on first connect. Clear to re-pin.",
                isRequired: false
            ),
        ]),
        actions: [
            PluginActionDescriptor(id: "testConnection", title: "Test Connection", symbol: "checkmark.shield"),
            PluginActionDescriptor(id: "refreshCameras", title: "Refresh Cameras", symbol: "arrow.clockwise"),
            PluginActionDescriptor(id: "reconnectStreams", title: "Reconnect Streams", symbol: "waveform.path.ecg"),
        ]
    )

    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var protectClient: ProtectClient?
    private var workers: [String: ProtectCameraWorker] = [:]
    private var eventTask: Task<Void, Never>?
    private var deviceEventTask: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?

    public init() {}

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        await connectAndDiscover(context: context)
    }

    public func stop() async {
        telemetryTask?.cancel()
        telemetryTask = nil

        eventTask?.cancel()
        eventTask = nil

        deviceEventTask?.cancel()
        deviceEventTask = nil

        for worker in workers.values {
            await worker.stop()
        }
        workers.removeAll()

        protectClient?.close()
        protectClient = nil
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        self.config = config
        guard let context else { return }
        await stop()
        await connectAndDiscover(context: context)
    }

    public func handleNetworkRestored() async {
        await context?.log(.info, "Network restored; reconnecting active Protect RTSPS streams")
        for worker in workers.values {
            await worker.reconnectRTSP()
        }
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else {
            return .failure("UniFi Protect plugin has not been initialized.")
        }

        switch actionID {
        case "testConnection":
            return await handleTestConnection(context: context)

        case "refreshCameras":
            await stop()
            await connectAndDiscover(context: context)
            return .success("Refreshed \(workers.count) Protect camera(s).")

        case "reconnectStreams":
            for worker in workers.values {
                await worker.reconnectRTSP()
            }
            return .success("Triggered RTSPS stream reconnect.")

        case "setCameraEnabled":
            guard let cameraID = payload["deviceId"]?.stringValue ?? payload["cameraId"]?.stringValue,
                  let enabled = payload["enabled"]?.boolValue,
                  let worker = workers[cameraID]
            else {
                return .failure("Missing deviceId or enabled flag.")
            }
            var pref = loadCameraPreference(cameraID: cameraID, fallbackName: worker.camera.name)
            pref.isEnabled = enabled
            try await saveCameraPreference(pref, cameraID: cameraID, context: context)
            await worker.applyPreference(pref)
            await publishDeviceSummaries(context: context)
            return .success("\(pref.displayName) \(enabled ? "enabled" : "disabled") in HomeKit.")

        case "setCameraChannel":
            guard let cameraID = payload["deviceId"]?.stringValue ?? payload["cameraId"]?.stringValue,
                  let rawChannel = payload["channel"]?.stringValue,
                  let channel = ProtectChannelPreference(rawValue: rawChannel),
                  let worker = workers[cameraID]
            else {
                return .failure("Missing deviceId or valid channel.")
            }
            var pref = loadCameraPreference(cameraID: cameraID, fallbackName: worker.camera.name)
            pref.channel = channel
            try await saveCameraPreference(pref, cameraID: cameraID, context: context)
            await worker.applyPreference(pref)
            await publishDeviceSummaries(context: context)
            return .success("Set \(pref.displayName) channel to \(channel.label).")

        case "setCameraStreamMode":
            guard let cameraID = payload["deviceId"]?.stringValue ?? payload["cameraId"]?.stringValue,
                  let rawMode = payload["streamMode"]?.stringValue,
                  let mode = ProtectStreamMode(rawValue: rawMode),
                  let worker = workers[cameraID]
            else {
                return .failure("Missing deviceId or valid streamMode.")
            }
            var pref = loadCameraPreference(cameraID: cameraID, fallbackName: worker.camera.name)
            pref.streamMode = mode
            try await saveCameraPreference(pref, cameraID: cameraID, context: context)
            await worker.applyPreference(pref)
            await publishDeviceSummaries(context: context)
            return .success("Set \(pref.displayName) stream mode to \(mode.label).")

        case "setCameraSmartSensors":
            guard let cameraID = payload["deviceId"]?.stringValue ?? payload["cameraId"]?.stringValue,
                  let enabled = payload["enabled"]?.boolValue,
                  let worker = workers[cameraID]
            else {
                return .failure("Missing deviceId or enabled flag.")
            }
            var pref = loadCameraPreference(cameraID: cameraID, fallbackName: worker.camera.name)
            pref.exposeSmartDetectSensors = enabled
            try await saveCameraPreference(pref, cameraID: cameraID, context: context)
            await worker.applyPreference(pref)
            await publishDeviceSummaries(context: context)
            return .success("\(enabled ? "Enabled" : "Disabled") Smart AI sensors on \(pref.displayName).")

        case "setCameraStatusLight":
            guard let cameraID = payload["deviceId"]?.stringValue ?? payload["cameraId"]?.stringValue,
                  let enabled = payload["enabled"]?.boolValue,
                  let worker = workers[cameraID]
            else {
                return .failure("Missing deviceId or enabled flag.")
            }
            let confirmed = try await worker.setStatusLight(enabled)
            await publishDeviceSummaries(context: context)
            return .success("Status light on \(worker.camera.name) turned \(confirmed ? "ON" : "OFF").")

        case "enableRTSPSStreams":
            guard let cameraID = payload["deviceId"]?.stringValue ?? payload["cameraId"]?.stringValue,
                  let protectClient,
                  let worker = workers[cameraID]
            else {
                return .failure("Protect is not connected or camera not found.")
            }
            let streams = try await protectClient.createRTSPSStreams(
                cameraID: cameraID,
                qualities: [.high, .medium]
            )
            await worker.updateAvailableStreams(streams)
            await worker.stop()
            await worker.start()
            await publishDeviceSummaries(context: context)
            return .success("Enabled RTSPS streams on \(worker.camera.name).")

        default:
            return .failure("Unknown Protect action '\(actionID)'.")
        }
    }

    // MARK: - Internals

    private func connectAndDiscover(context: any PluginContext) async {
        let host = (config["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let port = config["port"]?.intValue ?? 443
        let apiKey = (try? await context.loadSecret(key: "apiKey"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !host.isEmpty, !apiKey.isEmpty else {
            await context.publishStatus(.degraded("Configure Console Host and Integration API Key to connect."), detail: "Not configured")
            await context.publishDevices([])
            return
        }

        let pinnedRaw = (config["pinnedSHA256"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tlsPolicy: TLSPinPolicy = pinnedRaw.isEmpty
            ? .trustOnFirstUse
            : .pinnedSHA256(TLSPinPolicy.normalizeFingerprint(pinnedRaw))

        await context.publishStatus(.starting, detail: "Connecting to \(host)...")

        let client = ProtectClient(
            configuration: ProtectClientConfiguration(
                host: host,
                port: port,
                apiKey: apiKey,
                tlsPolicy: tlsPolicy
            )
        )
        self.protectClient = client

        do {
            let meta = try? await client.fetchMetaInfo()
            let discovered = try await client.fetchCameras()

            // Persist TOFU leaf SHA-256 fingerprint automatically on first connect
            var finalTLSPolicy = tlsPolicy
            if case .trustOnFirstUse = tlsPolicy, let observed = client.observedServerFingerprint {
                let normalized = TLSPinPolicy.normalizeFingerprint(observed)
                finalTLSPolicy = .pinnedSHA256(normalized)
                config["pinnedSHA256"] = .string(TLSPinPolicy.formatFingerprint(normalized))
                try? await context.persistConfig(config)
                await context.log(.info, "Pinned Protect TLS SHA-256 via TOFU: \(TLSPinPolicy.formatFingerprint(normalized))")
            }

            let rtspPolicy: RTSPTLSPolicy
            switch finalTLSPolicy {
            case .pinnedSHA256(let fp): rtspPolicy = .pinnedSHA256(fp)
            case .system: rtspPolicy = .system
            case .trustOnFirstUse: rtspPolicy = .trustOnFirstUse
            }

            var configDirty = false
            var camerasMap = config["cameras"]?.objectValue ?? [:]
            for cam in discovered {
                if camerasMap[cam.id] == nil {
                    let defaultPref = ProtectCameraPreference(
                        displayName: cam.name,
                        isEnabled: false,
                        channel: .auto
                    )
                    camerasMap[cam.id] = defaultPref.toJSONValue()
                    configDirty = true
                }
            }
            if configDirty {
                config["cameras"] = .object(camerasMap)
                try? await context.persistConfig(config)
            }

            for (idx, cam) in discovered.enumerated() {
                if idx > 0 {
                    // Pace per-camera RTSPS stream lookups slightly to stay well under UniFi Protect's Integration API rate limit.
                    try? await Task.sleep(for: .milliseconds(110))
                }
                let pref = loadCameraPreference(cameraID: cam.id, fallbackName: cam.name)
                let streams: ProtectRTSPSStreams
                do {
                    streams = try await client.fetchRTSPSStreams(cameraID: cam.id)
                } catch {
                    await context.log(.warning, "Failed to fetch RTSPS streams for '\(cam.name)': \(error.localizedDescription)")
                    streams = ProtectRTSPSStreams()
                }
                let worker = ProtectCameraWorker(
                    camera: cam,
                    preference: pref,
                    availableStreams: streams,
                    protectClient: client,
                    rtspTLSPolicy: rtspPolicy,
                    context: context
                )
                workers[cam.id] = worker
                if pref.isEnabled {
                    Task { await worker.start() }
                }
            }

            let versionLabel = meta?.applicationVersion.map { "v\($0)" } ?? ""
            await context.publishStatus(.running, detail: "Connected to \(host) \(versionLabel) • \(discovered.count) camera(s)".trimmingCharacters(in: .whitespaces))
            await context.log(.info, "Discovered \(discovered.count) UniFi Protect camera(s) on \(host)")

            await publishDeviceSummaries(context: context)
            startEventLoop(client: client, context: context)
            startTelemetryLoop(context: context)
        } catch {
            await context.log(.error, "UniFi Protect connection failed: \(error.localizedDescription)")
            await context.publishStatus(.error(error.localizedDescription), detail: nil)
        }
    }

    private func handleTestConnection(context: any PluginContext) async -> PluginActionResult {
        let host = (config["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let port = config["port"]?.intValue ?? 443
        let apiKey = (try? await context.loadSecret(key: "apiKey"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !host.isEmpty, !apiKey.isEmpty else {
            return .failure("Enter Console Host and Integration API Key first, then Save.")
        }

        let pinnedRaw = (config["pinnedSHA256"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tlsPolicy: TLSPinPolicy = pinnedRaw.isEmpty
            ? .trustOnFirstUse
            : .pinnedSHA256(TLSPinPolicy.normalizeFingerprint(pinnedRaw))

        let probe = ProtectClient(
            configuration: ProtectClientConfiguration(host: host, port: port, apiKey: apiKey, tlsPolicy: tlsPolicy)
        )
        defer { probe.close() }

        do {
            let cams = try await probe.fetchCameras()
            return .success("Connected to \(host) — found \(cams.count) camera(s).")
        } catch {
            return .failure("Connection failed: \(error.localizedDescription)")
        }
    }

    private func startEventLoop(client: ProtectClient, context: any PluginContext) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            do {
                for try await event in client.subscribeEvents() {
                    guard !Task.isCancelled, let self else { break }
                    await self.dispatchProtectEvent(event)
                }
            } catch {
                if !Task.isCancelled {
                    await context.log(.warning, "Protect event stream ended: \(error.localizedDescription)")
                }
            }
        }

        deviceEventTask?.cancel()
        deviceEventTask = Task { [weak self] in
            do {
                for try await event in client.subscribeDeviceUpdates() {
                    guard !Task.isCancelled, let self else { break }
                    await self.dispatchProtectEvent(event)
                }
            } catch {
                if !Task.isCancelled {
                    await context.log(.warning, "Protect device update stream ended: \(error.localizedDescription)")
                }
            }
        }
    }

    private func startTelemetryLoop(context: any PluginContext) {
        telemetryTask?.cancel()
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                await self.publishDeviceSummaries(context: context)
            }
        }
    }

    private func dispatchProtectEvent(_ event: ProtectEvent) async {
        let cameraID: String?
        switch event {
        case .motionChanged(let id, _, _): cameraID = id
        case .doorbellRing(let id, _): cameraID = id
        case .smartDetection(let id, _, _): cameraID = id
        case .cameraConnectivityChanged(let id, _, _): cameraID = id
        case .statusLightChanged(let id, _, _): cameraID = id
        case .other(_, let id, _, _): cameraID = id
        }
        guard let cameraID, let worker = workers[cameraID] else { return }
        await worker.handleProtectEvent(event)
    }

    private func publishDeviceSummaries(context: any PluginContext) async {
        var list: [PluginDeviceSummary] = []
        list.reserveCapacity(workers.count)
        for worker in workers.values {
            list.append(await worker.deviceSummary())
        }
        list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        await context.publishDevices(list)
    }

    private func loadCameraPreference(cameraID: String, fallbackName: String) -> ProtectCameraPreference {
        if let val = config["cameras"]?[cameraID] {
            return ProtectCameraPreference.fromJSONValue(val, fallbackName: fallbackName)
        }
        return ProtectCameraPreference(displayName: fallbackName, isEnabled: false, channel: .auto)
    }

    private func saveCameraPreference(
        _ pref: ProtectCameraPreference,
        cameraID: String,
        context: any PluginContext
    ) async throws {
        var camerasMap = config["cameras"]?.objectValue ?? [:]
        camerasMap[cameraID] = pref.toJSONValue()
        config["cameras"] = .object(camerasMap)
        try await context.persistConfig(config)
    }
}
