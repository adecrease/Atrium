import AtriumSDK
import CommonCrypto
import CryptoKit
import Foundation

// MARK: - Dyson Device Models & Product Family Classification

public enum DysonDeviceFamily: String, Sendable, Codable, Equatable {
    /// Modern Pure Cool / Purifier Cool (TP04, TP07, TP09, TP11, DP04 — 438, 438E, 438K, 438M)
    case pureCool
    /// Modern Pure Hot+Cool / Purifier Hot+Cool (HP04, HP07, HP7C, HP09 — 527, 527E, 527K, 527M)
    case pureHotCool
    /// Legacy Pure Cool Link (TP01, TP02, DP01, DP02 — 475, 469, 520)
    case pureCoolLink
    /// Legacy Pure Hot+Cool Link (HP02 — 455)
    case pureHotCoolLink
    /// Pure Humidify+Cool (PH01–PH04 — 358, 358E, 358K, 358M)
    case pureHumidifyCool
    /// Purifier Big+Quiet (BP02–BP04 — 664)
    case bigQuiet

    public init(productType: String) {
        let upper = productType.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper.hasPrefix("527") || upper.hasPrefix("HP04") || upper.hasPrefix("HP07") || upper.hasPrefix("HP7") || upper.hasPrefix("HP09") {
            self = .pureHotCool
        } else if upper == "455" || upper == "HP02" {
            self = .pureHotCoolLink
        } else if upper == "475" || upper == "469" || upper == "520" || upper.hasPrefix("TP01") || upper.hasPrefix("TP02") || upper.hasPrefix("DP01") || upper.hasPrefix("DP02") {
            self = .pureCoolLink
        } else if upper.hasPrefix("358") || upper.hasPrefix("PH0") {
            self = .pureHumidifyCool
        } else if upper.hasPrefix("664") || upper.hasPrefix("BP0") {
            self = .bigQuiet
        } else {
            self = .pureCool
        }
    }

    public var supportsHeating: Bool {
        self == .pureHotCool || self == .pureHotCoolLink
    }

    public var isLinkProtocol: Bool {
        self == .pureCoolLink || self == .pureHotCoolLink
    }

    public var supportsFrontAirflow: Bool {
        self == .pureCool || self == .pureHotCool || self == .pureHumidifyCool
    }

    public var supportsJetFocus: Bool {
        self == .pureHotCoolLink
    }

    public var friendlyName: String {
        switch self {
        case .pureCool: return "Dyson Purifier Cool"
        case .pureHotCool: return "Dyson Purifier Hot+Cool"
        case .pureCoolLink: return "Dyson Pure Cool Link"
        case .pureHotCoolLink: return "Dyson Pure Hot+Cool Link"
        case .pureHumidifyCool: return "Dyson Purifier Humidify+Cool"
        case .bigQuiet: return "Dyson Purifier Big+Quiet"
        }
    }
}

/// Persisted configuration for a single Dyson fan (local MQTT password is stored in SecretStore).
public struct DysonStoredDevice: Sendable, Codable, Equatable, Identifiable {
    public var id: String { serial }

    public var serial: String
    public var name: String
    /// Exact MQTT root topic prefix (e.g. "438", "438E", "527", "527E", "527K", "475").
    public var productType: String
    /// Optional static LAN IP; if nil/empty, Atrium resolves via Bonjour `_dyson_mqtt._tcp`.
    public var host: String?
    public var firmwareVersion: String?
    public var isEnabled: Bool

    public init(
        serial: String,
        name: String,
        productType: String,
        host: String? = nil,
        firmwareVersion: String? = nil,
        isEnabled: Bool = true
    ) {
        self.serial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.productType = productType.trimmingCharacters(in: .whitespacesAndNewlines)
        let h = host?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.host = (h?.isEmpty == false) ? h : nil
        self.firmwareVersion = firmwareVersion
        self.isEnabled = isEnabled
    }

    public var family: DysonDeviceFamily {
        DysonDeviceFamily(productType: productType)
    }

    public func toJSONValue() -> JSONValue {
        var obj: [String: JSONValue] = [
            "serial": .string(serial),
            "name": .string(name),
            "productType": .string(productType),
            "isEnabled": .bool(isEnabled),
        ]
        if let host { obj["host"] = .string(host) }
        if let firmwareVersion { obj["firmwareVersion"] = .string(firmwareVersion) }
        return .object(obj)
    }

    public static func fromJSONValue(_ value: JSONValue) -> DysonStoredDevice? {
        guard let obj = value.objectValue,
              let serial = obj["serial"]?.stringValue, !serial.isEmpty,
              let productType = obj["productType"]?.stringValue, !productType.isEmpty
        else { return nil }
        return DysonStoredDevice(
            serial: serial,
            name: obj["name"]?.stringValue ?? "Dyson \(serial)",
            productType: productType,
            host: obj["host"]?.stringValue,
            firmwareVersion: obj["firmwareVersion"]?.stringValue,
            isEnabled: obj["isEnabled"]?.boolValue ?? true
        )
    }
}

