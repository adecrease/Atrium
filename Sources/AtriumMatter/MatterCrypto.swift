import CommonCrypto
import CryptoKit
import Foundation
import Security

public enum MatterCryptoError: Error, Sendable, Equatable, LocalizedError {
    case invalidKeyLength
    case invalidNonceLength
    case authenticationFailed
    case invalidPoint
    case invalidScalar
    case invalidParameters(String)
    case cryptoFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "Invalid AES key length (expected 16 bytes)"
        case .invalidNonceLength: return "Invalid AES-CCM nonce length (expected 13 bytes)"
        case .authenticationFailed: return "AES-CCM authentication tag verification failed"
        case .invalidPoint: return "Invalid NIST P-256 curve point"
        case .invalidScalar: return "Invalid NIST P-256 scalar"
        case .invalidParameters(let s): return "Invalid Matter crypto parameters: \(s)"
        case .cryptoFailure(let s): return "Matter crypto error: \(s)"
        }
    }
}

// MARK: - AES-128-CCM (RFC 3610, L = 2, M = 16, Nonce = 13 bytes)

/// Pure-Swift + CommonCrypto RFC 3610 AES-128-CCM implementation used by Matter secure sessions
/// and CASE SIGMA2/SIGMA3 payload encryption.
public enum MatterAESCCM {
    public static let tagLength = 16
    public static let nonceLength = 13
    public static let keyLength = 16

    public static func seal(
        plaintext: Data,
        key: Data,
        nonce: Data,
        aad: Data
    ) throws -> Data {
        guard key.count == keyLength else { throw MatterCryptoError.invalidKeyLength }
        guard nonce.count == nonceLength else { throw MatterCryptoError.invalidNonceLength }

        let keyBytes = Array(key)
        let nonceBytes = Array(nonce)
        let ptBytes = Array(plaintext)
        let aadBytes = Array(aad)

        // 1. Compute CBC-MAC T over B_0 || formatted AAD || padded plaintext
        let macT = try computeCBCMAC(key: keyBytes, nonce: nonceBytes, aad: aadBytes, plaintext: ptBytes)

        // 2. Compute S_0 = E(K, A_0) for tag blinding
        let s0 = try encryptBlock(key: keyBytes, block: makeCounterBlock(nonce: nonceBytes, counter: 0))

        // 3. Encrypt plaintext with CTR mode starting at counter = 1
        var ciphertext = [UInt8](repeating: 0, count: ptBytes.count + tagLength)
        var counter: UInt16 = 1
        var offset = 0
        while offset < ptBytes.count {
            let ks = try encryptBlock(key: keyBytes, block: makeCounterBlock(nonce: nonceBytes, counter: counter))
            let chunk = min(16, ptBytes.count - offset)
            for i in 0..<chunk {
                ciphertext[offset + i] = ptBytes[offset + i] ^ ks[i]
            }
            offset += chunk
            counter &+= 1
        }

        // 4. Append blinded MIC U = T XOR S_0
        for i in 0..<tagLength {
            ciphertext[ptBytes.count + i] = macT[i] ^ s0[i]
        }

        return Data(ciphertext)
    }

    public static func open(
        ciphertextAndTag: Data,
        key: Data,
        nonce: Data,
        aad: Data
    ) throws -> Data {
        guard key.count == keyLength else { throw MatterCryptoError.invalidKeyLength }
        guard nonce.count == nonceLength else { throw MatterCryptoError.invalidNonceLength }
        guard ciphertextAndTag.count >= tagLength else { throw MatterCryptoError.authenticationFailed }

        let keyBytes = Array(key)
        let nonceBytes = Array(nonce)
        let aadBytes = Array(aad)
        let total = Array(ciphertextAndTag)
        let ctLen = total.count - tagLength
        let receivedU = Array(total[ctLen..<total.count])

        let s0 = try encryptBlock(key: keyBytes, block: makeCounterBlock(nonce: nonceBytes, counter: 0))

        var plaintext = [UInt8](repeating: 0, count: ctLen)
        var counter: UInt16 = 1
        var offset = 0
        while offset < ctLen {
            let ks = try encryptBlock(key: keyBytes, block: makeCounterBlock(nonce: nonceBytes, counter: counter))
            let chunk = min(16, ctLen - offset)
            for i in 0..<chunk {
                plaintext[offset + i] = total[offset + i] ^ ks[i]
            }
            offset += chunk
            counter &+= 1
        }

        let expectedT = try computeCBCMAC(key: keyBytes, nonce: nonceBytes, aad: aadBytes, plaintext: plaintext)
        var diff: UInt8 = 0
        for i in 0..<tagLength {
            diff |= (expectedT[i] ^ s0[i]) ^ receivedU[i]
        }
        guard diff == 0 else {
            throw MatterCryptoError.authenticationFailed
        }

        return Data(plaintext)
    }

