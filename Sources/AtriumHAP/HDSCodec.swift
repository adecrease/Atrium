import CryptoKit
import Foundation

/// Errors thrown while encoding, decoding, or decrypting HomeKit Data Stream (HDS) frames.
public enum HDSError: Error, Sendable, Equatable {
    case invalidKeyLength
    case invalidSaltLength
    case invalidFrameHeader
    case truncatedData
    case invalidValueTag(UInt8)
    case invalidMessage(String)
    case decryptionFailed
}

/// Typed value carried in HomeKit Data Stream (HDS) binary headers and message bodies.
public enum HDSValue: Sendable, Equatable {
    case bool(Bool)
    case null
    case uuid(UUID)
    case int(Int64)
    case float(Double)
    case string(String)
    case data(Data)
    case array([HDSValue])
    case dictionary([String: HDSValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int64? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var dataValue: Data? {
        if case .data(let d) = self { return d }
        return nil
    }

    public var dictionaryValue: [String: HDSValue]? {
        if case .dictionary(let d) = self { return d }
        return nil
    }

    public subscript(_ key: String) -> HDSValue? {
        dictionaryValue?[key]
    }
}

/// Binary encoder/decoder for Apple's HomeKit Data Stream (HDS) value format.
public enum HDSValueCodec {
    public static func encode(_ value: HDSValue) -> Data {
        var bytes: [UInt8] = []
        encodeValue(value, into: &bytes)
        return Data(bytes)
    }

    public static func decode(_ data: Data) throws -> HDSValue {
        var decoder = Decoder(bytes: Array(data))
        let value = try decoder.readValue()
        guard decoder.offset == decoder.bytes.count else {
            throw HDSError.invalidMessage("Trailing bytes after HDS value")
        }
        return value
    }

    private static func encodeValue(_ value: HDSValue, into out: inout [UInt8]) {
        switch value {
        case .bool(true):
            out.append(0x01)
        case .bool(false):
            out.append(0x02)
        case .null:
            out.append(0x04)
        case .uuid(let uuid):
            out.append(0x05)
            withUnsafeBytes(of: uuid.uuid) { out.append(contentsOf: $0) }
        case .int(let v):
            if v == -1 {
                out.append(0x07)
            } else if v >= 0 && v <= 39 {
                out.append(UInt8(0x08 + v))
            } else if v >= Int64(Int8.min) && v <= Int64(Int8.max) {
                out.append(0x30)
                out.append(UInt8(bitPattern: Int8(v)))
            } else if v >= Int64(Int16.min) && v <= Int64(Int16.max) {
                out.append(0x31)
                appendLE(Int16(v), to: &out)
            } else if v >= Int64(Int32.min) && v <= Int64(Int32.max) {
                out.append(0x32)
                appendLE(Int32(v), to: &out)
            } else {
                out.append(0x33)
                appendLE(v, to: &out)
            }
        case .float(let d):
            out.append(0x36)
            appendLE(d.bitPattern, to: &out)
        case .string(let s):
            let utf8 = Array(s.utf8)
            if utf8.count <= 0x20 {
                out.append(UInt8(0x40 + utf8.count))
            } else if utf8.count <= Int(UInt8.max) {
                out.append(0x61)
                out.append(UInt8(utf8.count))
            } else if utf8.count <= Int(UInt16.max) {
                out.append(0x62)
                appendLE(UInt16(utf8.count), to: &out)
            } else {
                out.append(0x63)
                appendLE(UInt32(utf8.count), to: &out)
            }
            out.append(contentsOf: utf8)
        case .data(let d):
            if d.count <= 0x20 {
                out.append(UInt8(0x70 + d.count))
            } else if d.count <= Int(UInt8.max) {
                out.append(0x91)
                out.append(UInt8(d.count))
            } else if d.count <= Int(UInt16.max) {
                out.append(0x92)
                appendLE(UInt16(d.count), to: &out)
            } else {
                out.append(0x93)
                appendLE(UInt32(d.count), to: &out)
            }
            out.append(contentsOf: d)
        case .array(let items):
            if items.count <= 0x0E {
                out.append(UInt8(0xD0 + items.count))
                for item in items { encodeValue(item, into: &out) }
            } else {
                out.append(0xDF)
                for item in items { encodeValue(item, into: &out) }
                out.append(0x03) // terminator
            }
        case .dictionary(let dict):
            let sorted = dict.sorted { $0.key < $1.key }
            if sorted.count <= 0x0E {
                out.append(UInt8(0xE0 + sorted.count))
                for (k, v) in sorted {
                    encodeValue(.string(k), into: &out)
                    encodeValue(v, into: &out)
                }
            } else {
                out.append(0xEF)
                for (k, v) in sorted {
                    encodeValue(.string(k), into: &out)
                    encodeValue(v, into: &out)
                }
                out.append(0x03) // terminator
            }
        }
    }

    private static func appendLE<T: FixedWidthInteger>(_ val: T, to out: inout [UInt8]) {
        var le = val.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    private struct Decoder {
        let bytes: [UInt8]
        var offset: Int = 0
        var history: [HDSValue] = []

        mutating func readValue() throws -> HDSValue {
            let tag = try readByte()
            switch tag {
            case 0x01: return .bool(true)
            case 0x02: return .bool(false)
            case 0x04: return .null
            case 0x05:
                let raw = try readBytes(16)
                let uuid = UUID(uuid: (
                    raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                    raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15]
                ))
                return track(.uuid(uuid))
            case 0x06:
                // Date (Float64 seconds since 2001-01-01)
                let bits = try readLE(UInt64.self)
                return track(.float(Double(bitPattern: bits)))
            case 0x07: return .int(-1)
            case 0x08...0x2F: return .int(Int64(tag - 0x08))
            case 0x30: return track(.int(Int64(Int8(bitPattern: try readByte()))))
            case 0x31: return track(.int(Int64(try readLE(Int16.self))))
            case 0x32: return track(.int(Int64(try readLE(Int32.self))))
            case 0x33: return track(.int(try readLE(Int64.self)))
            case 0x35:
                let bits = try readLE(UInt32.self)
                return track(.float(Double(Float(bitPattern: bits))))
            case 0x36:
                let bits = try readLE(UInt64.self)
                return track(.float(Double(bitPattern: bits)))

            case 0x40...0x60:
                return try readString(length: Int(tag - 0x40))
            case 0x61:
                return try readString(length: Int(try readByte()))
            case 0x62:
                return try readString(length: Int(try readLE(UInt16.self)))
            case 0x63:
                return try readString(length: Int(try readLE(UInt32.self)))
            case 0x64:
                return try readString(length: Int(try readLE(UInt64.self)))
            case 0x6F:
                var buf: [UInt8] = []
                while true {
                    let b = try readByte()
                    if b == 0 { break }
                    buf.append(b)
                }
                guard let s = String(bytes: buf, encoding: .utf8) else {
                    throw HDSError.invalidMessage("Invalid UTF-8 in null-terminated HDS string")
                }
                return track(.string(s))

            case 0x70...0x90:
                return track(.data(Data(try readBytes(Int(tag - 0x70)))))
            case 0x91:
                return track(.data(Data(try readBytes(Int(try readByte())))))
            case 0x92:
                return track(.data(Data(try readBytes(Int(try readLE(UInt16.self))))))
            case 0x93:
                return track(.data(Data(try readBytes(Int(try readLE(UInt32.self))))))
            case 0x94:
                return track(.data(Data(try readBytes(Int(try readLE(UInt64.self))))))
            case 0x9F:
                var buf: [UInt8] = []
                while true {
                    let b = try readByte()
                    if b == 0x03 { break }
                    buf.append(b)
                }
                return track(.data(Data(buf)))

            case 0xA0...0xCF:
                // Compression back-reference into previously decoded values
                let idx = Int(tag - 0xA0)
                guard idx < history.count else {
                    throw HDSError.invalidMessage("HDS back-reference \(idx) out of range")
                }
                return history[idx]

            case 0xD0...0xDE:
                let count = Int(tag - 0xD0)
                var items: [HDSValue] = []
                items.reserveCapacity(count)
                for _ in 0..<count { items.append(try readValue()) }
                return .array(items)
            case 0xDF:
                var items: [HDSValue] = []
                while offset < bytes.count && bytes[offset] != 0x03 {
                    items.append(try readValue())
                }
                _ = try readByte() // consume 0x03 terminator
                return .array(items)

            case 0xE0...0xEE:
                let count = Int(tag - 0xE0)
                var dict: [String: HDSValue] = [:]
                for _ in 0..<count {
                    guard case .string(let k) = try readValue() else {
                        throw HDSError.invalidMessage("HDS dictionary key is not a string")
                    }
                    dict[k] = try readValue()
                }
                return .dictionary(dict)
            case 0xEF:
                var dict: [String: HDSValue] = [:]
                while offset < bytes.count && bytes[offset] != 0x03 {
                    guard case .string(let k) = try readValue() else {
                        throw HDSError.invalidMessage("HDS dictionary key is not a string")
                    }
                    dict[k] = try readValue()
                }
                _ = try readByte() // consume 0x03 terminator
                return .dictionary(dict)

            default:
                throw HDSError.invalidValueTag(tag)
            }
        }

        private mutating func track(_ val: HDSValue) -> HDSValue {
            if history.count < 48 {
                history.append(val)
            }
            return val
        }

        private mutating func readString(length: Int) throws -> HDSValue {
            let raw = try readBytes(length)
            guard let str = String(bytes: raw, encoding: .utf8) else {
                throw HDSError.invalidMessage("Invalid UTF-8 string")
            }
            return track(.string(str))
        }

        private mutating func readByte() throws -> UInt8 {
            guard offset < bytes.count else { throw HDSError.truncatedData }
            defer { offset += 1 }
            return bytes[offset]
        }

        private mutating func readBytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, offset + count <= bytes.count else { throw HDSError.truncatedData }
            defer { offset += count }
            return Array(bytes[offset..<(offset + count)])
        }

        private mutating func readLE<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            let raw = try readBytes(size)
            var value: T = 0
            for (i, byte) in raw.enumerated() {
                value |= T(byte) << (i * 8)
            }
            return value
        }
    }
}

