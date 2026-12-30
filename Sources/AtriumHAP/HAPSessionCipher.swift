import Foundation

/// HAP-IP §6.5.2 authenticated encryption session cipher (ChaCha20-Poly1305 with 2-byte LE
/// length AAD, 1024-byte max plaintext block size, and separate 64-bit LE read/write nonces).
public struct HAPSessionCipher: Sendable {
    public static let maxBlockPlaintextLength = 1024
    public static let tagLength = 16

    private let encryptKey: Data
    private let decryptKey: Data
    private var encryptCounter: UInt64 = 0
    private var decryptCounter: UInt64 = 0
    private var receiveBuffer = Data()

    public init(encryptKey: Data, decryptKey: Data) {
        self.encryptKey = encryptKey
        self.decryptKey = decryptKey
    }

    /// Initializes the accessory-side cipher from a verified Pair-Verify session.
    public init(accessorySession: HAPVerifiedSession) {
        self.init(
            encryptKey: accessorySession.accessoryToControllerKey,
            decryptKey: accessorySession.controllerToAccessoryKey
        )
    }

    /// Encrypts arbitrary plaintext into one or more HAP-IP encrypted frames.
    public mutating func encrypt(_ plaintext: Data) throws -> Data {
        var output = Data()
        var offset = plaintext.startIndex

        repeat {
            let remaining = plaintext.distance(from: offset, to: plaintext.endIndex)
            let chunkLen = min(Self.maxBlockPlaintextLength, remaining)
            let next = plaintext.index(offset, offsetBy: chunkLen)
            let chunk = Data(plaintext[offset..<next])

            var leLen = UInt16(chunkLen).littleEndian
            let aad = withUnsafeBytes(of: &leLen) { Data($0) }
            let nonce = try HAPCrypto.hapNonce(counter: encryptCounter)
            encryptCounter &+= 1

            let sealed = try HAPCrypto.sealChaChaPoly(
                plaintext: chunk,
                key: encryptKey,
                nonce: nonce,
                authenticating: aad
            )

            output.append(aad)
            output.append(sealed)
            offset = next
        } while offset < plaintext.endIndex

        return output
    }

    /// Feeds newly received ciphertext bytes and returns all decrypted plaintext bytes available.
    public mutating func decrypt(_ incomingCiphertext: Data) throws -> Data {
        guard !incomingCiphertext.isEmpty else { return Data() }
        receiveBuffer.append(incomingCiphertext)

        var plaintextOut = Data()

        while receiveBuffer.count >= 2 {
            let start = receiveBuffer.startIndex
            let length = Int(receiveBuffer[start]) | (Int(receiveBuffer[start + 1]) << 8)
            guard length <= Self.maxBlockPlaintextLength else {
                receiveBuffer.removeAll(keepingCapacity: false)
                throw HAPCrypto.CryptoError.invalidCiphertext
            }

            let frameLength = 2 + length + Self.tagLength
            guard receiveBuffer.count >= frameLength else {
                break // wait for remaining bytes of this encrypted block
            }

            let aad = Data(receiveBuffer[start..<(start + 2)])
            let bodyAndTag = Data(receiveBuffer[(start + 2)..<(start + frameLength)])
            receiveBuffer.removeFirst(frameLength)

            let nonce = try HAPCrypto.hapNonce(counter: decryptCounter)
            decryptCounter &+= 1

            let plain = try HAPCrypto.openChaChaPoly(
                combinedCiphertextAndTag: bodyAndTag,
                key: decryptKey,
                nonce: nonce,
                authenticating: aad
            )
            plaintextOut.append(plain)
        }

        if receiveBuffer.isEmpty {
            if receiveBuffer.startIndex > 0 {
                receiveBuffer = Data()
            }
        } else if receiveBuffer.startIndex >= 65_536 {
            receiveBuffer = Data(receiveBuffer)
        }

        return plaintextOut
    }
}