    private static func makeCounterBlock(nonce: [UInt8], counter: UInt16) -> [UInt8] {
        // L = 2 -> flags = L - 1 = 1
        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 0x01
        for i in 0..<13 {
            block[1 + i] = nonce[i]
        }
        block[14] = UInt8((counter >> 8) & 0xFF)
        block[15] = UInt8(counter & 0xFF)
        return block
    }

    private static func computeCBCMAC(
        key: [UInt8],
        nonce: [UInt8],
        aad: [UInt8],
        plaintext: [UInt8]
    ) throws -> [UInt8] {
        // B_0: Flags | Nonce (13) | l(m) (2 BE)
        // Flags = 64*Adata + 8*((M-2)/2) + (L-1) = 64*(aad.isEmpty ? 0 : 1) + 8*7 + 1
        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = (aad.isEmpty ? 0x00 : 0x40) | (7 << 3) | 0x01
        for i in 0..<13 {
            b0[1 + i] = nonce[i]
        }
        let mLen = plaintext.count
        b0[14] = UInt8((mLen >> 8) & 0xFF)
        b0[15] = UInt8(mLen & 0xFF)

        var x = try encryptBlock(key: key, block: b0)

        // Process AAD blocks if non-empty
        if !aad.isEmpty {
            var aadStream: [UInt8] = []
            if aad.count < 0xFF00 {
                aadStream.append(UInt8((aad.count >> 8) & 0xFF))
                aadStream.append(UInt8(aad.count & 0xFF))
            } else {
                aadStream.append(contentsOf: [0xFF, 0xFE])
                aadStream.append(UInt8((aad.count >> 24) & 0xFF))
                aadStream.append(UInt8((aad.count >> 16) & 0xFF))
                aadStream.append(UInt8((aad.count >> 8) & 0xFF))
                aadStream.append(UInt8(aad.count & 0xFF))
            }
            aadStream.append(contentsOf: aad)
            let rem = aadStream.count % 16
            if rem != 0 {
                aadStream.append(contentsOf: repeatElement(UInt8(0), count: 16 - rem))
            }

            var off = 0
            while off < aadStream.count {
                var blk = [UInt8](repeating: 0, count: 16)
                for i in 0..<16 { blk[i] = x[i] ^ aadStream[off + i] }
                x = try encryptBlock(key: key, block: blk)
                off += 16
            }
        }

        // Process plaintext blocks
        var off = 0
        while off < plaintext.count {
            var blk = [UInt8](repeating: 0, count: 16)
            let chunk = min(16, plaintext.count - off)
            for i in 0..<chunk { blk[i] = x[i] ^ plaintext[off + i] }
            if chunk < 16 {
                for i in chunk..<16 { blk[i] = x[i] }
            }
            x = try encryptBlock(key: key, block: blk)
            off += 16
        }

        return x
    }

    private static func encryptBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var outLen = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode),
            key,
            kCCKeySizeAES128,
            nil,
            block,
            16,
            &out,
            16,
            &outLen
        )
        guard status == kCCSuccess, outLen == 16 else {
            throw MatterCryptoError.cryptoFailure("CCCrypt AES-ECB failed (\(status))")
        }
        return out
    }
}

// MARK: - HKDF-SHA256, PBKDF2-HMAC-SHA256, Compressed Fabric ID & Random Bytes

public enum MatterCrypto {
    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func hmacSHA256(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    public static func hkdfSHA256(
        ikm: Data,
        salt: Data,
        info: Data,
        length: Int
    ) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: length
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    public static func pbkdf2HMACSHA256(
        password: Data,
        salt: Data,
        iterations: UInt32,
        length: Int
    ) throws -> Data {
        var derived = [UInt8](repeating: 0, count: length)
        let status = password.withUnsafeBytes { pwPtr in
            salt.withUnsafeBytes { saltPtr in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
                    password.count,
                    saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    length
                )
            }
        }
        guard status == kCCSuccess else {
            throw MatterCryptoError.cryptoFailure("PBKDF2 failed (\(status))")
        }
        return Data(derived)
    }

