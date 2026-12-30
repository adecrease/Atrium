import Foundation

/// A decoded SuperBus 2000 RS-232 ASCII-hex frame `[LI, CMD, ...DATA, CS]`.
public struct DecodedConcordFrame: Sendable, Equatable {
    public let valid: Bool
    /// Full binary bytes: `[LI, CMD, ...DATA, CS]`.
    public let bytes: [UInt8]
    /// Raw uppercase ASCII hex string (excluding leading `0x0A` LF).
    public let rawHex: String
    public let reason: String?

    public init(valid: Bool, bytes: [UInt8], rawHex: String, reason: String? = nil) {
        self.valid = valid
        self.bytes = bytes
        self.rawHex = rawHex
        self.reason = reason
    }
}

/// Token emitted by `ConcordFrameParser` as raw RS-232 / TCP bytes arrive.
public enum ConcordStreamToken: Sendable, Equatable {
    case ack
    case nak
    case frame(DecodedConcordFrame)
}

/// Wire framing & checksum utilities for the Concord 4 SuperBus 2000 RS-232 protocol.
public enum ConcordFraming {
    /// Computes the 8-bit modulo-256 sum of an array of byte values.
    public static func computeChecksum(_ bytes: some Sequence<UInt8>) -> UInt8 {
        var sum: UInt8 = 0
        for b in bytes {
            sum &+= b
        }
        return sum
    }

    public static func byteToHex(_ byte: UInt8) -> String {
        String(format: "%02X", byte)
    }

    /// Encodes `[CMD, ...DATA]` into a wire-ready `Data` buffer starting with `0x0A` (LF)
    /// followed by uppercase ASCII hex of `[LI, CMD, ...DATA, CS]`.
    public static func encodeCommandFrame(_ payload: [UInt8]) -> Data {
        precondition(!payload.isEmpty, "Cannot encode an empty Concord command payload.")
        let lastIndex = UInt8((payload.count + 1) & 0xFF)
        var binary: [UInt8] = [lastIndex]
        binary.append(contentsOf: payload)
        let checksum = computeChecksum(binary)
        binary.append(checksum)

        var wire = Data(capacity: 1 + binary.count * 2)
        wire.append(ConcordControlByte.lf)
        let hex = binary.map(byteToHex).joined()
        wire.append(contentsOf: hex.utf8)
        return wire
    }

    /// Decodes and validates an ASCII hex string (excluding leading `0x0A` LF).
    public static func decodeHexFrame(_ asciiHex: String) -> DecodedConcordFrame {
        let cleaned = asciiHex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard cleaned.count >= 6, cleaned.count.isMultiple(of: 2) else {
            return DecodedConcordFrame(
                valid: false,
                bytes: [],
                rawHex: cleaned,
                reason: "Invalid hex frame length (\(cleaned.count) chars)"
            )
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else {
                return DecodedConcordFrame(
                    valid: false,
                    bytes: [],
                    rawHex: cleaned,
                    reason: "Frame contains non-hexadecimal characters"
                )
            }
            bytes.append(byte)
            idx = next
        }

        let expectedLastIndex = Int(bytes[0])
        if expectedLastIndex != bytes.count - 1 {
            return DecodedConcordFrame(
                valid: false,
                bytes: bytes,
                rawHex: cleaned,
                reason: "Length mismatch: LI=\(expectedLastIndex), actual following bytes=\(bytes.count - 1)"
            )
        }

        let receivedChecksum = bytes[bytes.count - 1]
        let calculatedChecksum = computeChecksum(bytes.dropLast())
        if receivedChecksum != calculatedChecksum {
            return DecodedConcordFrame(
                valid: false,
                bytes: bytes,
                rawHex: cleaned,
                reason: "Checksum mismatch: expected 0x\(byteToHex(calculatedChecksum)), got 0x\(byteToHex(receivedChecksum))"
            )
        }

        return DecodedConcordFrame(valid: true, bytes: bytes, rawHex: cleaned)
    }
}

/// Stateful byte-stream parser for the SuperBus 2000 RS-232 interface.
/// Emits `0x06` (ACK), `0x15` (NAK), and complete frames immediately upon reaching `(LI + 1) * 2` hex chars.
public struct ConcordFrameParser: Sendable {
    private var inFrame = false
    private var currentHex = ""
    private var expectedHexLength: Int?

    public init() {}

    public mutating func push(_ chunk: Data) -> [ConcordStreamToken] {
        var tokens: [ConcordStreamToken] = []

        for byte in chunk {
            if byte == ConcordControlByte.ack {
                tokens.append(.ack)
                continue
            }
            if byte == ConcordControlByte.nak {
                tokens.append(.nak)
                continue
            }
            if byte == ConcordControlByte.lf {
                inFrame = true
                currentHex = ""
                expectedHexLength = nil
                continue
            }
            // Ignore stray CR or whitespace
            if byte == 0x0D || byte == 0x20 || byte == 0x09 {
                continue
            }
            guard inFrame else { continue }

            currentHex.append(Character(UnicodeScalar(byte)))

            if currentHex.count == 2 && expectedHexLength == nil {
                guard let li = Int(currentHex, radix: 16), li >= 2 else {
                    tokens.append(.frame(ConcordFraming.decodeHexFrame(currentHex)))
                    resetFrame()
                    continue
                }
                expectedHexLength = (li + 1) * 2
            }

            if let expected = expectedHexLength, currentHex.count >= expected {
                tokens.append(.frame(ConcordFraming.decodeHexFrame(currentHex)))
                resetFrame()
            }
        }

        return tokens
    }

    public mutating func resetFrame() {
        inFrame = false
        currentHex = ""
        expectedHexLength = nil
    }
}
