import AtriumSDK
import Foundation

/// Pure-Swift local LAN plugin for Rain Bird irrigation controllers with LNK / LNK2 Wi-Fi modules
/// (ESP-Me, ESP-Me3, ESP-TM2, ESP-RZXe, ST8-WiFi, etc.), exposing native Apple Home
/// `IrrigationSystem` (`CF`) + linked per-zone `Valve` (`D0`) services with duration sliders & countdowns.
public actor AtriumRainBirdPlugin: AtriumPlugin {
    public static let pluginID = "dev.atrium.rainbird"
    private static let accessoryID = "rainbird-controller"
    private static let rainSensorAccessoryID = "rainbird-rain-sensor"

    public typealias ClientFactory = @Sendable (String, String) -> RainBirdClient

    public nonisolated let manifest = PluginManifest(
        id: AtriumRainBirdPlugin.pluginID,
        name: "Rain Bird Irrigation",
        version: "1.0.0",
        summary: "Local LAN control for Rain Bird LNK/LNK2 irrigation controllers (ESP-Me, ESP-TM2, ST8) exposed natively as an Apple Home Irrigation System.",
        author: "Atrium",
        iconSymbol: "sprinkler.and.droplets.fill",
        runtimeKind: .externalIPC,
        configSchema: PluginConfigSchema(fields: [
            ConfigField(
                key: "host",
                label: "LNK Module IP / Host",
                kind: .host,
                placeholder: "192.168.0.28",
                helpText: "Local IP address of your Rain Bird LNK / LNK2 Wi-Fi module.",
                isRequired: true,
                section: "Controller Connection"
            ),
            ConfigField(
                key: "password",
                label: "Controller Password / PIN",
                kind: .secret,
                placeholder: "Rain Bird controller password",
                helpText: "The password configured in the Rain Bird mobile app (stored securely in Atrium's 0600 secret store).",
                isRequired: true,
                section: "Controller Connection"
            ),
            ConfigField(
                key: "controllerName",
                label: "Display Name",
                kind: .string,
                placeholder: "Rain Bird Irrigation",
                isRequired: false,
                defaultValue: "Rain Bird Irrigation",
                section: "Controller Connection"
            ),
            ConfigField(
                key: "defaultDurationMinutes",
                label: "Default Zone Duration (Minutes)",
                kind: .integer(min: 1, max: 180),
                placeholder: "10",
                helpText: "Default run time when turning a zone on in Apple Home or the Dashboard (1–180 min).",
                isRequired: false,
                defaultValue: 10,
                section: "Zones & Polling"
            ),
            ConfigField(
                key: "pollIntervalSeconds",
                label: "Idle Poll Interval (Seconds)",
                kind: .integer(min: 15, max: 300),
                placeholder: "60",
                helpText: "How often to poll when idle (polls every 10s automatically while watering to stay gentle on the LNK bus).",
                isRequired: false,
                defaultValue: 60,
                section: "Zones & Polling"
            ),
            ConfigField(
                key: "zoneNames",
                label: "Zone Names (zone:Name, comma-separated)",
                kind: .string,
                placeholder: "1:Front Lawn, 2:Backyard, 3:Side Beds, 4:Garden",
                helpText: "Optional custom names for each discovered zone. Unlisted zones default to 'Zone 1', 'Zone 2', etc.",
                isRequired: false,
                section: "Zones & Polling"
            ),
            ConfigField(
                key: "exposeRainSensor",
                label: "Expose Rain Sensor in HomeKit",
                kind: .boolean,
                helpText: "Adds a separate Leak/Rain sensor accessory if your Rain Bird controller has a physical rain sensor wired.",
                isRequired: false,
                defaultValue: false,
                section: "Zones & Polling"
            ),
            ConfigField(
                key: "zoneDisplayMode",
                label: "Apple Home Tile Layout",
                kind: .select(options: [
                    ConfigSelectOption(value: "unified", label: "Single Irrigation Controller (Grouped Zones)"),
                    ConfigSelectOption(value: "separate", label: "Individual Valve Tile per Zone"),
                ]),
                helpText: "Grouped Zones exposes one native IrrigationSystem accessory. Individual Valve Tile exposes each zone as its own controllable sprinkler tile in rooms and the Water view.",
                isRequired: false,
                defaultValue: "unified",
                section: "Zones & Polling"
            ),
        ]),
        actions: [
            PluginActionDescriptor(id: "testConnection", title: "Test Connection", symbol: "checkmark.circle"),
            PluginActionDescriptor(id: "syncNow", title: "Refresh Now", symbol: "arrow.clockwise"),
            PluginActionDescriptor(id: "stopAll", title: "Stop All Watering", symbol: "stop.circle.fill", isDestructive: true),
        ]
    )

    private let clientFactory: ClientFactory

    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var client: RainBirdClient?
    private var pollTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?

    private var modelInfo: RainBirdSIP.ModelAndVersion?
    private var serialNumber: String = "RAINBIRD-0001"
    private var discoveredZones: [Int] = []
    private var activeZones: Set<Int> = []
    private var rainDelayDays: Int = 0
    private var rainSensorTriggered: Bool = false
    private var isControllerActive: Bool = true
    private var isSystemEnabled: Bool = true
    private var isOnline: Bool = false
    private var lastError: String?

    /// Per-zone configured duration in seconds (updated via Apple Home `SetDuration` slider or config default).
    private var zoneDurationSeconds: [Int: Int] = [:]
    /// Estimated completion date per active zone so Apple Home shows a live `RemainingDuration` countdown.
    private var zoneEndDates: [Int: Date] = [:]
    /// Signature of the currently registered HomeKit accessory structure (to avoid unnecessary re-registration).
    private var registeredStructureKey: String?
    /// Active HomeKit accessory IDs currently registered by this plugin.
    private var registeredAccessoryIDs: Set<String> = []

    public init(clientFactory: ClientFactory? = nil) {
        self.clientFactory = clientFactory ?? { host, password in
            RainBirdClient(host: host, password: password)
        }
    }

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        await connectAndStartPolling(context: context)
    }

    public func stop() async {
        pollTask?.cancel()
        pollTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        client = nil
        if let context, !registeredAccessoryIDs.isEmpty {
            for accID in registeredAccessoryIDs.sorted() {
                await context.unregisterAccessory(id: accID)
            }
            registeredAccessoryIDs.removeAll()
            registeredStructureKey = nil
        }
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        self.config = config
        guard let context else { return }
        pollTask?.cancel()
        pollTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        await connectAndStartPolling(context: context)
    }

    public func handleNetworkRestored() async {
        guard let context else { return }
        await pollOnce(context: context)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else {
            return .failure("Rain Bird plugin is not started.")
        }

        switch actionID {
        case "testConnection":
            let host = (config["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = (try? await context.loadSecret(key: "password"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !host.isEmpty, !password.isEmpty else {
                return .failure("Enter the LNK Module IP and Controller Password, click Save & Apply, then test again.")
            }
            let probe = clientFactory(host, password)
            do {
                let snap = try await probe.discoverAndPoll()
                return .success("Connected to Rain Bird \(snap.model.modelName) (SIP v\(snap.model.protocolVersionString)) — \(snap.availableZones.count) zone(s) discovered.")
            } catch {
                return .failure("Connection failed: \(error.localizedDescription)")
            }

        case "syncNow":
            await pollOnce(context: context)
            if isOnline {
                return .success("Synced Rain Bird controller (\(discoveredZones.count) zone(s), \(activeZones.count) watering).")
            }
            return .failure(lastError ?? "Unable to reach Rain Bird controller.")

        case "stopAll":
            guard let client else { return .failure("Rain Bird controller is not configured.") }
            do {
                try await client.stopAllIrrigation()
                activeZones.removeAll()
                zoneEndDates.removeAll()
                await syncHomeKitCharacteristics(context: context)
                await publishDeviceSummaries(context: context)
                await context.log(.info, "Stopped all Rain Bird irrigation zones.")
                return .success("Stopped all watering.")
            } catch {
                return .failure("Failed to stop irrigation: \(error.localizedDescription)")
            }

        case "toggleZone":
            guard let client,
                  let devID = payload["deviceId"]?.stringValue,
                  let zone = Self.parseZoneNumber(fromDeviceID: devID),
                  let active = payload["active"]?.boolValue
            else {
                return .failure("Missing zone deviceId or active state.")
            }
            do {
                if active {
                    let minutes = max(1, durationSeconds(for: zone) / 60)
                    try await startZone(zone, minutes: minutes, client: client, context: context)
                    return .success("Started \(zoneDisplayName(zone)) for \(minutes) min.")
                } else {
                    try await stopAllZones(client: client, context: context)
                    return .success("Stopped watering.")
                }
            } catch {
                return .failure("Rain Bird command failed: \(error.localizedDescription)")
            }

        case "setRainDelay":
            guard let client,
                  let raw = payload["days"]?.stringValue ?? payload["days"]?.intValue.map(String.init),
                  let days = Int(raw)
            else {
                return .failure("Missing rain delay days.")
            }
            do {
                try await client.setRainDelayDays(days)
                rainDelayDays = max(0, min(14, days))
                await syncHomeKitCharacteristics(context: context)
                await publishDeviceSummaries(context: context)
                await context.log(.info, "Set Rain Bird rain delay to \(rainDelayDays) day(s).")
                return .success(rainDelayDays == 0 ? "Cleared Rain Delay." : "Set Rain Delay to \(rainDelayDays) day(s).")
            } catch {
                return .failure("Failed to set Rain Delay: \(error.localizedDescription)")
            }

        default:
            return .failure("Unknown Rain Bird action '\(actionID)'.")
        }
    }

    // MARK: - Connection & Polling

    private func connectAndStartPolling(context: any PluginContext) async {
        let host = (config["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = (try? await context.loadSecret(key: "password"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !host.isEmpty, !password.isEmpty else {
            client = nil
            isOnline = false
            await context.publishStatus(.degraded("Configure LNK IP and Controller Password to connect."), detail: "Not configured")
            await context.publishDevices([])
            return
        }

        let newClient = clientFactory(host, password)
        self.client = newClient
        await context.publishStatus(.starting, detail: "Connecting to Rain Bird at \(host)...")

        await pollOnce(context: context)
        startPollingLoop(context: context)
    }

    private func startPollingLoop(context: any PluginContext) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = await self?.nextPollIntervalSeconds() ?? 60
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { break }
                await self.pollOnce(context: context)
            }
        }
    }

    private func nextPollIntervalSeconds() -> Int {
        if !activeZones.isEmpty {
            return 10
        }
        let configured = config["pollIntervalSeconds"]?.intValue ?? 60
        return max(15, min(300, configured))
    }

    private func pollOnce(context: any PluginContext) async {
        guard let client else { return }

        do {
            if modelInfo == nil || discoveredZones.isEmpty {
                let snap = try await client.discoverAndPoll()
                modelInfo = snap.model
                serialNumber = snap.serialNumber
                discoveredZones = snap.availableZones
                applyPolledRuntimeState(
                    activeZones: snap.activeZones,
                    rainDelayDays: snap.rainDelayDays,
                    rainSensor: snap.rainSensorTriggered,
                    controllerActive: snap.isControllerActive
                )
                isOnline = true
                lastError = nil
                await context.log(
                    .info,
                    "Connected to Rain Bird \(snap.model.modelName) (SIP v\(snap.model.protocolVersionString), \(snap.availableZones.count) zone(s): \(snap.availableZones.map(String.init).joined(separator: ", ")))"
                )
                await registerAccessoryIfNeeded(context: context)
            } else {
                let active = try await client.fetchActiveZones()
                let delayDays = (try? await client.fetchRainDelayDays()) ?? rainDelayDays
                let rainSensor = (try? await client.fetchRainSensorTriggered()) ?? rainSensorTriggered
                let controllerActive = (try? await client.fetchControllerActive()) ?? isControllerActive
                applyPolledRuntimeState(
                    activeZones: active,
                    rainDelayDays: delayDays,
                    rainSensor: rainSensor,
                    controllerActive: controllerActive
                )
                isOnline = true
                lastError = nil
                await registerAccessoryIfNeeded(context: context)
                await syncHomeKitCharacteristics(context: context)
            }

            let modelLabel = modelInfo?.modelName ?? "Rain Bird"
            let statusSummary: String
            if let runningZone = activeZones.sorted().first {
                let remMin = max(1, (remainingSeconds(for: runningZone) + 59) / 60)
                statusSummary = "\(modelLabel) • Watering \(zoneDisplayName(runningZone)) (\(remMin)m left)"
            } else if rainDelayDays > 0 {
                statusSummary = "\(modelLabel) • Rain Delay (\(rainDelayDays)d) • \(discoveredZones.count) zone(s)"
            } else {
                statusSummary = "\(modelLabel) • Idle • \(discoveredZones.count) zone(s)"
            }
            await context.publishStatus(.running, detail: statusSummary)
        } catch {
            isOnline = false
            lastError = error.localizedDescription
            await context.log(.warning, "Rain Bird poll failed: \(error.localizedDescription)")
            await context.publishStatus(.degraded("Unreachable"), detail: error.localizedDescription)
            await syncHomeKitCharacteristics(context: context)
        }

        await publishDeviceSummaries(context: context)
    }

    private func applyPolledRuntimeState(
        activeZones newActive: Set<Int>,
        rainDelayDays newDelay: Int,
        rainSensor: Bool,
        controllerActive: Bool
    ) {
        let now = Date()
        for zone in newActive where !activeZones.contains(zone) {
            if zoneEndDates[zone] == nil {
                zoneEndDates[zone] = now.addingTimeInterval(TimeInterval(durationSeconds(for: zone)))
            }
        }
        for zone in activeZones where !newActive.contains(zone) {
            zoneEndDates.removeValue(forKey: zone)
        }
        activeZones = newActive
        rainDelayDays = newDelay
        rainSensorTriggered = rainSensor
        isControllerActive = controllerActive

        if !activeZones.isEmpty {
            startCountdownTickerIfNeeded()
        } else {
            countdownTask?.cancel()
            countdownTask = nil
        }
    }

    private func startCountdownTickerIfNeeded() {
        guard countdownTask == nil, let context else { return }
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { break }
                let stillActive = await self.tickCountdown(context: context)
                if !stillActive { break }
            }
        }
    }

    private func tickCountdown(context: any PluginContext) async -> Bool {
        guard !activeZones.isEmpty else {
            countdownTask = nil
            return false
        }
        await syncHomeKitCharacteristics(context: context)
        return true
    }

    // MARK: - HomeKit IrrigationSystem + Linked Valve Registration

    private func registerAccessoryIfNeeded(context: any PluginContext) async {
        guard !discoveredZones.isEmpty else { return }

        let controllerName = nonEmpty(config["controllerName"]?.stringValue) ?? "Rain Bird Irrigation"
        let exposeRain = config["exposeRainSensor"]?.boolValue ?? false
        let separateMode = isSeparateZoneMode()
        let namePairs = discoveredZones.map { "\($0)=\(zoneDisplayName($0))" }.joined(separator: ",")
        let structureKey = "\(controllerName)|\(exposeRain)|\(separateMode)|\(namePairs)"
        guard registeredStructureKey != structureKey else { return }

        var desiredIDs: Set<String> = []
        var descriptors: [AccessoryDescriptor] = []

        if separateMode {
            for zone in discoveredZones {
                let zName = zoneDisplayName(zone)
                let accID = Self.zoneAccessoryID(zone)
                desiredIDs.insert(accID)
                descriptors.append(
                    AccessoryDescriptor(
                        id: accID,
                        name: zName,
                        manufacturer: "Rain Bird",
                        model: modelInfo?.modelName ?? "ESP-Me",
                        serialNumber: "\(serialNumber)-Z\(zone)",
                        firmwareRevision: modelInfo?.protocolVersionString ?? "1.0",
                        category: .sprinkler,
                        exposure: .mainBridge,
                        services: [
                            makeValveServiceDescriptor(zone: zone, isPrimary: true, includeServiceLabelIndex: false),
                        ]
                    )
                )
            }
        } else {
            desiredIDs.insert(Self.accessoryID)
            let valveServiceIDs = discoveredZones.map { Self.valveServiceID($0) }
            var services: [ServiceDescriptor] = [
                ServiceDescriptor(
                    id: "irrigation",
                    kind: .irrigationSystem,
                    displayName: controllerName,
                    isPrimary: true,
                    linkedServiceIDs: valveServiceIDs,
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .active,
                            format: .uint8,
                            permissions: [.read, .write, .events],
                            initialValue: .int(irrigationSystemActiveValue()),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1,
                            validValues: [0, 1]
                        ),
                        CharacteristicDescriptor(
                            kind: .programMode,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int(currentProgramMode()),
                            minValue: 0,
                            maxValue: 2,
                            minStep: 1,
                            validValues: [0, 1, 2]
                        ),
                        CharacteristicDescriptor(
                            kind: .inUse,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int(activeZones.isEmpty ? 0 : 1),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1,
                            validValues: [0, 1]
                        ),
                        CharacteristicDescriptor(
                            kind: .remainingDuration,
                            format: .uint32,
                            permissions: [.read, .events],
                            initialValue: .int(overallRemainingSeconds()),
                            minValue: 0,
                            maxValue: 3600,
                            minStep: 1
                        ),
                        CharacteristicDescriptor(
                            kind: .statusFault,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int(isOnline ? 0 : 1),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1
                        ),
                    ]
                ),
                ServiceDescriptor(
                    id: "service-label",
                    kind: .serviceLabel,
                    displayName: nil,
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .serviceLabelNamespace,
                            format: .uint8,
                            permissions: [.read],
                            initialValue: .int(1), // 1 = Arabic numerals (matches Valve ServiceLabelIndex 1..N)
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1,
                            validValues: [0, 1]
                        ),
                    ]
                ),
            ]

            for zone in discoveredZones {
                services.append(
                    makeValveServiceDescriptor(zone: zone, isPrimary: false, includeServiceLabelIndex: true)
                )
            }

            descriptors.append(
                AccessoryDescriptor(
                    id: Self.accessoryID,
                    name: controllerName,
                    manufacturer: "Rain Bird",
                    model: modelInfo?.modelName ?? "ESP-Me",
                    serialNumber: serialNumber,
                    firmwareRevision: modelInfo?.protocolVersionString ?? "1.0",
                    category: .sprinkler,
                    exposure: .mainBridge,
                    services: services
                )
            )
        }

        if exposeRain {
            desiredIDs.insert(Self.rainSensorAccessoryID)
            descriptors.append(
                AccessoryDescriptor(
                    id: Self.rainSensorAccessoryID,
                    name: "\(controllerName) Rain Sensor",
                    manufacturer: "Rain Bird",
                    model: modelInfo?.modelName ?? "ESP-Me",
                    serialNumber: "\(serialNumber)-RAIN",
                    firmwareRevision: modelInfo?.protocolVersionString ?? "1.0",
                    category: .sensor,
                    exposure: .mainBridge,
                    services: [
                        ServiceDescriptor(
                            id: "rain-sensor",
                            kind: .leakSensor,
                            displayName: "Rain Sensor",
                            isPrimary: true,
                            characteristics: [
                                CharacteristicDescriptor(
                                    kind: .leakDetected,
                                    format: .uint8,
                                    permissions: [.read, .events],
                                    initialValue: .int(rainSensorTriggered ? 1 : 0),
                                    minValue: 0,
                                    maxValue: 1,
                                    minStep: 1
                                ),
                            ]
                        ),
                    ]
                )
            )
        }

        // Unregister accessories that are no longer part of the active layout.
        let obsolete = registeredAccessoryIDs.subtracting(desiredIDs)
        for accID in obsolete.sorted() {
            await context.unregisterAccessory(id: accID)
            registeredAccessoryIDs.remove(accID)
        }

        do {
            for descriptor in descriptors {
                try await context.registerAccessory(
                    descriptor,
                    onWrite: { [weak self] _, serviceID, kind, val in
                        await self?.handleHomeKitWrite(serviceID: serviceID, characteristic: kind, value: val)
                    }
                )
                registeredAccessoryIDs.insert(descriptor.id)
            }
            registeredStructureKey = structureKey
        } catch {
            await context.log(.error, "Failed to register Rain Bird Irrigation accessory: \(error.localizedDescription)")
        }
    }

    private func makeValveServiceDescriptor(
        zone: Int,
        isPrimary: Bool,
        includeServiceLabelIndex: Bool
    ) -> ServiceDescriptor {
        let zName = zoneDisplayName(zone)
        let isRunning = activeZones.contains(zone)
        let setDur = durationSeconds(for: zone)
        let remDur = isRunning ? remainingSeconds(for: zone) : 0

        var chars: [CharacteristicDescriptor] = [
            CharacteristicDescriptor(
                kind: .active,
                format: .uint8,
                permissions: [.read, .write, .events],
                initialValue: .int(isRunning ? 1 : 0),
                minValue: 0,
                maxValue: 1,
                minStep: 1,
                validValues: [0, 1]
            ),
            CharacteristicDescriptor(
                kind: .inUse,
                format: .uint8,
                permissions: [.read, .events],
                initialValue: .int(isRunning ? 1 : 0),
                minValue: 0,
                maxValue: 1,
                minStep: 1,
                validValues: [0, 1]
            ),
            CharacteristicDescriptor(
                kind: .valveType,
                format: .uint8,
                permissions: [.read],
                initialValue: .int(1), // 1 = Irrigation
                minValue: 0,
                maxValue: 3,
                minStep: 1,
                validValues: [0, 1, 2, 3]
            ),
            CharacteristicDescriptor(
                kind: .setDuration,
                format: .uint32,
                permissions: [.read, .write, .events],
                initialValue: .int(setDur),
                minValue: 0,
                maxValue: 3600,
                minStep: 1
            ),
            CharacteristicDescriptor(
                kind: .remainingDuration,
                format: .uint32,
                permissions: [.read, .events],
                initialValue: .int(remDur),
                minValue: 0,
                maxValue: 3600,
                minStep: 1
            ),
            CharacteristicDescriptor(
                kind: .isConfigured,
                format: .uint8,
                permissions: [.read, .write, .events],
                initialValue: .int(1), // 1 = Configured
                minValue: 0,
                maxValue: 1,
                minStep: 1,
                validValues: [0, 1]
            ),
        ]

        if includeServiceLabelIndex {
            chars.append(
                CharacteristicDescriptor(
                    kind: .serviceLabelIndex,
                    format: .uint8,
                    permissions: [.read],
                    initialValue: .int(zone),
                    minValue: 1,
                    maxValue: 255,
                    minStep: 1
                )
            )
        }

        chars.append(
            CharacteristicDescriptor(
                kind: .configuredName,
                format: .string,
                permissions: [.read, .write, .events],
                initialValue: .string(zName),
                maxLen: 64
            )
        )

        return ServiceDescriptor(
            id: Self.valveServiceID(zone),
            kind: .valve,
            displayName: zName,
            isPrimary: isPrimary,
            characteristics: chars
        )
    }

    private func handleHomeKitWrite(
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async -> CharacteristicValue? {
        guard let context else { return nil }

        if serviceID == "irrigation" {
            guard characteristic == .active else { return nil }
            let turnOn = (value.intValue ?? 0) != 0
            if turnOn {
                isSystemEnabled = true
                await context.log(.info, "HomeKit -> Rain Bird irrigation system enabled")
                await syncHomeKitCharacteristics(context: context)
                return .int(1)
            } else {
                isSystemEnabled = false
                if let client, !activeZones.isEmpty {
                    do {
                        try await stopAllZones(client: client, context: context)
                    } catch {
                        await context.log(.error, "Rain Bird stop-all failed: \(error.localizedDescription)")
                    }
                } else {
                    await syncHomeKitCharacteristics(context: context)
                }
                await context.log(.info, "HomeKit -> Rain Bird irrigation system disabled")
                return .int(0)
            }
        }

        guard let zone = Self.parseZoneNumber(fromServiceID: serviceID) else {
            return nil
        }

        switch characteristic {
        case .setDuration:
            let seconds = max(60, min(3600, value.intValue ?? defaultDurationSeconds()))
            zoneDurationSeconds[zone] = seconds
            await context.log(.info, "HomeKit -> Rain Bird '\(zoneDisplayName(zone))' setDuration = \(seconds / 60)m")
            return .int(seconds)

        case .configuredName:
            if case .string(let raw) = value {
                let newName = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !newName.isEmpty {
                    await persistZoneNameOverride(zone: zone, name: newName, context: context)
                    return .string(newName)
                }
            }
            return nil

        case .isConfigured:
            return value

        case .active:
            guard let client else { return .int(0) }
            let turnOn = (value.intValue ?? 0) != 0
            do {
                if turnOn {
                    let minutes = max(1, durationSeconds(for: zone) / 60)
                    try await startZone(zone, minutes: minutes, client: client, context: context)
                    return .int(1)
                } else {
                    try await stopAllZones(client: client, context: context)
                    return .int(0)
                }
            } catch {
                await context.log(.error, "Rain Bird write failed for \(zoneDisplayName(zone)): \(error.localizedDescription)")
                return .int(activeZones.contains(zone) ? 1 : 0)
            }

        default:
            return nil
        }
    }

    private func startZone(
        _ zone: Int,
        minutes: Int,
        client: RainBirdClient,
        context: any PluginContext
    ) async throws {
        await context.log(.info, "Starting Rain Bird '\(zoneDisplayName(zone))' (Zone \(zone)) for \(minutes) min...")
        try await client.startZone(zone, minutes: minutes)
        // ESP-Me runs one station at a time; starting a new zone replaces the previously active zone.
        isSystemEnabled = true
        activeZones = [zone]
        zoneEndDates = [zone: Date().addingTimeInterval(TimeInterval(minutes * 60))]
        startCountdownTickerIfNeeded()
        await syncHomeKitCharacteristics(context: context)
        await publishDeviceSummaries(context: context)
    }

    private func stopAllZones(client: RainBirdClient, context: any PluginContext) async throws {
        await context.log(.info, "Stopping Rain Bird irrigation...")
        try await client.stopAllIrrigation()
        activeZones.removeAll()
        zoneEndDates.removeAll()
        countdownTask?.cancel()
        countdownTask = nil
        await syncHomeKitCharacteristics(context: context)
        await publishDeviceSummaries(context: context)
    }

    private func syncHomeKitCharacteristics(context: any PluginContext) async {
        guard registeredStructureKey != nil else { return }

        let separateMode = isSeparateZoneMode()
        if !separateMode {
            await context.updateCharacteristic(
                accessoryID: Self.accessoryID,
                serviceID: "irrigation",
                characteristic: .active,
                value: .int(irrigationSystemActiveValue())
            )
            await context.updateCharacteristic(
                accessoryID: Self.accessoryID,
                serviceID: "irrigation",
                characteristic: .programMode,
                value: .int(currentProgramMode())
            )
            await context.updateCharacteristic(
                accessoryID: Self.accessoryID,
                serviceID: "irrigation",
                characteristic: .inUse,
                value: .int(activeZones.isEmpty ? 0 : 1)
            )
            await context.updateCharacteristic(
                accessoryID: Self.accessoryID,
                serviceID: "irrigation",
                characteristic: .remainingDuration,
                value: .int(overallRemainingSeconds())
            )
            await context.updateCharacteristic(
                accessoryID: Self.accessoryID,
                serviceID: "irrigation",
                characteristic: .statusFault,
                value: .int(isOnline ? 0 : 1)
            )
        }

        for zone in discoveredZones {
            let accID = separateMode ? Self.zoneAccessoryID(zone) : Self.accessoryID
            let sid = Self.valveServiceID(zone)
            let running = activeZones.contains(zone)
            let rem = running ? remainingSeconds(for: zone) : 0
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: sid,
                characteristic: .active,
                value: .int(running ? 1 : 0)
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: sid,
                characteristic: .inUse,
                value: .int(running ? 1 : 0)
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: sid,
                characteristic: .remainingDuration,
                value: .int(rem)
            )
        }

        if config["exposeRainSensor"]?.boolValue == true {
            await context.updateCharacteristic(
                accessoryID: Self.rainSensorAccessoryID,
                serviceID: "rain-sensor",
                characteristic: .leakDetected,
                value: .int(rainSensorTriggered ? 1 : 0)
            )
        }
    }

    // MARK: - Dashboard Device Summaries

    private func publishDeviceSummaries(context: any PluginContext) async {
        var summaries: [PluginDeviceSummary] = []

        // Controller summary card with Rain Delay picker + Stop All button
        let modelLabel = modelInfo?.modelName ?? "ESP-Me"
        let host = config["host"]?.stringValue ?? ""
        var controllerMetrics: [String: String] = [
            "Model": modelLabel,
            "Zones": "\(discoveredZones.count)",
            "Rain Delay": rainDelayDays == 0 ? "Off" : "\(rainDelayDays)d",
            "Rain Sensor": rainSensorTriggered ? "Wet" : "Dry",
        ]
        if let activeZone = activeZones.sorted().first {
            let mins = max(1, (remainingSeconds(for: activeZone) + 59) / 60)
            controllerMetrics["Active"] = "\(zoneDisplayName(activeZone)) (\(mins)m)"
        }

        summaries.append(
            PluginDeviceSummary(
                id: "controller",
                name: nonEmpty(config["controllerName"]?.stringValue) ?? "Rain Bird Irrigation",
                subtitle: "Rain Bird \(modelLabel) • \(host)",
                iconSymbol: "sprinkler.and.droplets.fill",
                statusLabel: !isOnline ? "Offline" : (activeZones.isEmpty ? "Idle" : "Watering"),
                isHealthy: isOnline,
                isExposedToHomeKit: registeredStructureKey != nil,
                metrics: controllerMetrics,
                controls: [
                    .picker(
                        id: "rain-delay",
                        label: "Rain Delay",
                        selection: String(rainDelayDays),
                        options: [
                            ConfigSelectOption(value: "0", label: "Off"),
                            ConfigSelectOption(value: "1", label: "1 Day"),
                            ConfigSelectOption(value: "2", label: "2 Days"),
                            ConfigSelectOption(value: "3", label: "3 Days"),
                            ConfigSelectOption(value: "7", label: "7 Days"),
                        ],
                        actionID: "setRainDelay",
                        payloadKey: "days"
                    ),
                    .button(id: "stop-all", label: "Stop All", symbol: "stop.fill", actionID: "stopAll"),
                ],
                lastError: lastError
            )
        )

        // One card per discovered zone with an instant Water toggle
        for zone in discoveredZones {
            let running = activeZones.contains(zone)
            let durMin = max(1, durationSeconds(for: zone) / 60)
            var metrics: [String: String] = [
                "Duration": "\(durMin) min",
            ]
            if running {
                let remMin = max(1, (remainingSeconds(for: zone) + 59) / 60)
                metrics["Remaining"] = "\(remMin) min"
            }
            summaries.append(
                PluginDeviceSummary(
                    id: "zone-\(zone)",
                    name: zoneDisplayName(zone),
                    subtitle: "Zone \(zone) • Rain Bird \(modelLabel)",
                    iconSymbol: running ? "drop.fill" : "drop",
                    statusLabel: running ? "Watering" : "Idle",
                    isHealthy: isOnline,
                    isExposedToHomeKit: registeredStructureKey != nil,
                    metrics: metrics,
                    controls: [
                        .toggle(
                            id: "toggle-zone-\(zone)",
                            label: "Water",
                            isOn: running,
                            actionID: "toggleZone",
                            payloadKey: "active"
                        ),
                    ],
                    lastError: nil
                )
            )
        }

        await context.publishDevices(summaries)
    }

    // MARK: - Helpers

    private func currentProgramMode() -> Int {
        if !isControllerActive || rainDelayDays > 0 {
            return 0 // NO_PROGRAM_SCHEDULED
        }
        return 1 // PROGRAM_SCHEDULED
    }

    private func irrigationSystemActiveValue() -> Int {
        guard isOnline else { return 0 }
        return (isSystemEnabled || !activeZones.isEmpty) ? 1 : 0
    }

    private func defaultDurationSeconds() -> Int {
        let mins = max(1, min(60, config["defaultDurationMinutes"]?.intValue ?? 10))
        return mins * 60
    }

    private func durationSeconds(for zone: Int) -> Int {
        zoneDurationSeconds[zone] ?? defaultDurationSeconds()
    }

    private func remainingSeconds(for zone: Int) -> Int {
        guard activeZones.contains(zone) else { return 0 }
        guard let end = zoneEndDates[zone] else { return durationSeconds(for: zone) }
        return max(0, min(3600, Int(end.timeIntervalSinceNow.rounded(.up))))
    }

    private func overallRemainingSeconds() -> Int {
        activeZones.map { remainingSeconds(for: $0) }.max() ?? 0
    }

    private func zoneDisplayName(_ zone: Int) -> String {
        let map = Self.parseZoneNames(config["zoneNames"]?.stringValue ?? "")
        return map[zone] ?? "Zone \(zone)"
    }

    private func persistZoneNameOverride(zone: Int, name: String, context: any PluginContext) async {
        var map = Self.parseZoneNames(config["zoneNames"]?.stringValue ?? "")
        map[zone] = name
        let serialized = map.keys.sorted().map { "\($0):\(map[$0]!)" }.joined(separator: ", ")
        config["zoneNames"] = .string(serialized)
        try? await context.persistConfig(config)
    }

    public static func parseZoneNames(_ raw: String) -> [Int: String] {
        var result: [Int: String] = [:]
        for item in raw.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  let zone = Int(parts[0].trimmingCharacters(in: .whitespacesAndNewlines))
            else { continue }
            let label = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty {
                result[zone] = label
            }
        }
        return result
    }

    private func isSeparateZoneMode() -> Bool {
        (config["zoneDisplayMode"]?.stringValue ?? "unified") == "separate"
    }

    private static func zoneAccessoryID(_ zone: Int) -> String {
        "rainbird-zone-\(zone)"
    }

    private static func valveServiceID(_ zone: Int) -> String {
        "zone-\(zone)"
    }

    private static func parseZoneNumber(fromServiceID id: String) -> Int? {
        guard id.hasPrefix("zone-") else { return nil }
        return Int(id.dropFirst("zone-".count))
    }

    private static func parseZoneNumber(fromDeviceID id: String) -> Int? {
        guard id.hasPrefix("zone-") else { return nil }
        return Int(id.dropFirst("zone-".count))
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