    /// Matter Core Spec 4.3.2.2 Compressed Fabric Identifier:
    /// `HKDF-SHA256(salt = FabricID_BE_8, ikm = RootPubKey[1..<65], info = "CompressedFabric", len = 8)`
    public static func compressedFabricID(rootPublicKeyUncompressed: Data, fabricID: UInt64) throws -> Data {
        guard rootPublicKeyUncompressed.count == 65, rootPublicKeyUncompressed[0] == 0x04 else {
            throw MatterCryptoError.invalidPoint
        }
        var fidBE = fabricID.bigEndian
        let salt = withUnsafeBytes(of: &fidBE) { Data($0) }
        let ikm = rootPublicKeyUncompressed.subdata(in: 1..<65)
        return hkdfSHA256(ikm: ikm, salt: salt, info: Data("CompressedFabric".utf8), length: 8)
    }

    /// Matter Core Spec 4.13.2.4 Operational Group Key / IPK derivation from EpochKey:
    /// `HKDF-SHA256(salt = CompressedFabricID, ikm = EpochKey, info = "GroupKey v1.0", len = 16)`
    public static func deriveOperationalIPK(epochKey: Data, compressedFabricID: Data) -> Data {
        hkdfSHA256(
            ikm: epochKey,
            salt: compressedFabricID,
            info: Data("GroupKey v1.0".utf8),
            length: 16
        )
    }

    /// Matter Core Spec 4.13.2.4 CASE Destination Identifier:
    /// `HMAC-SHA256(key = IPK, data = initiatorRandom || rootPublicKey(65) || fabricID_LE(8) || nodeID_LE(8))`
    public static func computeDestinationID(
        ipk: Data,
        initiatorRandom: Data,
        rootPublicKeyUncompressed: Data,
        fabricID: UInt64,
        nodeID: UInt64
    ) -> Data {
        var msg = Data()
        msg.append(initiatorRandom)
        msg.append(rootPublicKeyUncompressed)
        var fidLE = fabricID.littleEndian
        withUnsafeBytes(of: &fidLE) { msg.append(contentsOf: $0) }
        var nidLE = nodeID.littleEndian
        withUnsafeBytes(of: &nidLE) { msg.append(contentsOf: $0) }
        return hmacSHA256(key: ipk, data: msg)
    }
}

// MARK: - Pure-Swift NIST P-256 (secp256r1) Arithmetic for SPAKE2+

/// 256-bit unsigned integer stored in 4 little-endian 64-bit limbs (`w0` = least significant).
public struct MatterUInt256: Sendable, Equatable, Comparable {
    public var w0: UInt64
    public var w1: UInt64
    public var w2: UInt64
    public var w3: UInt64

    public static let zero = MatterUInt256(0, 0, 0, 0)
    public static let one = MatterUInt256(1, 0, 0, 0)

    /// NIST P-256 prime modulus `p = 2^256 - 2^224 + 2^192 + 2^96 - 1`
    public static let p256P = MatterUInt256(
        0xFFFF_FFFF_FFFF_FFFF,
        0x0000_0000_FFFF_FFFF,
        0x0000_0000_0000_0000,
        0xFFFF_FFFF_0000_0001
    )

    /// NIST P-256 curve order `n`
    public static let p256N = MatterUInt256(
        0xF3B9_CAC2_FC63_2551,
        0xBCE6_FAAD_A717_9E84,
        0xFFFF_FFFF_FFFF_FFFF,
        0xFFFF_FFFF_0000_0000
    )

    /// NIST P-256 curve coefficient `b`
    public static let p256B = MatterUInt256(
        0x3BCE_3C3E_27D2_604B,
        0x651D_06B0_CC53_B0F6,
        0xB3EB_BD55_7698_86BC,
        0x5AC6_35D8_AA3A_93E7
    )

    /// NIST P-256 generator `G.x`
    public static let p256Gx = MatterUInt256(
        0xF4A1_3945_D898_C296,
        0x7703_7D81_2DEB_33A0,
        0xF8BC_E6E5_63A4_40F2,
        0x6B17_D1F2_E12C_4247
    )

    /// NIST P-256 generator `G.y`
    public static let p256Gy = MatterUInt256(
        0xCBB6_4068_37BF_51F5,
        0x2BCE_3357_6B31_5ECE,
        0x8EE7_EB4A_7C0F_9E16,
        0x4FE3_42E2_FE1A_7F9B
    )

    public init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    public init?(bigEndianData data: Data) {
        guard data.count == 32 else { return nil }
        let b = Array(data)
        func u64(_ off: Int) -> UInt64 {
            var v: UInt64 = 0
            for i in 0..<8 {
                v = (v << 8) | UInt64(b[off + i])
            }
            return v
        }
        self.w3 = u64(0)
        self.w2 = u64(8)
        self.w1 = u64(16)
        self.w0 = u64(24)
    }

