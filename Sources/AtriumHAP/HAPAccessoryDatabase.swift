import Foundation

/// Standard Apple HomeKit short service & characteristic UUIDs (HAP Specification R2).
public enum HAPUUID {
    // Services
    public static let accessoryInformation = "3E"
    public static let hapProtocolInformation = "A2"
    public static let motionSensor = "85"
    public static let doorbell = "121"
    public static let statelessProgrammableSwitch = "89"
    public static let cameraRTPStreamManagement = "110"
    public static let cameraOperatingMode = "21A"
    public static let cameraRecordingManagement = "204"
    public static let dataStreamTransportManagement = "129"
    public static let microphone = "112"
    public static let speaker = "113"

    // Characteristics
    public static let identify = "14"
    public static let manufacturer = "20"
    public static let model = "21"
    public static let motionDetected = "22"
    public static let name = "23"
    public static let serialNumber = "30"
    public static let version = "37"
    public static let firmwareRevision = "52"
    public static let programmableSwitchEvent = "73"
    public static let active = "B0"
    public static let supportedVideoStreamConfiguration = "114"
    public static let supportedAudioStreamConfiguration = "115"
    public static let supportedRTPConfiguration = "116"
    public static let selectedRTPStreamConfiguration = "117"
    public static let setupEndpoints = "118"
    public static let volume = "119"
    public static let mute = "11A"
    public static let streamingStatus = "120"
    public static let supportedDataStreamTransportConfiguration = "130"
    public static let setupDataStreamTransport = "131"
    public static let supportedCameraRecordingConfiguration = "205"
    public static let supportedVideoRecordingConfiguration = "206"
    public static let supportedAudioRecordingConfiguration = "207"
    public static let selectedCameraRecordingConfiguration = "209"
    public static let homeKitCameraActive = "21B"
    public static let cameraOperatingModeIndicator = "21D"
    public static let eventSnapshotsActive = "223"
    public static let periodicSnapshotsActive = "225"
    public static let recordingAudioActive = "226"
}

/// HAP characteristic value formats (HAP Spec R2 Table 6-5).
public enum HAPFormat: String, Sendable, Codable, Equatable {
    case bool
    case uint8
    case uint16
    case uint32
    case uint64
    case int
    case float
    case string
    case tlv8
    case data
}

/// HAP characteristic units (HAP Spec R2 Table 6-6).
public enum HAPUnit: String, Sendable, Codable, Equatable {
    case celsius
    case percentage
    case arcdegrees
    case lux
    case seconds
}

/// HAP characteristic permissions (HAP Spec R2 Table 6-4).
public enum HAPPermission: String, Sendable, Codable, Equatable {
    case pairedRead = "pr"
    case pairedWrite = "pw"
    case events = "ev"
    case writeResponse = "wr"
}

/// Typed value held by a HAP characteristic.
public enum HAPValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case float(Double)
    case string(String)
    case data(Data) // encoded as base64 in HAP JSON (used for tlv8 and data formats)
    case null

    public func toJSONObject() -> Any {
        switch self {
        case .bool(let b): return b
        case .int(let i): return i
        case .float(let d): return d
        case .string(let s): return s
        case .data(let d): return d.base64EncodedString()
        case .null: return NSNull()
        }
    }

    public static func fromJSONObject(_ raw: Any, format: HAPFormat) -> HAPValue? {
        if raw is NSNull { return .null }
        switch format {
        case .bool:
            if let b = raw as? Bool { return .bool(b) }
            if let n = raw as? NSNumber { return .bool(n.intValue != 0) }
            return nil
        case .uint8, .uint16, .uint32, .uint64, .int:
            if let i = raw as? Int { return .int(i) }
            if let n = raw as? NSNumber { return .int(n.intValue) }
            return nil
        case .float:
            if let d = raw as? Double { return .float(d) }
            if let n = raw as? NSNumber { return .float(n.doubleValue) }
            return nil
        case .string:
            if let s = raw as? String { return .string(s) }
            return nil
        case .tlv8, .data:
            if let s = raw as? String, let d = Data(base64Encoded: s) { return .data(d) }
            return nil
        }
    }
}

