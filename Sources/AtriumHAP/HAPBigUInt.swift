import Foundation

/// Minimal, zero-dependency unsigned arbitrary-precision integer built for 3072-bit SRP-6a
/// modular exponentiation in Apple HomeKit Pair-Setup.
///
/// Internally stores base-2^32 limbs in little-endian order (least-significant limb at index 0),
/// using `UInt64` intermediates for overflow-free multiplication and division.
public struct HAPBigUInt: Sendable, Equatable, Comparable {
    /// Little-endian 32-bit limbs with no trailing zero limbs (zero is represented as `[]`).
    private var limbs: [UInt32]

    public static let zero = HAPBigUInt(limbs: [])
    public static let one = HAPBigUInt(limbs: [1])

    private init(limbs: [UInt32]) {
        var trimmed = limbs
        while trimmed.last == 0 {
            trimmed.removeLast()
        }
        self.limbs = trimmed
    }

    public init(_ value: UInt64) {
        if value == 0 {
            self.limbs = []
        } else {
            let lo = UInt32(truncatingIfNeeded: value)
            let hi = UInt32(truncatingIfNeeded: value >> 32)
            self.limbs = hi == 0 ? [lo] : [lo, hi]
        }
    }

    /// Parses an unsigned big-endian byte sequence.
    public init(bigEndianData data: Data) {
        let trimmed = data.drop(while: { $0 == 0 })
        guard !trimmed.isEmpty else {
            self.init(limbs: [])
            return
        }

        let bytes = Array(trimmed)
        let limbCount = (bytes.count + 3) / 4
        var result = [UInt32](repeating: 0, count: limbCount)

        for (revIndex, byte) in bytes.reversed().enumerated() {
            let limbIdx = revIndex / 4
            let shift = (revIndex % 4) * 8
            result[limbIdx] |= UInt32(byte) << shift
        }
        self.init(limbs: result)
    }

