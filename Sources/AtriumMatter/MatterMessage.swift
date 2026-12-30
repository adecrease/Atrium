import Foundation

// MARK: - Matter Message Layer & Protocol Layer Framing (Matter Core Spec Section 4.4)

public enum MatterProtocolID: UInt16, Sendable, Equatable {
    case secureChannel = 0x0000
    case interactionModel = 0x0001
}

public enum MatterSecureChannelOpcode: UInt8, Sendable, Equatable {
    case msgCounterSyncReq = 0x00
    case msgCounterSyncResp = 0x01
    case mrpStandaloneAck = 0x10
    case pbkdfParamRequest = 0x20
    case pbkdfParamResponse = 0x21
    case pasePake1 = 0x22
    case pasePake2 = 0x23
    case pasePake3 = 0x24
    case caseSigma1 = 0x30
    case caseSigma2 = 0x31
    case caseSigma3 = 0x32
    case caseSigma2Resume = 0x33
    case statusReport = 0x40
    case checkIn = 0x50
}

public enum MatterIMOpcode: UInt8, Sendable, Equatable {
    case statusResponse = 0x01
    case readRequest = 0x02
    case subscribeRequest = 0x03
    case subscribeResponse = 0x04
    case reportData = 0x05
    case writeRequest = 0x06
    case writeResponse = 0x07
    case invokeRequest = 0x08
    case invokeResponse = 0x09
    case timedRequest = 0x0A
}

public enum MatterIMStatusCode: UInt8, Sendable, Equatable {
    case success = 0x00
    case failure = 0x01
    case invalidSubscription = 0x7D
    case unsupportedAccess = 0x7E
    case unsupportedEndpoint = 0x7F
    case invalidAction = 0x80
    case unsupportedCommand = 0x81
    case invalidCommand = 0x85
    case unsupportedAttribute = 0x86
    case constraintError = 0x87
    case unsupportedWrite = 0x88
    case resourceExhausted = 0x89
    case notFound = 0x8B
    case unreportableAttribute = 0x8C
    case invalidDataType = 0x8D
    case unsupportedRead = 0x8F
    case dataVersionMismatch = 0x92
    case timeout = 0x94
    case busy = 0x9C
    case unsupportedCluster = 0xC3
    case needsTimedInteraction = 0xC6
    case failSafeRequired = 0xCA
    case invalidInState = 0xCB
}

public struct MatterMessageFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let destNodeID = MatterMessageFlags(rawValue: 0x01)
    public static let destGroupID = MatterMessageFlags(rawValue: 0x02)
    public static let sourceNodeID = MatterMessageFlags(rawValue: 0x04)
}

public struct MatterSecurityFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let groupSession = MatterSecurityFlags(rawValue: 0x01)
    public static let messageExtensions = MatterSecurityFlags(rawValue: 0x20)
    public static let controlMessage = MatterSecurityFlags(rawValue: 0x40)
    public static let privacy = MatterSecurityFlags(rawValue: 0x80)
}

public struct MatterExchangeFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let initiator = MatterExchangeFlags(rawValue: 0x01)
    public static let acknowledgement = MatterExchangeFlags(rawValue: 0x02)
    public static let reliable = MatterExchangeFlags(rawValue: 0x04)
    public static let securedExtensions = MatterExchangeFlags(rawValue: 0x08)
    public static let vendorID = MatterExchangeFlags(rawValue: 0x10)
}

public enum MatterFramingError: Error, Sendable, Equatable, LocalizedError {
    case truncatedPacket
    case unsupportedFlags
    case decryptionFailed

    public var errorDescription: String? {
        switch self {
        case .truncatedPacket: return "Truncated Matter packet"
        case .unsupportedFlags: return "Unsupported Matter packet flags"
        case .decryptionFailed: return "Matter packet AES-CCM decryption failed"
        }
    }
}

/// Unencrypted Matter Message Header (also used as AAD for AES-128-CCM).
public struct MatterPlainHeader: Sendable, Equatable {
    public var flags: MatterMessageFlags
    public var sessionID: UInt16
    public var securityFlags: MatterSecurityFlags
    public var messageCounter: UInt32
    public var sourceNodeID: UInt64?
    public var destNodeID: UInt64?
    public var destGroupID: UInt16?

    public var isEncrypted: Bool {
        sessionID != 0 || securityFlags.contains(.groupSession)
    }