    public var bigEndianData: Data {
        var out = Data(capacity: 32)
        for limb in [w3, w2, w1, w0] {
            var be = limb.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        return out
    }

    public var isZero: Bool {
        w0 == 0 && w1 == 0 && w2 == 0 && w3 == 0
    }

    public func bit(at index: Int) -> Bool {
        let limb: UInt64 = switch index >> 6 {
        case 0: w0
        case 1: w1
        case 2: w2
        default: w3
        }
        return ((limb >> (index & 63)) & 1) == 1
    }

    public static func < (lhs: MatterUInt256, rhs: MatterUInt256) -> Bool {
        if lhs.w3 != rhs.w3 { return lhs.w3 < rhs.w3 }
        if lhs.w2 != rhs.w2 { return lhs.w2 < rhs.w2 }
        if lhs.w1 != rhs.w1 { return lhs.w1 < rhs.w1 }
        return lhs.w0 < rhs.w0
    }

    public static func addWithCarry(_ a: MatterUInt256, _ b: MatterUInt256) -> (MatterUInt256, Bool) {
        let (r0, c0) = a.w0.addingReportingOverflow(b.w0)
        let (t1, c1a) = a.w1.addingReportingOverflow(b.w1)
        let (r1, c1b) = t1.addingReportingOverflow(c0 ? 1 : 0)
        let c1 = c1a || c1b
        let (t2, c2a) = a.w2.addingReportingOverflow(b.w2)
        let (r2, c2b) = t2.addingReportingOverflow(c1 ? 1 : 0)
        let c2 = c2a || c2b
        let (t3, c3a) = a.w3.addingReportingOverflow(b.w3)
        let (r3, c3b) = t3.addingReportingOverflow(c2 ? 1 : 0)
        return (MatterUInt256(r0, r1, r2, r3), c3a || c3b)
    }

    public static func subWithBorrow(_ a: MatterUInt256, _ b: MatterUInt256) -> (MatterUInt256, Bool) {
        let (r0, b0) = a.w0.subtractingReportingOverflow(b.w0)
        let (t1, b1a) = a.w1.subtractingReportingOverflow(b.w1)
        let (r1, b1b) = t1.subtractingReportingOverflow(b0 ? 1 : 0)
        let b1 = b1a || b1b
        let (t2, b2a) = a.w2.subtractingReportingOverflow(b.w2)
        let (r2, b2b) = t2.subtractingReportingOverflow(b1 ? 1 : 0)
        let b2 = b2a || b2b
        let (t3, b3a) = a.w3.subtractingReportingOverflow(b.w3)
        let (r3, b3b) = t3.subtractingReportingOverflow(b2 ? 1 : 0)
        return (MatterUInt256(r0, r1, r2, r3), b3a || b3b)
    }

    // Modular arithmetic mod m (works for both P-256 field prime `p` and order `n`)
    public static func modAdd(_ a: MatterUInt256, _ b: MatterUInt256, mod m: MatterUInt256) -> MatterUInt256 {
        let (sum, carry) = addWithCarry(a, b)
        if carry || sum >= m {
            return subWithBorrow(sum, m).0
        }
        return sum
    }

    public static func modSub(_ a: MatterUInt256, _ b: MatterUInt256, mod m: MatterUInt256) -> MatterUInt256 {
        let (diff, borrow) = subWithBorrow(a, b)
        if borrow {
            return addWithCarry(diff, m).0
        }
        return diff
    }

    public static func modMul(_ a: MatterUInt256, _ b: MatterUInt256, mod m: MatterUInt256) -> MatterUInt256 {
        // Compute 512-bit product in 8 UInt64 limbs, then reduce via double-and-add?
        // Actually 256-bit shift-and-add mod m is simple, exact, and takes ~10 microseconds on Apple Silicon.
        var result = MatterUInt256.zero
        var base = a >= m ? reduceMod(a, mod: m) : a
        for i in 0..<256 {
            if b.bit(at: i) {
                result = modAdd(result, base, mod: m)
            }
            base = modAdd(base, base, mod: m)
        }
        return result
    }

    public static func reduceMod(_ a: MatterUInt256, mod m: MatterUInt256) -> MatterUInt256 {
        var x = a
        while x >= m {
            x = subWithBorrow(x, m).0
        }
        return x
    }

    /// Reduces an arbitrary-length big-endian unsigned byte array modulo `m` (used for 40-byte SPAKE2+ `w0s`/`w1s`).
    public static func reduceBigEndianBytes(_ bytes: Data, mod m: MatterUInt256) -> MatterUInt256 {
        var acc = MatterUInt256.zero
        for byte in bytes {
            for bitIdx in stride(from: 7, through: 0, by: -1) {
                acc = modAdd(acc, acc, mod: m)
                if ((byte >> bitIdx) & 1) == 1 {
                    acc = modAdd(acc, .one, mod: m)
                }
            }
        }
        return acc
    }

    /// Modular inverse via Fermat's Little Theorem (`a^(p-2) mod p`) for prime `p`.
    public static func modInversePrime(_ a: MatterUInt256, prime p: MatterUInt256) -> MatterUInt256 {
        let exp = subWithBorrow(p, MatterUInt256(2, 0, 0, 0)).0
        var result = MatterUInt256.one
        var base = a
        for i in 0..<256 {
            if exp.bit(at: i) {
                result = modMul(result, base, mod: p)
            }
            base = modMul(base, base, mod: p)
        }
        return result
    }
}

/// NIST P-256 curve point in Jacobian projective coordinates `(X, Y, Z)` where `(x, y) = (X/Z^2, Y/Z^3)`.
public struct MatterP256Point: Sendable, Equatable {
    public let x: MatterUInt256
    public let y: MatterUInt256
    public let z: MatterUInt256

