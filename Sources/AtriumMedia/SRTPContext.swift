import CommonCrypto
import Foundation

/// Pure-Swift RFC 3711 SRTP / SRTCP (`AES_CM_128_HMAC_SHA1_80`) implementation using Apple's
/// native `CommonCrypto` framework (zero external dependencies).
public struct SRTPContext: Sendable {
    public enum SRTPError: Error, Sendable, Equatable {
        case invalidMasterKeyLength
        case invalidMasterSaltLength
        case invalidPacket
        case authenticationFailed
        case cryptoFailure(Int32)
    }

    public let srtpEncryptKey: Data // 16 bytes (k_e)
    public let srtpAuthKey: Data    // 20 bytes (k_a)
    public let srtpSaltKey: Data    // 14 bytes (k_s)

    public let srtcpEncryptKey: Data // 16 bytes
    public let srtcpAuthKey: Data    // 20 bytes
    public let srtcpSaltKey: Data    // 14 bytes

    private var roc: UInt32 = 0
    private var lastSeq: UInt16?
    private var srtcpIndex: UInt32 = 0

    public init(masterKey: Data, masterSalt: Data) throws {
        guard masterKey.count == 16 else { throw SRTPError.invalidMasterKeyLength }
        guard masterSalt.count == 14 else { throw SRTPError.invalidMasterSaltLength }

        self.srtpEncryptKey = try Self.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x00, outputLength: 16)
        self.srtpAuthKey = try Self.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x01, outputLength: 20)
        self.srtpSaltKey = try Self.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x02, outputLength: 14)

        self.srtcpEncryptKey = try Self.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x03, outputLength: 16)
        self.srtcpAuthKey = try Self.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x04, outputLength: 20)
        self.srtcpSaltKey = try Self.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x05, outputLength: 14)
    }

    /// Protects an outbound RTP packet (header + plaintext payload) into an SRTP packet
    /// (`header || encrypted_payload || 10-byte HMAC-SHA1-80 tag`).
    public mutating func protectRTP(_ rtpPacket: Data) throws -> Data {
        guard rtpPacket.count >= 12 else { throw SRTPError.invalidPacket }
        let start = rtpPacket.startIndex
        let csrcCount = Int(rtpPacket[start] & 0x0F)
        let hasExtension = (rtpPacket[start] & 0x10) != 0

        var headerLen = 12 + csrcCount * 4
        guard rtpPacket.count >= headerLen else { throw SRTPError.invalidPacket }
        if hasExtension {
            guard rtpPacket.count >= headerLen + 4 else { throw SRTPError.invalidPacket }
            let extWords = (Int(rtpPacket[start + headerLen + 2]) << 8) | Int(rtpPacket[start + headerLen + 3])
            headerLen += 4 + extWords * 4
            guard rtpPacket.count >= headerLen else { throw SRTPError.invalidPacket }
        }

        let seq = (UInt16(rtpPacket[start + 2]) << 8) | UInt16(rtpPacket[start + 3])
        let ssrc =
            (UInt32(rtpPacket[start + 8]) << 24)
            | (UInt32(rtpPacket[start + 9]) << 16)
            | (UInt32(rtpPacket[start + 10]) << 8)
            | UInt32(rtpPacket[start + 11])

        // Update Rollover Counter (ROC) on 16-bit sequence wrap-around.
        if let prev = lastSeq, seq < prev, (prev - seq) > 0x8000 {
            roc &+= 1
        }
        lastSeq = seq

        let header = Data(rtpPacket[start..<(start + headerLen)])
        let payload = Data(rtpPacket[(start + headerLen)..<rtpPacket.endIndex])

        let iv = makeSRTPIV(salt: srtpSaltKey, ssrc: ssrc, roc: roc, seq: seq)
        let encryptedPayload = try Self.aesCTR(input: payload, key: srtpEncryptKey, iv: iv)

        var out = Data(capacity: header.count + encryptedPayload.count + 10)
        out.append(header)
        out.append(encryptedPayload)

        var rocBE = roc.bigEndian
        var authInput = out
        withUnsafeBytes(of: &rocBE) { authInput.append(contentsOf: $0) }
        let tag = hmacSHA1_80(key: srtpAuthKey, data: authInput)
        out.append(tag)
        return out
    }

    /// Verifies and decrypts an inbound SRTP packet (`header || encrypted_payload || 10B tag`)
    /// into a plaintext RTP packet (`header || plaintext_payload`).
    public mutating func unprotectRTP(_ srtpPacket: Data) throws -> Data {
        guard srtpPacket.count >= 12 + 10 else { throw SRTPError.invalidPacket }
        let start = srtpPacket.startIndex
        let tagStart = srtpPacket.index(srtpPacket.endIndex, offsetBy: -10)
        let authPortion = Data(srtpPacket[start..<tagStart])
        let receivedTag = Data(srtpPacket[tagStart..<srtpPacket.endIndex])

        let csrcCount = Int(authPortion[0] & 0x0F)
        let hasExtension = (authPortion[0] & 0x10) != 0
        var headerLen = 12 + csrcCount * 4
        guard authPortion.count >= headerLen else { throw SRTPError.invalidPacket }
        if hasExtension {
            guard authPortion.count >= headerLen + 4 else { throw SRTPError.invalidPacket }
            let extWords = (Int(authPortion[headerLen + 2]) << 8) | Int(authPortion[headerLen + 3])
            headerLen += 4 + extWords * 4
            guard authPortion.count >= headerLen else { throw SRTPError.invalidPacket }
        }

        let seq = (UInt16(authPortion[2]) << 8) | UInt16(authPortion[3])
        let ssrc =
            (UInt32(authPortion[8]) << 24)
            | (UInt32(authPortion[9]) << 16)
            | (UInt32(authPortion[10]) << 8)
            | UInt32(authPortion[11])

        // Estimate ROC for this packet (handling wrap-around and minor reordering)
        var estimatedROC = roc
        if let prev = lastSeq {
            if seq < prev && (prev - seq) > 0x8000 {
                estimatedROC &+= 1
            } else if seq > prev && (seq - prev) > 0x8000 && roc > 0 {
                estimatedROC &-= 1
            }
        }

        var rocBE = estimatedROC.bigEndian
        var authInput = authPortion
        withUnsafeBytes(of: &rocBE) { authInput.append(contentsOf: $0) }
        let expectedTag = hmacSHA1_80(key: srtpAuthKey, data: authInput)

        // Constant-time tag comparison
        var diff: UInt8 = 0
        for (a, b) in zip(expectedTag, receivedTag) { diff |= (a ^ b) }
        guard diff == 0 else {
            throw SRTPError.authenticationFailed
        }

        // Advance receiver state after authentication succeeds
        if let prev = lastSeq {
            if estimatedROC > roc || (estimatedROC == roc && seq > prev) {
                roc = estimatedROC
                lastSeq = seq
            }
        } else {
            roc = estimatedROC
            lastSeq = seq
        }

        let header = Data(authPortion[0..<headerLen])
        let encryptedPayload = Data(authPortion[headerLen..<authPortion.count])
        let iv = makeSRTPIV(salt: srtpSaltKey, ssrc: ssrc, roc: estimatedROC, seq: seq)
        // AES-CTR decryption is identical to encryption
        let plainPayload = try Self.aesCTR(input: encryptedPayload, key: srtpEncryptKey, iv: iv)

        var rtp = Data(capacity: header.count + plainPayload.count)
        rtp.append(header)
        rtp.append(plainPayload)
        return rtp
    }

    /// Protects an outbound RTCP packet (e.g., Sender Report) into an SRTCP packet
    /// (`8-byte header || encrypted_body || 4-byte E|index || 10-byte HMAC-SHA1-80 tag`).
    public mutating func protectRTCP(_ rtcpPacket: Data) throws -> Data {
        guard rtcpPacket.count >= 8 else { throw SRTPError.invalidPacket }
        let start = rtcpPacket.startIndex
        let ssrc =
            (UInt32(rtcpPacket[start + 4]) << 24)
            | (UInt32(rtcpPacket[start + 5]) << 16)
            | (UInt32(rtcpPacket[start + 6]) << 8)
            | UInt32(rtcpPacket[start + 7])

        let index = srtcpIndex & 0x7FFF_FFFF
        srtcpIndex = (srtcpIndex &+ 1) & 0x7FFF_FFFF

        let header = Data(rtcpPacket[start..<(start + 8)])
        let body = Data(rtcpPacket[(start + 8)..<rtcpPacket.endIndex])

        let iv = makeSRTCPIV(salt: srtcpSaltKey, ssrc: ssrc, index: index)
        let encryptedBody = try Self.aesCTR(input: body, key: srtcpEncryptKey, iv: iv)

        var eAndIndexBE = (0x8000_0000 | index).bigEndian
        var authPortion = Data(capacity: header.count + encryptedBody.count + 4)
        authPortion.append(header)
        authPortion.append(encryptedBody)
        withUnsafeBytes(of: &eAndIndexBE) { authPortion.append(contentsOf: $0) }

        let tag = hmacSHA1_80(key: srtcpAuthKey, data: authPortion)
        var out = Data(capacity: authPortion.count + 10)
        out.append(authPortion)
        out.append(tag)
        return out
    }

    /// Builds an RFC 3550 RTCP Sender Report (PT=200, 28 bytes) to keep HomeKit streams alive.
    public static func makeRTCPSenderReport(
        ssrc: UInt32,
        rtpTimestamp: UInt32,
        packetCount: UInt32,
        octetCount: UInt32,
        date: Date = Date()
    ) -> Data {
        // NTP epoch is 1900-01-01; Unix epoch offset is 2,208,988,800 seconds.
        let ntpEpochOffset: Double = 2_208_988_800.0
        let unixSeconds = date.timeIntervalSince1970
        let ntpTotal = unixSeconds + ntpEpochOffset
        let ntpSec = UInt32(floor(ntpTotal))
        let ntpFrac = UInt32((ntpTotal - floor(ntpTotal)) * Double(UInt64(1) << 32))

        var out = Data(capacity: 28)
        out.append(0x80) // V=2, P=0, RC=0
        out.append(200)  // PT=SR (200)
        out.append(contentsOf: [0x00, 0x06]) // length = 6 (28 bytes total)

        func appendBE(_ val: UInt32) {
            var be = val.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        appendBE(ssrc)
        appendBE(ntpSec)
        appendBE(ntpFrac)
        appendBE(rtpTimestamp)
        appendBE(packetCount)
        appendBE(octetCount)
        return out
    }

    // MARK: - RFC 3711 Key Derivation & Primitives

    /// RFC 3711 §4.3.1 AES-CM PRF key derivation (kdr = 0).
    public static func deriveKey(
        masterKey: Data,
        masterSalt: Data,
        label: UInt8,
        outputLength: Int
    ) throws -> Data {
        // IV = (master_salt << 16) XOR (label << 64)
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<14 {
            iv[i] = masterSalt[masterSalt.startIndex + i]
        }
        iv[7] ^= label
        // Bytes 14..15 remain 0x00 (block counter starts at 0)
        let zeros = Data(repeating: 0, count: outputLength)
        return try aesCTR(input: zeros, key: masterKey, iv: Data(iv))
    }

    private func makeSRTPIV(salt: Data, ssrc: UInt32, roc: UInt32, seq: UInt16) -> Data {
        // RFC 3711 §4.1.1:
        // IV = (k_s * 2^16) XOR (SSRC * 2^64) XOR (ROC * 2^32) XOR (SEQ * 2^16)
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<14 {
            iv[i] = salt[salt.startIndex + i]
        }
        // SSRC occupies bytes 4..7
        iv[4] ^= UInt8((ssrc >> 24) & 0xFF)
        iv[5] ^= UInt8((ssrc >> 16) & 0xFF)
        iv[6] ^= UInt8((ssrc >> 8) & 0xFF)
        iv[7] ^= UInt8(ssrc & 0xFF)
        // ROC occupies bytes 8..11
        iv[8] ^= UInt8((roc >> 24) & 0xFF)
        iv[9] ^= UInt8((roc >> 16) & 0xFF)
        iv[10] ^= UInt8((roc >> 8) & 0xFF)
        iv[11] ^= UInt8(roc & 0xFF)
        // SEQ occupies bytes 12..13
        iv[12] ^= UInt8((seq >> 8) & 0xFF)
        iv[13] ^= UInt8(seq & 0xFF)
        return Data(iv)
    }

    private func makeSRTCPIV(salt: Data, ssrc: UInt32, index: UInt32) -> Data {
        // RFC 3711 §4.1.1 for SRTCP:
        // IV = (k_s * 2^16) XOR (SSRC * 2^64) XOR (srtcp_index * 2^16)
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<14 {
            iv[i] = salt[salt.startIndex + i]
        }
        iv[4] ^= UInt8((ssrc >> 24) & 0xFF)
        iv[5] ^= UInt8((ssrc >> 16) & 0xFF)
        iv[6] ^= UInt8((ssrc >> 8) & 0xFF)
        iv[7] ^= UInt8(ssrc & 0xFF)
        // 31-bit index occupies bytes 10..13
        iv[10] ^= UInt8((index >> 24) & 0xFF)
        iv[11] ^= UInt8((index >> 16) & 0xFF)
        iv[12] ^= UInt8((index >> 8) & 0xFF)
        iv[13] ^= UInt8(index & 0xFF)
        return Data(iv)
    }

    private static func aesCTR(input: Data, key: Data, iv: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }

        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptor else {
            throw SRTPError.cryptoFailure(createStatus)
        }
        defer { CCCryptorRelease(cryptor) }

        var output = Data(count: input.count)
        var moved = 0
        let updateStatus = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    input.count,
                    outPtr.baseAddress,
                    outPtr.count,
                    &moved
                )
            }
        }
        guard updateStatus == kCCSuccess else {
            throw SRTPError.cryptoFailure(updateStatus)
        }
        output.count = moved
        return output
    }

    private func hmacSHA1_80(key: Data, data: Data) -> Data {
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        key.withUnsafeBytes { keyPtr in
            data.withUnsafeBytes { dataPtr in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA1),
                    keyPtr.baseAddress,
                    key.count,
                    dataPtr.baseAddress,
                    data.count,
                    &mac
                )
            }
        }
        return Data(mac.prefix(10))
    }
}
