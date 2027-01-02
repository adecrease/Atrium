import AtriumMedia
import Foundation

/// How a plugin exposes an accessory to Apple Home.
public enum AccessoryExposure: Sendable, Codable, Equatable, Hashable {
    /// Bridged behind Atrium's default main HAP Bridge (`aid = 1` hub, `aid >= 2` accessories).
    case mainBridge
    /// Bridged behind a dedicated per-plugin Child Bridge (Homebridge child-bridge model).
    case childBridge(id: String, name: String)
    /// Exposed as its own standalone HAP-IP server (recommended/required for HKSV cameras & doorbells).
    case standalone(port: UInt16? = nil)
}

/// High-level HomeKit accessory category decoupled from raw HAP numeric codes.
public enum AccessoryCategory: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case other
    case bridge
    case fan
    case garageDoorOpener
    case lightbulb
    case doorLock
    case outlet
    case `switch`
    case thermostat
    case sensor
    case securitySystem
    case door
    case window
    case windowCovering
    case programmableSwitch
    case ipCamera
    case videoDoorbell
    case airPurifier
    case heater
    case airConditioner
    case humidifier
    case dehumidifier
    case sprinkler
    case faucet
    case showerSystem
    case television
}

/// Standard HomeKit service kinds supported by `AtriumSDK`.
public enum ServiceKind: Sendable, Codable, Equatable, Hashable {
    case `switch`
    case outlet
    case lightbulb
    case motionSensor
    case contactSensor
    case occupancySensor
    case temperatureSensor
    case humiditySensor
    case lightSensor
    case leakSensor
    case smokeSensor
    case carbonMonoxideSensor
    case lockMechanism
    case garageDoorOpener
    case windowCovering
    case thermostat
    case fan
    case fanV2
    case airPurifier
    case heaterCooler
    case airQualitySensor
    case filterMaintenance
    case securitySystem
    case battery
    case statelessProgrammableSwitch
    case serviceLabel
    case doorbell
    case irrigationSystem
    case valve
    case custom(uuid: String)

    /// Stable string identifier for JSON-RPC and persistent IID mapping.
    public var canonicalName: String {
        switch self {
        case .switch: return "switch"
        case .outlet: return "outlet"
        case .lightbulb: return "lightbulb"
        case .motionSensor: return "motionSensor"
        case .contactSensor: return "contactSensor"
        case .occupancySensor: return "occupancySensor"
        case .temperatureSensor: return "temperatureSensor"
        case .humiditySensor: return "humiditySensor"
        case .lightSensor: return "lightSensor"
        case .leakSensor: return "leakSensor"
        case .smokeSensor: return "smokeSensor"
        case .carbonMonoxideSensor: return "carbonMonoxideSensor"
        case .lockMechanism: return "lockMechanism"
        case .garageDoorOpener: return "garageDoorOpener"
        case .windowCovering: return "windowCovering"
        case .thermostat: return "thermostat"
        case .fan: return "fan"
        case .fanV2: return "fanV2"
        case .airPurifier: return "airPurifier"
        case .heaterCooler: return "heaterCooler"
        case .airQualitySensor: return "airQualitySensor"
        case .filterMaintenance: return "filterMaintenance"
        case .securitySystem: return "securitySystem"
        case .battery: return "battery"
        case .statelessProgrammableSwitch: return "statelessProgrammableSwitch"
        case .serviceLabel: return "serviceLabel"
        case .doorbell: return "doorbell"
        case .irrigationSystem: return "irrigationSystem"
        case .valve: return "valve"
        case .custom(let uuid): return "custom:\(uuid)"
        }
    }