    public static let infinity = MatterP256Point(x: .zero, y: .one, z: .zero)
    public static let generator = MatterP256Point(x: .p256Gx, y: .p256Gy, z: .one)

    public var isInfinity: Bool { z.isZero }

    public init(x: MatterUInt256, y: MatterUInt256, z: MatterUInt256 = .one) {
        self.x = x
        self.y = y
        self.z = z
    }

    /// Decodes a 65-byte SEC1 uncompressed P-256 point (`0x04 || X || Y`) and verifies it lies on the curve.
    public init(uncompressed: Data) throws {
        guard uncompressed.count == 65, uncompressed[0] == 0x04 else {
            throw MatterCryptoError.invalidPoint
        }
        guard let px = MatterUInt256(bigEndianData: uncompressed.subdata(in: 1..<33)),
              let py = MatterUInt256(bigEndianData: uncompressed.subdata(in: 33..<65)),
              px < .p256P, py < .p256P
        else {
            throw MatterCryptoError.invalidPoint
        }
        let pt = MatterP256Point(x: px, y: py, z: .one)
        guard pt.isOnCurve() else {
            throw MatterCryptoError.invalidPoint
        }
        self = pt
    }

    /// Verifies `y^2 == x^3 - 3x + b (mod p)` for affine point (`z == 1`).
    public func isOnCurve() -> Bool {
        guard !isInfinity else { return false }
        let p = MatterUInt256.p256P
        let (ax, ay) = toAffine()
        let lhs = MatterUInt256.modMul(ay, ay, mod: p)
        let x2 = MatterUInt256.modMul(ax, ax, mod: p)
        let x3 = MatterUInt256.modMul(x2, ax, mod: p)
        let threeX = MatterUInt256.modAdd(MatterUInt256.modAdd(ax, ax, mod: p), ax, mod: p)
        let rhs = MatterUInt256.modAdd(MatterUInt256.modSub(x3, threeX, mod: p), .p256B, mod: p)
        return lhs == rhs
    }

    public func toAffine() -> (MatterUInt256, MatterUInt256) {
        guard !isInfinity else { return (.zero, .zero) }
        if z == .one { return (x, y) }
        let p = MatterUInt256.p256P
        let zInv = MatterUInt256.modInversePrime(z, prime: p)
        let zInv2 = MatterUInt256.modMul(zInv, zInv, mod: p)
        let zInv3 = MatterUInt256.modMul(zInv2, zInv, mod: p)
        let ax = MatterUInt256.modMul(x, zInv2, mod: p)
        let ay = MatterUInt256.modMul(y, zInv3, mod: p)
        return (ax, ay)
    }

    public func encodeUncompressed() throws -> Data {
        guard !isInfinity else { throw MatterCryptoError.invalidPoint }
        let (ax, ay) = toAffine()
        var out = Data(capacity: 65)
        out.append(0x04)
        out.append(ax.bigEndianData)
        out.append(ay.bigEndianData)
        return out
    }

    public func negated() -> MatterP256Point {
        guard !isInfinity else { return .infinity }
        let negY = y.isZero ? .zero : MatterUInt256.subWithBorrow(.p256P, y).0
        return MatterP256Point(x: x, y: negY, z: z)
    }

