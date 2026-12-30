import CryptoKit
import Foundation
import Security

/// Cryptographic helpers required by HAP-IP R2 (HKDF-SHA512, ChaCha20-Poly1305 with
/// HAP 12-byte padded nonces, Ed25519/X25519, Setup Hash, and Setup URI `X-HM://`).
public enum HAPCrypto {
    public enum CryptoError: Error, Sendable, Equatable {
        case invalidKeyLength
        case invalidNonceLength
        case invalidCiphertext
        case authenticationFailed
    }

    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with \(status)")
        return Data(bytes)
    }

    /// Constant-time equality comparison for MACs, proofs, and session keys.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    /// HKDF-SHA512 key derivation per HAP Specification R2.
    public static func hkdfSHA512(
        inputKeyMaterial: Data,
        salt: String,
        info: String,
        outputByteCount: Int = 32
    ) -> Data {
        let key = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: inputKeyMaterial),
            salt: Data(salt.utf8),
            info: Data(info.utf8),
            outputByteCount: outputByteCount
        )
        return key.withUnsafeBytes { Data($0) }
    }

    /// Builds a 12-byte IETF ChaCha20-Poly1305 nonce from an 8-byte HAP label (e.g. `"PS-Msg05"`).
    public static func hapNonce(ascii8 label: String) throws -> ChaChaPoly.Nonce {
        let labelBytes = Data(label.utf8)
        guard labelBytes.count == 8 else { throw CryptoError.invalidNonceLength }
        let full = Data([0, 0, 0, 0]) + labelBytes
        return try ChaChaPoly.Nonce(data: full)
    }

    /// Builds a 12-byte IETF ChaCha20-Poly1305 nonce from a 64-bit little-endian counter
    /// (HAP Spec R2 §6.5.2: 4 zero bytes followed by 64-bit LE counter).
    public static func hapNonce(counter: UInt64) throws -> ChaChaPoly.Nonce {
        var le = counter.littleEndian
        var full = Data([0, 0, 0, 0])
        withUnsafeBytes(of: &le) { full.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: full)
    }

    /// Encrypts plaintext using ChaCha20-Poly1305 and returns `ciphertext || 16-byte tag`.
    public static func sealChaChaPoly(
        plaintext: Data,
        key: Data,
        nonce: ChaChaPoly.Nonce,
        authenticating aad: Data = Data()
    ) throws -> Data {
        guard key.count == 32 else { throw CryptoError.invalidKeyLength }
        let sealed = try ChaChaPoly.seal(
            plaintext,
            using: SymmetricKey(data: key),
            nonce: nonce,
            authenticating: aad
        )
        return sealed.ciphertext + sealed.tag
    }

    /// Decrypts `ciphertext || 16-byte tag` using ChaCha20-Poly1305.
    public static func openChaChaPoly(
        combinedCiphertextAndTag: Data,
        key: Data,
        nonce: ChaChaPoly.Nonce,
        authenticating aad: Data = Data()
    ) throws -> Data {
        guard key.count == 32 else { throw CryptoError.invalidKeyLength }
        guard combinedCiphertextAndTag.count >= 16 else { throw CryptoError.invalidCiphertext }

        let splitIndex = combinedCiphertextAndTag.endIndex - 16
        let ciphertext = combinedCiphertextAndTag[combinedCiphertextAndTag.startIndex..<splitIndex]
        let tag = combinedCiphertextAndTag[splitIndex..<combinedCiphertextAndTag.endIndex]

        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw CryptoError.authenticationFailed
        }
    }

    /// Computes the Bonjour TXT `sh` (Setup Hash): Base64 of first 4 bytes of `SHA-512(setupID + deviceID)`.
    public static func setupHash(setupID: String, deviceID: String) -> String {
        let digest = SHA512.hash(data: Data((setupID + deviceID).utf8))
        return Data(digest.prefix(4)).base64EncodedString()
    }

    /// Generates an Apple HomeKit Setup Payload URI (`X-HM://...`) suitable for QR code pairing.
    public static func setupURI(
        category: HAPAccessoryCategory,
        setupCode: HAPSetupCode,
        setupID: String
    ) -> String {
        let codeValue = UInt64(setupCode.digitsOnly) ?? 0
        // Bit layout (45 bits):
        //   [44..42] version = 0 (3 bits)
        //   [41..38] reserved = 0 (4 bits)
        //   [37..30] category (8 bits)  -> wait: per HAP R2 Table 4-13:
        //   [44..43] version (3 bits: bits 43..45 in 46-bit total? Let's match exact HAP R2 bit positions!)
        // Exact HAP Spec R2 §4.11:
        //   bits  0..26 (27 bits): setup code
        //   bits 27..30 ( 4 bits): flags (bit 1 = IP -> value 2)
        //   bits 31..38 ( 8 bits): category ID
        //   bits 39..42 ( 4 bits): reserved = 0
        //   bits 43..45 ( 3 bits): version = 0
        var payload: UInt64 = 0
        payload |= (UInt64(category.rawValue) & 0xFF) << 31
        payload |= (UInt64(2) & 0x0F) << 27 // IP transport flag
        payload |= (codeValue & 0x07FF_FFFF)

        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var n = payload
        var chars: [Character] = []
        for _ in 0..<9 {
            chars.append(alphabet[Int(n % 36)])
            n /= 36
        }
        let base36 = String(chars.reversed())
        return "X-HM://\(base36)\(setupID.uppercased())"
    }

    /// Generates a random 4-character alphanumeric uppercase Setup ID (e.g. `"A7K2"`).
    public static func generateSetupID() -> String {
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        var generator = SystemRandomNumberGenerator()
        return String((0..<4).map { _ in alphabet.randomElement(using: &generator)! })
    }

    /// Generates a random locally-administered unicast MAC-style HAP Device ID (`"XX:XX:XX:XX:XX:XX"`).
    public static func generateDeviceID() -> String {
        var bytes = Array(randomBytes(count: 6))
        bytes[0] = (bytes[0] | 0x02) & 0xFE // locally administered, unicast
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}
