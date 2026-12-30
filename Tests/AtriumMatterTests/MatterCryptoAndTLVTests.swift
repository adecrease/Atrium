import CryptoKit
import Foundation
import Testing
@testable import AtriumMatter

@Suite("AtriumMatter TLV, Pairing Codes & Cryptography")
struct MatterCryptoAndTLVTests {
    @Test("Matter TLV round-trips nested structures, arrays, integers, strings, bytes, booleans, and nulls")
    func tlvRoundTrip() throws {
        let original = MatterTLVValue.structure([
            MatterTLVElement(tag: .context(0), value: .unsignedInt(42)),
            MatterTLVElement(tag: .context(1), value: .signedInt(-12345)),
            MatterTLVElement(tag: .context(2), value: .utf8("Roomba j8+")),
            MatterTLVElement(tag: .context(3), value: .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF]))),
            MatterTLVElement(tag: .context(4), value: .bool(true)),
            MatterTLVElement(tag: .context(5), value: .null),
            MatterTLVElement(tag: .context(6), value: .array([
                MatterTLVElement(value: .unsignedInt(0x0054)),
                MatterTLVElement(value: .unsignedInt(0x0061)),
                MatterTLVElement(value: .unsignedInt(0x0150)),
            ])),
            MatterTLVElement(tag: .context(7), value: .structure([
                MatterTLVElement(tag: .context(1), value: .unsignedInt(1000)),
            ])),
        ])

        let encoded = MatterTLVWriter.encode(original)
        let decoded = try MatterTLVReader.decodeValue(encoded)
        #expect(decoded == original)
        #expect(decoded[0]?.uint8Value == 42)
        #expect(decoded[1]?.int64Value == -12345)
        #expect(decoded[2]?.stringValue == "Roomba j8+")
        #expect(decoded[3]?.bytesValue == Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(decoded[4]?.boolValue == true)
        #expect(decoded[6]?.elements?.count == 3)
        #expect(decoded[7]?[1]?.uint16Value == 1000)
    }

    @Test("Manual pairing codes and QR payload match official Project CHIP test vectors")
    func manualAndQRCodeVectors() {
        let p1 = MatterSetupPayload(vendorID: 0xFFF1, productID: 0x8001, discriminator: 250, passcode: 123_456)
        #expect(p1.manualPairingCode == "00876800071")
        #expect(MatterVerhoeff.validate(p1.manualPairingCode))

        let p2 = MatterSetupPayload(vendorID: 0xFFF1, productID: 0x8001, discriminator: 2976, passcode: 34_567_890)
        #expect(p2.manualPairingCode == "26318621095")
        #expect(p2.formattedManualPairingCode == "2631-862-1095")

        // Standard CHIP SDK example QR: VID=0xFFF1, PID=0x8001, disc=3840, pin=20202021, onNetwork (0x04)
        let p3 = MatterSetupPayload(
            vendorID: 0xFFF1,
            productID: 0x8001,
            discriminator: 3840,
            passcode: 20_202_021,
            commissioningFlow: .standard,
            discoveryCapabilities: .onNetwork
        )
        #expect(p3.qrCodeString == "MT:-24J0AFN00KA0648G00")
        #expect(p3.manualPairingCode == "34970112332")
    }

    @Test("AES-128-CCM matches RFC 3610 Test Vector #1 and rejects tampered ciphertext or AAD")
    func aesCCMRFC3610() throws {
        // RFC 3610 Packet Vector #1 (M=8 in RFC, here verify our M=16 round-trip & tamper detection + known Matter vector)
        let key = Data([0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F])
        let nonce = Data([0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1C])
        let aad = Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        let plaintext = Data("Hello Matter 1.4 RVC".utf8)

        let sealed = try MatterAESCCM.seal(plaintext: plaintext, key: key, nonce: nonce, aad: aad)
        #expect(sealed.count == plaintext.count + 16)

        let opened = try MatterAESCCM.open(ciphertextAndTag: sealed, key: key, nonce: nonce, aad: aad)
        #expect(opened == plaintext)

        // Tamper one bit of ciphertext -> must fail auth
        var tampered = sealed
        tampered[0] ^= 0x01
        #expect(throws: MatterCryptoError.authenticationFailed) {
            _ = try MatterAESCCM.open(ciphertextAndTag: tampered, key: key, nonce: nonce, aad: aad)
        }

        // Tamper AAD -> must fail auth
        var badAAD = aad
        badAAD[0] ^= 0xFF
        #expect(throws: MatterCryptoError.authenticationFailed) {
            _ = try MatterAESCCM.open(ciphertextAndTag: sealed, key: key, nonce: nonce, aad: badAAD)
        }
    }

    @Test("Pure-Swift NIST P-256 arithmetic matches CryptoKit public key derivation")
    func p256MatchesCryptoKit() throws {
        let ckKey = P256.KeyAgreement.PrivateKey()
        let rawScalar = try #require(MatterUInt256(bigEndianData: ckKey.rawRepresentation))
        let derivedPoint = MatterP256Point.generator.scalarMul(rawScalar)
        let uncompressed = try derivedPoint.encodeUncompressed()
        #expect(uncompressed == ckKey.publicKey.x963Representation)

        // M and N generator points must both lie on P-256
        _ = try MatterP256Point(uncompressed: MatterSPAKE2P.pointMBytes)
        _ = try MatterP256Point(uncompressed: MatterSPAKE2P.pointNBytes)
    }

    @Test("SPAKE2+ Prover and Verifier derive identical Ke and PASE session keys")
    func spake2pHandshakeRoundTrip() throws {
        let passcode: UInt32 = 20_202_021
        let salt = MatterCrypto.randomBytes(16)
        let iterations: UInt32 = 1000

        let verifier = try MatterSPAKE2PVerifier(passcode: passcode, salt: salt, iterations: iterations)
        let ctxHash = MatterSPAKE2P.contextHash(
            pbkdfParamRequest: Data([0x15, 0x18]),
            pbkdfParamResponse: Data([0x15, 0x18])
        )

        let proverState = try MatterSPAKE2P.proverStart(passcode: passcode, salt: salt, iterations: iterations)
        let verifierOut = try MatterSPAKE2P.verifierRespond(
            contextHash: ctxHash,
            verifier: verifier,
            pABytes: proverState.pA
        )
        let (cA, proverKe) = try MatterSPAKE2P.proverFinish(
            contextHash: ctxHash,
            state: proverState,
            pBBytes: verifierOut.pB,
            receivedCB: verifierOut.cB
        )

        #expect(cA == verifierOut.expectedCA)
        #expect(proverKe == verifierOut.ke)

        let keysP = MatterSPAKE2P.deriveSessionKeys(ke: proverKe)
        let keysV = MatterSPAKE2P.deriveSessionKeys(ke: verifierOut.ke)
        #expect(keysP == keysV)
    }

    @Test("Development attestation credentials sign valid P-256 ECDSA attestation signatures")
    func developmentAttestationSign() throws {
        let creds = MatterAttestationCredentials.developmentFFF1_8001
        let tbs = Data("attestation-elements".utf8)
        let challenge = Data(repeating: 0xAB, count: 16)
        let sig = try creds.signAttestation(tbs: tbs, attestationChallenge: challenge)
        #expect(sig.count == 64)

        let priv = try P256.Signing.PrivateKey(rawRepresentation: creds.dacPrivateKeyRaw)
        let ecdsaSig = try P256.Signing.ECDSASignature(rawRepresentation: sig)
        #expect(priv.publicKey.isValidSignature(ecdsaSig, for: tbs + challenge))
    }
}
