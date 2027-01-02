import Foundation

/// Rain Bird SIP (Sprinkler Interface Protocol) command encoders and response decoders
/// tunneled over LNK / LNK2 `tunnelSip` JSON-RPC calls.
public enum RainBirdSIP {
    public struct ModelAndVersion: Sendable, Equatable {
        public let modelID: UInt16
        public let modelName: String
        public let protocolMajor: Int
        public let protocolMinor: Int

        public var protocolVersionString: String {
            "\(protocolMajor).\(protocolMinor)"
        }
    }

    public struct Command: Sendable, Equatable {
        public let hexData: String
        public let byteLength: Int

        public init(hexData: String) {
            let clean = hexData.uppercased()
            self.hexData = clean
            self.byteLength = clean.count / 2
        }
    }

    public enum DecodeError: Error, Sendable, LocalizedError, Equatable {
        case unexpectedResponse(expected: String, actual: String)
        case nak(commandEcho: UInt8, nakCode: UInt8)
        case malformedHex(String)

        public var errorDescription: String? {
            switch self {
            case .unexpectedResponse(let expected, let actual):
                return "Unexpected Rain Bird SIP response (expected 0x\(expected), got '\(actual)')"
            case .nak(let echo, let code):
                return String(format: "Rain Bird controller NAK for command 0x%02X (code=0x%02X)", echo, code)
            case .malformedHex(let raw):
                return "Malformed Rain Bird SIP hex payload: '\(raw)'"
            }
        }
    }

    // MARK: - Request Encoders

    /// `0x02` — Model & SIP protocol version (`response: 0x82`)
    public static func modelAndVersionRequest() -> Command {
        Command(hexData: "02")
    }

    /// `0x03` — Available stations bitmask for page (0 = zones 1..32, `response: 0x83`)
    public static func availableStationsRequest(page: UInt8 = 0) -> Command {
        Command(hexData: String(format: "03%02X", page))
    }

    /// `0x05` — Controller serial number (`response: 0x85`)
    public static func serialNumberRequest() -> Command {
        Command(hexData: "05")
    }

    /// `0x36` — Get current rain delay in days (`response: 0xB6`)
    public static func rainDelayGetRequest() -> Command {
        Command(hexData: "36")
    }

    /// `0x37` — Set rain delay in days (`0...14`, `response: 0x01`)
    public static func rainDelaySetRequest(days: Int) -> Command {
        let clamped = max(0, min(14, days))
        return Command(hexData: String(format: "37%04X", clamped))
    }

    /// `0x39` — Manually run a single station/zone (`1...255`) for `minutes` (`1...255`, `response: 0x01`)
    public static func manuallyRunStationRequest(zone: Int, minutes: Int) -> Command {
        let clampedZone = max(1, min(255, zone))
        let clampedMinutes = max(1, min(255, minutes))
        return Command(hexData: String(format: "39%04X%02X", clampedZone, clampedMinutes))
    }

    /// `0x3E` — Query wired rain sensor state (`response: 0xBE`)
    public static func rainSensorStateRequest() -> Command {
        Command(hexData: "3E")
    }

    /// `0x3F` — Query currently active/watering stations bitmask for page (`response: 0xBF`)
    public static func currentStationsActiveRequest(page: UInt8 = 0) -> Command {
        Command(hexData: String(format: "3F%02X", page))
    }

    /// `0x40` — Immediately stop all active irrigation (`response: 0x01`)
    public static func stopIrrigationRequest() -> Command {
        Command(hexData: "40")
    }

    /// `0x48` — Query controller auto/off state (`response: 0xC8`, `0=off`, `1=auto`)
    public static func currentIrrigationStateRequest() -> Command {
        Command(hexData: "48")
    }

    // MARK: - Response Decoders

    public static func checkNotNAK(_ hex: String) throws {
        let clean = hex.uppercased()
        if clean.hasPrefix("00"), clean.count >= 6,
           let echo = UInt8(clean.dropFirst(2).prefix(2), radix: 16),
           let code = UInt8(clean.dropFirst(4).prefix(2), radix: 16)
        {
            throw DecodeError.nak(commandEcho: echo, nakCode: code)
        }
    }

    public static func decodeAck(_ hex: String, expectedCommandEcho: UInt8? = nil) throws {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("01"), clean.count >= 4 else {
            throw DecodeError.unexpectedResponse(expected: "01", actual: clean)
        }
        if let expected = expectedCommandEcho {
            let echoHex = String(clean.dropFirst(2).prefix(2))
            guard let actual = UInt8(echoHex, radix: 16), actual == expected else {
                throw DecodeError.unexpectedResponse(expected: String(format: "01%02X", expected), actual: clean)
            }
        }
    }

