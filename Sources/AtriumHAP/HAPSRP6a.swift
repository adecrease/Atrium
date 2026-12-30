import CryptoKit
import Foundation

/// Pure-Swift Apple HomeKit SRP-6a (RFC 5054 3072-bit group, g=5, SHA-512),
/// matching Apple HomeKitADK's exact byte-padding rules.
public struct HAPSRP6aServer: Sendable {
    /// RFC 5054 Appendix A — 3072-bit safe prime N (384 bytes).
    public static let primeN: HAPBigUInt = HAPBigUInt(hexString: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E08\
        8A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B\
        302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9\
        A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE6\
        49286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8\
        FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D\
        670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C\
        180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718\
        3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D\
        04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7D\
        B3970F85A6E1E4C7ABF5AE8CDB0933D71E8C94E04A25619DCEE3D226\
        1AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C\
        BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFC\
        E0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """)!

    public static let generatorG = HAPBigUInt(5)
    public static let primeBytes = 384

    /// Multiplier `k = SHA512(N_384 || PAD(g)_384)`.
    public static let multiplierK: HAPBigUInt = {
        let nBytes = primeN.toBigEndianData(minLength: primeBytes)
        let gPadded = generatorG.toBigEndianData(minLength: primeBytes)
        let digest = sha512(nBytes, gPadded)
        return HAPBigUInt(bigEndianData: digest)
    }()

    public let username: String
    public let salt: Data
    public let verifier: HAPBigUInt
    public let privateKeyB: HAPBigUInt
    public let publicKeyB: Data // 384-byte padded big-endian

    public init(
        username: String = "Pair-Setup",
        password: String,
        salt: Data? = nil,
        privateKeyBytes: Data? = nil
    ) {
        let resolvedSalt = salt ?? HAPCrypto.randomBytes(count: 16)
        let privBytes = privateKeyBytes ?? HAPCrypto.randomBytes(count: 32)

        self.username = username
        self.salt = resolvedSalt
        self.privateKeyB = HAPBigUInt(bigEndianData: privBytes)

        let x = Self.computeX(salt: resolvedSalt, username: username, password: password)
        let v = Self.generatorG.power(x, modulus: Self.primeN)
        self.verifier = v

        let kv = (Self.multiplierK * v) % Self.primeN
        let gb = Self.generatorG.power(self.privateKeyB, modulus: Self.primeN)
        let bPub = (kv + gb) % Self.primeN
        self.publicKeyB = bPub.toBigEndianData(minLength: Self.primeBytes)
    }

    public struct VerificationResult: Sendable, Equatable {
        /// 64-byte SRP session key `K = SHA512(S_minimal)`.
        public let sessionKey: Data
        /// 64-byte server proof `M2 = SHA512(PAD(A) || M1 || K)`.
        public let serverProofM2: Data
    }

    /// Verifies the controller's SRP public key `A` and proof `M1`, returning `(K, M2)` on success
    /// or `nil` if `A % N == 0` or the proof is invalid.
    public func verifyClient(publicKeyA rawA: Data, proofM1 clientM1: Data) -> VerificationResult? {
        guard !rawA.isEmpty, rawA.count <= Self.primeBytes, clientM1.count == 64 else {
            return nil
        }

        let aInt = HAPBigUInt(bigEndianData: rawA)
        // RFC 5054 §2.5.4: abort if A mod N == 0
        guard !(aInt % Self.primeN).isZero else {
            return nil
        }

        let paddedA = aInt.toBigEndianData(minLength: Self.primeBytes)
        let uDigest = Self.sha512(paddedA, publicKeyB)
        let u = HAPBigUInt(bigEndianData: uDigest)

        // S = (A * v^u)^b mod N
        let vu = verifier.power(u, modulus: Self.primeN)
        let base = (aInt * vu) % Self.primeN
        let sharedS = base.power(privateKeyB, modulus: Self.primeN)

        // Per Apple HomeKitADK: K = SHA512(S with leading zeros stripped)
        let sMinimal = sharedS.toBigEndianData(minLength: 0)
        let sessionKey = Self.sha512(sMinimal)

        let expectedM1 = Self.computeM1(
            username: username,
            salt: salt,
            publicKeyA: aInt,
            publicKeyB: HAPBigUInt(bigEndianData: publicKeyB),
            sessionKey: sessionKey
        )

        guard HAPCrypto.constantTimeEqual(expectedM1, clientM1) else {
            return nil
        }

        // Per Apple HomeKitADK: M2 = SHA512(PAD(A) || M1 || K)
        let serverM2 = Self.sha512(paddedA, clientM1, sessionKey)
        return VerificationResult(sessionKey: sessionKey, serverProofM2: serverM2)
    }

    // MARK: - Shared SRP Formulas (also used by test client)

    public static func computeX(salt: Data, username: String, password: String) -> HAPBigUInt {
        let inner = sha512(Data("\(username):\(password)".utf8))
        let outer = sha512(salt, inner)
        return HAPBigUInt(bigEndianData: outer)
    }

    public static func computeM1(
        username: String,
        salt: Data,
        publicKeyA: HAPBigUInt,
        publicKeyB: HAPBigUInt,
        sessionKey: Data
    ) -> Data {
        let hN = sha512(primeN.toBigEndianData(minLength: primeBytes))
        let hG = sha512(generatorG.toBigEndianData(minLength: 0)) // [0x05]
        var hNXorG = Data(count: 64)
        for i in 0..<64 {
            hNXorG[i] = hN[i] ^ hG[i]
        }
        let hUser = sha512(Data(username.utf8))
        let aMinimal = publicKeyA.toBigEndianData(minLength: 0)
        let bMinimal = publicKeyB.toBigEndianData(minLength: 0)
        return sha512(hNXorG, hUser, salt, aMinimal, bMinimal, sessionKey)
    }

    public static func sha512(_ parts: Data...) -> Data {
        var hasher = SHA512()
        for part in parts {
            hasher.update(data: part)
        }
        return Data(hasher.finalize())
    }
}

/// Pure-Swift SRP-6a client (used in deterministic loopback Pair-Setup tests).
public struct HAPSRP6aClient: Sendable {
    public let username: String
    public let password: String
    public let privateKeyA: HAPBigUInt
    public let publicKeyA: Data // 384-byte padded big-endian

    public init(
        username: String = "Pair-Setup",
        password: String,
        privateKeyBytes: Data? = nil
    ) {
        let privBytes = privateKeyBytes ?? HAPCrypto.randomBytes(count: 32)
        self.username = username
        self.password = password
        self.privateKeyA = HAPBigUInt(bigEndianData: privBytes)
        let aPub = HAPSRP6aServer.generatorG.power(self.privateKeyA, modulus: HAPSRP6aServer.primeN)
        self.publicKeyA = aPub.toBigEndianData(minLength: HAPSRP6aServer.primeBytes)
    }

    public struct ProofResult: Sendable, Equatable {
        public let sessionKey: Data
        public let proofM1: Data
        public let expectedServerM2: Data
    }

    public func computeProof(salt: Data, serverPublicKeyB rawB: Data) -> ProofResult? {
        let bInt = HAPBigUInt(bigEndianData: rawB)
        guard !(bInt % HAPSRP6aServer.primeN).isZero else { return nil }

        let paddedB = bInt.toBigEndianData(minLength: HAPSRP6aServer.primeBytes)
        let u = HAPBigUInt(bigEndianData: HAPSRP6aServer.sha512(publicKeyA, paddedB))
        let x = HAPSRP6aServer.computeX(salt: salt, username: username, password: password)

        let gx = HAPSRP6aServer.generatorG.power(x, modulus: HAPSRP6aServer.primeN)
        let kgx = (HAPSRP6aServer.multiplierK * gx) % HAPSRP6aServer.primeN
        // base = (B - k*g^x) mod N
        let base = bInt >= kgx ? (bInt - kgx) : (bInt + HAPSRP6aServer.primeN - kgx)
        let exp = privateKeyA + u * x
        let sharedS = base.power(exp, modulus: HAPSRP6aServer.primeN)

        let sessionKey = HAPSRP6aServer.sha512(sharedS.toBigEndianData(minLength: 0))
        let m1 = HAPSRP6aServer.computeM1(
            username: username,
            salt: salt,
            publicKeyA: HAPBigUInt(bigEndianData: publicKeyA),
            publicKeyB: bInt,
            sessionKey: sessionKey
        )
        let expectedM2 = HAPSRP6aServer.sha512(publicKeyA, m1, sessionKey)
        return ProofResult(sessionKey: sessionKey, proofM1: m1, expectedServerM2: expectedM2)
    }
}
