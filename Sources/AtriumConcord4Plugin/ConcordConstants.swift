import Foundation

/// Control bytes on the GE / Interlogix SuperBus 2000 RS-232 Automation Module.
public enum ConcordControlByte {
    public static let ack: UInt8 = 0x06
    public static let lf: UInt8 = 0x0A
    public static let nak: UInt8 = 0x15
}

/// Default serial parameters for SuperBus 2000 RS-232 (9600 baud, 8O1).
public enum ConcordSerialDefaults {
    public static let baudRate: Int = 9600
}

/// HomeKit sensor type configuration for a Concord 4 zone.
public enum ConcordSensorTypeConfig: String, Sendable, Codable, Equatable, CaseIterable {
    case auto
    case contact
    case motion
    case smoke
    case co
    case leak

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .contact: return "Contact"
        case .motion: return "Motion"
        case .smoke: return "Smoke"
        case .co: return "CO"
        case .leak: return "Leak"
        }
    }
}

/// Concrete HomeKit sensor type resolved for a Concord 4 zone.
public enum ConcordResolvedSensorType: String, Sendable, Codable, Equatable, CaseIterable {
    case contact
    case motion
    case smoke
    case co
    case leak

    public var label: String {
        switch self {
        case .contact: return "Contact"
        case .motion: return "Motion"
        case .smoke: return "Smoke"
        case .co: return "CO"
        case .leak: return "Leak"
        }
    }
}

/// Primary Command IDs (Byte 1 of decoded binary frame).
public enum ConcordCommand: UInt8, Sendable, Equatable {
    case panelType = 0x01
    case equipmentListRequest = 0x02 // Also Automation Event Lost when sent by panel
    case zoneData = 0x03
    case partitionData = 0x04
    case superbusDevData = 0x05
    case superbusCapData = 0x06
    case outputData = 0x07
    case equipmentListComplete = 0x08
    case userData = 0x09
    case scheduleData = 0x0A
    case eventData = 0x0B
    case lightAttach = 0x0C
    case clearAutomationImage = 0x20 // Also Dynamic Data Refresh Request when sent to panel
    case zoneStatus = 0x21
    case panelEvent = 0x22
    case keypress = 0x40
}

/// Subcommand IDs when Byte 1 == `ConcordCommand.panelEvent` (`0x22`).
public enum PanelEventSubcommand: UInt8, Sendable, Equatable {
    case armingLevel = 0x01
    case alarmTrouble = 0x02
    case entryExitDelay = 0x03
    case sirenSetup = 0x04
    case sirenSync = 0x05
    case sirenGo = 0x06
    case touchpadDisplay = 0x09
    case sirenStop = 0x0B
    case featureState = 0x0C
    case temperature = 0x0D
    case timeAndDate = 0x0E
    case lightsState = 0x0F
    case userLights = 0x10
    case keyfobCommand = 0x11
}

/// Concord 4 Arming Levels (0x04 Byte 4 and 0x22 0x01 Byte 7).
public enum ConcordArmingLevel: UInt8, Sendable, Codable, Equatable {
    case zoneTest = 0x00
    case off = 0x01
    case stay = 0x02
    case away = 0x03
    case night = 0x04
    case silent = 0x05
    case phoneTest = 0x08
    case sensorTest = 0x09

    public var label: String {
        switch self {
        case .zoneTest: return "Zone Test"
        case .off: return "Disarmed"
        case .stay: return "Armed Stay"
        case .away: return "Armed Away"
        case .night: return "Armed Night"
        case .silent: return "Armed Silent"
        case .phoneTest: return "Phone Test"
        case .sensorTest: return "Sensor Test"
        }
    }
}

/// Zone State Bitmask (0x03 Byte 8 and 0x21 Byte 6).
public struct ConcordZoneStateFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let tripped  = ConcordZoneStateFlags(rawValue: 0x01)
    public static let faulted  = ConcordZoneStateFlags(rawValue: 0x02)
    public static let alarm    = ConcordZoneStateFlags(rawValue: 0x04)
    public static let trouble  = ConcordZoneStateFlags(rawValue: 0x08)
    public static let bypassed = ConcordZoneStateFlags(rawValue: 0x10)
}

/// Zone Type Codes (0x03 Byte 7).
public enum ConcordZoneType: UInt8, Sendable, Codable, Equatable {
    case hardwired = 0x00
    case rf = 0x01
    case rfTouchpad = 0x02

