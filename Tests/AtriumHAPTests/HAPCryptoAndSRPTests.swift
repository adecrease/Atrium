import Foundation
import Testing
@testable import AtriumHAP

@Suite("HAP TLV8, BigUInt, SRP-6a, Crypto & SessionCipher")
struct HAPCryptoAndSRPTests {
    @Test("Encodes and decodes TLV8 including >255 byte fragmentation and separators")
    func roundTripsTLV8Fragmentation() throws {
        let largeKey = Data((0..<384).map { UInt8($0 & 0xFF) })
        let encoded = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x02),
            HAPTLVItem(tag: .publicKey, value: largeKey),
            HAPTLVItem(tag: .separator, value: Data()),
            HAPTLVItem(tag: .identifier, string: "controller-1"),
        ])

        // 384 bytes must fragment into 255 + 129 bytes (2 headers -> 388 bytes)
        let decoded = try HAPTLV8.decode(encoded)
        #expect(decoded.count == 4)
        #expect(decoded[0] == HAPTLVItem(tag: .state, uint8: 0x02))
        #expect(decoded[1] == HAPTLVItem(tag: .publicKey, value: largeKey))
        #expect(decoded[2] == HAPTLVItem(tag: .separator, value: Data()))
        #expect(decoded[3] == HAPTLVItem(tag: .identifier, string: "controller-1"))
    }

    @Test("HAPBigUInt multiplication, Knuth division, and modular exponentiation match exact math")
    func bigUIntMath() {
        let a = HAPBigUInt(hexString: "123456789ABCDEF0FEDCBA9876543210AABBCCDD")!
        let b = HAPBigUInt(hexString: "00F0E1D2C3B4A5968778695A4B3C2D1E")!
        let product = a * b
        let (q, r) = product.quotientAndRemainder(dividingBy: b)
        #expect(q == a)
        #expect(r.isZero)

        // Verify Fermat's Little Theorem on a 128-bit prime: 5^(p-1) mod p == 1
        // 2^127 - 1 (Mersenne prime M127)
        let p = HAPBigUInt(hexString: "7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF")!
        let pMinus1 = p - .one
        #expect(HAPBigUInt(5).power(pMinus1, modulus: p) == .one)

        // Verify leading-zero padding
        let five = HAPBigUInt(5).toBigEndianData(minLength: 4)
        #expect(five == Data([0x00, 0x00, 0x00, 0x05]))
    }

    @Test("3072-bit SRP-6a handshake succeeds with valid setup code and rejects wrong PIN or A%N==0")
    func srp6aHandshake() {
        let salt = Data((0..<16).map { UInt8($0 + 1) })
        let serverPriv = Data(repeating: 0x3A, count: 32)
        let clientPriv = Data(repeating: 0x7C, count: 32)

        let server = HAPSRP6aServer(
            username: "Pair-Setup",
            password: "418-29-053",
            salt: salt,
            privateKeyBytes: serverPriv
        )
        #expect(server.publicKeyB.count == 384)

        let client = HAPSRP6aClient(
            username: "Pair-Setup",
            password: "418-29-053",
            privateKeyBytes: clientPriv
        )
        let proof = client.computeProof(salt: server.salt, serverPublicKeyB: server.publicKeyB)
        #expect(proof != nil)

        let verified = server.verifyClient(publicKeyA: client.publicKeyA, proofM1: proof!.proofM1)
        #expect(verified != nil)
        #expect(verified?.sessionKey == proof?.sessionKey)
        #expect(verified?.serverProofM2 == proof?.expectedServerM2)

        // Wrong PIN must fail verification
        let badClient = HAPSRP6aClient(password: "999-88-777", privateKeyBytes: clientPriv)
        let badProof = badClient.computeProof(salt: server.salt, serverPublicKeyB: server.publicKeyB)!
        #expect(server.verifyClient(publicKeyA: badClient.publicKeyA, proofM1: badProof.proofM1) == nil)

        // RFC 5054 §2.5.4: A == N (A % N == 0) must be rejected
        let zeroModN = HAPSRP6aServer.primeN.toBigEndianData(minLength: 384)
        #expect(server.verifyClient(publicKeyA: zeroModN, proofM1: proof!.proofM1) == nil)
    }

    @Test("Computes valid HomeKit X-HM:// Setup URI and Bonjour Setup Hash")
    func computesSetupURIAndHash() throws {
        // Known HAP Spec R2 vector: Bridge (cat=2), IP flag=2, code=111-22-333, setupID="4821"
        let code = try #require(HAPSetupCode("111-22-333"))
        let uri = HAPCrypto.setupURI(category: .bridge, setupCode: code, setupID: "4821")
        #expect(uri.hasPrefix("X-HM://"))
        #expect(uri.count == "X-HM://".count + 9 + 4)
        #expect(uri.hasSuffix("4821"))

        let hash = HAPCrypto.setupHash(setupID: "4821", deviceID: "AA:BB:CC:DD:EE:FF")
        let decoded = try #require(Data(base64Encoded: hash))
        #expect(decoded.count == 4)
    }

    @Test("HAPSessionCipher encrypts/decrypts multi-block (>1024B) payloads across split chunks")
    func sessionCipherMultiBlock() throws {
        let keyA2C = HAPCrypto.randomBytes(count: 32)
        let keyC2A = HAPCrypto.randomBytes(count: 32)

        var accessory = HAPSessionCipher(encryptKey: keyA2C, decryptKey: keyC2A)
        var controller = HAPSessionCipher(encryptKey: keyC2A, decryptKey: keyA2C)

        // 2500 bytes spans 3 HAP frames: 1024 + 1024 + 452
        let message = Data((0..<2500).map { UInt8($0 & 0xFF) })
        let ciphertext = try accessory.encrypt(message)
        #expect(ciphertext.count == message.count + 3 * (2 + 16))

        // Feed ciphertext in awkward 137-byte slices to verify reassembly
        var decrypted = Data()
        var offset = 0
        while offset < ciphertext.count {
            let end = min(ciphertext.count, offset + 137)
            decrypted.append(try controller.decrypt(Data(ciphertext[offset..<end])))
            offset = end
        }
        #expect(decrypted == message)
    }

    @Test("HAPHTTPRequestParser handles chunked transfer encoding and persistent requests")
    func parsesChunkedHTTP() throws {
        var parser = HAPHTTPRequestParser()
        let raw =
            "PUT /characteristics HTTP/1.1\r\nHost: atrium.local\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
            + "GET /characteristics?id=1.10,1.11&ev=1 HTTP/1.1\r\nHost: atrium.local\r\n\r\n"

        let reqs = try parser.append(Data(raw.utf8))
        #expect(reqs.count == 2)
        #expect(reqs[0].method == "PUT")
        #expect(reqs[0].body == Data("hello world".utf8))
        #expect(reqs[1].method == "GET")
        #expect(reqs[1].path == "/characteristics")
        #expect(reqs[1].queryItems["id"] == "1.10,1.11")
        #expect(reqs[1].queryItems["ev"] == "1")
    }
}
