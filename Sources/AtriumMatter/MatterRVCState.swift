import Foundation

// MARK: - Matter 1.4 Robotic Vacuum Cleaner (0x0074) Domain Model

/// Matter `RvcRunMode` (`0x0054`) mode values & standard mode tags (Matter Device Library 7.2).
public enum MatterRVCRunMode: UInt8, Sendable, Codable, Equatable, CaseIterable {
    case idle = 0
    case cleaning = 1
    case mapping = 2

    public var label: String {
        switch self {
        case .idle: return "Idle"
        case .cleaning: return "Cleaning"
        case .mapping: return "Mapping"
        }
    }

    /// Standard Matter `RvcRunMode` ModeTag value (Idle = 0x4000, Cleaning = 0x4001, Mapping = 0x4002).
    public var semanticTag: UInt16 {
        switch self {
        case .idle: return 0x4000
        case .cleaning: return 0x4001
        case .mapping: return 0x4002
        }
    }
}

/// Matter `RvcCleanMode` (`0x0055`) mode values & standard mode tags (Matter Device Library 7.3).
public enum MatterRVCCleanMode: UInt8, Sendable, Codable, Equatable, CaseIterable {
    case vacuum = 0
    case deepClean = 1

    public var label: String {
        switch self {
        case .vacuum: return "Vacuum"
        case .deepClean: return "Deep Clean"
        }
    }

    /// Standard ModeTags (`RvcCleanMode` 0x0055): Vacuum = 0x4001, DeepClean = 0x4000 (0x4002 is Mop).
    public var semanticTags: [UInt16] {
        switch self {
        case .vacuum: return [0x4001]
        case .deepClean: return [0x4001, 0x4000]
        }
    }
}

/// Matter `RvcOperationalState` (`0x0061`) operational state enum (Matter Device Library 7.4).
public enum MatterRVCOperationalState: UInt8, Sendable, Codable, Equatable, CaseIterable {
    case stopped = 0x00
    case running = 0x01
    case paused = 0x02
    case error = 0x03
    case seekingCharger = 0x40
    case charging = 0x41
    case docked = 0x42

    public var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .running: return "Running"
        case .paused: return "Paused"
        case .error: return "Error"
        case .seekingCharger: return "Returning to Dock"
        case .charging: return "Charging"
        case .docked: return "Docked"
        }
    }
}

/// Matter `RvcOperationalState` error codes (0x00 = NoError, 0x40..0x4A = RVC specific errors).
public enum MatterRVCOperationalError: UInt8, Sendable, Codable, Equatable {
    case noError = 0x00
    case unableToStartOrResume = 0x01
    case unableToCompleteOperation = 0x02
    case commandInvalidInState = 0x03
    case failedToFindChargingDock = 0x40
    case stuck = 0x41
    case dustBinMissing = 0x42
    case dustBinFull = 0x43
    case waterTankEmpty = 0x44
    case waterTankMissing = 0x45
    case waterTankLidOpen = 0x46
    case mopCleaningPadMissing = 0x47

    public var label: String {
        switch self {
        case .noError: return "No Error"
        case .unableToStartOrResume: return "Unable to Start"
        case .unableToCompleteOperation: return "Unable to Complete"
        case .commandInvalidInState: return "Invalid in State"
        case .failedToFindChargingDock: return "Failed to Find Dock"
        case .stuck: return "Stuck"
        case .dustBinMissing: return "Dust Bin Missing"
        case .dustBinFull: return "Dust Bin Full"
        case .waterTankEmpty: return "Water Tank Empty"
        case .waterTankMissing: return "Water Tank Missing"
        case .waterTankLidOpen: return "Water Tank Lid Open"
        case .mopCleaningPadMissing: return "Mop Pad Missing"
        }
    }
}