    public init(
        sessionID: UInt16 = 0,
        securityFlags: MatterSecurityFlags = [],
        messageCounter: UInt32 = 0,
        sourceNodeID: UInt64? = nil,
        destNodeID: UInt64? = nil,
        destGroupID: UInt16? = nil
    ) {
        var f: MatterMessageFlags = []
        if sourceNodeID != nil { f.insert(.sourceNodeID) }
        if destNodeID != nil { f.insert(.destNodeID) }
        else if destGroupID != nil { f.insert(.destGroupID) }
        self.flags = f
        self.sessionID = sessionID
        self.securityFlags = securityFlags
        self.messageCounter = messageCounter
        self.sourceNodeID = sourceNodeID
        self.destNodeID = destNodeID
        self.destGroupID = destGroupID
    }

    public func encode() -> Data {
        var f = flags
        if sourceNodeID != nil { f.insert(.sourceNodeID) } else { f.remove(.sourceNodeID) }
        if destNodeID != nil {
            f.insert(.destNodeID)
            f.remove(.destGroupID)
        } else if destGroupID != nil {
            f.insert(.destGroupID)
            f.remove(.destNodeID)
        }

        var out = Data(capacity: 16)
        out.append(f.rawValue)
        appendLE(sessionID, to: &out)
        out.append(securityFlags.rawValue)
        appendLE(messageCounter, to: &out)
        if let src = sourceNodeID {
            appendLE(src, to: &out)
        }
        if let dst = destNodeID {
            appendLE(dst, to: &out)
        } else if let grp = destGroupID {
            appendLE(grp, to: &out)
        }
        return out
    }

    public static func decode(from data: Data) throws -> (header: MatterPlainHeader, headerLength: Int) {
        let b = Array(data)
        guard b.count >= 8 else { throw MatterFramingError.truncatedPacket }
        let flags = MatterMessageFlags(rawValue: b[0])
        let sessionID = UInt16(b[1]) | (UInt16(b[2]) << 8)
        let secFlags = MatterSecurityFlags(rawValue: b[3])
        let msgCounter = readUInt32LE(b, at: 4)
        var off = 8

        var srcNode: UInt64?
        if flags.contains(.sourceNodeID) {
            guard off + 8 <= b.count else { throw MatterFramingError.truncatedPacket }
            srcNode = readUInt64LE(b, at: off)
            off += 8
        }

        var dstNode: UInt64?
        var dstGroup: UInt16?
        let dsiz = flags.rawValue & 0x03
        if dsiz == 0x01 {
            guard off + 8 <= b.count else { throw MatterFramingError.truncatedPacket }
            dstNode = readUInt64LE(b, at: off)
            off += 8
        } else if dsiz == 0x02 {
            guard off + 2 <= b.count else { throw MatterFramingError.truncatedPacket }
            dstGroup = UInt16(b[off]) | (UInt16(b[off + 1]) << 8)
            off += 2
        }

        // Skip Message Extensions if present (2-byte length prefix + bytes)
        if secFlags.contains(.messageExtensions) {
            guard off + 2 <= b.count else { throw MatterFramingError.truncatedPacket }
            let extLen = Int(UInt16(b[off]) | (UInt16(b[off + 1]) << 8))
            off += 2
            guard off + extLen <= b.count else { throw MatterFramingError.truncatedPacket }
            off += extLen
        }

        let header = MatterPlainHeader(
            sessionID: sessionID,
            securityFlags: secFlags,
            messageCounter: msgCounter,
            sourceNodeID: srcNode,
            destNodeID: dstNode,
            destGroupID: dstGroup
        )
        return (header, off)
    }

    /// Builds the 13-byte AES-128-CCM nonce: `secFlags(1) || msgCounter_LE(4) || sourceNodeID_LE(8)`.
    public func makeNonce(effectiveSourceNodeID: UInt64) -> Data {
        var nonce = Data(capacity: 13)
        nonce.append(securityFlags.rawValue)
        appendLE(messageCounter, to: &nonce)
        appendLE(effectiveSourceNodeID, to: &nonce)
        return nonce
    }
}

/// Encrypted (or plaintext when unsecured) Matter Protocol Header inside the message payload.
public struct MatterProtocolHeader: Sendable, Equatable {
    public var exchangeFlags: MatterExchangeFlags
    public var opcode: UInt8
    public var exchangeID: UInt16
    public var protocolID: UInt16
    public var vendorID: UInt16?
    public var ackMessageCounter: UInt32?

