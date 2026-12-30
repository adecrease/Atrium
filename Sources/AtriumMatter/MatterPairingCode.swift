import Foundation

// MARK: - Matter Onboarding Payload (QR Code `MT:...` + 11/21-digit Manual Pairing Code)

public struct MatterDiscoveryCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let softAP = MatterDiscoveryCapabilities(rawValue: 1 << 0)
    public static let ble = MatterDiscoveryCapabilities(rawValue: 1 << 1)
    public static let onNetwork = MatterDiscoveryCapabilities(rawValue: 1 << 2)
}

public enum MatterCommissioningFlow: UInt8, Sendable, Equatable {
    case standard = 0
    case userIntent = 1
    case custom = 2
}

/// Generates spec-compliant Matter onboarding QR payloads (`MT:...`) and 11-digit manual
/// setup codes with Verhoeff check digits (Matter Core Spec Section 5.1).
public struct MatterSetupPayload: Sendable, Equatable {
    public let vendorID: UInt16
    public let productID: UInt16
    /// 12-bit discriminator (`0...4095`).
    public let discriminator: UInt16
    /// 27-bit setup passcode (`1...99999998`, excluding invalid repeating/sequential PINs).
    public let passcode: UInt32
    public let commissioningFlow: MatterCommissioningFlow
    public let discoveryCapabilities: MatterDiscoveryCapabilities

    public init(
        vendorID: UInt16 = 0xFFF1,
        productID: UInt16 = 0x8001,
        discriminator: UInt16,
        passcode: UInt32,
        commissioningFlow: MatterCommissioningFlow = .standard,
        discoveryCapabilities: MatterDiscoveryCapabilities = .onNetwork
    ) {
        self.vendorID = vendorID
        self.productID = productID
        self.discriminator = discriminator & 0x0FFF
        self.passcode = passcode
        self.commissioningFlow = commissioningFlow
        self.discoveryCapabilities = discoveryCapabilities
    }

    /// 4-bit short discriminator (top 4 bits of the 12-bit discriminator) advertised as `S` in `_matterc._udp`.
    public var shortDiscriminator: UInt8 {
        UInt8((discriminator >> 8) & 0x0F)
    }

    /// Standard `MT:<Base38>` QR code string accepted by Apple Home.
    public var qrCodeString: String {
        // Pack 88 bits (11 bytes) LSB-first per Matter Core Spec 5.1.3:
        // [0..2]   version (3 bits = 0)
        // [3..18]  vendorID (16 bits)
        // [19..34] productID (16 bits)
        // [35..36] commissioningFlow (2 bits)
        // [37..44] discoveryCapabilities (8 bits)
        // [45..56] discriminator (12 bits)
        // [57..83] passcode (27 bits)
        // [84..87] padding (4 bits = 0)
        var bytes = [UInt8](repeating: 0, count: 11)
        var bitPos = 0

        func writeBits(_ value: UInt32, count: Int) {
            for i in 0..<count {
                if ((value >> i) & 1) == 1 {
                    bytes[bitPos / 8] |= UInt8(1 << (bitPos % 8))
                }
                bitPos += 1
            }
        }

        writeBits(0, count: 3)
        writeBits(UInt32(vendorID), count: 16)
        writeBits(UInt32(productID), count: 16)
        writeBits(UInt32(commissioningFlow.rawValue), count: 2)
        writeBits(UInt32(discoveryCapabilities.rawValue), count: 8)
        writeBits(UInt32(discriminator), count: 12)
        writeBits(passcode, count: 27)
        writeBits(0, count: 4)

        return "MT:" + MatterBase38.encode(Data(bytes))
    }

    /// 11-digit manual pairing code (without hyphens) including Verhoeff check digit.
    public var manualPairingCode: String {
        let d1 = UInt8((discriminator >> 10) & 0x03)
        let chunk2 = UInt32(((discriminator & 0x0300) << 6)) | (passcode & 0x3FFF)
        let chunk3 = passcode >> 14
        let raw = String(format: "%u%05u%04u", d1, chunk2, chunk3)
        let check = MatterVerhoeff.checkDigit(for: raw)
        return raw + String(check)
    }