    public var label: String {
        switch self {
        case .hardwired: return "Hardwired"
        case .rf: return "Wireless RF"
        case .rfTouchpad: return "RF Touchpad"
        }
    }
}

/// Feature State Bitmask (0x22 0x0C Byte 5).
public struct ConcordFeatureStateFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let chime        = ConcordFeatureStateFlags(rawValue: 0x01)
    public static let energySaver  = ConcordFeatureStateFlags(rawValue: 0x02)
    public static let noDelay      = ConcordFeatureStateFlags(rawValue: 0x04)
    public static let latchkey     = ConcordFeatureStateFlags(rawValue: 0x08)
    public static let silentArming = ConcordFeatureStateFlags(rawValue: 0x10)
    public static let quickArm     = ConcordFeatureStateFlags(rawValue: 0x20)
}

/// Alarm / Trouble General Event Types (0x22 0x02 Byte 9).
public enum ConcordAlarmGeneralType: UInt8, Sendable, Equatable {
    case alarm = 1
    case alarmCancel = 2
    case alarmRestoral = 3
    case fireTrouble = 4
    case fireTroubleRestoral = 5
    case nonFireTrouble = 6
    case nonFireTroubleRestoral = 7
    case bypass = 8
    case unbypass = 9
    case opening = 10
    case closing = 11
    case partitionConfigChange = 12
    case partitionEvent = 13
    case partitionTest = 14
    case systemEvent = 15
    case systemNonFireTrouble = 16
    case systemNonFireTroubleRestoral = 17
    case systemConfigChange = 18
}

/// Touchpad Keypress Codes (Command 0x40).
public enum ConcordKeypressCode: UInt8, Sendable, Equatable {
    case digit0 = 0x00
    case digit1 = 0x01
    case digit2 = 0x02
    case digit3 = 0x03
    case digit4NoDelay = 0x04
    case digit5Silent = 0x05
    case digit6 = 0x06
    case digit7 = 0x07
    case digit8 = 0x08
    case digit9 = 0x09
    case star = 0x0A
    case pound = 0x0B
    case policePanic = 0x0C
    case auxPanic = 0x0D
    case firePanic = 0x0E
    case lightsOn = 0x10
    case lightsOff = 0x11
    case lightsToggle = 0x12
    case keyswitchOn = 0x13
    case keyswitchOff = 0x14
    case keyswitchToggle = 0x15
    case fireTPAck = 0x1C
    case fireTPSilence = 0x1D
    case fireTPTest = 0x1E
    case fireTPSmokeReset = 0x1F
    case keyfobDisarm = 0x20
    case keyfobArm = 0x21
    case keyfobLights = 0x22
    case keyfobStar = 0x23
    case keyfobArmDisarm = 0x24
    case keyfobLightsStar = 0x25
    case keyfobLongLights = 0x26
    case keyfobDirectArmAway = 0x27
    case keyfobDirectArmStay = 0x28
    case keyfobArmStar = 0x29
    case keyfobDisarmLights = 0x2A
    case tpA = 0x2C
    case tpC = 0x2D
    case tpE = 0x2E
    case tpB = 0x30
    case tpD = 0x33
    case tpF = 0x36
}