/// Composite `(aid, iid)` address identifying a single HAP characteristic.
public struct HAPCharacteristicID: Hashable, Sendable, Equatable {
    public let aid: Int
    public let iid: Int

    public init(aid: Int, iid: Int) {
        self.aid = aid
        self.iid = iid
    }
}

/// A single HAP characteristic within a service.
public struct HAPCharacteristic: Sendable {
    public let iid: Int
    public let type: String
    public let perms: [HAPPermission]
    public let format: HAPFormat
    public var value: HAPValue?
    public let unit: HAPUnit?
    public let maxLen: Int?
    public let minValue: Double?
    public let maxValue: Double?
    public let minStep: Double?
    public let validValues: [Int]?

    public init(
        iid: Int,
        type: String,
        perms: [HAPPermission],
        format: HAPFormat,
        value: HAPValue? = nil,
        unit: HAPUnit? = nil,
        maxLen: Int? = nil,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        minStep: Double? = nil,
        validValues: [Int]? = nil
    ) {
        self.iid = iid
        self.type = type
        self.perms = perms
        self.format = format
        self.value = value
        self.unit = unit
        self.maxLen = maxLen
        self.minValue = minValue
        self.maxValue = maxValue
        self.minStep = minStep
        self.validValues = validValues
    }

    public var isReadable: Bool { perms.contains(.pairedRead) }
    public var isWritable: Bool { perms.contains(.pairedWrite) }
    public var supportsEvents: Bool { perms.contains(.events) }

    public func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "iid": iid,
            "type": type,
            "perms": perms.map(\.rawValue),
            "format": format.rawValue,
        ]
        if isReadable {
            obj["value"] = (value ?? .null).toJSONObject()
        }
        if let unit { obj["unit"] = unit.rawValue }
        if let maxLen { obj["maxLen"] = maxLen }
        if let minValue { obj["minValue"] = minValue }
        if let maxValue { obj["maxValue"] = maxValue }
        if let minStep { obj["minStep"] = minStep }
        if let validValues { obj["valid-values"] = validValues }
        return obj
    }
}

/// A single HAP service within an accessory.
public struct HAPService: Sendable {
    public let iid: Int
    public let type: String
    public let isPrimary: Bool
    public let isHidden: Bool
    public let linkedServiceIIDs: [Int]
    public var characteristics: [HAPCharacteristic]

    public init(
        iid: Int,
        type: String,
        isPrimary: Bool = false,
        isHidden: Bool = false,
        linkedServiceIIDs: [Int] = [],
        characteristics: [HAPCharacteristic]
    ) {
        self.iid = iid
        self.type = type
        self.isPrimary = isPrimary
        self.isHidden = isHidden
        self.linkedServiceIIDs = linkedServiceIIDs
        self.characteristics = characteristics
    }

    public func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "iid": iid,
            "type": type,
            "characteristics": characteristics.map { $0.toJSONObject() },
        ]
        if isPrimary { obj["primary"] = true }
        if isHidden { obj["hidden"] = true }
        if !linkedServiceIIDs.isEmpty { obj["linked"] = linkedServiceIIDs }
        return obj
    }
}

/// A single HAP accessory (standalone `aid = 1`, or bridged `aid >= 2`).
public struct HAPAccessory: Sendable {
    public let aid: Int
    public var services: [HAPService]

    public init(aid: Int, services: [HAPService]) {
        self.aid = aid
        self.services = services
    }

    public func toJSONObject() -> [String: Any] {
        [
            "aid": aid,
            "services": services.map { $0.toJSONObject() },
        ]
    }
}