    /// Formatted 11-digit manual pairing code (`XXXX-XXX-XXXX`) for human display.
    public var formattedManualPairingCode: String {
        let digits = Array(manualPairingCode)
        guard digits.count == 11 else { return manualPairingCode }
        return "\(String(digits[0..<4]))-\(String(digits[4..<7]))-\(String(digits[7..<11]))"
    }

    /// Generates a random valid 27-bit Matter setup passcode excluding forbidden values.
    public static func randomValidPasscode() -> UInt32 {
        while true {
            let candidate = UInt32.random(in: 1...99_999_998)
            if isValidPasscode(candidate) {
                return candidate
            }
        }
    }

    public static func isValidPasscode(_ pin: UInt32) -> Bool {
        guard pin >= 1 && pin <= 99_999_998 else { return false }
        let forbidden: Set<UInt32> = [
            11_111_111, 22_222_222, 33_333_333, 44_444_444,
            55_555_555, 66_666_666, 77_777_777, 88_888_888,
            12_345_678, 87_654_321,
        ]
        return !forbidden.contains(pin)
    }
}

// MARK: - Matter Base38 Codec (Matter Core Spec Section 5.1.3.2)

public enum MatterBase38 {
    private static let alphabet: [Character] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-.")

    public static func encode(_ data: Data) -> String {
        let bytes = Array(data)
        var out = ""
        out.reserveCapacity((bytes.count / 3 + 1) * 5)

        var idx = 0
        while idx < bytes.count {
            let remaining = bytes.count - idx
            let chunkLen = min(3, remaining)
            var value: UInt32 = 0
            for j in 0..<chunkLen {
                value |= UInt32(bytes[idx + j]) << (8 * j)
            }
            let charCount: Int = switch chunkLen {
            case 1: 2
            case 2: 4
            default: 5
            }
            for _ in 0..<charCount {
                let rem = Int(value % 38)
                out.append(alphabet[rem])
                value /= 38
            }
            idx += chunkLen
        }
        return out
    }
}

// MARK: - Verhoeff Check Digit (Matter Core Spec Section 5.1.4.1)

public enum MatterVerhoeff {
    private static let d: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9],
        [1, 2, 3, 4, 0, 6, 7, 8, 9, 5],
        [2, 3, 4, 0, 1, 7, 8, 9, 5, 6],
        [3, 4, 0, 1, 2, 8, 9, 5, 6, 7],
        [4, 0, 1, 2, 3, 9, 5, 6, 7, 8],
        [5, 9, 8, 7, 6, 0, 4, 3, 2, 1],
        [6, 5, 9, 8, 7, 1, 0, 4, 3, 2],
        [7, 6, 5, 9, 8, 2, 1, 0, 4, 3],
        [8, 7, 6, 5, 9, 3, 2, 1, 0, 4],
        [9, 8, 7, 6, 5, 4, 3, 2, 1, 0],
    ]

    private static let p: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9],
        [1, 5, 7, 6, 2, 8, 3, 0, 9, 4],
        [5, 8, 0, 3, 7, 9, 6, 1, 4, 2],
        [8, 9, 1, 6, 0, 4, 3, 5, 2, 7],
        [9, 4, 5, 3, 1, 2, 6, 8, 7, 0],
        [4, 2, 8, 6, 5, 7, 3, 9, 0, 1],
        [2, 7, 9, 3, 8, 0, 6, 4, 1, 5],
        [7, 0, 4, 6, 9, 1, 3, 2, 5, 8],
    ]

    private static let inv: [Int] = [0, 4, 3, 2, 1, 5, 6, 7, 8, 9]

    public static func checkDigit(for digits: String) -> Int {
        var c = 0
        for (i, ch) in digits.reversed().enumerated() {
            guard let digit = ch.wholeNumberValue else { continue }
            c = d[c][p[(i + 1) % 8][digit]]
        }
        return inv[c]
    }

    public static func validate(_ digitsWithCheck: String) -> Bool {
        var c = 0
        for (i, ch) in digitsWithCheck.reversed().enumerated() {
            guard let digit = ch.wholeNumberValue else { return false }
            c = d[c][p[i % 8][digit]]
        }
        return c == 0
    }
}