/// Decoded HDS message envelope (`[1-byte headerLength][headerDict][bodyDict]`).
public struct HDSMessage: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case event
        case request(id: Int64)
        case response(id: Int64, status: Int64)
    }

    public let kind: Kind
    public let protocolName: String
    public let topic: String
    public let body: [String: HDSValue]

    public init(kind: Kind, protocolName: String, topic: String, body: [String: HDSValue] = [:]) {
        self.kind = kind
        self.protocolName = protocolName
        self.topic = topic
        self.body = body
    }

    public func encode() -> Data {
        var headerDict: [String: HDSValue] = [
            "protocol": .string(protocolName),
        ]
        switch kind {
        case .event:
            headerDict["event"] = .string(topic)
        case .request(let id):
            headerDict["request"] = .string(topic)
            headerDict["id"] = .int(id)
        case .response(let id, let status):
            headerDict["response"] = .string(topic)
            headerDict["id"] = .int(id)
            headerDict["status"] = .int(status)
        }

        let headerBytes = HDSValueCodec.encode(.dictionary(headerDict))
        let bodyBytes = HDSValueCodec.encode(.dictionary(body))

        var out = Data(capacity: 1 + headerBytes.count + bodyBytes.count)
        out.append(UInt8(headerBytes.count))
        out.append(headerBytes)
        out.append(bodyBytes)
        return out
    }

    public static func decode(_ payload: Data) throws -> HDSMessage {
        guard !payload.isEmpty else { throw HDSError.truncatedData }
        let start = payload.startIndex
        let headerLen = Int(payload[start])
        guard payload.count >= 1 + headerLen else { throw HDSError.truncatedData }

        let headerData = Data(payload[(start + 1)..<(start + 1 + headerLen)])
        let bodyData = Data(payload[(start + 1 + headerLen)..<payload.endIndex])

        guard case .dictionary(let header) = try HDSValueCodec.decode(headerData),
              let proto = header["protocol"]?.stringValue
        else {
            throw HDSError.invalidMessage("Missing protocol in HDS header")
        }

        let bodyDict: [String: HDSValue]
        if bodyData.isEmpty {
            bodyDict = [:]
        } else if case .dictionary(let d) = try HDSValueCodec.decode(bodyData) {
            bodyDict = d
        } else {
            throw HDSError.invalidMessage("HDS body is not a dictionary")
        }

        if let topic = header["event"]?.stringValue {
            return HDSMessage(kind: .event, protocolName: proto, topic: topic, body: bodyDict)
        }
        if let topic = header["request"]?.stringValue, let id = header["id"]?.intValue {
            return HDSMessage(kind: .request(id: id), protocolName: proto, topic: topic, body: bodyDict)
        }
        if let topic = header["response"]?.stringValue, let id = header["id"]?.intValue {
            let status = header["status"]?.intValue ?? 0
            return HDSMessage(kind: .response(id: id, status: status), protocolName: proto, topic: topic, body: bodyDict)
        }

        throw HDSError.invalidMessage("Unrecognized HDS header kind")
    }
}

