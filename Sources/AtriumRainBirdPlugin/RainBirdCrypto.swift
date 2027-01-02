import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Pure-Swift AES-256-CBC + SHA-256 envelope cipher for Rain Bird LNK / LNK2 local `/stick` JSON-RPC payloads.
///
/// Wire format (identical to `pyrainbird`'s `encryption.py`):
/// - Key: `SHA256(password.utf8)` (32 bytes)
/// - Request:  `SHA256(plaintext) [32B] || randomIV [16B] || AES-256-CBC(zeroPadded(plaintext), key, iv)`
/// - Response: `expectedDigest [32B] || iv [16B] || AES-256-CBC(paddedResponse, key, iv)`
public enum RainBirdCrypto {
    public enum CryptoError: Error, Sendable, LocalizedError, Equatable {
        case invalidPayloadLength
        case digestMismatch
        case cipherFailed(Int32)
        case invalidUTF8

        public var errorDescription: String? {
            switch self {
            case .invalidPayloadLength:
                return "Invalid Rain Bird encrypted payload length"
            case .digestMismatch:
                return "Rain Bird response integrity check failed (check controller password)"
            case .cipherFailed(let status):
                return "AES-256-CBC cipher failed (status=\(status))"
            case .invalidUTF8:
                return "Decrypted Rain Bird payload is not valid UTF-8"
            }
        }
    }

    public static let blockSize = 16
    public static let headerSize = 48 // 32-byte SHA-256 digest + 16-byte IV

    /// Encrypts a UTF-8 JSON-RPC request string for Rain Bird's `/stick` endpoint.
    public static func encrypt(plaintext: Data, password: String, iv: Data? = nil) throws -> Data {
        let key = Data(SHA256.hash(data: Data(password.utf8)))
        let digest = Data(SHA256.hash(data: plaintext))

        let chosenIV: Data
        if let iv, iv.count == blockSize {
            chosenIV = iv
        } else {
            var bytes = [UInt8](repeating: 0, count: blockSize)
            let status = SecRandomCopyBytes(kSecRandomDefault, blockSize, &bytes)
            guard status == errSecSuccess else {
                throw CryptoError.cipherFailed(status)
            }
            chosenIV = Data(bytes)
        }

        // Rain Bird LNK uses 0x00 zero-padding to 16-byte block boundary (no PKCS7).
        var padded = plaintext
        let padLen = (blockSize - (padded.count % blockSize)) % blockSize
        if padLen > 0 {
            padded.append(contentsOf: repeatElement(UInt8(0x00), count: padLen))
        }
        if padded.isEmpty {
            padded.append(contentsOf: repeatElement(UInt8(0x00), count: blockSize))
        }

        let ciphertext = try aes256CBC(operation: CCOperation(kCCEncrypt), input: padded, key: key, iv: chosenIV)
        var wire = Data(capacity: headerSize + ciphertext.count)
        wire.append(digest)
        wire.append(chosenIV)
        wire.append(ciphertext)
        return wire
    }

    /// Decrypts and verifies a Rain Bird `/stick` binary response, returning trimmed UTF-8 JSON bytes.
    public static func decrypt(payload: Data, password: String) throws -> Data {
        guard payload.count >= headerSize + blockSize,
              (payload.count - headerSize) % blockSize == 0
        else {
            throw CryptoError.invalidPayloadLength
        }

        let expectedDigest = Data(payload[0..<32])
        let iv = Data(payload[32..<48])
        let ciphertext = Data(payload[48...])
        let key = Data(SHA256.hash(data: Data(password.utf8)))

        let rawDecrypted = try aes256CBC(operation: CCOperation(kCCDecrypt), input: ciphertext, key: key, iv: iv)

        // LNK1/LNK2 firmware varies on whether the SHA-256 digest covers padded or stripped plaintext
        // (matching pyrainbird's 3-candidate constant-time verification).
        let trimmedZeros = trimTrailing(rawDecrypted, bytes: [0x00])
        let trimmedZerosAndDLE = trimTrailing(rawDecrypted, bytes: [0x00, 0x10])
        let candidates = [
            Data(SHA256.hash(data: rawDecrypted)),
            Data(SHA256.hash(data: trimmedZeros)),
            Data(SHA256.hash(data: trimmedZerosAndDLE)),
        ]
        guard candidates.contains(where: { constantTimeEqual($0, expectedDigest) }) else {
            throw CryptoError.digestMismatch
        }

        guard let text = String(data: rawDecrypted, encoding: .utf8) else {
            throw CryptoError.invalidUTF8
        }
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{0000}\u{0010}\r\n\t "))
        return Data(cleaned.utf8)
    }

    private static func aes256CBC(
        operation: CCOperation,
        input: Data,
        key: Data,
        iv: Data
    ) throws -> Data {
        var outBuffer = [UInt8](repeating: 0, count: input.count + blockSize)
        var outMoved: Int = 0

        let status: CCCryptorStatus = input.withUnsafeBytes { inputPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(0), // CBC mode, no PKCS7 padding (Rain Bird uses 0x00 block padding)
                        keyPtr.baseAddress,
                        kCCKeySizeAES256,
                        ivPtr.baseAddress,
                        inputPtr.baseAddress,
                        input.count,
                        &outBuffer,
                        outBuffer.count,
                        &outMoved
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw CryptoError.cipherFailed(status)
        }
        return Data(outBuffer.prefix(outMoved))
    }

    private static func trimTrailing(_ data: Data, bytes: Set<UInt8>) -> Data {
        var end = data.endIndex
        while end > data.startIndex {
            let prev = data.index(before: end)
            if bytes.contains(data[prev]) {
                end = prev
            } else {
                break
            }
        }
        return Data(data[data.startIndex..<end])
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}