    /// Parses an unsigned hexadecimal string (whitespace/newlines ignored).
    public init?(hexString: String) {
        let clean = hexString.filter { !$0.isWhitespace }
        guard !clean.isEmpty else {
            self = .zero
            return
        }
        let padded = clean.count.isMultiple(of: 2) ? clean : "0" + clean
        var data = Data(capacity: padded.count / 2)
        var idx = padded.startIndex
        while idx < padded.endIndex {
            let next = padded.index(idx, offsetBy: 2)
            guard let byte = UInt8(padded[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        self.init(bigEndianData: data)
    }

    public var isZero: Bool { limbs.isEmpty }

    public var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    /// Returns minimal big-endian byte representation (empty data for 0, or `[0]` when `nonEmpty: true`).
    public func toBigEndianData(minLength: Int = 0) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(max(minLength, limbs.count * 4))

        for limb in limbs.reversed() {
            bytes.append(UInt8((limb >> 24) & 0xFF))
            bytes.append(UInt8((limb >> 16) & 0xFF))
            bytes.append(UInt8((limb >> 8) & 0xFF))
            bytes.append(UInt8(limb & 0xFF))
        }

        // Strip leading zeros
        var firstNonZero = 0
        while firstNonZero < bytes.count && bytes[firstNonZero] == 0 {
            firstNonZero += 1
        }
        let minimal = Array(bytes[firstNonZero...])

        if minimal.count >= minLength {
            return Data(minimal)
        }
        return Data(repeating: 0, count: minLength - minimal.count) + Data(minimal)
    }

    // MARK: - Comparison

    public static func < (lhs: HAPBigUInt, rhs: HAPBigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    // MARK: - Arithmetic

    public static func + (lhs: HAPBigUInt, rhs: HAPBigUInt) -> HAPBigUInt {
        let count = max(lhs.limbs.count, rhs.limbs.count)
        var result = [UInt32](repeating: 0, count: count)
        var carry: UInt64 = 0

        for i in 0..<count {
            let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            result[i] = UInt32(truncatingIfNeeded: sum)
            carry = sum >> 32
        }
        if carry > 0 {
            result.append(UInt32(carry))
        }
        return HAPBigUInt(limbs: result)
    }

    /// Computes `lhs - rhs` assuming `lhs >= rhs`.
    public static func - (lhs: HAPBigUInt, rhs: HAPBigUInt) -> HAPBigUInt {
        precondition(lhs >= rhs, "HAPBigUInt underflow")
        var result = lhs.limbs
        var borrow: Int64 = 0

        for i in 0..<result.count {
            let a = Int64(result[i])
            let b = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = a - b - borrow
            if diff < 0 {
                diff += (1 << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            result[i] = UInt32(diff)
        }
        return HAPBigUInt(limbs: result)
    }

    public static func * (lhs: HAPBigUInt, rhs: HAPBigUInt) -> HAPBigUInt {
        guard !lhs.isZero && !rhs.isZero else { return .zero }
        var result = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)

        for i in 0..<lhs.limbs.count {
            let a = UInt64(lhs.limbs[i])
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let prod = a * UInt64(rhs.limbs[j]) + UInt64(result[i + j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: prod)
                carry = prod >> 32
            }
            result[i + rhs.limbs.count] = UInt32(truncatingIfNeeded: UInt64(result[i + rhs.limbs.count]) + carry)
        }
        return HAPBigUInt(limbs: result)
    }

    /// Computes `(quotient, remainder)` using Knuth Algorithm D (base 2^32).
    public func quotientAndRemainder(dividingBy divisor: HAPBigUInt) -> (quotient: HAPBigUInt, remainder: HAPBigUInt) {
        precondition(!divisor.isZero, "Division by zero")
        if self < divisor {
            return (.zero, self)
        }
        if divisor.limbs.count == 1 {
            return divideBySingleLimb(divisor.limbs[0])
        }

        // Knuth Algorithm D
        let n = divisor.limbs.count
        let m = limbs.count - n

        // Normalize so MSB of divisor's top limb is 1
        let shift = divisor.limbs[n - 1].leadingZeroBitCount
        let v = shiftLeftLimbs(divisor.limbs, by: shift)
        var u = shiftLeftLimbs(limbs, by: shift)
        if u.count == limbs.count {
            u.append(0)
        }

        let base: UInt64 = 1 << 32
        let vTop = UInt64(v[n - 1])
        let vNext = UInt64(v[n - 2])
        var q = [UInt32](repeating: 0, count: m + 1)

        for j in stride(from: m, through: 0, by: -1) {
            let uHigh = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
            var qHat = uHigh / vTop
            var rHat = uHigh % vTop

            while qHat >= base || qHat * vNext > (rHat << 32) | UInt64(u[j + n - 2]) {
                qHat -= 1
                rHat += vTop
                if rHat >= base { break }
            }

            // Multiply and subtract qHat * v from u[j ... j+n]
            var borrow: Int64 = 0
            var mulCarry: UInt64 = 0
            for i in 0..<n {
                let p = qHat * UInt64(v[i]) + mulCarry
                mulCarry = p >> 32
                let pLo = Int64(p & 0xFFFF_FFFF)
                let diff = Int64(u[j + i]) - pLo - borrow
                if diff < 0 {
                    u[j + i] = UInt32(truncatingIfNeeded: diff + Int64(base))
                    borrow = 1
                } else {
                    u[j + i] = UInt32(diff)
                    borrow = 0
                }
            }
            let topDiff = Int64(u[j + n]) - Int64(mulCarry) - borrow
            if topDiff < 0 {
                // qHat was 1 too large — add back v
                qHat -= 1
                var addCarry: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[j + i]) + UInt64(v[i]) + addCarry
                    u[j + i] = UInt32(truncatingIfNeeded: sum)
                    addCarry = sum >> 32
                }
                u[j + n] = UInt32(truncatingIfNeeded: Int64(u[j + n]) + Int64(addCarry) - Int64(mulCarry) - borrow + Int64(base))
            } else {
                u[j + n] = UInt32(topDiff)
            }

            q[j] = UInt32(qHat)
        }

        let remLimbs = shiftRightLimbs(Array(u[0..<n]), by: shift)
        return (HAPBigUInt(limbs: q), HAPBigUInt(limbs: remLimbs))
    }

    public static func % (lhs: HAPBigUInt, rhs: HAPBigUInt) -> HAPBigUInt {
        lhs.quotientAndRemainder(dividingBy: rhs).remainder
    }

    /// Computes `(self ^ exponent) mod modulus`.
    /// Uses Montgomery CIOS multiplication when `modulus` is odd (e.g., RFC 5054 SRP prime N),
    /// eliminating expensive multi-limb division from the inner squaring loop.
    public func power(_ exponent: HAPBigUInt, modulus: HAPBigUInt) -> HAPBigUInt {
        precondition(!modulus.isZero, "Modulus must be non-zero")
        if modulus == .one { return .zero }
        if exponent.isZero { return .one }

        if (modulus.limbs[0] & 1) == 1 {
            return powerMontgomery(exponent: exponent, modulus: modulus)
        }

        var result = HAPBigUInt.one
        var base = self % modulus

        for limbIndex in 0..<exponent.limbs.count {
            let limb = exponent.limbs[limbIndex]
            let bitsInLimb = (limbIndex == exponent.limbs.count - 1) ? (32 - limb.leadingZeroBitCount) : 32
            for bit in 0..<bitsInLimb {
                if ((limb >> bit) & 1) == 1 {
                    result = (result * base) % modulus
                }
                base = (base * base) % modulus
            }
        }
        return result
    }

    // MARK: - Montgomery CIOS Modular Exponentiation (base 2^32)

    private func powerMontgomery(exponent: HAPBigUInt, modulus: HAPBigUInt) -> HAPBigUInt {
        let mod = modulus.limbs
        let n = mod.count

        // Compute n0Inv = -mod[0]^{-1} mod 2^32 using Newton's method (5 iterations).
        var inv: UInt32 = 1
        let m0 = mod[0]
        for _ in 0..<5 {
            inv = inv &* (2 &- m0 &* inv)
        }
        let n0Inv: UInt32 = 0 &- inv

        // R = 2^(32*n), compute R^2 mod N to convert into Montgomery domain.
        var r2Limbs = [UInt32](repeating: 0, count: 2 * n + 1)
        r2Limbs[2 * n] = 1
        let r2ModN = (HAPBigUInt(limbs: r2Limbs) % modulus).paddedLimbs(to: n)

        let baseMod = (self % modulus).paddedLimbs(to: n)
        var baseMont = montgomeryMultiply(baseMod, r2ModN, mod: mod, n0Inv: n0Inv)
        var oneLimbs = [UInt32](repeating: 0, count: n)
        oneLimbs[0] = 1
        var accMont = montgomeryMultiply(oneLimbs, r2ModN, mod: mod, n0Inv: n0Inv)

        for limbIndex in 0..<exponent.limbs.count {
            let limb = exponent.limbs[limbIndex]
            let bitsInLimb = (limbIndex == exponent.limbs.count - 1) ? (32 - limb.leadingZeroBitCount) : 32
            for bit in 0..<bitsInLimb {
                if ((limb >> bit) & 1) == 1 {
                    accMont = montgomeryMultiply(accMont, baseMont, mod: mod, n0Inv: n0Inv)
                }
                baseMont = montgomeryMultiply(baseMont, baseMont, mod: mod, n0Inv: n0Inv)
            }
        }

        // Convert back from Montgomery domain: accMont * 1 * R^{-1} mod N
        let finalLimbs = montgomeryMultiply(accMont, oneLimbs, mod: mod, n0Inv: n0Inv)
        return HAPBigUInt(limbs: finalLimbs)
    }

    private func paddedLimbs(to count: Int) -> [UInt32] {
        if limbs.count >= count { return Array(limbs.prefix(count)) }
        return limbs + [UInt32](repeating: 0, count: count - limbs.count)
    }

    private func montgomeryMultiply(_ a: [UInt32], _ b: [UInt32], mod: [UInt32], n0Inv: UInt32) -> [UInt32] {
        let n = mod.count
        var t = [UInt32](repeating: 0, count: n + 2)

        for i in 0..<n {
            let ai = UInt64(a[i])
            var carry: UInt64 = 0
            for j in 0..<n {
                let sum = UInt64(t[j]) + ai * UInt64(b[j]) + carry
                t[j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            let sumTop = UInt64(t[n]) + carry
            t[n] = UInt32(truncatingIfNeeded: sumTop)
            t[n + 1] = UInt32(truncatingIfNeeded: UInt64(t[n + 1]) + (sumTop >> 32))

            let m = UInt64(t[0] &* n0Inv)
            let first = UInt64(t[0]) + m * UInt64(mod[0])
            carry = first >> 32

            for j in 1..<n {
                let sum = UInt64(t[j]) + m * UInt64(mod[j]) + carry
                t[j - 1] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            let sumHigh = UInt64(t[n]) + carry
            t[n - 1] = UInt32(truncatingIfNeeded: sumHigh)
            t[n] = t[n + 1] &+ UInt32(truncatingIfNeeded: sumHigh >> 32)
            t[n + 1] = 0
        }

        // Conditional final subtraction if t >= mod
        var needsSub = t[n] != 0
        if !needsSub {
            for i in stride(from: n - 1, through: 0, by: -1) {
                if t[i] != mod[i] {
                    needsSub = t[i] > mod[i]
                    break
                }
                if i == 0 { needsSub = true } // t == mod
            }
        }

        var result = [UInt32](repeating: 0, count: n)
        if needsSub {
            var borrow: Int64 = 0
            for i in 0..<n {
                let diff = Int64(t[i]) - Int64(mod[i]) - borrow
                if diff < 0 {
                    result[i] = UInt32(truncatingIfNeeded: diff + (1 << 32))
                    borrow = 1
                } else {
                    result[i] = UInt32(diff)
                    borrow = 0
                }
            }
        } else {
            for i in 0..<n {
                result[i] = t[i]
            }
        }
        return result
    }

    // MARK: - Helpers

    private func divideBySingleLimb(_ d: UInt32) -> (HAPBigUInt, HAPBigUInt) {
        let div = UInt64(d)
        var q = [UInt32](repeating: 0, count: limbs.count)
        var rem: UInt64 = 0
        for i in stride(from: limbs.count - 1, through: 0, by: -1) {
            let cur = (rem << 32) | UInt64(limbs[i])
            q[i] = UInt32(cur / div)
            rem = cur % div
        }
        return (HAPBigUInt(limbs: q), HAPBigUInt(rem))
    }

    private func shiftLeftLimbs(_ input: [UInt32], by bits: Int) -> [UInt32] {
        guard bits > 0 else { return input }
        var out = [UInt32](repeating: 0, count: input.count)
        var carry: UInt32 = 0
        let inv = 32 - bits
        for i in 0..<input.count {
            out[i] = (input[i] << bits) | carry
            carry = input[i] >> inv
        }
        if carry != 0 {
            out.append(carry)
        }
        return out
    }

    private func shiftRightLimbs(_ input: [UInt32], by bits: Int) -> [UInt32] {
        guard bits > 0 else { return input }
        var out = [UInt32](repeating: 0, count: input.count)
        var carry: UInt32 = 0
        let inv = 32 - bits
        for i in stride(from: input.count - 1, through: 0, by: -1) {
            out[i] = (input[i] >> bits) | carry
            carry = input[i] << inv
        }
        return out
    }
}
