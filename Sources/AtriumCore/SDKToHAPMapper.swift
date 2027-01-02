import AtriumHAP
import AtriumMedia
import AtriumSDK
import Foundation

/// Translates between `AtriumSDK` platform-neutral descriptors/values and `AtriumHAP` wire types.
public enum SDKToHAPMapper {
    public static func category(_ c: AccessoryCategory) -> HAPAccessoryCategory {
        switch c {
        case .other: return .other
        case .bridge: return .bridge
        case .fan: return .fan
        case .garageDoorOpener: return .garageDoorOpener
        case .lightbulb: return .lightbulb
        case .doorLock: return .doorLock
        case .outlet: return .outlet
        case .switch: return .switch
        case .thermostat: return .thermostat
        case .sensor: return .sensor
        case .securitySystem: return .securitySystem
        case .door: return .door
        case .window: return .window
        case .windowCovering: return .windowCovering
        case .programmableSwitch: return .programmableSwitch
        case .ipCamera: return .ipCamera
        case .videoDoorbell: return .videoDoorbell
        case .airPurifier: return .airPurifier
        case .heater: return .heater
        case .airConditioner: return .airConditioner
        case .humidifier: return .humidifier
        case .dehumidifier: return .dehumidifier
        case .sprinkler: return .sprinkler
        case .faucet: return .faucet
        case .showerSystem: return .showerSystem
        case .television: return .television
        }
    }

    public static func serviceUUID(_ kind: ServiceKind) -> String {
        switch kind {
        case .switch: return HAPUUID.switch
        case .outlet: return HAPUUID.outlet
        case .lightbulb: return HAPUUID.lightbulb
        case .motionSensor: return HAPUUID.motionSensor
        case .contactSensor: return HAPUUID.contactSensor
        case .occupancySensor: return HAPUUID.occupancySensor
        case .temperatureSensor: return HAPUUID.temperatureSensor
        case .humiditySensor: return HAPUUID.humiditySensor
        case .lightSensor: return HAPUUID.lightSensor
        case .leakSensor: return HAPUUID.leakSensor
        case .smokeSensor: return HAPUUID.smokeSensor
        case .carbonMonoxideSensor: return HAPUUID.carbonMonoxideSensor
        case .lockMechanism: return HAPUUID.lockMechanism
        case .garageDoorOpener: return HAPUUID.garageDoorOpener
        case .windowCovering: return HAPUUID.windowCovering
        case .thermostat: return HAPUUID.thermostat
        case .fan: return HAPUUID.fan
        case .fanV2: return HAPUUID.fanV2
        case .airPurifier: return HAPUUID.airPurifier
        case .heaterCooler: return HAPUUID.heaterCooler
        case .airQualitySensor: return HAPUUID.airQualitySensor
        case .filterMaintenance: return HAPUUID.filterMaintenance
        case .securitySystem: return HAPUUID.securitySystem
        case .battery: return HAPUUID.battery
        case .statelessProgrammableSwitch: return HAPUUID.statelessProgrammableSwitch
        case .serviceLabel: return HAPUUID.serviceLabel
        case .doorbell: return HAPUUID.doorbell
        case .irrigationSystem: return HAPUUID.irrigationSystem
        case .valve: return HAPUUID.valve
        case .custom(let uuid): return uuid
        }
    }