    public func doubled() -> MatterP256Point {
        guard !isInfinity, !y.isZero else { return .infinity }
        let p = MatterUInt256.p256P
        let mul = { MatterUInt256.modMul($0, $1, mod: p) }
        let add = { MatterUInt256.modAdd($0, $1, mod: p) }
        let sub = { MatterUInt256.modSub($0, $1, mod: p) }

        // Standard Jacobian doubling for a = -3 (P-256):
        // delta = Z^2, gamma = Y^2, beta = X * gamma
        // alpha = 3 * (X - delta) * (X + delta)
        // X3 = alpha^2 - 8 * beta
        // Z3 = (Y + Z)^2 - gamma - delta
        // Y3 = alpha * (4 * beta - X3) - 8 * gamma^2
        let delta = mul(z, z)
        let gamma = mul(y, y)
        let beta = mul(x, gamma)
        let alpha = mul(MatterUInt256(3, 0, 0, 0), mul(sub(x, delta), add(x, delta)))

        let beta2 = add(beta, beta)
        let beta4 = add(beta2, beta2)
        let beta8 = add(beta4, beta4)

        let x3 = sub(mul(alpha, alpha), beta8)
        let yPlusZ = add(y, z)
        let z3 = sub(sub(mul(yPlusZ, yPlusZ), gamma), delta)

        let gamma2 = mul(gamma, gamma)
        let g2_2 = add(gamma2, gamma2)
        let g2_4 = add(g2_2, g2_2)
        let g2_8 = add(g2_4, g2_4)
        let y3 = sub(mul(alpha, sub(beta4, x3)), g2_8)

        return MatterP256Point(x: x3, y: y3, z: z3)
    }

    public func adding(_ other: MatterP256Point) -> MatterP256Point {
        if isInfinity { return other }
        if other.isInfinity { return self }

        let p = MatterUInt256.p256P
        let mul = { MatterUInt256.modMul($0, $1, mod: p) }
        let add = { MatterUInt256.modAdd($0, $1, mod: p) }
        let sub = { MatterUInt256.modSub($0, $1, mod: p) }

        let z1z1 = mul(z, z)
        let z2z2 = mul(other.z, other.z)
        let u1 = mul(x, z2z2)
        let u2 = mul(other.x, z1z1)
        let s1 = mul(y, mul(other.z, z2z2))
        let s2 = mul(other.y, mul(z, z1z1))

        let h = sub(u2, u1)
        let r = sub(s2, s1)
        if h.isZero {
            return r.isZero ? doubled() : .infinity
        }

        let hh = mul(h, h)
        let hhh = mul(h, hh)
        let v = mul(u1, hh)

        let twoV = add(v, v)
        let x3 = sub(sub(mul(r, r), hhh), twoV)
        let y3 = sub(mul(r, sub(v, x3)), mul(s1, hhh))
        let z3 = mul(mul(z, other.z), h)

        return MatterP256Point(x: x3, y: y3, z: z3)
    }

    public func scalarMul(_ scalar: MatterUInt256) -> MatterP256Point {
        var result = MatterP256Point.infinity
        var addend = self
        for i in 0..<256 {
            if scalar.bit(at: i) {
                result = result.adding(addend)
            }
            addend = addend.doubled()
        }
        return result
    }
}

// MARK: - SPAKE2+ (Matter Core Spec Section 3.10 & RFC 9383)

public struct MatterSPAKE2PVerifier: Sendable, Equatable {
    public let w0: MatterUInt256
    public let pointL: Data // 65-byte uncompressed point w1 * G
    public let salt: Data
    public let iterations: UInt32

    public init(passcode: UInt32, salt: Data, iterations: UInt32 = 2000) throws {
        guard salt.count >= 16 && salt.count <= 32 else {
            throw MatterCryptoError.invalidParameters("Salt must be 16...32 bytes")
        }
        guard iterations >= 1000 && iterations <= 100_000 else {
            throw MatterCryptoError.invalidParameters("Iterations must be 1000...100000")
        }
        var pinLE = passcode.littleEndian
        let pwData = withUnsafeBytes(of: &pinLE) { Data($0) }
        let derived = try MatterCrypto.pbkdf2HMACSHA256(password: pwData, salt: salt, iterations: iterations, length: 80)
        let w0s = derived.subdata(in: 0..<40)
        let w1s = derived.subdata(in: 40..<80)
        self.w0 = MatterUInt256.reduceBigEndianBytes(w0s, mod: .p256N)
        let w1 = MatterUInt256.reduceBigEndianBytes(w1s, mod: .p256N)
        self.pointL = try MatterP256Point.generator.scalarMul(w1).encodeUncompressed()
        self.salt = salt
        self.iterations = iterations
    }
}

public struct MatterPASESessionKeys: Sendable, Equatable {
    public let i2rKey: Data               // 16 bytes
    public let r2iKey: Data               // 16 bytes
    public let attestationChallenge: Data // 16 bytes
}

public enum MatterSPAKE2P {
    public static let contextPrefix = Data("CHIP PAKE V1 Commissioning".utf8)