/// Actor-isolated HAP Accessory Attribute Database backing `/accessories` and `/characteristics`.
public actor HAPAccessoryDatabase {
    public typealias ReadHandler = @Sendable (HAPCharacteristicID) async -> HAPValue?
    public typealias WriteHandler = @Sendable (HAPCharacteristicID, HAPValue) async -> HAPValue?
    public typealias SessionWriteHandler = @Sendable (HAPCharacteristicID, HAPValue, HAPVerifiedSession?) async -> HAPValue?

    private var accessories: [HAPAccessory]
    private var readHandlers: [HAPCharacteristicID: ReadHandler] = [:]
    private var writeHandlers: [HAPCharacteristicID: SessionWriteHandler] = [:]

    public init(accessories: [HAPAccessory]) {
        self.accessories = accessories
    }

    /// Returns a snapshot of all accessories currently in the database.
    public func allAccessories() -> [HAPAccessory] {
        accessories
    }

    /// Returns the accessory matching `aid`, if present.
    public func accessory(aid: Int) -> HAPAccessory? {
        accessories.first(where: { $0.aid == aid })
    }

    /// Inserts or replaces an accessory by `aid` (used by Bridge mode when plugins dynamically
    /// add or update bridged accessories). Returns `true` if the accessory structure changed.
    @discardableResult
    public func upsertAccessory(_ accessory: HAPAccessory) -> Bool {
        if let idx = accessories.firstIndex(where: { $0.aid == accessory.aid }) {
            let existing = accessories[idx]
            let structureChanged = !Self.haveEquivalentStructure(existing, accessory)
            accessories[idx] = accessory
            return structureChanged
        } else {
            accessories.append(accessory)
            accessories.sort { $0.aid < $1.aid }
            return true
        }
    }

    /// Removes an accessory by `aid` along with all read/write handlers bound to it.
    /// Returns `true` if an accessory was removed.
    @discardableResult
    public func removeAccessory(aid: Int) -> Bool {
        guard let idx = accessories.firstIndex(where: { $0.aid == aid }) else { return false }
        accessories.remove(at: idx)
        removeHandlers(forAID: aid)
        return true
    }

    /// Removes all read and write handlers bound to a specific accessory `aid`.
    public func removeHandlers(forAID aid: Int) {
        readHandlers = readHandlers.filter { $0.key.aid != aid }
        writeHandlers = writeHandlers.filter { $0.key.aid != aid }
    }

    /// Registers an optional async pull-read handler invoked on `GET /characteristics`.
    public func setReadHandler(for id: HAPCharacteristicID, handler: @escaping ReadHandler) {
        readHandlers[id] = handler
    }

    /// Registers an async write handler for a specific characteristic (e.g. `Identify` or camera TLV writes).
    public func setWriteHandler(for id: HAPCharacteristicID, handler: @escaping WriteHandler) {
        writeHandlers[id] = { cid, value, _ in
            await handler(cid, value)
        }
    }

    /// Registers a session-aware write handler (needed by `SetupDataStreamTransport` to access
    /// the controller's Pair-Verify shared secret for HDS key derivation).
    public func setSessionWriteHandler(for id: HAPCharacteristicID, handler: @escaping SessionWriteHandler) {
        writeHandlers[id] = handler
    }

    /// Serializes the full `GET /accessories` HAP JSON payload.
    public func serializeAccessoriesJSON() throws -> Data {
        let root: [String: Any] = [
            "accessories": accessories.map { $0.toJSONObject() },
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [])
    }

    /// Reads the current value of a characteristic.
    public func value(for id: HAPCharacteristicID) -> HAPValue? {
        findCharacteristic(id)?.value
    }

    /// Updates a characteristic's value locally and returns the `EVENT/1.0` JSON payload if it changed
    /// (or if `forceNotify` is true, as required for stateless events like doorbell `ProgrammableSwitchEvent`).
    public func updateValue(_ newValue: HAPValue, for id: HAPCharacteristicID, forceNotify: Bool = false) throws -> Data? {
        for aIdx in accessories.indices where accessories[aIdx].aid == id.aid {
            for sIdx in accessories[aIdx].services.indices {
                for cIdx in accessories[aIdx].services[sIdx].characteristics.indices
                    where accessories[aIdx].services[sIdx].characteristics[cIdx].iid == id.iid
                {
                    let oldValue = accessories[aIdx].services[sIdx].characteristics[cIdx].value
                    guard forceNotify || oldValue != newValue else { return nil }
                    // Stateless programmable switch values remain null on read per HAP spec,
                    // while still broadcasting the event integer in EVENT/1.0 notifications.
                    let isStatelessSwitch =
                        accessories[aIdx].services[sIdx].characteristics[cIdx].type == HAPUUID.programmableSwitchEvent
                    if !isStatelessSwitch {
                        accessories[aIdx].services[sIdx].characteristics[cIdx].value = newValue
                    }

                    let payload: [String: Any] = [
                        "characteristics": [
                            [
                                "aid": id.aid,
                                "iid": id.iid,
                                "value": newValue.toJSONObject(),
                            ],
                        ],
                    ]
                    return try JSONSerialization.data(withJSONObject: payload, options: [])
                }
            }
        }
        return nil
    }

    /// Handles `GET /characteristics?id=1.10,1.11[&meta=1&perms=1&type=1&ev=1]`.
    public func handleGetCharacteristics(
        queryItems: [String: String],
        subscribedIDs: Set<HAPCharacteristicID>
    ) async -> HAPHTTPResponse {
        guard let idParam = queryItems["id"], !idParam.isEmpty else {
            return .badRequest
        }

        let includeMeta = queryItems["meta"] == "1"
        let includePerms = queryItems["perms"] == "1"
        let includeType = queryItems["type"] == "1"
        let includeEV = queryItems["ev"] == "1"

        var results: [[String: Any]] = []
        var hasError = false

        for token in idParam.split(separator: ",") {
            let parts = token.split(separator: ".")
            guard parts.count == 2,
                  let aid = Int(parts[0]),
                  let iid = Int(parts[1])
            else {
                return .badRequest
            }

            let cid = HAPCharacteristicID(aid: aid, iid: iid)
            guard let ch = findCharacteristic(cid) else {
                hasError = true
                results.append(["aid": aid, "iid": iid, "status": -70409]) // Resource does not exist
                continue
            }

            guard ch.isReadable else {
                hasError = true
                results.append(["aid": aid, "iid": iid, "status": -70405]) // Write-only characteristic
                continue
            }

            var currentValue = ch.value ?? .null
            if let readHandler = readHandlers[cid], let freshValue = await readHandler(cid) {
                currentValue = freshValue
                setCharacteristicValue(freshValue, for: cid)
            }

            var entry: [String: Any] = [
                "aid": aid,
                "iid": iid,
                "value": currentValue.toJSONObject(),
            ]
            if includeType { entry["type"] = ch.type }
            if includePerms { entry["perms"] = ch.perms.map(\.rawValue) }
            if includeEV { entry["ev"] = subscribedIDs.contains(cid) }
            if includeMeta {
                entry["format"] = ch.format.rawValue
                if let unit = ch.unit { entry["unit"] = unit.rawValue }
                if let maxLen = ch.maxLen { entry["maxLen"] = maxLen }
                if let minValue = ch.minValue { entry["minValue"] = minValue }
                if let maxValue = ch.maxValue { entry["maxValue"] = maxValue }
                if let minStep = ch.minStep { entry["minStep"] = minStep }
                if let validValues = ch.validValues { entry["valid-values"] = validValues }
            }
            if hasError {
                entry["status"] = 0
            }
            results.append(entry)
        }

        if hasError {
            // Ensure every entry includes a status field in 207 Multi-Status
            results = results.map { item in
                var copy = item
                if copy["status"] == nil { copy["status"] = 0 }
                return copy
            }
        }

        guard let data = try? JSONSerialization.data(withJSONObject: ["characteristics": results]) else {
            return .internalError
        }
        return .hapJSON(
            data,
            statusCode: hasError ? 207 : 200,
            reason: hasError ? "Multi-Status" : "OK"
        )
    }

    public struct PutCharacteristicsOutcome: Sendable {
        public let response: HAPHTTPResponse
        public let eventSubscriptionsToAdd: [HAPCharacteristicID]
        public let eventSubscriptionsToRemove: [HAPCharacteristicID]
        /// Value changes produced by `PUT /characteristics` writes, ready to broadcast as `EVENT/1.0`
        /// to all *other* subscribed controllers per HAP Spec R2 §6.8.1.
        public let changedEvents: [(id: HAPCharacteristicID, payload: Data)]
        /// Non-zero HAP status diagnostics from failed writes or subscriptions.
        public let errorDescriptions: [String]
    }

    /// Handles `PUT /characteristics` (value writes and `ev` event subscriptions).
    public func handlePutCharacteristics(
        body: Data,
        session: HAPVerifiedSession? = nil
    ) async -> PutCharacteristicsOutcome {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let list = root["characteristics"] as? [[String: Any]]
        else {
            return PutCharacteristicsOutcome(
                response: .badRequest,
                eventSubscriptionsToAdd: [],
                eventSubscriptionsToRemove: [],
                changedEvents: [],
                errorDescriptions: ["malformed PUT /characteristics JSON"]
            )
        }

        var addEV: [HAPCharacteristicID] = []
        var removeEV: [HAPCharacteristicID] = []
        var changedEvents: [(id: HAPCharacteristicID, payload: Data)] = []
        var errorDescriptions: [String] = []
        var statusEntries: [[String: Any]] = []
        var hasError = false
        var hasWriteResponse = false

        for item in list {
            guard let aid = item["aid"] as? Int,
                  let iid = item["iid"] as? Int
            else {
                return PutCharacteristicsOutcome(
                    response: .badRequest,
                    eventSubscriptionsToAdd: [],
                    eventSubscriptionsToRemove: [],
                    changedEvents: [],
                    errorDescriptions: ["missing aid/iid in PUT /characteristics"]
                )
            }

            let cid = HAPCharacteristicID(aid: aid, iid: iid)
            guard let ch = findCharacteristic(cid) else {
                hasError = true
                errorDescriptions.append("aid=\(aid) iid=\(iid) status=-70409 (not found)")
                statusEntries.append(["aid": aid, "iid": iid, "status": -70409])
                continue
            }

            if let evBool = item["ev"] as? Bool {
                if ch.supportsEvents {
                    if evBool { addEV.append(cid) } else { removeEV.append(cid) }
                } else {
                    hasError = true
                    errorDescriptions.append("aid=\(aid) iid=\(iid) type=\(ch.type) status=-70406 (events unsupported)")
                    statusEntries.append(["aid": aid, "iid": iid, "status": -70406]) // Notification not supported
                    continue
                }
            }

            var responseValue: HAPValue?
            if let rawVal = item["value"] {
                guard ch.isWritable else {
                    hasError = true
                    errorDescriptions.append("aid=\(aid) iid=\(iid) type=\(ch.type) status=-70404 (read-only)")
                    statusEntries.append(["aid": aid, "iid": iid, "status": -70404]) // Read-only
                    continue
                }
                guard let typed = HAPValue.fromJSONObject(rawVal, format: ch.format) else {
                    hasError = true
                    errorDescriptions.append("aid=\(aid) iid=\(iid) type=\(ch.type) format=\(ch.format.rawValue) status=-70410 (invalid value '\(rawVal)')")
                    statusEntries.append(["aid": aid, "iid": iid, "status": -70410]) // Invalid value
                    continue
                }

                let previousValue = ch.value
                setCharacteristicValue(typed, for: cid)
                var finalValue = typed
                if let handler = writeHandlers[cid] {
                    responseValue = await handler(cid, typed, session)
                    if let responseValue {
                        // Store handler-computed response (e.g. SetupEndpoints / SetupDataStreamTransport reply TLV)
                        // so a subsequent GET reads the accessory response rather than the request.
                        setCharacteristicValue(responseValue, for: cid)
                        finalValue = responseValue
                    }
                }

                if ch.supportsEvents,
                   previousValue != finalValue,
                   let eventData = try? JSONSerialization.data(
                       withJSONObject: [
                           "characteristics": [
                               [
                                   "aid": aid,
                                   "iid": iid,
                                   "value": finalValue.toJSONObject(),
                               ],
                           ],
                       ],
                       options: []
                   )
                {
                    changedEvents.append((id: cid, payload: eventData))
                }
            }

            let wantsResponse = (item["r"] as? Bool) == true
            if wantsResponse, let responseValue {
                hasWriteResponse = true
                statusEntries.append([
                    "aid": aid,
                    "iid": iid,
                    "status": 0,
                    "value": responseValue.toJSONObject(),
                ])
            } else {
                statusEntries.append(["aid": aid, "iid": iid, "status": 0])
            }
        }

        if !hasError && !hasWriteResponse {
            return PutCharacteristicsOutcome(
                response: .noContent,
                eventSubscriptionsToAdd: addEV,
                eventSubscriptionsToRemove: removeEV,
                changedEvents: changedEvents,
                errorDescriptions: errorDescriptions
            )
        }

        guard let data = try? JSONSerialization.data(withJSONObject: ["characteristics": statusEntries]) else {
            return PutCharacteristicsOutcome(
                response: .internalError,
                eventSubscriptionsToAdd: [],
                eventSubscriptionsToRemove: [],
                changedEvents: changedEvents,
                errorDescriptions: errorDescriptions
            )
        }
        return PutCharacteristicsOutcome(
            response: .hapJSON(data, statusCode: hasError ? 207 : 200, reason: hasError ? "Multi-Status" : "OK"),
            eventSubscriptionsToAdd: addEV,
            eventSubscriptionsToRemove: removeEV,
            changedEvents: changedEvents,
            errorDescriptions: errorDescriptions
        )
    }

    // MARK: - Builders

    /// Standard standalone accessory containing `AccessoryInformation`, `HAPProtocolInformation`,
    /// `MotionSensor`, and (optionally) `Doorbell` (`StatelessProgrammableSwitch`).
    ///
    /// Returns `(database, motionCharacteristicID, doorbellCharacteristicID?)`.
    public static func makeStandaloneSensorAccessory(
        name: String,
        manufacturer: String = "Ubiquiti",
        model: String,
        serialNumber: String,
        firmwareRevision: String = "0.1.0",
        includeDoorbell: Bool = false
    ) -> (database: HAPAccessoryDatabase, motionID: HAPCharacteristicID, doorbellID: HAPCharacteristicID?) {
        var nextIID = 1
        func allocIID() -> Int {
            defer { nextIID += 1 }
            return nextIID
        }

        let infoService = HAPService(
            iid: allocIID(),
            type: HAPUUID.accessoryInformation,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.identify, perms: [.pairedWrite], format: .bool),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.manufacturer, perms: [.pairedRead], format: .string, value: .string(manufacturer), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.model, perms: [.pairedRead], format: .string, value: .string(model), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string(name), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.serialNumber, perms: [.pairedRead], format: .string, value: .string(serialNumber), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.firmwareRevision, perms: [.pairedRead], format: .string, value: .string(firmwareRevision), maxLen: 64),
            ]
        )

        let protocolService = HAPService(
            iid: allocIID(),
            type: HAPUUID.hapProtocolInformation,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.version, perms: [.pairedRead], format: .string, value: .string("1.1.0"), maxLen: 64),
            ]
        )

        let motionServiceIID = allocIID()
        let motionCharIID = allocIID()
        let motionService = HAPService(
            iid: motionServiceIID,
            type: HAPUUID.motionSensor,
            isPrimary: !includeDoorbell,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) Motion"), maxLen: 64),
                HAPCharacteristic(iid: motionCharIID, type: HAPUUID.motionDetected, perms: [.pairedRead, .events], format: .bool, value: .bool(false)),
            ]
        )

        var services = [infoService, protocolService, motionService]
        var doorbellCharID: HAPCharacteristicID?

        if includeDoorbell {
            let dbServiceIID = allocIID()
            let switchEventIID = allocIID()
            let doorbellService = HAPService(
                iid: dbServiceIID,
                type: HAPUUID.doorbell,
                isPrimary: true,
                characteristics: [
                    HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) Doorbell"), maxLen: 64),
                    HAPCharacteristic(
                        iid: switchEventIID,
                        type: HAPUUID.programmableSwitchEvent,
                        perms: [.pairedRead, .events],
                        format: .uint8,
                        value: .null,
                        minValue: 0,
                        maxValue: 0,
                        minStep: 1,
                        validValues: [0]
                    ),
                ]
            )
            services.append(doorbellService)
            doorbellCharID = HAPCharacteristicID(aid: 1, iid: switchEventIID)
        }

        let accessory = HAPAccessory(aid: 1, services: services)
        return (
            database: HAPAccessoryDatabase(accessories: [accessory]),
            motionID: HAPCharacteristicID(aid: 1, iid: motionCharIID),
            doorbellID: doorbellCharID
        )
    }

    /// Creates a `HAPAccessoryDatabase` pre-populated with the root Bridge accessory (`aid = 1`).
    public static func makeBridgeDatabase(
        name: String,
        manufacturer: String = "Atrium",
        model: String = "Atrium Bridge",
        serialNumber: String,
        firmwareRevision: String = "1.0.0"
    ) -> HAPAccessoryDatabase {
        HAPAccessoryDatabase(accessories: [
            HAPCatalog.makeBridgeAccessory(
                name: name,
                manufacturer: manufacturer,
                model: model,
                serialNumber: serialNumber,
                firmwareRevision: firmwareRevision
            ),
        ])
    }

    // MARK: - Private Lookup Helpers

    private static func haveEquivalentStructure(_ lhs: HAPAccessory, _ rhs: HAPAccessory) -> Bool {
        guard lhs.aid == rhs.aid, lhs.services.count == rhs.services.count else { return false }
        for (ls, rs) in zip(lhs.services, rhs.services) {
            guard ls.iid == rs.iid,
                  ls.type == rs.type,
                  ls.isPrimary == rs.isPrimary,
                  ls.isHidden == rs.isHidden,
                  ls.linkedServiceIIDs == rs.linkedServiceIIDs,
                  ls.characteristics.count == rs.characteristics.count
            else {
                return false
            }
            for (lc, rc) in zip(ls.characteristics, rs.characteristics) {
                guard lc.iid == rc.iid,
                      lc.type == rc.type,
                      lc.perms == rc.perms,
                      lc.format == rc.format,
                      lc.unit == rc.unit,
                      lc.maxLen == rc.maxLen,
                      lc.minValue == rc.minValue,
                      lc.maxValue == rc.maxValue,
                      lc.minStep == rc.minStep,
                      lc.validValues == rc.validValues
                else {
                    return false
                }
            }
        }
        return true
    }

    private func findCharacteristic(_ id: HAPCharacteristicID) -> HAPCharacteristic? {
        for acc in accessories where acc.aid == id.aid {
            for svc in acc.services {
                if let ch = svc.characteristics.first(where: { $0.iid == id.iid }) {
                    return ch
                }
            }
        }
        return nil
    }

    private func setCharacteristicValue(_ value: HAPValue, for id: HAPCharacteristicID) {
        for aIdx in accessories.indices where accessories[aIdx].aid == id.aid {
            for sIdx in accessories[aIdx].services.indices {
                for cIdx in accessories[aIdx].services[sIdx].characteristics.indices
                    where accessories[aIdx].services[sIdx].characteristics[cIdx].iid == id.iid
                {
                    accessories[aIdx].services[sIdx].characteristics[cIdx].value = value
                    return
                }
            }
        }
    }
}
