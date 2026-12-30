import Foundation

/// Standard HAP-IP TLV8 tags for Pair-Setup, Pair-Verify, and `/pairings` (HAP Spec R2, Table 4-6).
public enum HAPTLVTag: UInt8, Sendable, Equatable {
    case method = 0x00
    case identifier = 0x01
    case salt = 0x02
    case publicKey = 0x03
    case proof = 0x04
    case encryptedData = 0x05
    case state = 0x06
    case error = 0x07
    case retryDelay = 0x08
    case certificate = 0x09
    case signature = 0x0A
    case permissions = 0x0B
    case fragmentData = 0x0C
    case fragmentLast = 0x0D
    case flags = 0x13
    case separator = 0xFF
}

/// HAP-IP TLV error codes (HAP Spec R2, Table 4-5).
public enum HAPTLVErrorCode: UInt8, Sendable, Equatable {
    case unknown = 0x01
    case authentication = 0x02
    case backoff = 0x03
    case maxPeers = 0x04
    case maxTries = 0x05
    case unavailable = 0x06
    case busy = 0x07
}

/// HAP-IP pairing methods (HAP Spec R2, Table 4-4).
public enum HAPPairingMethod: UInt8, Sendable, Equatable {
    case pairSetup = 0x00
    case pairSetupWithAuth = 0x01
    case pairVerify = 0x02
    case addPairing = 0x03
    case removePairing = 0x04
    case listPairings = 0x05
}

/// Single logical TLV8 entry (before 255-byte wire fragmentation or after reassembly).
public struct HAPTLVItem: Sendable, Equatable {
    public let tag: UInt8
    public let value: Data

    public init(tag: UInt8, value: Data) {
        self.tag = tag
        self.value = value
    }

    public init(tag: HAPTLVTag, value: Data) {
        self.tag = tag.rawValue
        self.value = value
    }

    public init(tag: HAPTLVTag, uint8: UInt8) {
        self.tag = tag.rawValue
        self.value = Data([uint8])
    }

    public init(tag: HAPTLVTag, string: String) {
        self.tag = tag.rawValue
        self.value = Data(string.utf8)
    }
}

/// Pure-Swift HAP TLV8 encoder and decoder with automatic 255-byte fragmentation/reassembly
/// (HAP Spec R2 §14.1).
public enum HAPTLV8 {
    public enum DecodeError: Error, Sendable, Equatable {
        case truncatedHeader
        case truncatedValue(tag: UInt8, expected: Int, remaining: Int)
    }

    /// Encodes logical TLV items into wire bytes, fragmenting any value > 255 bytes into
    /// consecutive chunks with the same tag.
    public static func encode(_ items: [HAPTLVItem]) -> Data {
        var out = Data()
        for item in items {
            if item.value.isEmpty {
                out.append(item.tag)
                out.append(0)
                continue
            }

            var offset = item.value.startIndex
            while offset < item.value.endIndex {
                let remaining = item.value.distance(from: offset, to: item.value.endIndex)
                let chunkLen = min(255, remaining)
                let next = item.value.index(offset, offsetBy: chunkLen)
                out.append(item.tag)
                out.append(UInt8(chunkLen))
                out.append(item.value[offset..<next])
                offset = next
            }
        }
        return out
    }

    /// Decodes wire bytes into logical TLV items, concatenating consecutive fragments that
    /// share the same tag (unless separated by a `0xFF` separator or another tag).
    public static func decode(_ data: Data) throws -> [HAPTLVItem] {
        var items: [HAPTLVItem] = []
        var offset = data.startIndex

        while offset < data.endIndex {
            guard data.distance(from: offset, to: data.endIndex) >= 2 else {
                throw DecodeError.truncatedHeader
            }
            let tag = data[offset]
            let length = Int(data[data.index(after: offset)])
            offset = data.index(offset, offsetBy: 2)

            let remaining = data.distance(from: offset, to: data.endIndex)
            guard remaining >= length else {
                throw DecodeError.truncatedValue(tag: tag, expected: length, remaining: remaining)
            }

            let next = data.index(offset, offsetBy: length)
            let chunk = Data(data[offset..<next])
            offset = next

            // Merge consecutive chunks with identical non-separator tag (HAP Spec §14.1).
            if tag != HAPTLVTag.separator.rawValue,
               let last = items.last,
               last.tag == tag
            {
                var merged = last.value
                merged.append(chunk)
                items[items.count - 1] = HAPTLVItem(tag: tag, value: merged)
            } else {
                items.append(HAPTLVItem(tag: tag, value: chunk))
            }
        }

        return items
    }

    /// Convenience dictionary view for pairing TLV payloads (where each tag appears once).
    public static func decodeDictionary(_ data: Data) throws -> [UInt8: Data] {
        let items = try decode(data)
        var dict: [UInt8: Data] = [:]
        for item in items where item.tag != HAPTLVTag.separator.rawValue {
            dict[item.tag] = item.value
        }
        return dict
    }
}

public extension Dictionary where Key == UInt8, Value == Data {
    subscript(_ tag: HAPTLVTag) -> Data? {
        get { self[tag.rawValue] }
        set { self[tag.rawValue] = newValue }
    }

    func uint8(_ tag: HAPTLVTag) -> UInt8? {
        guard let data = self[tag.rawValue], data.count == 1 else { return nil }
        return data[data.startIndex]
    }

    func utf8String(_ tag: HAPTLVTag) -> String? {
        guard let data = self[tag.rawValue] else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