    public static let pointMBytes = Data([
        0x04, 0x88, 0x6e, 0x2f, 0x97, 0xac, 0xe4, 0x6e, 0x55, 0xba, 0x9d, 0xd7, 0x24, 0x25, 0x79,
        0xf2, 0x99, 0x3b, 0x64, 0xe1, 0x6e, 0xf3, 0xdc, 0xab, 0x95, 0xaf, 0xd4, 0x97, 0x33, 0x3d,
        0x8f, 0xa1, 0x2f, 0x5f, 0xf3, 0x55, 0x16, 0x3e, 0x43, 0xce, 0x22, 0x4e, 0x0b, 0x0e, 0x65,
        0xff, 0x02, 0xac, 0x8e, 0x5c, 0x7b, 0xe0, 0x94, 0x19, 0xc7, 0x85, 0xe0, 0xca, 0x54, 0x7d,
        0x55, 0xa1, 0x2e, 0x2d, 0x20,
    ])

    public static let pointNBytes = Data([
        0x04, 0xd8, 0xbb, 0xd6, 0xc6, 0x39, 0xc6, 0x29, 0x37, 0xb0, 0x4d, 0x99, 0x7f, 0x38, 0xc3,
        0x77, 0x07, 0x19, 0xc6, 0x29, 0xd7, 0x01, 0x4d, 0x49, 0xa2, 0x4b, 0x4f, 0x98, 0xba, 0xa1,
        0x29, 0x2b, 0x49, 0x07, 0xd6, 0x0a, 0xa6, 0xbf, 0xad, 0xe4, 0x50, 0x08, 0xa6, 0x36, 0x33,
        0x7f, 0x51, 0x68, 0xc6, 0x4d, 0x9b, 0xd3, 0x60, 0x34, 0x80, 0x8c, 0xd5, 0x64, 0x49, 0x0b,
        0x1e, 0x65, 0x6e, 0xdb, 0xe7,
    ])

    public struct VerifierStepOutput: Sendable, Equatable {
        public let pB: Data       // 65 bytes
        public let cB: Data       // 32 bytes
        public let expectedCA: Data // 32 bytes
        public let ke: Data       // 16 bytes
    }

    public struct ProverState: Sendable {
        public let pA: Data
        public let x: MatterUInt256
        public let w0: MatterUInt256
        public let w1: MatterUInt256
    }

    public static func contextHash(pbkdfParamRequest: Data, pbkdfParamResponse: Data) -> Data {
        var buf = Data()
        buf.append(contextPrefix)
        buf.append(pbkdfParamRequest)
        buf.append(pbkdfParamResponse)
        return MatterCrypto.sha256(buf)
    }

    /// Generates a random non-zero P-256 scalar in `[1, n-1]`.
    public static func randomScalar() -> MatterUInt256 {
        while true {
            let bytes = MatterCrypto.randomBytes(40)
            let s = MatterUInt256.reduceBigEndianBytes(bytes, mod: .p256N)
            if !s.isZero { return s }
        }
    }

    /// Responder (Commissionee / Verifier) computation on receiving `Pake1(pA)`.
    public static func verifierRespond(
        contextHash: Data,
        verifier: MatterSPAKE2PVerifier,
        pABytes: Data,
        yScalar: MatterUInt256? = nil
    ) throws -> VerifierStepOutput {
        let pointX = try MatterP256Point(uncompressed: pABytes)
        let pointM = try MatterP256Point(uncompressed: pointMBytes)
        let pointN = try MatterP256Point(uncompressed: pointNBytes)
        let pointL = try MatterP256Point(uncompressed: verifier.pointL)

        let y = yScalar ?? randomScalar()
        // Y = y*G + w0*N
        let pointY = MatterP256Point.generator.scalarMul(y)
            .adding(pointN.scalarMul(verifier.w0))
        let pBBytes = try pointY.encodeUncompressed()

        // Z = y*(X - w0*M), V = y*L
        let xMinusW0M = pointX.adding(pointM.scalarMul(verifier.w0).negated())
        let pointZ = xMinusW0M.scalarMul(y)
        let pointV = pointL.scalarMul(y)

        let (ke, cA, cB) = try deriveTranscriptKeys(
            contextHash: contextHash,
            pA: pABytes,
            pB: pBBytes,
            zBytes: try pointZ.encodeUncompressed(),
            vBytes: try pointV.encodeUncompressed(),
            w0Bytes: verifier.w0.bigEndianData
        )
        return VerifierStepOutput(pB: pBBytes, cB: cB, expectedCA: cA, ke: ke)
    }