    public init(
        exchangeFlags: MatterExchangeFlags = [],
        opcode: UInt8,
        exchangeID: UInt16,
        protocolID: UInt16,
        vendorID: UInt16? = nil,
        ackMessageCounter: UInt32? = nil
    ) {
        var flags = exchangeFlags
        if vendorID != nil { flags.insert(.vendorID) } else { flags.remove(.vendorID) }
        if ackMessageCounter != nil { flags.insert(.acknowledgement) } else { flags.remove(.acknowledgement) }
        self.exchangeFlags = flags
        self.opcode = opcode
        self.exchangeID = exchangeID
        self.protocolID = protocolID
        self.vendorID = vendorID
        self.ackMessageCounter = ackMessageCounter
    }

    public func encode() -> Data {
        var flags = exchangeFlags
        if vendorID != nil { flags.insert(.vendorID) } else { flags.remove(.vendorID) }
        if ackMessageCounter != nil { flags.insert(.acknowledgement) } else { flags.remove(.acknowledgement) }

        var out = Data(capacity: 12)
        out.append(flags.rawValue)
        out.append(opcode)
        appendLE(exchangeID, to: &out)
        appendLE(protocolID, to: &out)
        if let vid = vendorID {
            appendLE(vid, to: &out)
        }
        if let ack = ackMessageCounter {
            appendLE(ack, to: &out)
        }
        return out
    }

    public static func decode(from data: Data) throws -> (header: MatterProtocolHeader, payload: Data) {
        let b = Array(data)
        guard b.count >= 6 else { throw MatterFramingError.truncatedPacket }
        let flags = MatterExchangeFlags(rawValue: b[0])
        let opcode = b[1]
        let exchangeID = UInt16(b[2]) | (UInt16(b[3]) << 8)
        let protocolID = UInt16(b[4]) | (UInt16(b[5]) << 8)
        var off = 6

        var vendorID: UInt16?
        if flags.contains(.vendorID) {
            guard off + 2 <= b.count else { throw MatterFramingError.truncatedPacket }
            vendorID = UInt16(b[off]) | (UInt16(b[off + 1]) << 8)
            off += 2
        }

        var ackCounter: UInt32?
        if flags.contains(.acknowledgement) {
            guard off + 4 <= b.count else { throw MatterFramingError.truncatedPacket }
            ackCounter = readUInt32LE(b, at: off)
            off += 4
        }

        if flags.contains(.securedExtensions) {
            guard off + 2 <= b.count else { throw MatterFramingError.truncatedPacket }
            let extLen = Int(UInt16(b[off]) | (UInt16(b[off + 1]) << 8))
            off += 2
            guard off + extLen <= b.count else { throw MatterFramingError.truncatedPacket }
            off += extLen
        }

        let header = MatterProtocolHeader(
            exchangeFlags: flags,
            opcode: opcode,
            exchangeID: exchangeID,
            protocolID: protocolID,
            vendorID: vendorID,
            ackMessageCounter: ackCounter
        )
        return (header, Data(b[off..<b.count]))
    }
}

/// Complete decoded Matter packet (Plain Header + Protocol Header + Application Payload).
public struct MatterPacket: Sendable, Equatable {
    public let plainHeader: MatterPlainHeader
    public let protocolHeader: MatterProtocolHeader
    public let payload: Data

    public init(
        plainHeader: MatterPlainHeader,
        protocolHeader: MatterProtocolHeader,
        payload: Data
    ) {
        self.plainHeader = plainHeader
        self.protocolHeader = protocolHeader
        self.payload = payload
    }

    public func encode(encryptionKey: Data? = nil, localNodeID: UInt64 = 0) throws -> Data {
        let aad = plainHeader.encode()
        var inner = protocolHeader.encode()
        inner.append(payload)

        if let key = encryptionKey, plainHeader.isEncrypted {
            let nonce = plainHeader.makeNonce(effectiveSourceNodeID: plainHeader.sourceNodeID ?? localNodeID)
            let sealed = try MatterAESCCM.seal(plaintext: inner, key: key, nonce: nonce, aad: aad)
            return aad + sealed
        } else {
            return aad + inner
        }
    }