/// HKDF-SHA512 derived encryption keys for a single HDS TCP session.
public struct HDSKeyMaterial: Sendable, Equatable {
    /// Key used by accessory to ENCRYPT outbound frames (`HDS-Read-Encryption-Key`).
    public let accessoryToControllerKey: Data
    /// Key used by accessory to DECRYPT inbound frames (`HDS-Write-Encryption-Key`).
    public let controllerToAccessoryKey: Data

    public init(
        hapSharedSecret: Data,
        controllerKeySalt: Data,
        accessoryKeySalt: Data
    ) throws {
        guard hapSharedSecret.count == 32 else { throw HDSError.invalidKeyLength }
        guard controllerKeySalt.count == 32, accessoryKeySalt.count == 32 else {
            throw HDSError.invalidSaltLength
        }

        let salt = controllerKeySalt + accessoryKeySalt
        let a2c = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: hapSharedSecret),
            salt: salt,
            info: Data("HDS-Read-Encryption-Key".utf8),
            outputByteCount: 32
        )
        let c2a = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: hapSharedSecret),
            salt: salt,
            info: Data("HDS-Write-Encryption-Key".utf8),
            outputByteCount: 32
        )
        self.accessoryToControllerKey = a2c.withUnsafeBytes { Data($0) }
        self.controllerToAccessoryKey = c2a.withUnsafeBytes { Data($0) }
    }
}