    /// Initiator (Commissioner / Prover) step 1: generate `pA = x*G + w0*M`.
    public static func proverStart(
        passcode: UInt32,
        salt: Data,
        iterations: UInt32,
        xScalar: MatterUInt256? = nil
    ) throws -> ProverState {
        var pinLE = passcode.littleEndian
        let pwData = withUnsafeBytes(of: &pinLE) { Data($0) }
        let derived = try MatterCrypto.pbkdf2HMACSHA256(password: pwData, salt: salt, iterations: iterations, length: 80)
        let w0 = MatterUInt256.reduceBigEndianBytes(derived.subdata(in: 0..<40), mod: .p256N)
        let w1 = MatterUInt256.reduceBigEndianBytes(derived.subdata(in: 40..<80), mod: .p256N)

        let x = xScalar ?? randomScalar()
        let pointM = try MatterP256Point(uncompressed: pointMBytes)
        let pointX = MatterP256Point.generator.scalarMul(x).adding(pointM.scalarMul(w0))
        return ProverState(pA: try pointX.encodeUncompressed(), x: x, w0: w0, w1: w1)
    }

    /// Initiator (Commissioner / Prover) step 2: verify `cB` and compute `cA` and `Ke`.
    public static func proverFinish(
        contextHash: Data,
        state: ProverState,
        pBBytes: Data,
        receivedCB: Data
    ) throws -> (cA: Data, ke: Data) {
        let pointY = try MatterP256Point(uncompressed: pBBytes)
        let pointN = try MatterP256Point(uncompressed: pointNBytes)

        let yMinusW0N = pointY.adding(pointN.scalarMul(state.w0).negated())
        let pointZ = yMinusW0N.scalarMul(state.x)
        let pointV = yMinusW0N.scalarMul(state.w1)

        let (ke, cA, expectedCB) = try deriveTranscriptKeys(
            contextHash: contextHash,
            pA: state.pA,
            pB: pBBytes,
            zBytes: try pointZ.encodeUncompressed(),
            vBytes: try pointV.encodeUncompressed(),
            w0Bytes: state.w0.bigEndianData
        )
        guard constantTimeEqual(expectedCB, receivedCB) else {
            throw MatterCryptoError.authenticationFailed
        }
        return (cA, ke)
    }

    /// Derives Matter PASE session keys (`I2RKey || R2IKey || AttestationChallenge`) from `Ke`.
    public static func deriveSessionKeys(ke: Data) -> MatterPASESessionKeys {
        let out = MatterCrypto.hkdfSHA256(
            ikm: ke,
            salt: Data(),
            info: Data("SessionKeys".utf8),
            length: 48
        )
        return MatterPASESessionKeys(
            i2rKey: out.subdata(in: 0..<16),
            r2iKey: out.subdata(in: 16..<32),
            attestationChallenge: out.subdata(in: 32..<48)
        )
    }

    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    private static func deriveTranscriptKeys(
        contextHash: Data,
        pA: Data,
        pB: Data,
        zBytes: Data,
        vBytes: Data,
        w0Bytes: Data
    ) throws -> (ke: Data, cA: Data, cB: Data) {
        var tt = Data()
        func appendItem(_ d: Data) {
            var lenLE = UInt64(d.count).littleEndian
            withUnsafeBytes(of: &lenLE) { tt.append(contentsOf: $0) }
            tt.append(d)
        }
        appendItem(contextHash)
        appendItem(Data()) // idProver = ""
        appendItem(Data()) // idVerifier = ""
        appendItem(pointMBytes)
        appendItem(pointNBytes)
        appendItem(pA)
        appendItem(pB)
        appendItem(zBytes)
        appendItem(vBytes)
        appendItem(w0Bytes)

        let ttHash = MatterCrypto.sha256(tt)
        let ka = ttHash.subdata(in: 0..<16)
        let ke = ttHash.subdata(in: 16..<32)

        let confirmKeys = MatterCrypto.hkdfSHA256(
            ikm: ka,
            salt: Data(),
            info: Data("ConfirmationKeys".utf8),
            length: 32
        )
        let kcA = confirmKeys.subdata(in: 0..<16)
        let kcB = confirmKeys.subdata(in: 16..<32)

        let cA = MatterCrypto.hmacSHA256(key: kcA, data: pB)
        let cB = MatterCrypto.hmacSHA256(key: kcB, data: pA)
        return (ke, cA, cB)
    }
}
