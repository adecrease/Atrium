import AtriumSDK
import Foundation

/// Persisted per-zone override settings stored inside `AtriumConcord4Plugin`'s config dictionary.
public struct ConcordZonePreference: Sendable, Codable, Equatable {
    public var displayName: String?
    public var sensorType: ConcordSensorTypeConfig
    public var isExcluded: Bool

    public init(
        displayName: String? = nil,
        sensorType: ConcordSensorTypeConfig = .auto,
        isExcluded: Bool = false
    ) {
        self.displayName = displayName
        self.sensorType = sensorType
        self.isExcluded = isExcluded
    }

    public func toJSONValue() -> JSONValue {
        var obj: [String: JSONValue] = [
            "sensorType": .string(sensorType.rawValue),
            "isExcluded": .bool(isExcluded),
        ]
        if let displayName, !displayName.isEmpty {
            obj["displayName"] = .string(displayName)
        }
        return .object(obj)
    }

    public static func fromJSONValue(_ val: JSONValue) -> ConcordZonePreference {
        let name = val["displayName"]?.stringValue
        let typeRaw = val["sensorType"]?.stringValue ?? "auto"
        let sensorType = ConcordSensorTypeConfig(rawValue: typeRaw) ?? .auto
        let excluded = val["isExcluded"]?.boolValue ?? false
        return ConcordZonePreference(displayName: name, sensorType: sensorType, isExcluded: excluded)
    }
}