/// HDS encrypted frame codec (`[0x01][3-byte BE plaintext length]` AAD + ChaCha20-Poly1305 + 16B tag).
public enum HDSFrameCodec {
    public static let payloadType: UInt8 = 0x01
    public static let tagLength = 16

    public struct RawFrame: Sendable, Equatable {
        public let payloadType: UInt8
        public let header: Data
        public let ciphertextAndTag: Data
    }

    public static func encodeFrame(plaintext: Data, key: Data, counter: UInt64) throws -> Data {
        let len = plaintext.count
        guard len <= 0x00FF_FFFF else { throw HDSError.invalidFrameHeader }
        let header = Data([
            payloadType,
            UInt8((len >> 16) & 0xFF),
            UInt8((len >> 8) & 0xFF),
            UInt8(len & 0xFF),
        ])
        let nonce = try HAPCrypto.hapNonce(counter: counter)
        let sealed = try HAPCrypto.sealChaChaPoly(plaintext: plaintext, key: key, nonce: nonce, authenticating: header)
        return header + sealed
    }

    public static func decodeFrame(_ frame: RawFrame, key: Data, counter: UInt64) throws -> Data {
        let nonce = try HAPCrypto.hapNonce(counter: counter)
        do {
            return try HAPCrypto.openChaChaPoly(
                combinedCiphertextAndTag: frame.ciphertextAndTag,
                key: key,
                nonce: nonce,
                authenticating: frame.header
            )
        } catch {
            throw HDSError.decryptionFailed
        }
    }
}

/// Incremental TCP buffer splitting incoming HDS bytes into complete `HDSFrameCodec.RawFrame`s.
public struct HDSFrameBuffer: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    public mutating func nextFrame() throws -> HDSFrameCodec.RawFrame? {
        guard buffer.count >= 4 else { return nil }
        let s = buffer.startIndex
        let payloadType = buffer[s]
        let payloadLen = (Int(buffer[s + 1]) << 16) | (Int(buffer[s + 2]) << 8) | Int(buffer[s + 3])
        let totalNeeded = 4 + payloadLen + HDSFrameCodec.tagLength
        guard buffer.count >= totalNeeded else { return nil }

        let header = Data(buffer[s..<(s + 4)])
        let bodyAndTag = Data(buffer[(s + 4)..<(s + totalNeeded)])
        buffer.removeFirst(totalNeeded)
        if buffer.isEmpty {
            if buffer.startIndex > 0 {
                buffer = Data()
            }
        } else if buffer.startIndex >= 65_536 {
            buffer = Data(buffer)
        }
        return HDSFrameCodec.RawFrame(payloadType: payloadType, header: header, ciphertextAndTag: bodyAndTag)
    }
}
