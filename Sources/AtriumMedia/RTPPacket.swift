import Foundation

/// Parsed RFC 3550 RTP packet header and payload.
public struct RTPPacket: Sendable, Equatable {
    public let version: UInt8
    public let hasPadding: Bool
    public let hasExtension: Bool
    public let marker: Bool
    public let payloadType: UInt8
    public let sequenceNumber: UInt16
    public let timestamp: UInt32
    public let ssrc: UInt32
    public let payload: Data

    public init?(parsing data: Data) {
        guard data.count >= 12 else { return nil }
        let start = data.startIndex
        let b0 = data[start]
        let b1 = data[start + 1]

        let version = (b0 >> 6) & 0x03
        guard version == 2 else { return nil }

        let hasPadding = (b0 & 0x20) != 0
        let hasExtension = (b0 & 0x10) != 0
        let csrcCount = Int(b0 & 0x0F)

        let marker = (b1 & 0x80) != 0
        let payloadType = b1 & 0x7F

        let sequenceNumber = (UInt16(data[start + 2]) << 8) | UInt16(data[start + 3])
        let timestamp =
            (UInt32(data[start + 4]) << 24)
            | (UInt32(data[start + 5]) << 16)
            | (UInt32(data[start + 6]) << 8)
            | UInt32(data[start + 7])
        let ssrc =
            (UInt32(data[start + 8]) << 24)
            | (UInt32(data[start + 9]) << 16)
            | (UInt32(data[start + 10]) << 8)
            | UInt32(data[start + 11])

        var offset = 12 + csrcCount * 4
        guard data.count >= offset else { return nil }

        if hasExtension {
            guard data.count >= offset + 4 else { return nil }
            let extLengthWords = (Int(data[start + offset + 2]) << 8) | Int(data[start + offset + 3])
            offset += 4 + extLengthWords * 4
            guard data.count >= offset else { return nil }
        }

        var endOffset = data.count
        if hasPadding {
            guard endOffset > offset else { return nil }
            let paddingLength = Int(data[start + endOffset - 1])
            guard paddingLength > 0 && endOffset - paddingLength >= offset else { return nil }
            endOffset -= paddingLength
        }

        self.version = version
        self.hasPadding = hasPadding
        self.hasExtension = hasExtension
        self.marker = marker
        self.payloadType = payloadType
        self.sequenceNumber = sequenceNumber
        self.timestamp = timestamp
        self.ssrc = ssrc
        self.payload = Data(data[(start + offset)..<(start + endOffset)])
    }
}

/// Unwraps 32-bit RFC 3550 RTP timestamps into monotonically increasing 64-bit ticks
/// anchored to zero at the first packet.
public struct RTPTimestampUnwrapper: Sendable {
    private var initialTimestamp: UInt32?
    private var lastRawTimestamp: UInt32 = 0
    private var wrapCount: UInt64 = 0

    public init() {}

    public mutating func unwrap(_ rawTimestamp: UInt32) -> UInt64 {
        guard let initial = initialTimestamp else {
            initialTimestamp = rawTimestamp
            lastRawTimestamp = rawTimestamp
            return 0
        }

        // Detect forward 32-bit wrap-around when signed delta is negative while unsigned forward jump is huge.
        let delta = Int32(bitPattern: rawTimestamp &- lastRawTimestamp)
        if delta > 0 && rawTimestamp < lastRawTimestamp {
            wrapCount += 1
        } else if delta < 0 && rawTimestamp > lastRawTimestamp && wrapCount > 0 {
            // Brief out-of-order packet straddling the wrap boundary.
            let adjustedWraps = wrapCount - 1
            let extended = (adjustedWraps << 32) | UInt64(rawTimestamp)
            return extended >= UInt64(initial) ? extended - UInt64(initial) : 0
        }

        if delta >= 0 {
            lastRawTimestamp = rawTimestamp
        }

        let extended = (wrapCount << 32) | UInt64(rawTimestamp)
        return extended >= UInt64(initial) ? extended - UInt64(initial) : 0
    }
}