/// Concord 4 Text Token decoding and zone sensor inference helpers.
public enum ConcordTextDecoder {
    /// Complete Concord 4 text token dictionary (`0x00`–`0x2E` single characters; `0x2F`–`0xD8` words).
    public static let tokens: [UInt8: String] = [
        0x00: "0", 0x01: "1", 0x02: "2", 0x03: "3", 0x04: "4",
        0x05: "5", 0x06: "6", 0x07: "7", 0x08: "8", 0x09: "9",
        0x0C: "#", 0x0D: ":", 0x0E: "/", 0x0F: "?", 0x10: ".",
        0x11: "A", 0x12: "B", 0x13: "C", 0x14: "D", 0x15: "E",
        0x16: "F", 0x17: "G", 0x18: "H", 0x19: "I", 0x1A: "J",
        0x1B: "K", 0x1C: "L", 0x1D: "M", 0x1E: "N", 0x1F: "O",
        0x20: "P", 0x21: "Q", 0x22: "R", 0x23: "S", 0x24: "T",
        0x25: "U", 0x26: "V", 0x27: "W", 0x28: "X", 0x29: "Y",
        0x2A: "Z", 0x2B: " ", 0x2C: "'", 0x2D: "-", 0x2E: "*",
        0x2F: "AC POWER", 0x31: "ACCESS", 0x32: "ACCOUNT", 0x33: "ALARM",
        0x34: "ALL", 0x35: "ARM", 0x36: "ARMING", 0x37: "AREA",
        0x38: "ATTIC", 0x39: "AUTO", 0x3A: "AUXILIARY", 0x3B: "AWAY",
        0x3C: "BACK", 0x3D: "BATTERY", 0x3E: "BEDROOM", 0x3F: "BEEPS",
        0x40: "BOTTOM", 0x41: "BREEZEWAY", 0x42: "BASEMENT", 0x43: "BATHROOM",
        0x44: "BUS", 0x45: "BYPASS", 0x46: "BYPASSED", 0x47: "CABINET",
        0x48: "CANCELED", 0x49: "CARPET", 0x4A: "CHIME", 0x4B: "CLOSET",
        0x4C: "CLOSING", 0x4D: "CODE", 0x4E: "CONTROL", 0x4F: "CPU",
        0x50: "DEGREES", 0x51: "DEN", 0x52: "DESK", 0x53: "DELAY",
        0x54: "DELETE", 0x55: "DINING", 0x56: "DIRECT", 0x57: "DOOR",
        0x58: "DOWN", 0x59: "DOWNLOAD", 0x5A: "DOWNSTAIRS", 0x5B: "DRAWER",
        0x5C: "DISPLAY", 0x5D: "DURESS", 0x5E: "EAST", 0x5F: "ENERGY SAVER",
        0x60: "ENTER", 0x61: "ENTRY", 0x62: "ERROR", 0x63: "EXIT",
        0x64: "FAIL", 0x65: "FAILURE", 0x66: "FAMILY", 0x67: "FEATURES",
        0x68: "FIRE", 0x69: "FIRST", 0x6A: "FLOOR", 0x6B: "FORCE",
        0x6C: "FORMAT", 0x6D: "FREEZE", 0x6E: "FRONT", 0x6F: "FURNACE",
        0x70: "GARAGE", 0x71: "GALLERY", 0x72: "GOODBYE", 0x73: "GROUP",
        0x74: "HALL", 0x75: "HEAT", 0x76: "HELLO", 0x77: "HELP",
        0x78: "HIGH", 0x79: "HOURLY", 0x7A: "HOUSE", 0x7B: "IMMEDIATE",
        0x7C: "IN SERVICE", 0x7D: "INTERIOR", 0x7E: "INTRUSION", 0x7F: "INVALID",
        0x80: "IS", 0x81: "KEY", 0x82: "KITCHEN", 0x83: "LAUNDRY",
        0x84: "LEARN", 0x85: "LEFT", 0x86: "LIBRARY", 0x87: "LEVEL",
        0x88: "LIGHT", 0x89: "LIGHTS", 0x8A: "LIVING", 0x8B: "LOW",
        0x8C: "MAIN", 0x8D: "MASTER", 0x8E: "MEDICAL", 0x8F: "MEMORY",
        0x90: "MIN", 0x91: "MODE", 0x92: "MOTION", 0x93: "NIGHT",
        0x94: "NORTH", 0x95: "NOT", 0x96: "NUMBER", 0x97: "OFF",
        0x98: "OFFICE", 0x99: "OK", 0x9A: "ON", 0x9B: "OPEN",
        0x9C: "OPENING", 0x9D: "PANIC", 0x9E: "PARTITION", 0x9F: "PATIO",
        0xA0: "PHONE", 0xA1: "POLICE", 0xA2: "POOL", 0xA3: "PORCH",
        0xA4: "PRESS", 0xA5: "QUIET", 0xA6: "QUICK", 0xA7: "RECEIVER",
        0xA8: "REAR", 0xA9: "REPORT", 0xAA: "REMOTE", 0xAB: "RESTORE",
        0xAC: "RIGHT", 0xAD: "ROOM", 0xAE: "SCHEDULE", 0xAF: "SCRIPT",
        0xB0: "SEC", 0xB1: "SECOND", 0xB2: "SET", 0xB3: "SENSOR",
        0xB4: "SHOCK", 0xB5: "SIDE", 0xB6: "SIREN", 0xB7: "SLIDING",
        0xB8: "SMOKE", 0xB9: "Sn", 0xBA: "SOUND", 0xBB: "SOUTH",
        0xBC: "SPECIAL", 0xBD: "STAIRS", 0xBE: "START", 0xBF: "STATUS",
        0xC0: "STAY", 0xC1: "STOP", 0xC2: "SUPERVISORY", 0xC3: "SYSTEM",
        0xC4: "TAMPER", 0xC5: "TEMPERATURE", 0xC6: "TEMPORARY", 0xC7: "TEST",
        0xC8: "TIME", 0xC9: "TIMEOUT", 0xCA: "TOUCHPAD", 0xCB: "TRIP",
        0xCC: "TROUBLE", 0xCD: "UNBYPASS", 0xCE: "UNIT", 0xCF: "UP",
        0xD0: "VERIFY", 0xD1: "VIOLATION", 0xD2: "WARNING", 0xD3: "WEST",
        0xD4: "WINDOW", 0xD5: "MENU", 0xD6: "RETURN", 0xD7: "POUND",
        0xD8: "HOME", 0xF9: " ", 0xFA: " ", 0xFB: " ",
    ]