// MARK: - Live Dyson Device State & Sensor Projections

public struct DysonDeviceState: Sendable, Equatable {
    public var isConnected: Bool = false
    public var isOn: Bool = false
    public var isFanSpinning: Bool = false
    public var isAutoMode: Bool = false
    /// Manual fan speed `1...10` (nil when in Auto mode; last manual speed remembered for display).
    public var fanSpeed: Int = 5
    public var isOscillating: Bool = false
    public var oscillationUsesOION: Bool = false
    public var oscillationAngleLow: Int = 45
    public var oscillationAngleHigh: Int = 315
    public var isNightMode: Bool = false
    public var isFrontAirflow: Bool = true
    public var isContinuousMonitoring: Bool = true

    // Heating (Hot+Cool models like HP7C / 527* / 455)
    public var isHeatModeEnabled: Bool = false
    public var isActivelyHeating: Bool = false
    /// Target heating temperature in Celsius (`1.0...37.0` °C; Dyson wire unit is tenths of Kelvin).
    public var heatTargetCelsius: Double = 22.0

    // Filter life (`0...100` %)
    public var hepaFilterLifePercent: Int? = nil
    public var carbonFilterLifePercent: Int? = nil
    public var linkFilterLifeHours: Int? = nil

    // Environmental sensors
    public var temperatureCelsius: Double? = nil
    public var humidityPercent: Double? = nil
    public var pm25: Double? = nil
    public var pm10: Double? = nil
    public var vocIndex: Double? = nil
    public var no2Index: Double? = nil
    public var formaldehydeMgM3: Double? = nil

    public init() {}

    /// Effective filter life percentage (`0...100`).
    public var effectiveFilterLifePercent: Double {
        if let hepa = hepaFilterLifePercent {
            if let carbon = carbonFilterLifePercent {
                return Double(min(hepa, carbon))
            }
            return Double(hepa)
        }
        if let hours = linkFilterLifeHours {
            return min(max((Double(hours) / 4300.0) * 100.0, 0), 100)
        }
        return 100.0
    }

    /// HAP `AirQuality` enum: `0`=Unknown, `1`=Excellent, `2`=Good, `3`=Fair, `4`=Inferior, `5`=Poor.
    public var homeKitAirQualityRating: Int {
        var worst = 0
        if let pm25 {
            let r: Int
            if pm25 <= 12 { r = 1 }
            else if pm25 <= 35 { r = 2 }
            else if pm25 <= 55 { r = 3 }
            else if pm25 <= 150 { r = 4 }
            else { r = 5 }
            worst = max(worst, r)
        }
        if let pm10 {
            let r: Int
            if pm10 <= 25 { r = 1 }
            else if pm10 <= 50 { r = 2 }
            else if pm10 <= 90 { r = 3 }
            else if pm10 <= 180 { r = 4 }
            else { r = 5 }
            worst = max(worst, r)
        }
        if let voc = vocIndex {
            let r: Int
            if voc <= 3 { r = 1 }
            else if voc <= 6 { r = 2 }
            else if voc <= 8 { r = 3 }
            else if voc <= 9 { r = 4 }
            else { r = 5 }
            worst = max(worst, r)
        }
        if let no2 = no2Index {
            let r: Int
            if no2 <= 3 { r = 1 }
            else if no2 <= 6 { r = 2 }
            else if no2 <= 8 { r = 3 }
            else if no2 <= 9 { r = 4 }
            else { r = 5 }
            worst = max(worst, r)
        }
        return worst
    }

    public var airQualityLabel: String {
        switch homeKitAirQualityRating {
        case 1: return "Excellent"
        case 2: return "Good"
        case 3: return "Fair"
        case 4: return "Inferior"
        case 5: return "Poor"
        default: return "Unknown"
        }
    }

    /// HAP `CurrentAirPurifierState`: `0`=Inactive, `1`=Idle, `2`=PurifyingAir.
    public var hapCurrentAirPurifierState: Int {
        if !isOn { return 0 }
        return isFanSpinning ? 2 : 1
    }

    /// HAP `TargetAirPurifierState`: `0`=Manual, `1`=Auto.
    public var hapTargetAirPurifierState: Int {
        isAutoMode ? 1 : 0
    }

    /// HAP `CurrentHeaterCoolerState`: `0`=Inactive, `1`=Idle, `2`=Heating, `3`=Cooling.
    public var hapCurrentHeaterCoolerState: Int {
        if !isOn { return 0 }
        if isHeatModeEnabled {
            return isActivelyHeating ? 2 : 1
        }
        return isFanSpinning ? 3 : 1
    }

