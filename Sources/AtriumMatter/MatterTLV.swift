import Foundation

// MARK: - Matter TLV (Tag-Length-Value) Specification Codec (Matter Core Spec Appendix A)

public enum MatterTLVError: Error, Sendable, Equatable, LocalizedError {
    case unexpectedEOF
    case invalidControlByte(UInt8)
    case invalidUTF8
    case unexpectedEndOfContainer
    case missingEndOfContainer
    case typeMismatch(String)
    case depthLimitExceeded

    public var errorDescription: String? {
        switch self {
        case .unexpectedEOF: return "Unexpected end of Matter TLV buffer"
        case .invalidControlByte(let b): return String(format: "Invalid Matter TLV control byte 0x%02X", b)
        case .invalidUTF8: return "Invalid UTF-8 string in Matter TLV"
        case .unexpectedEndOfContainer: return "Unexpected EndOfContainer in Matter TLV"
        case .missingEndOfContainer: return "Missing EndOfContainer in Matter TLV"
        case .typeMismatch(let msg): return "Matter TLV type mismatch: \(msg)"
        case .depthLimitExceeded: return "Matter TLV nesting depth exceeded"
        }
    }
}

/// Tag attached to a Matter TLV element.
public enum MatterTLVTag: Sendable, Equatable, Hashable {
    case anonymous
    case context(UInt8)
    case commonProfile2(UInt16)
    case commonProfile4(UInt32)
    case implicitProfile2(UInt16)
    case implicitProfile4(UInt32)
    case fullyQualified6(vendorID: UInt16, profile: UInt16, tag: UInt16)
    case fullyQualified8(vendorID: UInt16, profile: UInt16, tag: UInt32)

    public var contextTag: UInt8? {
        if case .context(let t) = self { return t }
        return nil
    }
}

/// Decoded Matter TLV element pairing a tag with its typed value.
public struct MatterTLVElement: Sendable, Equatable {
    public let tag: MatterTLVTag
    public let value: MatterTLVValue

    public init(tag: MatterTLVTag = .anonymous, value: MatterTLVValue) {
        self.tag = tag
        self.value = value
    }
}

