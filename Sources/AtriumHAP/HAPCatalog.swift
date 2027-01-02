import Foundation

/// Extended standard Apple HomeKit short Service & Characteristic UUIDs (HAP Specification R2).
public extension HAPUUID {
    // MARK: - General Services
    static let fan = "40"
    static let garageDoorOpener = "41"
    static let lightbulb = "43"
    static let lockMechanism = "45"
    static let outlet = "47"
    static let `switch` = "49"
    static let thermostat = "4A"
    static let securitySystem = "7E"
    static let carbonMonoxideSensor = "7F"
    static let contactSensor = "80"
    static let humiditySensor = "82"
    static let leakSensor = "83"
    static let lightSensor = "84"
    static let occupancySensor = "86"
    static let smokeSensor = "87"
    static let temperatureSensor = "8A"
    static let windowCovering = "8C"
    static let airQualitySensor = "8D"
    static let battery = "96"
    static let fanV2 = "B7"
    static let filterMaintenance = "BA"
    static let airPurifier = "BB"
    static let heaterCooler = "BC"
    static let serviceLabel = "CC"
    static let irrigationSystem = "CF"
    static let valve = "D0"

    // MARK: - General Characteristics
    static let brightness = "8"
    static let coolingThresholdTemperature = "D"
    static let currentDoorState = "E"
    static let currentHeatingCoolingState = "F"
    static let currentRelativeHumidity = "10"
    static let currentTemperature = "11"
    static let heatingThresholdTemperature = "12"
    static let hue = "13"
    static let lockCurrentState = "1D"
    static let lockTargetState = "1E"
    static let obstructionDetected = "24"
    static let on = "25"
    static let outletInUse = "26"
    static let rotationDirection = "28"
    static let rotationSpeed = "29"
    static let saturation = "2F"
    static let targetDoorState = "32"
    static let targetHeatingCoolingState = "33"
    static let targetTemperature = "35"
    static let temperatureDisplayUnits = "36"
    static let batteryLevel = "68"
    static let carbonMonoxideDetected = "69"
    static let contactSensorState = "6A"
    static let currentAmbientLightLevel = "6B"
    static let currentPosition = "6D"
    static let securitySystemCurrentState = "66"
    static let securitySystemTargetState = "67"
    static let leakDetected = "70"
    static let occupancyDetected = "71"
    static let positionState = "72"
    static let smokeDetected = "76"
    static let statusActive = "75"
    static let statusFault = "77"
    static let statusLowBattery = "79"
    static let statusTampered = "7A"
    static let targetPosition = "7C"
    static let chargingState = "8F"
    static let airQuality = "95"
    static let targetAirPurifierState = "A8"
    static let currentAirPurifierState = "A9"
    static let filterLifeLevel = "AB"
    static let filterChangeIndication = "AC"
    static let currentHeaterCoolerState = "B1"
    static let targetHeaterCoolerState = "B2"
    static let swingMode = "B6"
    static let nitrogenDioxideDensity = "C4"
    static let pm25Density = "C6"
    static let pm10Density = "C7"
    static let vocDensity = "C8"
    static let serviceLabelIndex = "CB"
    static let serviceLabelNamespace = "CD"
    static let colorTemperature = "CE"
    static let programMode = "D1"
    static let inUse = "D2"
    static let setDuration = "D3"
    static let remainingDuration = "D4"
    static let valveType = "D5"
    static let isConfigured = "D6"
    static let configuredName = "E3"
}

/// High-level catalog helpers for constructing valid standard HomeKit accessories and services
/// (both bridged `aid >= 2` and standalone `aid = 1`).
public enum HAPCatalog {
    /// Builds the mandatory `AccessoryInformation` service (`3E`) for any accessory.
    public static func makeAccessoryInformationService(
        startIID: inout Int,
        name: String,
        manufacturer: String,
        model: String,
        serialNumber: String,
        firmwareRevision: String = "1.0.0"
    ) -> HAPService {
        func alloc() -> Int { defer { startIID += 1 }; return startIID }
        return HAPService(
            iid: alloc(),
            type: HAPUUID.accessoryInformation,
            characteristics: [
                HAPCharacteristic(iid: alloc(), type: HAPUUID.identify, perms: [.pairedWrite], format: .bool),
                HAPCharacteristic(iid: alloc(), type: HAPUUID.manufacturer, perms: [.pairedRead], format: .string, value: .string(manufacturer), maxLen: 64),
                HAPCharacteristic(iid: alloc(), type: HAPUUID.model, perms: [.pairedRead], format: .string, value: .string(model), maxLen: 64),
                HAPCharacteristic(iid: alloc(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string(name), maxLen: 64),
                HAPCharacteristic(iid: alloc(), type: HAPUUID.serialNumber, perms: [.pairedRead], format: .string, value: .string(serialNumber), maxLen: 64),
                HAPCharacteristic(iid: alloc(), type: HAPUUID.firmwareRevision, perms: [.pairedRead], format: .string, value: .string(firmwareRevision), maxLen: 64),
            ]
        )
    }

    /// Builds the `HAPProtocolInformation` service (`A2`), required on the primary accessory (`aid = 1`).
    public static func makeProtocolInformationService(startIID: inout Int) -> HAPService {
        func alloc() -> Int { defer { startIID += 1 }; return startIID }
        return HAPService(
            iid: alloc(),
            type: HAPUUID.hapProtocolInformation,
            characteristics: [
                HAPCharacteristic(iid: alloc(), type: HAPUUID.version, perms: [.pairedRead], format: .string, value: .string("1.1.0"), maxLen: 64),
            ]
        )
    }

    /// Builds the root Bridge accessory (`aid = 1`) for a multi-accessory HAP Bridge.
    public static func makeBridgeAccessory(
        name: String,
        manufacturer: String = "Atrium",
        model: String = "Atrium Bridge",
        serialNumber: String,
        firmwareRevision: String = "1.0.0"
    ) -> HAPAccessory {
        var iid = 1
        let info = makeAccessoryInformationService(
            startIID: &iid,
            name: name,
            manufacturer: manufacturer,
            model: model,
            serialNumber: serialNumber,
            firmwareRevision: firmwareRevision
        )
        let proto = makeProtocolInformationService(startIID: &iid)
        return HAPAccessory(aid: 1, services: [info, proto])
    }
}