/// First-party Atrium plugin migrating `homebridge-concord4` to pure Swift 6:
/// Connects to a GE / Interlogix Concord 4 panel via local RS-232 serial (`termios` 9600 8O1)
/// or TCP (`ser2net` / Ethernet-to-RS232) and exposes Partitions (`SecuritySystem`) and Zones
/// (`ContactSensor`, `MotionSensor`, `SmokeSensor`, `CarbonMonoxideSensor`, `LeakSensor`) to Apple Home.
public actor AtriumConcord4Plugin: AtriumPlugin {
    public static let pluginID = "dev.atrium.concord4"

    public typealias TransportFactory = @Sendable ([String: JSONValue]) -> (any ConcordTransport)?

    public nonisolated let manifest = PluginManifest(
        id: AtriumConcord4Plugin.pluginID,
        name: "Concord 4 Alarm",
        version: "1.0.0",
        summary: "GE / Interlogix Concord 4 Security Panel via SuperBus 2000 RS-232 (Serial or TCP ser2net) with partitions and zone sensors.",
        author: "Atrium",
        iconSymbol: "shield.lefthalf.filled",
        runtimeKind: .inProcess,
        configSchema: PluginConfigSchema(fields: [
            ConfigField(
                key: "connectionType",
                label: "Connection Type",
                kind: .select(options: [
                    ConfigSelectOption(value: "tcp", label: "Network TCP (ser2net / IP-to-Serial)"),
                    ConfigSelectOption(value: "serial", label: "Local RS-232 Serial Port"),
                ]),
                isRequired: true,
                defaultValue: "tcp"
            ),
            ConfigField(
                key: "tcpHost",
                label: "TCP Bridge Host / IP",
                kind: .host,
                placeholder: "192.168.1.50",
                helpText: "IP or hostname of your ser2net / Ethernet-to-RS232 bridge (when using TCP).",
                isRequired: false
            ),
            ConfigField(
                key: "tcpPort",
                label: "TCP Port",
                kind: .integer(min: 1, max: 65_535),
                placeholder: "2000",
                isRequired: false,
                defaultValue: 2000
            ),
            ConfigField(
                key: "serialPort",
                label: "Local Serial Device Path",
                kind: .string,
                placeholder: "/dev/cu.usbserial-1410",
                helpText: "macOS serial device path for USB-to-RS232 adapter (9600 baud 8O1).",
                isRequired: false
            ),
            ConfigField(
                key: "baudRate",
                label: "Serial Baud Rate",
                kind: .integer(min: 1200, max: 115_200),
                placeholder: "9600",
                isRequired: false,
                defaultValue: 9600
            ),
            ConfigField(
                key: "pinCode",
                label: "User PIN Code",
                kind: .secret,
                placeholder: "4–6 digit Concord PIN",
                helpText: "Optional user code when 'Use PIN for Arming/Disarming' is enabled.",
                isRequired: false
            ),
            ConfigField(
                key: "usePinForArming",
                label: "Use PIN for Arming / Disarming",
                kind: .boolean,
                helpText: "When off, uses direct SuperBus Keyfob commands (instant, no PIN required).",
                isRequired: false,
                defaultValue: false
            ),
            ConfigField(
                key: "autoDiscoverZones",
                label: "Auto-Discover Zones",
                kind: .boolean,
                helpText: "Automatically expose discovered hardwired and wireless zones in Apple Home.",
                isRequired: false,
                defaultValue: true
            ),
            ConfigField(
                key: "debugProtocol",
                label: "Log Raw RS-232 Frames",
                kind: .boolean,
                isRequired: false,
                defaultValue: false
            ),
        ]),
        actions: [
            PluginActionDescriptor(id: "syncEquipment", title: "Sync Equipment & State", symbol: "arrow.clockwise"),
            PluginActionDescriptor(id: "reconnect", title: "Reconnect Panel", symbol: "cable.connector"),
        ]
    )

    private let customTransportFactory: TransportFactory?

    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var client: ConcordClient?

    private var registeredPartitions: Set<Int> = []
    private var registeredZones: [Int: ConcordResolvedSensorType] = [:]
    private var pendingTargetStates: [Int: Int] = [:]

    public init(transportFactory: TransportFactory? = nil) {
        self.customTransportFactory = transportFactory
    }

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        await connectPanel(context: context)
    }

    private func disconnectClientOnly() async {
        if let client {
            await client.stop()
            self.client = nil
        }
        pendingTargetStates.removeAll()
    }

    public func stop() async {
        await disconnectClientOnly()
        if let context {
            for pNum in registeredPartitions {
                await context.unregisterAccessory(id: Self.partitionAccessoryID(pNum))
            }
            for zNum in registeredZones.keys {
                await context.unregisterAccessory(id: Self.zoneAccessoryID(zNum))
            }
        }
        registeredPartitions.removeAll()
        registeredZones.removeAll()
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        self.config = config
        guard let context else { return }
        await disconnectClientOnly()
        await connectPanel(context: context)
    }

    public func handleNetworkRestored() async {
        let connType = config["connectionType"]?.stringValue ?? "tcp"
        guard connType == "tcp", let context else { return }
        await context.log(.info, "Network restored; reconnecting Concord 4 TCP bridge")
        await disconnectClientOnly()
        await connectPanel(context: context)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else {
            return .failure("Concord 4 plugin is not started.")
        }

        switch actionID {
        case "syncEquipment":
            guard let client else { return .failure("Not connected to Concord 4 panel.") }
            try await client.requestEquipmentList()
            return .success("Requested Concord 4 equipment & dynamic state sync.")

        case "reconnect":
            await disconnectClientOnly()
            await connectPanel(context: context)
            return .success("Reconnecting to Concord 4 panel...")

        case "setPartitionMode":
            guard let client,
                  let devID = payload["deviceId"]?.stringValue,
                  let pNum = Self.parsePartitionNumber(fromDeviceID: devID),
                  let mode = payload["mode"]?.stringValue
            else {
                return .failure("Missing partition deviceId or target mode.")
            }
            switch mode {
            case "stay": try await client.armStay(partitionNumber: pNum)
            case "away": try await client.armAway(partitionNumber: pNum)
            case "night": try await client.armNight(partitionNumber: pNum)
            case "disarm": try await client.disarm(partitionNumber: pNum)
            default: return .failure("Unknown arming mode '\(mode)'.")
            }
            return .success("Sent '\(mode)' command to Partition \(pNum).")

        case "setZoneExposed":
            guard let devID = payload["deviceId"]?.stringValue,
                  let zNum = Self.parseZoneNumber(fromDeviceID: devID),
                  let exposed = payload["exposed"]?.boolValue
            else {
                return .failure("Missing zone deviceId or exposed flag.")
            }
            var pref = loadZonePreference(zoneNumber: zNum)
            pref.isExcluded = !exposed
            try await saveZonePreference(pref, zoneNumber: zNum, context: context)
            if let zone = await client?.zone(zNum) {
                if shouldExposeZone(zone) {
                    await upsertZoneAccessory(zone, context: context)
                } else {
                    await unregisterZoneAccessory(zNum, context: context)
                }
            }
            await publishDeviceSummaries(context: context)
            return .success("Zone \(zNum) \(exposed ? "exposed" : "hidden") in HomeKit.")

        case "setZoneSensorType":
            guard let devID = payload["deviceId"]?.stringValue,
                  let zNum = Self.parseZoneNumber(fromDeviceID: devID),
                  let rawType = payload["sensorType"]?.stringValue,
                  let sensorType = ConcordSensorTypeConfig(rawValue: rawType)
            else {
                return .failure("Missing zone deviceId or valid sensorType.")
            }
            var pref = loadZonePreference(zoneNumber: zNum)
            pref.sensorType = sensorType
            try await saveZonePreference(pref, zoneNumber: zNum, context: context)
            if let zone = await client?.zone(zNum), shouldExposeZone(zone) {
                await upsertZoneAccessory(zone, context: context)
            }
            await publishDeviceSummaries(context: context)
            return .success("Updated Zone \(zNum) sensor type to \(sensorType.label).")

        default:
            return .failure("Unknown Concord 4 action '\(actionID)'.")
        }
    }

    // MARK: - Connection & Event Handling

    private func connectPanel(context: any PluginContext) async {
        guard let transport = buildTransport() else {
            await context.publishStatus(.degraded("Configure TCP host or Serial port path to connect."), detail: "Not configured")
            await context.publishDevices([])
            return
        }

        let pin = (try? await context.loadSecret(key: "pinCode"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usePin = config["usePinForArming"]?.boolValue ?? false
        let debugProto = config["debugProtocol"]?.boolValue ?? false

        let client = ConcordClient(
            transport: transport,
            pinCode: pin,
            usePinForArming: usePin,
            debugProtocol: debugProto,
            onEvent: { [weak self] event in
                await self?.handleClientEvent(event)
            }
        )
        self.client = client

        await context.publishStatus(.starting, detail: "Connecting to \(transport.descriptionLabel)...")

        do {
            try await client.start()
        } catch {
            await context.log(.error, "Initial Concord 4 connect failed (\(error.localizedDescription)); retrying in background...")
            await context.publishStatus(.degraded("Reconnecting to \(transport.descriptionLabel)..."), detail: error.localizedDescription)
        }
    }

    private func buildTransport() -> (any ConcordTransport)? {
        if let customTransportFactory {
            return customTransportFactory(config)
        }

        let connType = config["connectionType"]?.stringValue ?? "tcp"
        if connType == "serial" {
            let path = (config["serialPort"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            let baud = config["baudRate"]?.intValue ?? ConcordSerialDefaults.baudRate
            return ConcordSerialTransport(path: path, baudRate: baud)
        } else {
            let host = (config["tcpHost"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { return nil }
            let port = UInt16(clamping: config["tcpPort"]?.intValue ?? 2000)
            return ConcordTCPTransport(host: host, port: port)
        }
    }

    private func handleClientEvent(_ event: ConcordClientEvent) async {
        guard let context else { return }

        switch event {
        case .connected:
            let label = client?.transport.descriptionLabel ?? "Concord 4"
            await context.publishStatus(.running, detail: "Connected to \(label)")
            await publishDeviceSummaries(context: context)

        case .disconnected(let reason):
            await context.publishStatus(.degraded("Disconnected\(reason.map { ": \($0)" } ?? "")"), detail: "Reconnecting...")
            await publishDeviceSummaries(context: context)

        case .log(let level, let msg):
            let logLevel = PluginLogLevel(rawValue: level) ?? .info
            await context.log(logLevel, msg)

        case .partitionUpdated(let partition):
            if await shouldExposePartition(partition) {
                await upsertPartitionAccessory(partition, context: context)
            }
            await publishDeviceSummaries(context: context)

        case .zoneUpdated(let zone, _):
            if shouldExposeZone(zone) {
                await upsertZoneAccessory(zone, context: context)
            }
            if let parent = await client?.partition(zone.partitionNumber),
               await shouldExposePartition(parent)
            {
                await upsertPartitionAccessory(parent, context: context)
            }
            await publishDeviceSummaries(context: context)

        case .equipmentListComplete:
            if let client {
                for part in await client.allPartitions() where await shouldExposePartition(part) {
                    await upsertPartitionAccessory(part, context: context)
                }
                for zone in await client.allZones() {
                    if shouldExposeZone(zone) {
                        await upsertZoneAccessory(zone, context: context)
                    } else {
                        await unregisterZoneAccessory(zone.zoneNumber, context: context)
                    }
                }
                let pCount = await client.allPartitions().count
                let zCount = await client.allZones().count
                let label = client.transport.descriptionLabel
                await context.publishStatus(.running, detail: "Connected (\(label)) • \(pCount) partition(s), \(zCount) zone(s)")
            }
            await publishDeviceSummaries(context: context)
        }
    }

    // MARK: - HomeKit Accessory Mapping (Partitions -> SecuritySystem, Zones -> Sensors)

    private func shouldExposePartition(_ partition: ConcordPartitionState) async -> Bool {
        if partition.partitionNumber == 1 { return true }
        let zones = await client?.allZones() ?? []
        let hasZones = zones.contains { $0.partitionNumber == partition.partitionNumber }
        return hasZones || partition.armingLevel != .off
    }

    private func shouldExposeZone(_ zone: ConcordZoneState) -> Bool {
        let pref = loadZonePreference(zoneNumber: zone.zoneNumber)
        if pref.isExcluded { return false }
        let hasExplicitOverride = config["zones"]?[String(zone.zoneNumber)] != nil
        if zone.zoneType == .rfTouchpad && !hasExplicitOverride { return false }
        let autoDiscover = config["autoDiscoverZones"]?.boolValue ?? true
        if !autoDiscover && !hasExplicitOverride { return false }
        return true
    }

    private func resolveSensorType(for zone: ConcordZoneState) -> ConcordResolvedSensorType {
        let pref = loadZonePreference(zoneNumber: zone.zoneNumber)
        switch pref.sensorType {
        case .auto: return zone.inferredSensorType
        case .contact: return .contact
        case .motion: return .motion
        case .smoke: return .smoke
        case .co: return .co
        case .leak: return .leak
        }
    }

    private func upsertPartitionAccessory(_ partition: ConcordPartitionState, context: any PluginContext) async {
        let pNum = partition.partitionNumber
        let accID = Self.partitionAccessoryID(pNum)
        let currentHK = mapCurrentSecurityState(partition)
        let targetHK = mapTargetSecurityState(partition)

        if let pending = pendingTargetStates[pNum], pending == targetHK {
            pendingTargetStates.removeValue(forKey: pNum)
        }

        if registeredPartitions.contains(pNum) {
            if !partition.inAlarm {
                await context.updateCharacteristic(
                    accessoryID: accID,
                    serviceID: "security",
                    characteristic: .securitySystemTargetState,
                    value: .int(targetHK)
                )
            }
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "security",
                characteristic: .securitySystemCurrentState,
                value: .int(currentHK)
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "security",
                characteristic: .statusFault,
                value: .int(partition.inTrouble ? 1 : 0)
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "security",
                characteristic: .statusTampered,
                value: .int(partition.inAlarm ? 1 : 0)
            )
            return
        }

        let displayName = partition.name == "Partition \(pNum)" && pNum == 1
            ? "Concord 4 Alarm"
            : partition.name

        let descriptor = AccessoryDescriptor(
            id: accID,
            name: displayName,
            manufacturer: "GE / Interlogix",
            model: "Concord 4 Partition",
            serialNumber: "CONCORD4-P\(pNum)",
            firmwareRevision: "1.0.0",
            category: .securitySystem,
            exposure: .mainBridge,
            services: [
                ServiceDescriptor(
                    id: "security",
                    kind: .securitySystem,
                    displayName: displayName,
                    isPrimary: true,
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .securitySystemCurrentState,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int(currentHK),
                            minValue: 0,
                            maxValue: 4,
                            minStep: 1,
                            validValues: [0, 1, 2, 3, 4]
                        ),
                        CharacteristicDescriptor(
                            kind: .securitySystemTargetState,
                            format: .uint8,
                            permissions: [.read, .write, .events],
                            initialValue: .int(targetHK),
                            minValue: 0,
                            maxValue: 3,
                            minStep: 1,
                            validValues: [0, 1, 2, 3]
                        ),
                        CharacteristicDescriptor(
                            kind: .statusFault,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int(partition.inTrouble ? 1 : 0),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1
                        ),
                        CharacteristicDescriptor(
                            kind: .statusTampered,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int(partition.inAlarm ? 1 : 0),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1
                        ),
                    ]
                ),
            ]
        )

        do {
            try await context.registerAccessory(
                descriptor,
                onWrite: { [weak self] _, _, kind, val in
                    guard let self, kind == .securitySystemTargetState, case .int(let target) = val else {
                        return nil
                    }
                    await self.handleHomeKitTargetStateWrite(partitionNumber: pNum, targetState: target)
                    return nil
                }
            )
            registeredPartitions.insert(pNum)
        } catch {
            await context.log(.error, "Failed to register Concord 4 Partition \(pNum): \(error.localizedDescription)")
        }
    }

    private func handleHomeKitTargetStateWrite(partitionNumber: Int, targetState: Int) async {
        guard let client, let context else { return }
        pendingTargetStates[partitionNumber] = targetState

        do {
            switch targetState {
            case 0: // STAY_ARM
                await context.log(.info, "Arming Partition \(partitionNumber) to Stay...")
                try await client.armStay(partitionNumber: partitionNumber)
            case 1: // AWAY_ARM
                await context.log(.info, "Arming Partition \(partitionNumber) to Away...")
                try await client.armAway(partitionNumber: partitionNumber)
            case 2: // NIGHT_ARM
                await context.log(.info, "Arming Partition \(partitionNumber) to Night (Stay + No Delay)...")
                try await client.armNight(partitionNumber: partitionNumber)
            case 3: // DISARM
                await context.log(.info, "Disarming Partition \(partitionNumber)...")
                try await client.disarm(partitionNumber: partitionNumber)
            default:
                await context.log(.warning, "Unsupported SecuritySystemTargetState value: \(targetState)")
            }
        } catch {
            pendingTargetStates.removeValue(forKey: partitionNumber)
            await context.log(.error, "Failed to set target state on Partition \(partitionNumber): \(error.localizedDescription)")
        }
    }

    private func upsertZoneAccessory(_ zone: ConcordZoneState, context: any PluginContext) async {
        let zNum = zone.zoneNumber
        let accID = Self.zoneAccessoryID(zNum)
        let sensorType = resolveSensorType(for: zone)
        let isActive = zone.tripped || zone.alarm

        if let existingType = registeredZones[zNum], existingType == sensorType {
            let (primaryChar, primaryVal) = primaryZoneCharacteristic(sensorType: sensorType, isActive: isActive)
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "sensor",
                characteristic: primaryChar,
                value: primaryVal
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "sensor",
                characteristic: .statusActive,
                value: .bool(!zone.bypassed)
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "sensor",
                characteristic: .statusFault,
                value: .int((zone.faulted || zone.trouble) ? 1 : 0)
            )
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "sensor",
                characteristic: .statusTampered,
                value: .int((zone.alarm || zone.trouble) ? 1 : 0)
            )
            return
        }

        let pref = loadZonePreference(zoneNumber: zNum)
        let displayName = (pref.displayName?.isEmpty == false ? pref.displayName! : zone.name)
        let model = zone.zoneType == .rf
            ? "Concord 4 Wireless Zone (Group \(zone.groupNumber))"
            : "Concord 4 Hardwired Zone (Group \(zone.groupNumber))"

        let (serviceKind, primaryDescriptor) = sensorServiceDefinition(sensorType: sensorType, isActive: isActive)

        let descriptor = AccessoryDescriptor(
            id: accID,
            name: displayName,
            manufacturer: "GE / Interlogix",
            model: model,
            serialNumber: String(format: "CONCORD4-Z%02d", zNum),
            firmwareRevision: "1.0.0",
            category: .sensor,
            exposure: .mainBridge,
            services: [
                ServiceDescriptor(
                    id: "sensor",
                    kind: serviceKind,
                    displayName: displayName,
                    isPrimary: true,
                    characteristics: [
                        primaryDescriptor,
                        CharacteristicDescriptor(
                            kind: .statusActive,
                            format: .bool,
                            permissions: [.read, .events],
                            initialValue: .bool(!zone.bypassed)
                        ),
                        CharacteristicDescriptor(
                            kind: .statusFault,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int((zone.faulted || zone.trouble) ? 1 : 0),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1
                        ),
                        CharacteristicDescriptor(
                            kind: .statusTampered,
                            format: .uint8,
                            permissions: [.read, .events],
                            initialValue: .int((zone.alarm || zone.trouble) ? 1 : 0),
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1
                        ),
                    ]
                ),
            ]
        )

        do {
            try await context.registerAccessory(descriptor, onWrite: nil)
            registeredZones[zNum] = sensorType
        } catch {
            await context.log(.error, "Failed to register Concord 4 Zone \(zNum): \(error.localizedDescription)")
        }
    }

    private func unregisterZoneAccessory(_ zoneNumber: Int, context: any PluginContext) async {
        guard registeredZones.removeValue(forKey: zoneNumber) != nil else { return }
        await context.unregisterAccessory(id: Self.zoneAccessoryID(zoneNumber))
    }

    // MARK: - HAP SecuritySystem & Sensor Value Mappers

    /// HAP `SecuritySystemCurrentState`: 0=Stay, 1=Away, 2=Night, 3=Disarmed, 4=Alarm Triggered
    private func mapCurrentSecurityState(_ state: ConcordPartitionState) -> Int {
        if state.inAlarm { return 4 }
        switch state.armingLevel {
        case .away: return 1
        case .night: return 2
        case .stay, .silent: return state.noDelay ? 2 : 0
        default: return 3
        }
    }

    /// HAP `SecuritySystemTargetState`: 0=Stay, 1=Away, 2=Night, 3=Disarm
    private func mapTargetSecurityState(_ state: ConcordPartitionState) -> Int {
        if let pending = pendingTargetStates[state.partitionNumber] {
            return pending
        }
        switch state.armingLevel {
        case .away: return 1
        case .night: return 2
        case .stay, .silent: return state.noDelay ? 2 : 0
        default: return 3
        }
    }

    private func primaryZoneCharacteristic(
        sensorType: ConcordResolvedSensorType,
        isActive: Bool
    ) -> (CharacteristicKind, CharacteristicValue) {
        switch sensorType {
        case .contact: return (.contactSensorState, .int(isActive ? 1 : 0))
        case .motion: return (.motionDetected, .bool(isActive))
        case .smoke: return (.smokeDetected, .int(isActive ? 1 : 0))
        case .co: return (.carbonMonoxideDetected, .int(isActive ? 1 : 0))
        case .leak: return (.leakDetected, .int(isActive ? 1 : 0))
        }
    }

    private func sensorServiceDefinition(
        sensorType: ConcordResolvedSensorType,
        isActive: Bool
    ) -> (ServiceKind, CharacteristicDescriptor) {
        switch sensorType {
        case .contact:
            return (
                .contactSensor,
                CharacteristicDescriptor(
                    kind: .contactSensorState,
                    format: .uint8,
                    permissions: [.read, .events],
                    initialValue: .int(isActive ? 1 : 0),
                    minValue: 0,
                    maxValue: 1,
                    minStep: 1
                )
            )
        case .motion:
            return (
                .motionSensor,
                CharacteristicDescriptor(
                    kind: .motionDetected,
                    format: .bool,
                    permissions: [.read, .events],
                    initialValue: .bool(isActive)
                )
            )
        case .smoke:
            return (
                .smokeSensor,
                CharacteristicDescriptor(
                    kind: .smokeDetected,
                    format: .uint8,
                    permissions: [.read, .events],
                    initialValue: .int(isActive ? 1 : 0),
                    minValue: 0,
                    maxValue: 1,
                    minStep: 1
                )
            )
        case .co:
            return (
                .carbonMonoxideSensor,
                CharacteristicDescriptor(
                    kind: .carbonMonoxideDetected,
                    format: .uint8,
                    permissions: [.read, .events],
                    initialValue: .int(isActive ? 1 : 0),
                    minValue: 0,
                    maxValue: 1,
                    minStep: 1
                )
            )
        case .leak:
            return (
                .leakSensor,
                CharacteristicDescriptor(
                    kind: .leakDetected,
                    format: .uint8,
                    permissions: [.read, .events],
                    initialValue: .int(isActive ? 1 : 0),
                    minValue: 0,
                    maxValue: 1,
                    minStep: 1
                )
            )
        }
    }

    // MARK: - Dashboard Device Summaries

    private func publishDeviceSummaries(context: any PluginContext) async {
        guard let client else {
            await context.publishDevices([])
            return
        }

        var summaries: [PluginDeviceSummary] = []

        for part in await client.allPartitions() where await shouldExposePartition(part) {
            let currentSelection: String
            switch mapTargetSecurityState(part) {
            case 0: currentSelection = "stay"
            case 1: currentSelection = "away"
            case 2: currentSelection = "night"
            default: currentSelection = "disarm"
            }

            var metrics: [String: String] = ["Partition": "\(part.partitionNumber)"]
            if part.chime { metrics["Chime"] = "On" }
            if part.noDelay { metrics["Entry Delay"] = "None" }
            if !part.lastDisplayText.isEmpty { metrics["Display"] = part.lastDisplayText }

            summaries.append(
                PluginDeviceSummary(
                    id: Self.partitionAccessoryID(part.partitionNumber),
                    name: part.name == "Partition \(part.partitionNumber)" && part.partitionNumber == 1
                        ? "Concord 4 Alarm"
                        : part.name,
                    subtitle: "SecuritySystem • Partition \(part.partitionNumber)",
                    iconSymbol: part.inAlarm ? "exclamationmark.shield.fill" : "shield.lefthalf.filled",
                    statusLabel: part.statusLabel,
                    isHealthy: !part.inAlarm && !part.inTrouble,
                    isExposedToHomeKit: registeredPartitions.contains(part.partitionNumber),
                    metrics: metrics,
                    controls: [
                        .picker(
                            id: "arm-\(part.partitionNumber)",
                            label: "Mode",
                            selection: currentSelection,
                            options: [
                                ConfigSelectOption(value: "disarm", label: "Disarmed"),
                                ConfigSelectOption(value: "stay", label: "Stay"),
                                ConfigSelectOption(value: "night", label: "Night"),
                                ConfigSelectOption(value: "away", label: "Away"),
                            ],
                            actionID: "setPartitionMode",
                            payloadKey: "mode"
                        ),
                    ],
                    lastError: part.inTrouble ? "Panel trouble reported" : nil
                )
            )
        }

        for zone in await client.allZones() {
            let pref = loadZonePreference(zoneNumber: zone.zoneNumber)
            let resolved = resolveSensorType(for: zone)
            let isExposed = registeredZones[zone.zoneNumber] != nil
            let isActive = zone.tripped || zone.alarm

            let statusLabel: String
            if zone.alarm { statusLabel = "Alarm" }
            else if zone.bypassed { statusLabel = "Bypassed" }
            else if zone.faulted || zone.trouble { statusLabel = "Fault / Trouble" }
            else if isActive {
                statusLabel = resolved == .contact ? "Open" : (resolved == .motion ? "Motion" : "Triggered")
            } else {
                statusLabel = resolved == .contact ? "Closed" : "Normal"
            }

            let icon: String
            switch resolved {
            case .contact: icon = isActive ? "door.left.hand.open" : "door.left.hand.closed"
            case .motion: icon = "figure.walk.motion"
            case .smoke: icon = "smoke"
            case .co: icon = "carbon.monoxide.cloud"
            case .leak: icon = "drop.triangle"
            }

            summaries.append(
                PluginDeviceSummary(
                    id: Self.zoneAccessoryID(zone.zoneNumber),
                    name: pref.displayName ?? zone.name,
                    subtitle: "Zone \(zone.zoneNumber) • Group \(zone.groupNumber) • \(zone.zoneType.label) • \(resolved.label)",
                    iconSymbol: icon,
                    statusLabel: statusLabel,
                    isHealthy: !zone.alarm && !zone.faulted && !zone.trouble,
                    isExposedToHomeKit: isExposed,
                    metrics: ["Partition": "\(zone.partitionNumber)"],
                    controls: [
                        .toggle(
                            id: "expose-\(zone.zoneNumber)",
                            label: "Enable",
                            isOn: !pref.isExcluded && shouldExposeZone(zone),
                            actionID: "setZoneExposed",
                            payloadKey: "exposed"
                        ),
                        .picker(
                            id: "type-\(zone.zoneNumber)",
                            label: "Type",
                            selection: pref.sensorType.rawValue,
                            options: ConcordSensorTypeConfig.allCases.map {
                                ConfigSelectOption(value: $0.rawValue, label: $0.label)
                            },
                            actionID: "setZoneSensorType",
                            payloadKey: "sensorType"
                        ),
                    ],
                    lastError: (zone.faulted || zone.trouble) ? "Zone fault or supervision trouble" : nil
                )
            )
        }

        await context.publishDevices(summaries)
    }

    // MARK: - Persistence & ID Helpers

    private func loadZonePreference(zoneNumber: Int) -> ConcordZonePreference {
        if let val = config["zones"]?[String(zoneNumber)] {
            return ConcordZonePreference.fromJSONValue(val)
        }
        return ConcordZonePreference()
    }

    private func saveZonePreference(
        _ pref: ConcordZonePreference,
        zoneNumber: Int,
        context: any PluginContext
    ) async throws {
        var zonesMap = config["zones"]?.objectValue ?? [:]
        zonesMap[String(zoneNumber)] = pref.toJSONValue()
        config["zones"] = .object(zonesMap)
        try await context.persistConfig(config)
    }

    public static func partitionAccessoryID(_ number: Int) -> String {
        "partition-\(number)"
    }

    public static func zoneAccessoryID(_ number: Int) -> String {
        "zone-\(number)"
    }

    private static func parsePartitionNumber(fromDeviceID id: String) -> Int? {
        guard id.hasPrefix("partition-") else { return nil }
        return Int(id.dropFirst("partition-".count))
    }

    private static func parseZoneNumber(fromDeviceID id: String) -> Int? {
        guard id.hasPrefix("zone-") else { return nil }
        return Int(id.dropFirst("zone-".count))
    }
}