/// Matter TLV value tree supporting all Matter Core Specification Appendix A primitive & container types.
public indirect enum MatterTLVValue: Sendable, Equatable {
    case signedInt(Int64)
    case unsignedInt(UInt64)
    case bool(Bool)
    case float32(Float)
    case float64(Double)
    case utf8(String)
    case bytes(Data)
    case null
    case structure([MatterTLVElement])
    case array([MatterTLVElement])
    case list([MatterTLVElement])

    // MARK: - Convenience Accessors

    public var uint64Value: UInt64? {
        switch self {
        case .unsignedInt(let v): return v
        case .signedInt(let v) where v >= 0: return UInt64(v)
        default: return nil
        }
    }

    public var uint32Value: UInt32? {
        guard let v = uint64Value, v <= UInt64(UInt32.max) else { return nil }
        return UInt32(v)
    }

    public var uint16Value: UInt16? {
        guard let v = uint64Value, v <= UInt64(UInt16.max) else { return nil }
        return UInt16(v)
    }

    public var uint8Value: UInt8? {
        guard let v = uint64Value, v <= UInt64(UInt8.max) else { return nil }
        return UInt8(v)
    }

    public var int64Value: Int64? {
        switch self {
        case .signedInt(let v): return v
        case .unsignedInt(let v) where v <= UInt64(Int64.max): return Int64(v)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var stringValue: String? {
        if case .utf8(let s) = self { return s }
        return nil
    }

    public var bytesValue: Data? {
        if case .bytes(let d) = self { return d }
        return nil
    }

    public var elements: [MatterTLVElement]? {
        switch self {
        case .structure(let els), .array(let els), .list(let els):
            return els
        default:
            return nil
        }
    }

    /// Looks up the first child element matching a 1-byte context tag inside a structure or list.
    public subscript(contextTag: UInt8) -> MatterTLVValue? {
        guard let elements else { return nil }
        return elements.first(where: { $0.tag == .context(contextTag) })?.value
    }

    /// Returns all child elements matching a 1-byte context tag inside a structure or list.
    public func all(contextTag: UInt8) -> [MatterTLVValue] {
        guard let elements else { return [] }
        return elements.filter { $0.tag == .context(contextTag) }.map(\.value)
    }
}

// MARK: - Matter TLV Encoder

public struct MatterTLVWriter: Sendable {
    public private(set) var data = Data()

    public init() {}

    public static func encode(_ element: MatterTLVElement) -> Data {
        var writer = MatterTLVWriter()
        writer.write(element)
        return writer.data
    }

    public static func encode(_ value: MatterTLVValue, tag: MatterTLVTag = .anonymous) -> Data {
        encode(MatterTLVElement(tag: tag, value: value))
    }

    public mutating func write(_ element: MatterTLVElement) {
        write(element.value, tag: element.tag)
    }

    public mutating func write(_ value: MatterTLVValue, tag: MatterTLVTag = .anonymous) {
        switch value {
        case .signedInt(let v):
            if v >= Int64(Int8.min) && v <= Int64(Int8.max) {
                writeControlAndTag(valueType: 0x00, tag: tag)
                data.append(UInt8(bitPattern: Int8(v)))
            } else if v >= Int64(Int16.min) && v <= Int64(Int16.max) {
                writeControlAndTag(valueType: 0x01, tag: tag)
                appendLE(UInt16(bitPattern: Int16(v)))
            } else if v >= Int64(Int32.min) && v <= Int64(Int32.max) {
                writeControlAndTag(valueType: 0x02, tag: tag)
                appendLE(UInt32(bitPattern: Int32(v)))
            } else {
                writeControlAndTag(valueType: 0x03, tag: tag)
                appendLE(UInt64(bitPattern: v))
            }

        case .unsignedInt(let v):
            if v <= UInt64(UInt8.max) {
                writeControlAndTag(valueType: 0x04, tag: tag)
                data.append(UInt8(v))
            } else if v <= UInt64(UInt16.max) {
                writeControlAndTag(valueType: 0x05, tag: tag)
                appendLE(UInt16(v))
            } else if v <= UInt64(UInt32.max) {
                writeControlAndTag(valueType: 0x06, tag: tag)
                appendLE(UInt32(v))
            } else {
                writeControlAndTag(valueType: 0x07, tag: tag)
                appendLE(v)
            }

        case .bool(let b):
            writeControlAndTag(valueType: b ? 0x09 : 0x08, tag: tag)

        case .float32(let f):
            writeControlAndTag(valueType: 0x0A, tag: tag)
            appendLE(f.bitPattern)

        case .float64(let d):
            writeControlAndTag(valueType: 0x0B, tag: tag)
            appendLE(d.bitPattern)

        case .utf8(let s):
            let utf8 = Data(s.utf8)
            writeVariableLength(baseType: 0x0C, payload: utf8, tag: tag)

        case .bytes(let b):
            writeVariableLength(baseType: 0x10, payload: b, tag: tag)

        case .null:
            writeControlAndTag(valueType: 0x14, tag: tag)

        case .structure(let elements):
            writeControlAndTag(valueType: 0x15, tag: tag)
            for el in elements { write(el) }
            data.append(0x18) // EndOfContainer

        case .array(let elements):
            writeControlAndTag(valueType: 0x16, tag: tag)
            for el in elements {
                // Matter spec requires anonymous tags for array elements
                write(el.value, tag: .anonymous)
            }
            data.append(0x18)

        case .list(let elements):
            writeControlAndTag(valueType: 0x17, tag: tag)
            for el in elements { write(el) }
            data.append(0x18)
        }
    }

    /// Writes an unsigned integer with an explicit minimum width (helpful when protocols expect fixed width).
    public mutating func writeUInt8(_ v: UInt8, tag: MatterTLVTag) {
        writeControlAndTag(valueType: 0x04, tag: tag)
        data.append(v)
    }

    public mutating func writeUInt16(_ v: UInt16, tag: MatterTLVTag) {
        writeControlAndTag(valueType: 0x05, tag: tag)
        appendLE(v)
    }

    public mutating func writeUInt32(_ v: UInt32, tag: MatterTLVTag) {
        writeControlAndTag(valueType: 0x06, tag: tag)
        appendLE(v)
    }

    public mutating func writeUInt64(_ v: UInt64, tag: MatterTLVTag) {
        writeControlAndTag(valueType: 0x07, tag: tag)
        appendLE(v)
    }

    private mutating func writeVariableLength(baseType: UInt8, payload: Data, tag: MatterTLVTag) {
        let len = payload.count
        if len <= Int(UInt8.max) {
            writeControlAndTag(valueType: baseType, tag: tag)
            data.append(UInt8(len))
        } else if len <= Int(UInt16.max) {
            writeControlAndTag(valueType: baseType + 1, tag: tag)
            appendLE(UInt16(len))
        } else {
            writeControlAndTag(valueType: baseType + 2, tag: tag)
            appendLE(UInt32(len))
        }
        data.append(payload)
    }

    private mutating func writeControlAndTag(valueType: UInt8, tag: MatterTLVTag) {
        switch tag {
        case .anonymous:
            data.append(valueType)
        case .context(let t):
            data.append((1 << 5) | valueType)
            data.append(t)
        case .commonProfile2(let t):
            data.append((2 << 5) | valueType)
            appendLE(t)
        case .commonProfile4(let t):
            data.append((3 << 5) | valueType)
            appendLE(t)
        case .implicitProfile2(let t):
            data.append((4 << 5) | valueType)
            appendLE(t)
        case .implicitProfile4(let t):
            data.append((5 << 5) | valueType)
            appendLE(t)
        case .fullyQualified6(let vid, let prof, let t):
            data.append((6 << 5) | valueType)
            appendLE(vid)
            appendLE(prof)
            appendLE(t)
        case .fullyQualified8(let vid, let prof, let t):
            data.append((7 << 5) | valueType)
            appendLE(vid)
            appendLE(prof)
            appendLE(t)
        }
    }

    private mutating func appendLE(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private mutating func appendLE(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private mutating func appendLE(_ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Matter TLV Decoder

public struct MatterTLVReader: Sendable {
    private let bytes: [UInt8]
    public private(set) var offset: Int = 0

    public init(_ data: Data) {
        self.bytes = Array(data)
    }

    public static func decode(_ data: Data) throws -> MatterTLVElement {
        var reader = MatterTLVReader(data)
        return try reader.readElement(depth: 0)
    }

    public static func decodeValue(_ data: Data) throws -> MatterTLVValue {
        try decode(data).value
    }

    public var isAtEnd: Bool { offset >= bytes.count }

    public mutating func readElement(depth: Int = 0) throws -> MatterTLVElement {
        guard depth <= 32 else { throw MatterTLVError.depthLimitExceeded }
        let control = try readUInt8()
        let tagControl = (control >> 5) & 0x07
        let elementType = control & 0x1F

        if elementType == 0x18 {
            throw MatterTLVError.unexpectedEndOfContainer
        }

        let tag = try readTag(tagControl)
        let value = try readValue(elementType: elementType, depth: depth)
        return MatterTLVElement(tag: tag, value: value)
    }

    private mutating func readTag(_ tagControl: UInt8) throws -> MatterTLVTag {
        switch tagControl {
        case 0: return .anonymous
        case 1: return .context(try readUInt8())
        case 2: return .commonProfile2(try readUInt16LE())
        case 3: return .commonProfile4(try readUInt32LE())
        case 4: return .implicitProfile2(try readUInt16LE())
        case 5: return .implicitProfile4(try readUInt32LE())
        case 6:
            let vid = try readUInt16LE()
            let prof = try readUInt16LE()
            let tag = try readUInt16LE()
            return .fullyQualified6(vendorID: vid, profile: prof, tag: tag)
        case 7:
            let vid = try readUInt16LE()
            let prof = try readUInt16LE()
            let tag = try readUInt32LE()
            return .fullyQualified8(vendorID: vid, profile: prof, tag: tag)
        default:
            throw MatterTLVError.invalidControlByte(tagControl)
        }
    }

    private mutating func readValue(elementType: UInt8, depth: Int) throws -> MatterTLVValue {
        switch elementType {
        case 0x00: return .signedInt(Int64(Int8(bitPattern: try readUInt8())))
        case 0x01: return .signedInt(Int64(Int16(bitPattern: try readUInt16LE())))
        case 0x02: return .signedInt(Int64(Int32(bitPattern: try readUInt32LE())))
        case 0x03: return .signedInt(Int64(bitPattern: try readUInt64LE()))
        case 0x04: return .unsignedInt(UInt64(try readUInt8()))
        case 0x05: return .unsignedInt(UInt64(try readUInt16LE()))
        case 0x06: return .unsignedInt(UInt64(try readUInt32LE()))
        case 0x07: return .unsignedInt(try readUInt64LE())
        case 0x08: return .bool(false)
        case 0x09: return .bool(true)
        case 0x0A: return .float32(Float(bitPattern: try readUInt32LE()))
        case 0x0B: return .float64(Double(bitPattern: try readUInt64LE()))
        case 0x0C: return .utf8(try readUTF8(length: Int(try readUInt8())))
        case 0x0D: return .utf8(try readUTF8(length: Int(try readUInt16LE())))
        case 0x0E: return .utf8(try readUTF8(length: Int(try readUInt32LE())))
        case 0x0F: return .utf8(try readUTF8(length: Int(try readUInt64LE())))
        case 0x10: return .bytes(try readBytes(length: Int(try readUInt8())))
        case 0x11: return .bytes(try readBytes(length: Int(try readUInt16LE())))
        case 0x12: return .bytes(try readBytes(length: Int(try readUInt32LE())))
        case 0x13: return .bytes(try readBytes(length: Int(try readUInt64LE())))
        case 0x14: return .null
        case 0x15: return .structure(try readContainerElements(depth: depth + 1))
        case 0x16: return .array(try readContainerElements(depth: depth + 1))
        case 0x17: return .list(try readContainerElements(depth: depth + 1))
        default:
            throw MatterTLVError.invalidControlByte(elementType)
        }
    }

    private mutating func readContainerElements(depth: Int) throws -> [MatterTLVElement] {
        var result: [MatterTLVElement] = []
        while true {
            guard offset < bytes.count else { throw MatterTLVError.missingEndOfContainer }
            if bytes[offset] == 0x18 {
                offset += 1
                return result
            }
            result.append(try readElement(depth: depth))
        }
    }

    private mutating func readUInt8() throws -> UInt8 {
        guard offset < bytes.count else { throw MatterTLVError.unexpectedEOF }
        let b = bytes[offset]
        offset += 1
        return b
    }

    private mutating func readUInt16LE() throws -> UInt16 {
        guard offset + 2 <= bytes.count else { throw MatterTLVError.unexpectedEOF }
        let v = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        offset += 2
        return v
    }

    private mutating func readUInt32LE() throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw MatterTLVError.unexpectedEOF }
        let v = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        offset += 4
        return v
    }

    private mutating func readUInt64LE() throws -> UInt64 {
        let lo = UInt64(try readUInt32LE())
        let hi = UInt64(try readUInt32LE())
        return lo | (hi << 32)
    }

    private mutating func readBytes(length: Int) throws -> Data {
        guard length >= 0, offset + length <= bytes.count else { throw MatterTLVError.unexpectedEOF }
        let slice = Data(bytes[offset..<(offset + length)])
        offset += length
        return slice
    }

    private mutating func readUTF8(length: Int) throws -> String {
        let raw = try readBytes(length: length)
        guard let str = String(data: raw, encoding: .utf8) else {
            throw MatterTLVError.invalidUTF8
        }
        return str
    }
}