    public static func decodeModelAndVersion(_ hex: String) throws -> ModelAndVersion {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("82"), clean.count >= 10,
              let modelID = UInt16(slice(clean, 2, 4), radix: 16),
              let major = Int(slice(clean, 6, 2), radix: 16),
              let minor = Int(slice(clean, 8, 2), radix: 16)
        else {
            throw DecodeError.unexpectedResponse(expected: "82", actual: clean)
        }
        return ModelAndVersion(
            modelID: modelID,
            modelName: modelName(for: modelID),
            protocolMajor: major,
            protocolMinor: minor
        )
    }

    public static func decodeSerialNumber(_ hex: String) throws -> String {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("85"), clean.count >= 18 else {
            throw DecodeError.unexpectedResponse(expected: "85", actual: clean)
        }
        return slice(clean, 2, 16)
    }

    /// Decodes `0x83` (`AvailableStationsResponse`) -> sorted 1-based zone numbers.
    public static func decodeAvailableStations(_ hex: String) throws -> [Int] {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("83"), clean.count >= 12,
              let page = Int(slice(clean, 2, 2), radix: 16)
        else {
            throw DecodeError.unexpectedResponse(expected: "83", actual: clean)
        }
        let maskHex = slice(clean, 4, 8)
        return decodeStationBitmask(maskHex, page: page)
    }

    /// Decodes `0xBF` (`CurrentStationsActiveResponse`) -> sorted 1-based active zone numbers.
    public static func decodeActiveStations(_ hex: String) throws -> [Int] {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("BF"), clean.count >= 12,
              let page = Int(slice(clean, 2, 2), radix: 16)
        else {
            throw DecodeError.unexpectedResponse(expected: "BF", actual: clean)
        }
        let maskHex = slice(clean, 4, 8)
        return decodeStationBitmask(maskHex, page: page)
    }

    /// Decodes `0xB6` (`RainDelaySettingResponse`) -> rain delay days.
    public static func decodeRainDelay(_ hex: String) throws -> Int {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("B6"), clean.count >= 6,
              let days = Int(slice(clean, 2, 4), radix: 16)
        else {
            throw DecodeError.unexpectedResponse(expected: "B6", actual: clean)
        }
        return days
    }

    /// Decodes `0xBE` (`CurrentRainSensorStateResponse`) -> `true` if rain detected.
    public static func decodeRainSensor(_ hex: String) throws -> Bool {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("BE"), clean.count >= 4,
              let state = Int(slice(clean, 2, 2), radix: 16)
        else {
            throw DecodeError.unexpectedResponse(expected: "BE", actual: clean)
        }
        return state != 0
    }

    /// Decodes `0xC8` (`CurrentIrrigationStateResponse`) -> `true` if controller is in Auto/Active mode.
    public static func decodeIrrigationState(_ hex: String) throws -> Bool {
        let clean = hex.uppercased()
        try checkNotNAK(clean)
        guard clean.hasPrefix("C8"), clean.count >= 4,
              let state = Int(slice(clean, 2, 2), radix: 16)
        else {
            throw DecodeError.unexpectedResponse(expected: "C8", actual: clean)
        }
        return state != 0
    }

    /// Parses Rain Bird's LSB-first-per-byte station bitmask (`0F000000` -> `[1, 2, 3, 4]`).
    public static func decodeStationBitmask(_ maskHex: String, page: Int = 0) -> [Int] {
        var zones: [Int] = []
        let chars = Array(maskHex)
        let byteCount = chars.count / 2
        let baseZone = page * 32

        for byteIndex in 0..<byteCount {
            let pair = String(chars[(byteIndex * 2)..<(byteIndex * 2 + 2)])
            guard let byteVal = UInt8(pair, radix: 16) else { continue }
            for bit in 0..<8 {
                if (byteVal & (1 << bit)) != 0 {
                    zones.append(baseZone + byteIndex * 8 + bit + 1)
                }
            }
        }
        return zones
    }

    /// Human-readable controller model names from Rain Bird SIP model IDs.
    public static func modelName(for modelID: UInt16) -> String {
        switch modelID {
        case 0x0003: return "ESP-RZXe"
        case 0x0005: return "ESP-TM2"
        case 0x0006: return "ST8X-WiFi"
        case 0x0007: return "ESP-Me"
        case 0x0008: return "ESP-Me3"
        case 0x0009: return "ESP-TM2v2"
        case 0x000A: return "ST8X-WiFi2"
        case 0x000B: return "RC2"
        case 0x000C: return "LXME2"
        case 0x0010: return "ARC8"
        case 0x0107: return "ESP-Me WiFi"
        default: return String(format: "Rain Bird (0x%04X)", modelID)
        }
    }

    private static func slice(_ str: String, _ offset: Int, _ length: Int) -> String {
        let start = str.index(str.startIndex, offsetBy: offset)
        let end = str.index(start, offsetBy: length)
        return String(str[start..<end])
    }
}