/// A room or zone exposed via Matter 1.4 `ServiceArea` (`0x0150`) cluster.
public struct MatterServiceArea: Sendable, Codable, Equatable, Identifiable {
    public let id: UInt32
    public let name: String
    /// Optional Matter AreaTypeTag (e.g., Kitchen=48, LivingRoom=51, Bedroom=7, Office=56, Hallway=37).
    public let areaTypeTag: UInt8?
    public let mapID: UInt32?

    public init(id: UInt32, name: String, areaTypeTag: UInt8? = nil, mapID: UInt32? = nil) {
        self.id = id
        self.name = name
        self.areaTypeTag = areaTypeTag
        self.mapID = mapID
    }
}

/// Complete live state of a Matter Robotic Vacuum Cleaner endpoint (`0x0074`).
public struct MatterRVCState: Sendable, Codable, Equatable {
    public var runMode: MatterRVCRunMode
    public var cleanMode: MatterRVCCleanMode
    public var operationalState: MatterRVCOperationalState
    public var operationalError: MatterRVCOperationalError
    public var operationalErrorDetails: String
    /// Battery percentage `0...100`.
    public var batteryPercent: UInt8
    public var isCharging: Bool
    public var supportedAreas: [MatterServiceArea]
    public var selectedAreaIDs: [UInt32]
    public var currentAreaID: UInt32?

    public init(
        runMode: MatterRVCRunMode = .idle,
        cleanMode: MatterRVCCleanMode = .vacuum,
        operationalState: MatterRVCOperationalState = .docked,
        operationalError: MatterRVCOperationalError = .noError,
        operationalErrorDetails: String = "",
        batteryPercent: UInt8 = 100,
        isCharging: Bool = false,
        supportedAreas: [MatterServiceArea] = [],
        selectedAreaIDs: [UInt32] = [],
        currentAreaID: UInt32? = nil
    ) {
        self.runMode = runMode
        self.cleanMode = cleanMode
        self.operationalState = operationalState
        self.operationalError = operationalError
        self.operationalErrorDetails = operationalErrorDetails
        self.batteryPercent = min(100, batteryPercent)
        self.isCharging = isCharging
        self.supportedAreas = supportedAreas
        self.selectedAreaIDs = selectedAreaIDs
        self.currentAreaID = currentAreaID
    }
}

/// Commands dispatched by Apple Home (or any Matter controller) to the RVC backend plugin.
public enum MatterRVCCommand: Sendable, Equatable {
    case startCleaning(areaIDs: [UInt32], cleanMode: MatterRVCCleanMode)
    case stopToIdle
    case pause
    case resume
    case goHome
    case selectAreas([UInt32])
    case setCleanMode(MatterRVCCleanMode)
}

/// Concrete attribute path triple `(endpoint, cluster, attribute)`.
public struct MatterConcreteAttributePath: Sendable, Hashable {
    public let endpoint: UInt16
    public let cluster: UInt32
    public let attribute: UInt32

    public init(endpoint: UInt16, cluster: UInt32, attribute: UInt32) {
        self.endpoint = endpoint
        self.cluster = cluster
        self.attribute = attribute
    }
}

/// Wildcard-capable attribute path decoded from an Interaction Model `ReadRequest` or `SubscribeRequest`.
public struct MatterAttributePathFilter: Sendable, Equatable {
    public let endpoint: UInt16?
    public let cluster: UInt32?
    public let attribute: UInt32?

    public init(endpoint: UInt16?, cluster: UInt32?, attribute: UInt32?) {
        self.endpoint = endpoint
        self.cluster = cluster
        self.attribute = attribute
    }

    public func matches(_ concrete: MatterConcreteAttributePath) -> Bool {
        if let ep = endpoint, ep != concrete.endpoint { return false }
        if let cl = cluster, cl != concrete.cluster { return false }
        if let at = attribute, at != concrete.attribute { return false }
        return true
    }

    public static func decode(from tlv: MatterTLVValue) -> MatterAttributePathFilter {
        MatterAttributePathFilter(
            endpoint: tlv[2]?.uint16Value,
            cluster: tlv[3]?.uint32Value,
            attribute: tlv[4]?.uint32Value
        )
    }
}