    public static func decode(
        _ rawData: Data,
        decryptionKeyForSession: (UInt16) -> (key: Data, peerNodeID: UInt64)?
    ) throws -> MatterPacket {
        let (plainHeader, headerLen) = try MatterPlainHeader.decode(from: rawData)
        let aad = rawData.subdata(in: 0..<headerLen)
        let body = rawData.subdata(in: headerLen..<rawData.count)

        let innerPlaintext: Data
        if plainHeader.isEncrypted {
            guard let sessionInfo = decryptionKeyForSession(plainHeader.sessionID) else {
                throw MatterFramingError.decryptionFailed
            }
            let nonce = plainHeader.makeNonce(effectiveSourceNodeID: plainHeader.sourceNodeID ?? sessionInfo.peerNodeID)
            do {
                innerPlaintext = try MatterAESCCM.open(
                    ciphertextAndTag: body,
                    key: sessionInfo.key,
                    nonce: nonce,
                    aad: aad
                )
            } catch {
                throw MatterFramingError.decryptionFailed
            }
        } else {
            innerPlaintext = body
        }

        let (protoHeader, payload) = try MatterProtocolHeader.decode(from: innerPlaintext)
        return MatterPacket(plainHeader: plainHeader, protocolHeader: protoHeader, payload: payload)
    }
}

// MARK: - Secure Channel StatusReport (Opcode 0x40)

public enum MatterGeneralStatusCode: UInt16, Sendable, Equatable {
    case success = 0
    case failure = 1
    case badPrecondition = 2
    case outOfRange = 3
    case badRequest = 4
    case unsupported = 5
    case unexpected = 6
    case resourceExhausted = 7
    case busy = 8
    case timeout = 9
    case invalidArgument = 12
    case notFound = 13
    case alreadyExists = 14
    case permissionDenied = 15
}

public enum MatterSCStatusCode: UInt16, Sendable, Equatable {
    case sessionEstablishmentSuccess = 0
    case noSharedTrustRoots = 1
    case invalidParameter = 2
    case closeSession = 3
    case busy = 4
}

public struct MatterStatusReport: Sendable, Equatable {
    public let generalCode: UInt16
    public let protocolID: UInt32
    public let protocolCode: UInt16
    public let protocolData: Data

    public init(
        generalCode: MatterGeneralStatusCode,
        protocolID: UInt32 = UInt32(MatterProtocolID.secureChannel.rawValue),
        protocolCode: MatterSCStatusCode,
        protocolData: Data = Data()
    ) {
        self.generalCode = generalCode.rawValue
        self.protocolID = protocolID
        self.protocolCode = protocolCode.rawValue
        self.protocolData = protocolData
    }

    public init(generalCode: UInt16, protocolID: UInt32, protocolCode: UInt16, protocolData: Data = Data()) {
        self.generalCode = generalCode
        self.protocolID = protocolID
        self.protocolCode = protocolCode
        self.protocolData = protocolData
    }

    public func encode() -> Data {
        var out = Data(capacity: 8 + protocolData.count)
        appendLE(generalCode, to: &out)
        appendLE(protocolID, to: &out)
        appendLE(protocolCode, to: &out)
        out.append(protocolData)
        return out
    }

    public static func decode(_ data: Data) -> MatterStatusReport? {
        let b = Array(data)
        guard b.count >= 8 else { return nil }
        let g = UInt16(b[0]) | (UInt16(b[1]) << 8)
        let p = readUInt32LE(b, at: 2)
        let c = UInt16(b[6]) | (UInt16(b[7]) << 8)
        return MatterStatusReport(
            generalCode: g,
            protocolID: p,
            protocolCode: c,
            protocolData: Data(b[8..<b.count])
        )
    }

    public static let sessionEstablishmentSuccess = MatterStatusReport(
        generalCode: .success,
        protocolCode: .sessionEstablishmentSuccess
    )

    public static let invalidParameter = MatterStatusReport(
        generalCode: .failure,
        protocolCode: .invalidParameter
    )

    public static let noSharedTrustRoots = MatterStatusReport(
        generalCode: .failure,
        protocolCode: .noSharedTrustRoots
    )

    public static let closeSession = MatterStatusReport(
        generalCode: .success,
        protocolCode: .closeSession
    )
}

// MARK: - Little-Endian Helpers

private func appendLE(_ v: UInt16, to data: inout Data) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func appendLE(_ v: UInt32, to data: inout Data) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func appendLE(_ v: UInt64, to data: inout Data) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func readUInt32LE(_ b: [UInt8], at off: Int) -> UInt32 {
    UInt32(b[off])
        | (UInt32(b[off + 1]) << 8)
        | (UInt32(b[off + 2]) << 16)
        | (UInt32(b[off + 3]) << 24)
}

private func readUInt64LE(_ b: [UInt8], at off: Int) -> UInt64 {
    let lo = UInt64(readUInt32LE(b, at: off))
    let hi = UInt64(readUInt32LE(b, at: off + 4))
    return lo | (hi << 32)
}