    /// Decodes Concord token bytes into Title Case or raw UPPERCASE text.
    public static func decode(_ tokenBytes: some Sequence<UInt8>, titleCase: Bool = true) -> String {
        var result = ""
        var previousWasSingleChar = false

        for byte in tokenBytes {
            if byte == 0xFD {
                if !result.isEmpty { result.removeLast() }
                continue
            }
            if byte == 0xFE {
                continue // Blink next token modifier
            }
            guard let tokenText = tokens[byte] else { continue }

            let isSingleChar = byte <= 0x2E
            if isSingleChar {
                if !previousWasSingleChar && !result.isEmpty && !result.hasSuffix(" ") && tokenText != " " {
                    result += " "
                }
                result += tokenText
                previousWasSingleChar = tokenText != " "
            } else {
                if !result.isEmpty && !result.hasSuffix(" ") && tokenText != " " {
                    result += " "
                }
                result += tokenText
                previousWasSingleChar = false
            }
        }

        let words = result.split(whereSeparator: \.isWhitespace).map(String.init)
        let normalized = words.joined(separator: " ")
        guard titleCase, !normalized.isEmpty else { return normalized }

        let preserveAcronyms: Set<String> = ["CO", "AC", "CPU", "RF"]
        return words.map { word in
            if preserveAcronyms.contains(word) { return word }
            return word.prefix(1).uppercased() + word.dropFirst().lowercased()
        }.joined(separator: " ")
    }

    /// Infers the most appropriate HomeKit sensor type from Concord 4 Zone Group and decoded Zone Name.
    public static func inferSensorType(groupNumber: Int, zoneName: String) -> ConcordResolvedSensorType {
        // 1. High-confidence life-safety & environmental groups
        if groupNumber == 26 { return .smoke }
        if groupNumber == 34 { return .co }
        if groupNumber == 38 { return .leak }

        // 2. Explicit keywords in zone name (word-boundary matched)
        let tokens = Set(
            zoneName
                .uppercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        if !tokens.isDisjoint(with: ["SMOKE", "FIRE", "HEAT"]) { return .smoke }
        if !tokens.isDisjoint(with: ["CO", "CARBON"]) { return .co }
        if !tokens.isDisjoint(with: ["WATER", "LEAK", "FLOOD", "SUMP", "MOISTURE"]) { return .leak }
        if !tokens.isDisjoint(with: ["MOTION", "PIR"]) { return .motion }
        if !tokens.isDisjoint(with: ["DOOR", "WINDOW", "GARAGE", "SLIDING", "PATIO", "ENTRY", "GATE"]) { return .contact }

        // 3. Concord 4 interior motion groups vs perimeter contact groups
        if (14...18).contains(groupNumber) || groupNumber == 20 {
            return .motion
        }
        return .contact
    }

    /// Converts a PIN string (e.g. `"1234"`) into Concord keypress digit codes (`0x00`..`0x09`).
    public static func pinToKeypressCodes(_ pin: String) -> [UInt8] {
        pin.trimmingCharacters(in: .whitespacesAndNewlines).compactMap { ch in
            guard let digit = ch.wholeNumberValue, (0...9).contains(digit) else { return nil }
            return UInt8(digit)
        }
    }
}
