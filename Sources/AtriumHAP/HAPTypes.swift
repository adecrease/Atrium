import Foundation

/// HAP Accessory Category Identifiers (HAP Specification R2, Table 13-1).
public enum HAPAccessoryCategory: UInt16, Sendable, Codable, Equatable, CaseIterable {
    case other = 1
    case bridge = 2
    case fan = 3
    case garageDoorOpener = 4
    case lightbulb = 5
    case doorLock = 6
    case outlet = 7
    case `switch` = 8
    case thermostat = 9
    case sensor = 10
    case securitySystem = 11
    case door = 12
    case window = 13
    case windowCovering = 14
    case programmableSwitch = 15
    case ipCamera = 17
    case videoDoorbell = 18
    case airPurifier = 19
    case heater = 20
    case airConditioner = 21
    case humidifier = 22
    case dehumidifier = 23
    case sprinkler = 28
    case faucet = 29
    case showerSystem = 30
    case television = 31
    case targetController = 32
}

/// How an accessory or plugin is exposed to Apple Home.
public enum HAPTopologyMode: String, Sendable, Codable, Equatable {
    /// Dedicated HAP-IP server for a single accessory (required/recommended for HKSV cameras & doorbells).
    case standalone
    /// Bridged behind a shared HAP-IP Bridge (`aid = 1` Bridge + `aid >= 2` bridged accessories).
    case bridge
}

/// Validated 8-digit HomeKit Setup Code (`XXX-XX-XXX`) conforming to HAP Specification R2.
public struct HAPSetupCode: Sendable, Codable, Equatable, CustomStringConvertible {
    /// Disallowed trivial PINs forbidden by the HAP specification.
    public static let forbiddenCodes: Set<String> = [
        "000-00-000",
        "111-11-111",
        "222-22-222",
        "333-33-333",
        "444-44-444",
        "555-55-555",
        "666-66-666",
        "777-77-777",
        "888-88-888",
        "999-99-999",
        "123-45-678",
        "876-54-321",
    ]

    public let rawValue: String

    public var description: String { rawValue }

    /// Numeric digits without hyphens (e.g. `"41829053"`).
    public var digitsOnly: String {
        rawValue.replacingOccurrences(of: "-", with: "")
    }

    public init?(_ string: String) {
        guard Self.isValid(string) else { return nil }
        self.rawValue = string
    }

    public static func isValid(_ string: String) -> Bool {
        let chars = Array(string)
        guard chars.count == 10,
              chars[3] == "-",
              chars[6] == "-"
        else {
            return false
        }

        for (index, ch) in chars.enumerated() where index != 3 && index != 6 {
            guard ch.isASCII, ch.isNumber else { return false }
        }

        return !forbiddenCodes.contains(string)
    }

    /// Generates a cryptographically random, spec-compliant HAP setup code.
    public static func generateRandom() -> HAPSetupCode {
        while true {
            var generator = SystemRandomNumberGenerator()
            let a = Int.random(in: 0...999, using: &generator)
            let b = Int.random(in: 0...99, using: &generator)
            let c = Int.random(in: 0...999, using: &generator)
            let candidate = String(format: "%03d-%02d-%03d", a, b, c)
            if let valid = HAPSetupCode(candidate) {
                return valid
            }
        }
    }
}