    public init(canonicalName: String) {
        switch canonicalName {
        case "switch": self = .switch
        case "outlet": self = .outlet
        case "lightbulb": self = .lightbulb
        case "motionSensor": self = .motionSensor
        case "contactSensor": self = .contactSensor
        case "occupancySensor": self = .occupancySensor
        case "temperatureSensor": self = .temperatureSensor
        case "humiditySensor": self = .humiditySensor
        case "lightSensor": self = .lightSensor
        case "leakSensor": self = .leakSensor
        case "smokeSensor": self = .smokeSensor
        case "carbonMonoxideSensor": self = .carbonMonoxideSensor
        case "lockMechanism": self = .lockMechanism
        case "garageDoorOpener": self = .garageDoorOpener
        case "windowCovering": self = .windowCovering
        case "thermostat": self = .thermostat
        case "fan": self = .fan
        case "fanV2": self = .fanV2
        case "airPurifier": self = .airPurifier
        case "heaterCooler": self = .heaterCooler
        case "airQualitySensor": self = .airQualitySensor
        case "filterMaintenance": self = .filterMaintenance
        case "securitySystem": self = .securitySystem
        case "battery": self = .battery
        case "statelessProgrammableSwitch": self = .statelessProgrammableSwitch
        case "serviceLabel": self = .serviceLabel
        case "doorbell": self = .doorbell
        case "irrigationSystem": self = .irrigationSystem
        case "valve": self = .valve
        default:
            if canonicalName.hasPrefix("custom:") {
                self = .custom(uuid: String(canonicalName.dropFirst("custom:".count)))
            } else {
                self = .custom(uuid: canonicalName)
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        self.init(canonicalName: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(canonicalName)
    }
}

/// Standard HomeKit characteristic kinds supported by `AtriumSDK`.
public enum CharacteristicKind: Sendable, Codable, Equatable, Hashable {
    case name
    case on
    case brightness
    case hue
    case saturation
    case colorTemperature
    case outletInUse
    case motionDetected
    case contactSensorState
    case occupancyDetected
    case currentTemperature
    case targetTemperature
    case currentRelativeHumidity
    case currentAmbientLightLevel
    case leakDetected
    case smokeDetected
    case carbonMonoxideDetected
    case lockCurrentState
    case lockTargetState
    case currentDoorState
    case targetDoorState
    case obstructionDetected
    case currentPosition
    case targetPosition
    case positionState
    case currentHeatingCoolingState
    case targetHeatingCoolingState
    case coolingThresholdTemperature
    case heatingThresholdTemperature
    case temperatureDisplayUnits
    case active
    case rotationSpeed
    case rotationDirection
    case swingMode
    case currentAirPurifierState
    case targetAirPurifierState
    case currentHeaterCoolerState
    case targetHeaterCoolerState
    case filterLifeLevel
    case filterChangeIndication
    case airQuality
    case pm25Density
    case pm10Density
    case nitrogenDioxideDensity
    case vocDensity
    case batteryLevel
    case chargingState
    case statusLowBattery
    case statusActive
    case statusFault
    case statusTampered
    case securitySystemCurrentState
    case securitySystemTargetState
    case programmableSwitchEvent
    case serviceLabelIndex
    case serviceLabelNamespace
    case programMode
    case inUse
    case setDuration
    case remainingDuration
    case valveType
    case isConfigured
    case configuredName
    case custom(uuid: String)

    public var canonicalName: String {
        switch self {
        case .name: return "name"
        case .on: return "on"
        case .brightness: return "brightness"
        case .hue: return "hue"
        case .saturation: return "saturation"
        case .colorTemperature: return "colorTemperature"
        case .outletInUse: return "outletInUse"
        case .motionDetected: return "motionDetected"
        case .contactSensorState: return "contactSensorState"
        case .occupancyDetected: return "occupancyDetected"
        case .currentTemperature: return "currentTemperature"
        case .targetTemperature: return "targetTemperature"
        case .currentRelativeHumidity: return "currentRelativeHumidity"
        case .currentAmbientLightLevel: return "currentAmbientLightLevel"
        case .leakDetected: return "leakDetected"
        case .smokeDetected: return "smokeDetected"
        case .carbonMonoxideDetected: return "carbonMonoxideDetected"
        case .lockCurrentState: return "lockCurrentState"
        case .lockTargetState: return "lockTargetState"
        case .currentDoorState: return "currentDoorState"
        case .targetDoorState: return "targetDoorState"
        case .obstructionDetected: return "obstructionDetected"
        case .currentPosition: return "currentPosition"
        case .targetPosition: return "targetPosition"
        case .positionState: return "positionState"
        case .currentHeatingCoolingState: return "currentHeatingCoolingState"
        case .targetHeatingCoolingState: return "targetHeatingCoolingState"
        case .coolingThresholdTemperature: return "coolingThresholdTemperature"
        case .heatingThresholdTemperature: return "heatingThresholdTemperature"
        case .temperatureDisplayUnits: return "temperatureDisplayUnits"
        case .active: return "active"
        case .rotationSpeed: return "rotationSpeed"
        case .rotationDirection: return "rotationDirection"
        case .swingMode: return "swingMode"
        case .currentAirPurifierState: return "currentAirPurifierState"
        case .targetAirPurifierState: return "targetAirPurifierState"
        case .currentHeaterCoolerState: return "currentHeaterCoolerState"
        case .targetHeaterCoolerState: return "targetHeaterCoolerState"
        case .filterLifeLevel: return "filterLifeLevel"
        case .filterChangeIndication: return "filterChangeIndication"
        case .airQuality: return "airQuality"
        case .pm25Density: return "pm25Density"
        case .pm10Density: return "pm10Density"
        case .nitrogenDioxideDensity: return "nitrogenDioxideDensity"
        case .vocDensity: return "vocDensity"
        case .batteryLevel: return "batteryLevel"
        case .chargingState: return "chargingState"
        case .statusLowBattery: return "statusLowBattery"
        case .statusActive: return "statusActive"
        case .statusFault: return "statusFault"
        case .statusTampered: return "statusTampered"
        case .securitySystemCurrentState: return "securitySystemCurrentState"
        case .securitySystemTargetState: return "securitySystemTargetState"
        case .programmableSwitchEvent: return "programmableSwitchEvent"
        case .serviceLabelIndex: return "serviceLabelIndex"
        case .serviceLabelNamespace: return "serviceLabelNamespace"
        case .programMode: return "programMode"
        case .inUse: return "inUse"
        case .setDuration: return "setDuration"
        case .remainingDuration: return "remainingDuration"
        case .valveType: return "valveType"
        case .isConfigured: return "isConfigured"
        case .configuredName: return "configuredName"
        case .custom(let uuid): return "custom:\(uuid)"
        }
    }

    public init(canonicalName: String) {
        switch canonicalName {
        case "name": self = .name
        case "on": self = .on
        case "brightness": self = .brightness
        case "hue": self = .hue
        case "saturation": self = .saturation
        case "colorTemperature": self = .colorTemperature
        case "outletInUse": self = .outletInUse
        case "motionDetected": self = .motionDetected
        case "contactSensorState": self = .contactSensorState
        case "occupancyDetected": self = .occupancyDetected
        case "currentTemperature": self = .currentTemperature
        case "targetTemperature": self = .targetTemperature
        case "currentRelativeHumidity": self = .currentRelativeHumidity
        case "currentAmbientLightLevel": self = .currentAmbientLightLevel
        case "leakDetected": self = .leakDetected
        case "smokeDetected": self = .smokeDetected
        case "carbonMonoxideDetected": self = .carbonMonoxideDetected
        case "lockCurrentState": self = .lockCurrentState
        case "lockTargetState": self = .lockTargetState
        case "currentDoorState": self = .currentDoorState
        case "targetDoorState": self = .targetDoorState
        case "obstructionDetected": self = .obstructionDetected
        case "currentPosition": self = .currentPosition
        case "targetPosition": self = .targetPosition
        case "positionState": self = .positionState
        case "currentHeatingCoolingState": self = .currentHeatingCoolingState
        case "targetHeatingCoolingState": self = .targetHeatingCoolingState
        case "coolingThresholdTemperature": self = .coolingThresholdTemperature
        case "heatingThresholdTemperature": self = .heatingThresholdTemperature
        case "temperatureDisplayUnits": self = .temperatureDisplayUnits
        case "active": self = .active
        case "rotationSpeed": self = .rotationSpeed
        case "rotationDirection": self = .rotationDirection
        case "swingMode": self = .swingMode
        case "currentAirPurifierState": self = .currentAirPurifierState
        case "targetAirPurifierState": self = .targetAirPurifierState
        case "currentHeaterCoolerState": self = .currentHeaterCoolerState
        case "targetHeaterCoolerState": self = .targetHeaterCoolerState
        case "filterLifeLevel": self = .filterLifeLevel
        case "filterChangeIndication": self = .filterChangeIndication
        case "airQuality": self = .airQuality
        case "pm25Density": self = .pm25Density
        case "pm10Density": self = .pm10Density
        case "nitrogenDioxideDensity": self = .nitrogenDioxideDensity
        case "vocDensity": self = .vocDensity
        case "batteryLevel": self = .batteryLevel
        case "chargingState": self = .chargingState
        case "statusLowBattery": self = .statusLowBattery
        case "statusActive": self = .statusActive
        case "statusFault": self = .statusFault
        case "statusTampered": self = .statusTampered
        case "securitySystemCurrentState": self = .securitySystemCurrentState
        case "securitySystemTargetState": self = .securitySystemTargetState
        case "programmableSwitchEvent": self = .programmableSwitchEvent
        case "serviceLabelIndex": self = .serviceLabelIndex
        case "serviceLabelNamespace": self = .serviceLabelNamespace
        case "programMode": self = .programMode
        case "inUse": self = .inUse
        case "setDuration": self = .setDuration
        case "remainingDuration": self = .remainingDuration
        case "valveType": self = .valveType
        case "isConfigured": self = .isConfigured
        case "configuredName": self = .configuredName
        default:
            if canonicalName.hasPrefix("custom:") {
                self = .custom(uuid: String(canonicalName.dropFirst("custom:".count)))
            } else {
                self = .custom(uuid: canonicalName)
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        self.init(canonicalName: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(canonicalName)
    }
}

public enum CharacteristicPermission: String, Sendable, Codable, Equatable, Hashable {
    case read
    case write
    case events
}

public enum CharacteristicFormat: String, Sendable, Codable, Equatable, Hashable {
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

/// Typed value carried by a HomeKit characteristic across `AtriumSDK` and `AtriumIPC`.
public enum CharacteristicValue: Sendable, Codable, Equatable, Hashable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case data(Data)
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported CharacteristicValue")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .data(let d): try c.encode(d.base64EncodedString())
        case .null: try c.encodeNil()
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        if case .int(let i) = self { return i != 0 }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        if case .double(let d) = self { return Int(d.rounded()) }
        if case .bool(let b) = self { return b ? 1 : 0 }
        return nil
    }

    public var doubleValue: Double? {
        if case .double(let d) = self { return d }
        if case .int(let i) = self { return Double(i) }
        return nil
    }

    public var displayString: String {
        switch self {
        case .bool(let b): return b ? "On" : "Off"
        case .int(let i): return "\(i)"
        case .double(let d): return String(format: "%.1f", d)
        case .string(let s): return s
        case .data(let d): return "\(d.count) B"
        case .null: return "—"
        }
    }
}

/// Declarative definition of a single HomeKit characteristic inside a service.
public struct CharacteristicDescriptor: Sendable, Codable, Equatable, Hashable {
    public let kind: CharacteristicKind
    public let format: CharacteristicFormat
    public let permissions: [CharacteristicPermission]
    public let initialValue: CharacteristicValue?
    public let minValue: Double?
    public let maxValue: Double?
    public let minStep: Double?
    public let validValues: [Int]?
    public let maxLen: Int?

    public init(
        kind: CharacteristicKind,
        format: CharacteristicFormat,
        permissions: [CharacteristicPermission] = [.read, .events],
        initialValue: CharacteristicValue? = nil,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        minStep: Double? = nil,
        validValues: [Int]? = nil,
        maxLen: Int? = nil
    ) {
        self.kind = kind
        self.format = format
        self.permissions = permissions
        self.initialValue = initialValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.minStep = minStep
        self.validValues = validValues
        self.maxLen = maxLen
    }
}

/// Declarative definition of a HomeKit service belonging to an accessory.
public struct ServiceDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: String
    public let kind: ServiceKind
    public let displayName: String?
    public let isPrimary: Bool
    public let isHidden: Bool
    public let linkedServiceIDs: [String]
    public let characteristics: [CharacteristicDescriptor]

    public init(
        id: String,
        kind: ServiceKind,
        displayName: String? = nil,
        isPrimary: Bool = false,
        isHidden: Bool = false,
        linkedServiceIDs: [String] = [],
        characteristics: [CharacteristicDescriptor]
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.isPrimary = isPrimary
        self.isHidden = isHidden
        self.linkedServiceIDs = linkedServiceIDs
        self.characteristics = characteristics
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, displayName, isPrimary, isHidden, linkedServiceIDs, characteristics
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = try c.decode(ServiceKind.self, forKey: .kind)
        self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        self.isPrimary = try c.decodeIfPresent(Bool.self, forKey: .isPrimary) ?? false
        self.isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        self.linkedServiceIDs = try c.decodeIfPresent([String].self, forKey: .linkedServiceIDs) ?? []
        self.characteristics = try c.decode([CharacteristicDescriptor].self, forKey: .characteristics)
    }
}

/// Declarative definition of a general HomeKit accessory registered by an in-process or external plugin.
public struct AccessoryDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let manufacturer: String
    public let model: String
    public let serialNumber: String
    public let firmwareRevision: String
    public let category: AccessoryCategory
    public let exposure: AccessoryExposure
    public let services: [ServiceDescriptor]

    public init(
        id: String,
        name: String,
        manufacturer: String = "Atrium",
        model: String = "Atrium Accessory",
        serialNumber: String,
        firmwareRevision: String = "1.0.0",
        category: AccessoryCategory = .other,
        exposure: AccessoryExposure = .mainBridge,
        services: [ServiceDescriptor]
    ) {
        self.id = id
        self.name = name
        self.manufacturer = manufacturer
        self.model = model
        self.serialNumber = serialNumber
        self.firmwareRevision = firmwareRevision
        self.category = category
        self.exposure = exposure
        self.services = services
    }
}

// MARK: - First-Class Camera Accessory SDK Types

/// Talkback RTP endpoint returned lazily by a camera plugin when the user taps "Talk" in Apple Home.
public struct CameraTalkbackEndpoint: Sendable, Equatable {
    public enum Codec: String, Sendable, Equatable {
        case opus
        case aac
    }

    public let host: String
    public let port: UInt16
    public let codec: Codec
    public let samplingRate: Int

    public init(host: String, port: UInt16, codec: Codec = .opus, samplingRate: Int = 24_000) {
        self.host = host
        self.port = port
        self.codec = codec
        self.samplingRate = samplingRate
    }
}

/// First-class standalone HomeKit Camera / Doorbell / HKSV / Two-Way Audio accessory descriptor
/// for in-process Swift media plugins (such as `AtriumProtectPlugin`).
public struct CameraAccessoryDescriptor: Sendable {
    public let id: String
    public let name: String
    public let manufacturer: String
    public let model: String
    public let serialNumber: String
    public let firmwareRevision: String
    public let isDoorbell: Bool
    public let hasSpeaker: Bool
    public let enableHKSV: Bool
    public let nativeWidth: Int
    public let nativeHeight: Int
    public let maxFPS: Int
    public let audioSampleRateHz: Int?
    public let streamCount: Int
    public let standalonePort: UInt16?
    public let ringBuffer: GOPRingBuffer
    public let fetchSnapshot: @Sendable () async throws -> Data
    public let createTalkbackEndpoint: (@Sendable () async throws -> CameraTalkbackEndpoint)?
    /// Optional AI smart-detection motion sensor types (e.g. `["person", "vehicle", "animal", "package"]`)
    /// exposed as additional HomeKit `MotionSensor` services on this standalone camera accessory.
    public let smartDetectSensorTypes: [String]
    /// Optional callback fired whenever the active Apple Home Live View viewer count changes (e.g. `0 -> 1` or `1 -> 0`),
    /// enabling on-demand RTSPS ingest for low-CPU non-HKSV cameras.
    public let onLiveStreamActiveChanged: (@Sendable (Int) async -> Void)?
    /// Initial state of the camera's physical status LED (`nil` hides the HomeKit Camera Status Light toggle).
    public let initialStatusLightOn: Bool?
    /// Callback invoked when Apple Home toggles **Camera Settings → Camera Status Light** (`21D`).
    /// Returns the confirmed state (or `nil` to keep the requested value).
    public let onStatusLightChanged: (@Sendable (Bool) async -> Bool?)?
    /// Whether the underlying camera is currently online/reachable when registered.
    /// When `false`, Atrium registers the standalone camera pairing record in a paused state
    /// (without opening HAP TCP/Bonjour) so Apple Home cleanly reports it Offline until reachable.
    public let isInitiallyReachable: Bool

    public init(
        id: String,
        name: String,
        manufacturer: String,
        model: String,
        serialNumber: String,
        firmwareRevision: String = "1.0.0",
        isDoorbell: Bool = false,
        hasSpeaker: Bool = false,
        enableHKSV: Bool = true,
        nativeWidth: Int = 1920,
        nativeHeight: Int = 1080,
        maxFPS: Int = 30,
        audioSampleRateHz: Int? = nil,
        streamCount: Int = 4,
        standalonePort: UInt16? = nil,
        ringBuffer: GOPRingBuffer,
        fetchSnapshot: @escaping @Sendable () async throws -> Data,
        createTalkbackEndpoint: (@Sendable () async throws -> CameraTalkbackEndpoint)? = nil,
        smartDetectSensorTypes: [String] = [],
        onLiveStreamActiveChanged: (@Sendable (Int) async -> Void)? = nil,
        initialStatusLightOn: Bool? = nil,
        onStatusLightChanged: (@Sendable (Bool) async -> Bool?)? = nil,
        isInitiallyReachable: Bool = true
    ) {
        self.id = id
        self.name = name
        self.manufacturer = manufacturer
        self.model = model
        self.serialNumber = serialNumber
        self.firmwareRevision = firmwareRevision
        self.isDoorbell = isDoorbell
        self.hasSpeaker = hasSpeaker
        self.enableHKSV = enableHKSV
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.maxFPS = maxFPS
        self.audioSampleRateHz = audioSampleRateHz
        self.streamCount = streamCount
        self.standalonePort = standalonePort
        self.ringBuffer = ringBuffer
        self.fetchSnapshot = fetchSnapshot
        self.createTalkbackEndpoint = createTalkbackEndpoint
        self.smartDetectSensorTypes = smartDetectSensorTypes
        self.onLiveStreamActiveChanged = onLiveStreamActiveChanged
        self.initialStatusLightOn = initialStatusLightOn
        self.onStatusLightChanged = onStatusLightChanged
        self.isInitiallyReachable = isInitiallyReachable
    }
}

/// Handle returned when a plugin registers a camera accessory, enabling real-time motion/doorbell/smart-detection pushes.
public protocol CameraAccessoryHandle: Sendable {
    var accessoryID: String { get }
    func setMotionDetected(_ isActive: Bool) async
    func triggerDoorbellRing() async
    func setSmartDetection(_ type: String, isActive: Bool) async
    func setStatusLight(_ isOn: Bool) async
    /// Pauses or resumes the standalone camera's HAP-IP server so Apple Home natively shows
    /// steady Offline / No Response while the underlying camera is disconnected (instead of
    /// flickering between No Response and stale cached snapshots).
    func setReachable(_ isReachable: Bool) async
}

public extension CameraAccessoryHandle {
    func setSmartDetection(_ type: String, isActive: Bool) async {}
    func setStatusLight(_ isOn: Bool) async {}
    func setReachable(_ isReachable: Bool) async {}
}