    /// HAP `TargetHeaterCoolerState`: `1`=Heat, `2`=Cool (Fan).
    public var hapTargetHeaterCoolerState: Int {
        isHeatModeEnabled ? 1 : 2
    }

    /// HAP `CurrentHeatingCoolingState` for heater-only `Thermostat` UI: `0`=Off/Idle, `1`=Heating.
    public var hapCurrentHeatingCoolingState: Int {
        (isOn && isHeatModeEnabled && isActivelyHeating) ? 1 : 0
    }

    /// HAP `TargetHeatingCoolingState` for heater-only `Thermostat` UI: `0`=Off (or Cool fan), `1`=Heat.
    public var hapTargetHeatingCoolingState: Int {
        (isOn && isHeatModeEnabled) ? 1 : 0
    }

    /// Heat target clamped to HAP `Thermostat` range (`10.0...37.0°C`).
    public var hapThermostatTargetCelsius: Double {
        let clamped = min(max(heatTargetCelsius, 10.0), 37.0)
        return (clamped * 10.0).rounded() / 10.0
    }

    /// Rotation speed percentage (`0...100`) for Apple Home slider.
    public var hapRotationSpeedPercent: Double {
        if !isOn { return 0 }
        return Double(min(max(fanSpeed, 1), 10) * 10)
    }

    /// Applies an inbound Dyson MQTT JSON message (`CURRENT-STATE`, `STATE-CHANGE`, or `ENVIRONMENTAL-CURRENT-SENSOR-DATA`).
    public mutating func applyMQTTMessage(_ message: [String: JSONValue], family: DysonDeviceFamily) {
        guard let msgType = message["msg"]?.stringValue else { return }

        if msgType == "CURRENT-STATE" || msgType == "STATE-CHANGE" {
            guard let ps = message["product-state"]?.objectValue else { return }

            if family.isLinkProtocol {
                if let fmod = extractStateString(ps["fmod"]) {
                    isOn = (fmod == "FAN" || fmod == "AUTO")
                    isAutoMode = (fmod == "AUTO")
                }
                if let filf = extractStateInt(ps["filf"]) {
                    linkFilterLifeHours = filf
                }
                if let ffoc = extractStateString(ps["ffoc"]) {
                    isFrontAirflow = (ffoc == "ON")
                }
            } else {
                if let fpwr = extractStateString(ps["fpwr"]) {
                    isOn = (fpwr == "ON")
                }
                if let auto = extractStateString(ps["auto"]) {
                    isAutoMode = (auto == "ON")
                }
                if let fdir = extractStateString(ps["fdir"]) {
                    isFrontAirflow = (fdir == "ON")
                }
                if let hflr = extractStateInt(ps["hflr"]) {
                    hepaFilterLifePercent = min(max(hflr, 0), 100)
                }
                if let cflr = extractStateInt(ps["cflr"]) {
                    carbonFilterLifePercent = min(max(cflr, 0), 100)
                }
            }

            if let fnst = extractStateString(ps["fnst"]) {
                isFanSpinning = (fnst == "FAN")
            }
            if let fnsp = extractStateString(ps["fnsp"]) {
                if fnsp != "AUTO", let parsed = Int(fnsp), (1...10).contains(parsed) {
                    fanSpeed = parsed
                }
            }
            if let oson = extractStateString(ps["oson"]) {
                if oson == "OION" || oson == "OIOF" {
                    oscillationUsesOION = true
                }
                isOscillating = (oson == "ON" || oson == "OION")
            }
            if let osal = extractStateInt(ps["osal"]), (5...355).contains(osal) {
                oscillationAngleLow = osal
            }
            if let osau = extractStateInt(ps["osau"]), (5...355).contains(osau) {
                oscillationAngleHigh = osau
            }
            if let nmod = extractStateString(ps["nmod"]) {
                isNightMode = (nmod == "ON")
            }
            if let rhtm = extractStateString(ps["rhtm"]) {
                isContinuousMonitoring = (rhtm == "ON")
            }
            if let hmod = extractStateString(ps["hmod"]) {
                isHeatModeEnabled = (hmod == "HEAT")
            }
            if let hsta = extractStateString(ps["hsta"]) {
                isActivelyHeating = (hsta == "HEAT")
            }
            if let hmax = extractStateInt(ps["hmax"]), hmax >= 2740, hmax <= 3110 {
                let kelvin = Double(hmax) / 10.0
                heatTargetCelsius = ((kelvin - 273.15) * 10.0).rounded() / 10.0
            }
        } else if msgType == "ENVIRONMENTAL-CURRENT-SENSOR-DATA" {
            guard let data = message["data"]?.objectValue else { return }

            if let tact = extractSensorNumber(data["tact"]), tact > 2000 {
                let celsius = (tact / 10.0) - 273.15
                temperatureCelsius = (celsius * 10.0).rounded() / 10.0
            }
            if let hact = extractSensorNumber(data["hact"]), hact >= 0, hact <= 100 {
                humidityPercent = hact
            }
            if let p25 = extractSensorNumber(data["p25r"]) ?? extractSensorNumber(data["pm25"]) {
                pm25 = max(0, p25)
            } else if let pact = extractSensorNumber(data["pact"]) {
                // Pure Cool Link generic particulate index -> approximate PM2.5 scale
                pm25 = max(0, pact * 10.0)
            }
            if let p10 = extractSensorNumber(data["p10r"]) ?? extractSensorNumber(data["pm10"]) {
                pm10 = max(0, p10)
            }
            if let va10 = extractSensorNumber(data["va10"]) {
                vocIndex = max(0, va10 / 10.0)
            } else if let vact = extractSensorNumber(data["vact"]) {
                vocIndex = max(0, vact)
            }
            if let noxl = extractSensorNumber(data["noxl"]) {
                no2Index = max(0, noxl / 10.0)
            }
            if let hchr = extractSensorNumber(data["hchr"]) {
                formaldehydeMgM3 = max(0, hchr / 1000.0)
            }
        }
    }

