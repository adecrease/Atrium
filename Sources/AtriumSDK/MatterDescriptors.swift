import Foundation

// MARK: - Matter Robotic Vacuum Cleaner (0x0074) SDK Descriptors

/// Room or zone exposed by a Matter 1.4 Robotic Vacuum Cleaner (`ServiceArea` cluster `0x0150`).
public struct MatterRVCAreaDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: UInt32
    public let name: String
    /// Optional Matter AreaTypeTag (e.g. Kitchen=48, LivingRoom=51, Bedroom=7, Office=56, DiningRoom=20, Hallway=37).
    public let areaTypeTag: UInt8?

    public init(id: UInt32, name: String, areaTypeTag: UInt8? = nil) {
        self.id = id
        self.name = name
        self.areaTypeTag = areaTypeTag
    }
}

/// Protocol-neutral live state of a Matter Robotic Vacuum Cleaner published by a plugin to `AtriumCore`.
public struct MatterRVCStateSnapshot: Sendable, Codable, Equatable {
    /// `"idle"`, `"cleaning"`, or `"mapping"`
    public var runMode: String
    /// `"vacuum"` or `"deepClean"`
    public var cleanMode: String
    /// `"stopped"`, `"running"`, `"paused"`, `"error"`, `"seekingCharger"`, `"charging"`, or `"docked"`
    public var operationalState: String
    /// `"noError"`, `"stuck"`, `"dustBinFull"`, `"dustBinMissing"`, `"failedToFindChargingDock"`, etc.
    public var operationalError: String
    public var operationalErrorDetails: String
    public var batteryPercent: UInt8
    public var isCharging: Bool
    public var supportedAreas: [MatterRVCAreaDescriptor]
    public var selectedAreaIDs: [UInt32]
    public var currentAreaID: UInt32?

    public init(
        runMode: String = "idle",
        cleanMode: String = "vacuum",
        operationalState: String = "docked",
        operationalError: String = "noError",
        operationalErrorDetails: String = "",
        batteryPercent: UInt8 = 100,
        isCharging: Bool = false,
        supportedAreas: [MatterRVCAreaDescriptor] = [],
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

/// Command delivered from Apple Home (or Atrium Dashboard) to a Matter RVC plugin.
public struct MatterRVCCommandEvent: Sendable, Codable, Equatable {
    /// `"startCleaning"`, `"stopToIdle"`, `"pause"`, `"resume"`, `"goHome"`, `"selectAreas"`, `"setCleanMode"`
    public let kind: String
    public let areaIDs: [UInt32]
    public let cleanMode: String?

    public init(kind: String, areaIDs: [UInt32] = [], cleanMode: String? = nil) {
        self.kind = kind
        self.areaIDs = areaIDs
        self.cleanMode = cleanMode
    }
}

/// Descriptor used by a plugin to register a standalone Matter 1.4 Robotic Vacuum Cleaner node.
public struct MatterRVCDescriptor: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let manufacturer: String
    public let model: String
    public let serialNumber: String
    public let firmwareRevision: String
    public let port: UInt16?
    public let initialState: MatterRVCStateSnapshot

    public init(
        id: String,
        name: String,
        manufacturer: String,
        model: String,
        serialNumber: String,
        firmwareRevision: String = "1.0.0",
        port: UInt16? = nil,
        initialState: MatterRVCStateSnapshot = MatterRVCStateSnapshot()
    ) {
        self.id = id
        self.name = name
        self.manufacturer = manufacturer
        self.model = model
        self.serialNumber = serialNumber
        self.firmwareRevision = firmwareRevision
        self.port = port
        self.initialState = initialState
    }
}

public typealias MatterRVCCommandHandler = @Sendable (
    _ accessoryID: String,
    _ command: MatterRVCCommandEvent
) async -> Void
