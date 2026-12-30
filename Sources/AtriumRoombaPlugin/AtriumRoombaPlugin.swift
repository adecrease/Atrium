import AtriumSDK
import Foundation

/// Pure-Swift local-LAN iRobot Roomba plugin exposing your Roomba natively to Apple Home
/// as a **Matter 1.4 Robotic Vacuum Cleaner (`0x0074`)** with room-by-room cleaning (`ServiceArea`),
/// battery/charging status (`PowerSource`), and bin-full/stuck error reporting.
public actor AtriumRoombaPlugin: AtriumPlugin {
    public nonisolated let manifest = PluginManifest(
        id: "dev.atrium.roomba",
        name: "iRobot Roomba (Matter)",
        version: "1.0.0",
        summary: "Local TLS MQTT control for iRobot Roomba (j7+/j8+/i7/s9) exposed to Apple Home as a native Matter 1.4 Robotic Vacuum Cleaner with room selection.",
        author: "Atrium",
        iconSymbol: "circle.circle.fill",
        runtimeKind: .inProcess,
        configSchema: PluginConfigSchema(fields: [
            ConfigField(
                key: "host",
                label: "Roomba Local IP",
                kind: .host,
                placeholder: "192.168.1.50",
                helpText: "Click 'Discover Roomba on LAN' to auto-detect IP and BLID via UDP 5678, or enter manually.",
                isRequired: true,
                section: "Roomba Connection"
            ),
            ConfigField(
                key: "blid",
                label: "Roomba BLID (Robot ID)",
                kind: .string,
                placeholder: "0123456789ABCDEF0123456789ABCDEF",
                helpText: "Unique 32-character robot identifier (auto-filled by LAN Discovery).",
                isRequired: true,
                section: "Roomba Connection"
            ),
            ConfigField(
                key: "robotPassword",
                label: "Local MQTT Password",
                kind: .secret,
                placeholder: ":1:1701268357:...",
                helpText: "Your Roomba's local port-8883 MQTT password (stored securely in Atrium's secret store).",
                isRequired: true,
                section: "Roomba Connection"
            ),
            ConfigField(
                key: "robotName",
                label: "Display Name",
                kind: .string,
                placeholder: "Roomba j8+",
                isRequired: false,
                defaultValue: .string("Roomba"),
                section: "Roomba Connection"
            ),
            ConfigField(
                key: "model",
                label: "Model",
                kind: .string,
                placeholder: "j8+",
                isRequired: false,
                defaultValue: .string("j8+"),
                section: "Roomba Connection"
            ),

            // Room Cleaning & Matter ServiceArea section
            ConfigField(
                key: "pmapId",
                label: "Smart Map ID (pmap_id)",
                kind: .string,
                placeholder: "EXAMPLE_PMAP_ID",
                helpText: "Required for room-by-room cleaning in Apple Home. Auto-captured from Roomba when available.",
                isRequired: false,
                section: "Rooms & Smart Map (Matter Service Area)"
            ),
            ConfigField(
                key: "userPmapvId",
                label: "Map Version (user_pmapv_id)",
                kind: .string,
                placeholder: "251205T171510",
                isRequired: false,
                section: "Rooms & Smart Map (Matter Service Area)"
            ),
            ConfigField(
                key: "rooms",
                label: "Rooms (region_id:Name, comma-separated)",
                kind: .string,
                placeholder: "3:Kitchen, 5:Living Room, 6:Dining Room, 1:Hallway",
                helpText: "Maps Roomba region IDs to friendly room names exposed via Matter 1.4 ServiceArea for Apple Home & Siri.",
                isRequired: false,
                section: "Rooms & Smart Map (Matter Service Area)"
            ),
            ConfigField(
                key: "stopBehaviour",
                label: "Stop Behaviour",
                kind: .select(options: [
                    ConfigSelectOption(value: "dock", label: "Stop & Return to Dock (Recommended)"),
                    ConfigSelectOption(value: "pause", label: "Pause in Place"),
                ]),
                isRequired: false,
                defaultValue: .string("dock"),
                section: "Rooms & Smart Map (Matter Service Area)"
            ),

            // Advanced Matter port
            ConfigField(
                key: "matterPort",
                label: "Fixed Matter UDP Port (Optional)",
                kind: .integer(min: 1024, max: 65535),
                placeholder: "Auto (e.g. 5541)",
                helpText: "Leave blank for an automatic UDP port, or set a fixed port (avoid 5540 if Homebridge Matter is still running).",
                isRequired: false,
                section: "Advanced"
            ),
        ]),
        actions: [
            PluginActionDescriptor(id: "discoverLAN", title: "Discover Roomba on LAN", symbol: "antenna.radiowaves.left.and.right"),
            PluginActionDescriptor(id: "cleanNow", title: "Clean Now", symbol: "play.fill"),
            PluginActionDescriptor(id: "pauseResume", title: "Pause / Resume", symbol: "pause.circle"),
            PluginActionDescriptor(id: "returnHome", title: "Return to Dock", symbol: "house"),
        ]
    )

    private let streamFactory: any RoombaTLSStreamFactory
    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var mqttClient: RoombaLocalMQTTClient?
    private var liveState = RoombaLiveState()
    private var selectedAreaIDs: [UInt32] = []
    private var cleanMode: String = "vacuum"
    private var registeredAccessoryID: String?

    public init(streamFactory: any RoombaTLSStreamFactory = NWRoombaTLSStreamFactory()) {
        self.streamFactory = streamFactory
    }

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        await connectIfConfigured(context: context)
    }

    public func stop() async {
        if let client = mqttClient {
            await client.stop()
            mqttClient = nil
        }
        if let accID = registeredAccessoryID, let context {
            await context.unregisterMatterRVC(id: accID)
            registeredAccessoryID = nil
        }
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        self.config = config
        guard let context else { return }
        if let client = mqttClient {
            await client.stop()
            mqttClient = nil
        }
        await connectIfConfigured(context: context)
    }

    public func handleNetworkRestored() async {
        guard let context else { return }
        await connectIfConfigured(context: context)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else { return .failure("Plugin not started.") }

        switch actionID {
        case "discoverLAN":
            let found = await RoombaLANDiscovery.discover(timeoutSeconds: 2.5)
            guard let first = found.first else {
                return .failure("No Roomba responded to UDP 5678 broadcast on your local network.")
            }
            var updated = config
            updated["host"] = .string(first.ip)
            updated["blid"] = .string(first.blid)
            if (updated["robotName"]?.stringValue ?? "").isEmpty {
                updated["robotName"] = .string(first.robotName)
            }
            if (updated["model"]?.stringValue ?? "").isEmpty {
                updated["model"] = .string(first.sku)
            }
            config = updated
            try? await context.persistConfig(updated)
            return .success("Discovered \(first.robotName) (\(first.sku)) at \(first.ip) • BLID \(first.blid). Enter your local MQTT password and Save & Apply.")

        case "cleanNow":
            await handleMatterCommand(.init(kind: "startCleaning", areaIDs: selectedAreaIDs, cleanMode: cleanMode))
            return .success("Sent Start Cleaning command to Roomba.")

        case "pauseResume":
            let isPaused = liveState.phase == "stop" && liveState.cycle != "none"
            await handleMatterCommand(.init(kind: isPaused ? "resume" : "pause"))
            return .success(isPaused ? "Sent Resume command to Roomba." : "Sent Pause command to Roomba.")

        case "returnHome":
            await handleMatterCommand(.init(kind: "goHome"))
            return .success("Sent Return to Dock command to Roomba.")

        default:
            return .failure("Unknown action '\(actionID)'")
        }
    }

    // MARK: - Connection & Matter Registration

    private func connectIfConfigured(context: any PluginContext) async {
        let host = (config["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let blid = (config["blid"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = (try? await context.loadSecret(key: "robotPassword"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !host.isEmpty, !blid.isEmpty, !password.isEmpty else {
            await context.publishStatus(.degraded("Needs Roomba IP, BLID & local password"), detail: "Click 'Discover Roomba on LAN' or enter credentials.")
            await context.publishDevices([])
            return
        }

        let name = nonEmpty(config["robotName"]?.stringValue) ?? "Roomba"
        let model = nonEmpty(config["model"]?.stringValue) ?? "j8+"
        let fixedPort: UInt16? = config["matterPort"]?.intValue.flatMap { UInt16(exactly: $0) }
        let rooms = configuredRooms()

        let accID = "roomba-\(blid)"
        let initialMatter = liveState.toMatterRVCState(
            rooms: rooms,
            selectedAreaIDs: selectedAreaIDs,
            cleanMode: cleanMode
        )

        if registeredAccessoryID != accID {
            if let old = registeredAccessoryID {
                await context.unregisterMatterRVC(id: old)
            }
            let descriptor = MatterRVCDescriptor(
                id: accID,
                name: name,
                manufacturer: "iRobot",
                model: model,
                serialNumber: blid,
                firmwareRevision: liveState.softwareVersion ?? "1.0.0",
                port: fixedPort,
                initialState: initialMatter
            )
            do {
                try await context.registerMatterRVC(descriptor) { [weak self] _, cmd in
                    await self?.handleMatterCommand(cmd)
                }
                registeredAccessoryID = accID
            } catch {
                await context.log(.error, "Failed to register Matter RVC node: \(error.localizedDescription)")
                await context.publishStatus(.error(error.localizedDescription), detail: nil)
                return
            }
        } else {
            await context.updateMatterRVCState(id: accID, state: initialMatter)
        }

        let client = RoombaLocalMQTTClient(
            host: host,
            blid: blid,
            password: password,
            streamFactory: streamFactory,
            onStateUpdate: { [weak self] newState in
                await self?.handleRoombaStateUpdate(newState)
            },
            onLog: { [weak self] msg in
                await self?.logMessage(msg)
            }
        )
        self.mqttClient = client
        await client.start()

        await context.publishStatus(.starting, detail: "Connecting to \(name) at \(host):8883…")
        await publishDeviceSummary()
    }

    private func handleRoombaStateUpdate(_ newState: RoombaLiveState) async {
        self.liveState = newState
        guard let context else { return }

        // Auto-capture pmap_id / user_pmapv_id if not configured yet
        if let pmap = newState.activePmapID, (config["pmapId"]?.stringValue ?? "").isEmpty {
            config["pmapId"] = .string(pmap)
            if let v = newState.activeUserPmapvID { config["userPmapvId"] = .string(v) }
            try? await context.persistConfig(config)
        }

        if let accID = registeredAccessoryID {
            let matterState = newState.toMatterRVCState(
                rooms: configuredRooms(),
                selectedAreaIDs: selectedAreaIDs,
                cleanMode: cleanMode
            )
            await context.updateMatterRVCState(id: accID, state: matterState)
        }

        if newState.isConnected {
            let name = nonEmpty(config["robotName"]?.stringValue) ?? "Roomba"
            await context.publishStatus(
                .running,
                detail: "\(name) • \(newState.humanPhaseLabel) • Battery \(newState.batteryPercent)%"
            )
        } else {
            await context.publishStatus(.degraded("Reconnecting to Roomba…"), detail: "Roomba allows 1 local MQTT client at a time.")
        }

        await publishDeviceSummary()
    }

    private func handleMatterCommand(_ command: MatterRVCCommandEvent) async {
        guard let context else { return }
        let rooms = configuredRooms()

        do {
            switch command.kind {
            case "selectAreas":
                selectedAreaIDs = command.areaIDs
                await syncMatterState()

            case "setCleanMode":
                if let m = command.cleanMode {
                    cleanMode = m
                    await syncMatterState()
                }

            case "startCleaning":
                let targetAreaIDs = command.areaIDs.isEmpty ? selectedAreaIDs : command.areaIDs
                let effectiveCleanMode = command.cleanMode ?? cleanMode
                let twoPass = (effectiveCleanMode == "deepClean")
                let pmapID = nonEmpty(config["pmapId"]?.stringValue) ?? liveState.activePmapID
                let userPmapvID = nonEmpty(config["userPmapvId"]?.stringValue) ?? liveState.activeUserPmapvID

                let regionIDs: [String] = targetAreaIDs.compactMap { aid in
                    rooms.first(where: { $0.areaID == aid })?.regionID
                }

                if let pmapID, !regionIDs.isEmpty {
                    await context.log(.info, "Starting Roomba room clean (pmap=\(pmapID), regions=\(regionIDs.joined(separator: ",")), twoPass=\(twoPass))")
                    try await mqttClient?.sendCleanRegions(
                        pmapID: pmapID,
                        userPmapvID: userPmapvID,
                        regionIDs: regionIDs,
                        twoPass: twoPass
                    )
                } else {
                    await context.log(.info, "Starting Roomba full-home clean")
                    try await mqttClient?.sendSimpleCommand("start")
                }

            case "stopToIdle":
                let stopPref = config["stopBehaviour"]?.stringValue ?? "dock"
                if stopPref == "pause" {
                    try await mqttClient?.sendSimpleCommand("pause")
                } else {
                    try await mqttClient?.sendSimpleCommand("stop")
                    try? await Task.sleep(for: .milliseconds(400))
                    try await mqttClient?.sendSimpleCommand("dock")
                }

            case "pause":
                try await mqttClient?.sendSimpleCommand("pause")

            case "resume":
                try await mqttClient?.sendSimpleCommand("resume")

            case "goHome":
                if liveState.phase == "run" {
                    try? await mqttClient?.sendSimpleCommand("stop")
                    try? await Task.sleep(for: .milliseconds(350))
                }
                try await mqttClient?.sendSimpleCommand("dock")

            default:
                break
            }
        } catch {
            await context.log(.error, "Roomba command '\(command.kind)' failed: \(error.localizedDescription)")
        }
    }

    private func syncMatterState() async {
        guard let accID = registeredAccessoryID, let context else { return }
        let snap = liveState.toMatterRVCState(
            rooms: configuredRooms(),
            selectedAreaIDs: selectedAreaIDs,
            cleanMode: cleanMode
        )
        await context.updateMatterRVCState(id: accID, state: snap)
    }

    private func publishDeviceSummary() async {
        guard let context else { return }
        let name = nonEmpty(config["robotName"]?.stringValue) ?? "Roomba"
        let model = nonEmpty(config["model"]?.stringValue) ?? "j8+"
        let host = config["host"]?.stringValue ?? ""
        let blid = config["blid"]?.stringValue ?? ""
        let rooms = configuredRooms()

        var metrics: [String: String] = [
            "Battery": "\(liveState.batteryPercent)%",
            "Bin": !liveState.binPresent ? "Missing" : (liveState.binFull ? "Full" : "OK"),
        ]
        if !rooms.isEmpty {
            metrics["Rooms"] = "\(rooms.count)"
        }

        let summary = PluginDeviceSummary(
            id: "roomba-\(blid)",
            name: name,
            subtitle: "iRobot \(model) • \(host) • Matter 1.4 RVC",
            iconSymbol: "circle.circle.fill",
            statusLabel: liveState.humanPhaseLabel,
            isHealthy: liveState.isConnected && liveState.errorCode == 0 && !liveState.binFull,
            isExposedToHomeKit: registeredAccessoryID != nil,
            metrics: metrics,
            controls: [
                .button(id: "clean", label: "Clean", symbol: "play.fill", actionID: "cleanNow"),
                .button(id: "dock", label: "Dock", symbol: "house", actionID: "returnHome"),
            ],
            lastError: liveState.binFull ? "Dust bin is full" : (liveState.errorCode != 0 ? "Roomba error \(liveState.errorCode)" : nil)
        )
        await context.publishDevices([summary])
    }

    private func configuredRooms() -> [RoombaRoomRegion] {
        RoombaRoomRegion.parseRoomsString(config["rooms"]?.stringValue ?? "")
    }

    private func logMessage(_ msg: String) async {
        await context?.log(.info, msg)
    }

    private func nonEmpty(_ s: String?) -> String? {
        guard let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