    private func extractStateString(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let arr = value.arrayValue, arr.count >= 2 {
            return arr[1].stringValue
        }
        return value.stringValue
    }

    private func extractStateInt(_ value: JSONValue?) -> Int? {
        guard let str = extractStateString(value), str != "INV", str != "OFF", str != "NONE" else {
            return nil
        }
        return Int(str)
    }

    private func extractSensorNumber(_ value: JSONValue?) -> Double? {
        guard let str = extractStateString(value) else { return nil }
        let upper = str.uppercased()
        if upper == "OFF" || upper == "INIT" || upper == "FAIL" || upper == "NONE" || upper == "INV" {
            return nil
        }
        return Double(str)
    }
}

// MARK: - Dyson LocalCredentials AES-256-CBC Decryption & Link Password Hashing

public enum DysonCryptoError: Error, LocalizedError, Sendable {
    case invalidBase64
    case decryptionFailed(Int32)
    case invalidDecryptedPayload

    public var errorDescription: String? {
        switch self {
        case .invalidBase64: return "Invalid base64 in Dyson LocalCredentials."
        case .decryptionFailed(let code): return "AES-256-CBC decryption failed (CCCryptorStatus \(code))."
        case .invalidDecryptedPayload: return "Decrypted Dyson LocalCredentials missing apPasswordHash."
        }
    }
}

public enum DysonCredentialCrypto {
    /// Standard 32-byte Dyson AES-256-CBC key (`0x01...0x20`) used by `appapi.cp.dyson.com` manifest payloads.
    public static let aesKey = Data((UInt8(1)...UInt8(32)))
    public static let aesIV = Data(repeating: 0, count: 16)

    /// Decrypts Dyson Cloud `LocalCredentials` (base64 AES-256-CBC PKCS#7) into the local MQTT password (`apPasswordHash`).
    public static func decryptLocalCredentials(_ base64Ciphertext: String) throws -> String {
        guard let ciphertext = Data(base64Encoded: base64Ciphertext) else {
            throw DysonCryptoError.invalidBase64
        }

        let bufferSize = ciphertext.count + kCCBlockSizeAES128
        var outBytes = Data(count: bufferSize)
        var outLength: size_t = 0

        let status: CCCryptorStatus = outBytes.withUnsafeMutableBytes { outBuf in
            ciphertext.withUnsafeBytes { inBuf in
                aesKey.withUnsafeBytes { keyBuf in
                    aesIV.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            aesKey.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            ciphertext.count,
                            outBuf.baseAddress,
                            bufferSize,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw DysonCryptoError.decryptionFailed(status)
        }

        let plaintext = outBytes.prefix(outLength)
        guard let json = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let passwordHash = json["apPasswordHash"] as? String,
              !passwordHash.isEmpty
        else {
            throw DysonCryptoError.invalidDecryptedPayload
        }
        return passwordHash
    }

    /// Computes the local MQTT password hash from an 8-character Wi-Fi sticker password on older Pure Cool Link models.
    /// If the input is already a base64 SHA-512 hash (length >= 44), returns it unchanged.
    public static func normalizeLocalPassword(_ rawInput: String) -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 8 {
            let digest = SHA512.hash(data: Data(trimmed.utf8))
            return Data(digest).base64EncodedString()
        }
        return trimmed
    }
}