    public static func characteristicUUID(_ kind: CharacteristicKind) -> String {
        switch kind {
        case .name: return HAPUUID.name
        case .on: return HAPUUID.on
        case .brightness: return HAPUUID.brightness
        case .hue: return HAPUUID.hue
        case .saturation: return HAPUUID.saturation
        case .colorTemperature: return HAPUUID.colorTemperature
        case .outletInUse: return HAPUUID.outletInUse
        case .motionDetected: return HAPUUID.motionDetected
        case .contactSensorState: return HAPUUID.contactSensorState
        case .occupancyDetected: return HAPUUID.occupancyDetected
        case .currentTemperature: return HAPUUID.currentTemperature
        case .targetTemperature: return HAPUUID.targetTemperature
        case .currentRelativeHumidity: return HAPUUID.currentRelativeHumidity
        case .currentAmbientLightLevel: return HAPUUID.currentAmbientLightLevel
        case .leakDetected: return HAPUUID.leakDetected
        case .smokeDetected: return HAPUUID.smokeDetected
        case .carbonMonoxideDetected: return HAPUUID.carbonMonoxideDetected
        case .lockCurrentState: return HAPUUID.lockCurrentState
        case .lockTargetState: return HAPUUID.lockTargetState
        case .currentDoorState: return HAPUUID.currentDoorState
        case .targetDoorState: return HAPUUID.targetDoorState
        case .obstructionDetected: return HAPUUID.obstructionDetected
        case .currentPosition: return HAPUUID.currentPosition
        case .targetPosition: return HAPUUID.targetPosition
        case .positionState: return HAPUUID.positionState
        case .currentHeatingCoolingState: return HAPUUID.currentHeatingCoolingState
        case .targetHeatingCoolingState: return HAPUUID.targetHeatingCoolingState
        case .coolingThresholdTemperature: return HAPUUID.coolingThresholdTemperature
        case .heatingThresholdTemperature: return HAPUUID.heatingThresholdTemperature
        case .temperatureDisplayUnits: return HAPUUID.temperatureDisplayUnits
        case .active: return HAPUUID.active
        case .rotationSpeed: return HAPUUID.rotationSpeed
        case .rotationDirection: return HAPUUID.rotationDirection
        case .swingMode: return HAPUUID.swingMode
        case .currentAirPurifierState: return HAPUUID.currentAirPurifierState
        case .targetAirPurifierState: return HAPUUID.targetAirPurifierState
        case .currentHeaterCoolerState: return HAPUUID.currentHeaterCoolerState
        case .targetHeaterCoolerState: return HAPUUID.targetHeaterCoolerState
        case .filterLifeLevel: return HAPUUID.filterLifeLevel
        case .filterChangeIndication: return HAPUUID.filterChangeIndication
        case .airQuality: return HAPUUID.airQuality
        case .pm25Density: return HAPUUID.pm25Density
        case .pm10Density: return HAPUUID.pm10Density
        case .nitrogenDioxideDensity: return HAPUUID.nitrogenDioxideDensity
        case .vocDensity: return HAPUUID.vocDensity
        case .batteryLevel: return HAPUUID.batteryLevel
        case .chargingState: return HAPUUID.chargingState
        case .statusLowBattery: return HAPUUID.statusLowBattery
        case .statusActive: return HAPUUID.statusActive
        case .statusFault: return HAPUUID.statusFault
        case .statusTampered: return HAPUUID.statusTampered
        case .securitySystemCurrentState: return HAPUUID.securitySystemCurrentState
        case .securitySystemTargetState: return HAPUUID.securitySystemTargetState
        case .programmableSwitchEvent: return HAPUUID.programmableSwitchEvent
        case .serviceLabelIndex: return HAPUUID.serviceLabelIndex
        case .serviceLabelNamespace: return HAPUUID.serviceLabelNamespace
        case .programMode: return HAPUUID.programMode
        case .inUse: return HAPUUID.inUse
        case .setDuration: return HAPUUID.setDuration
        case .remainingDuration: return HAPUUID.remainingDuration
        case .valveType: return HAPUUID.valveType
        case .isConfigured: return HAPUUID.isConfigured
        case .configuredName: return HAPUUID.configuredName
        case .custom(let uuid): return uuid
        }
    }

    public static func format(_ f: CharacteristicFormat) -> HAPFormat {
        switch f {
        case .bool: return .bool
        case .uint8: return .uint8
        case .uint16: return .uint16
        case .uint32: return .uint32
        case .uint64: return .uint64
        case .int: return .int
        case .float: return .float
        case .string: return .string
        case .tlv8: return .tlv8
        case .data: return .data
        }
    }

    /// Standard HAP Spec R2 unit for characteristics that define one.
    public static func unit(_ kind: CharacteristicKind) -> HAPUnit? {
        switch kind {
        case .currentTemperature, .targetTemperature, .coolingThresholdTemperature, .heatingThresholdTemperature:
            return .celsius
        case .currentRelativeHumidity, .rotationSpeed, .brightness, .saturation,
             .currentPosition, .targetPosition, .batteryLevel, .filterLifeLevel:
            return .percentage
        case .hue:
            return .arcdegrees
        case .currentAmbientLightLevel:
            return .lux
        case .setDuration, .remainingDuration:
            return .seconds
        default:
            return nil
        }
    }

    public static func permissions(_ perms: [CharacteristicPermission]) -> [HAPPermission] {
        perms.map {
            switch $0 {
            case .read: return .pairedRead
            case .write: return .pairedWrite
            case .events: return .events
            }
        }
    }

    public static func hapValue(_ v: CharacteristicValue) -> HAPValue {
        switch v {
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .double(let d): return .float(d)
        case .string(let s): return .string(s)
        case .data(let d): return .data(d)
        case .null: return .null
        }
    }

    public static func sdkValue(_ v: HAPValue) -> CharacteristicValue {
        switch v {
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .float(let d): return .double(d)
        case .string(let s): return .string(s)
        case .data(let d): return .data(d)
        case .null: return .null
        }
    }

    public static func talkbackTarget(_ endpoint: CameraTalkbackEndpoint) -> HAPTalkbackTarget {
        let codec: TalkbackAudioTranscoder.TargetCodec = endpoint.codec == .aac ? .aac : .opus
        return HAPTalkbackTarget(
            host: endpoint.host,
            port: endpoint.port,
            codec: codec,
            samplingRate: endpoint.samplingRate
        )
    }
}
