import Foundation

/// RFC 6184 H.264 RTP packetizer for HomeKit Live View streaming.
///
/// Converts AVCC `EncodedAccessUnit` video frames into MTU-bounded RTP packets (Single NAL
/// and FU-A fragmentation), injecting SPS and PPS right before every IDR keyframe so Apple
/// Home renders frame 1 instantaneously.
public struct H264RTPPacketizer: Sendable {
    public let payloadType: UInt8
    public let ssrc: UInt32
    public let maxRTPPayloadBytes: Int

    public private(set) var sequenceNumber: UInt16
    public private(set) var packetsSent: UInt32 = 0
    public private(set) var octetsSent: UInt32 = 0

    public init(
        payloadType: UInt8 = 99,
        ssrc: UInt32,
        mtu: Int = 1378,
        initialSequenceNumber: UInt16 = UInt16.random(in: 1...60_000)
    ) {
        self.payloadType = payloadType
        self.ssrc = ssrc
        // Reserve room for RTP header (12B) + SRTP tag (10B) + UDP/IP overhead.
        self.maxRTPPayloadBytes = max(256, min(mtu, 1378) - 28)
        self.sequenceNumber = initialSequenceNumber
    }

    /// Packetizes one compressed H.264 video access unit into one or more raw RTP packets.
    public mutating func packetize(
        unit: EncodedAccessUnit,
        sps: Data?,
        pps: Data?,
        timestampOffset: UInt32 = 0
    ) -> [Data] {
        var nalUnits: [Data] = []
        if unit.isVideoKeyframe {
            if let sps, !sps.isEmpty { nalUnits.append(sps) }
            if let pps, !pps.isEmpty { nalUnits.append(pps) }
        }
        nalUnits.append(contentsOf: unit.unpackAVCCNALUnits())
        guard !nalUnits.isEmpty else { return [] }

        let rtpTS = UInt32(truncatingIfNeeded: unit.pts) &+ timestampOffset
        var packets: [Data] = []

        for (nalIndex, nal) in nalUnits.enumerated() {
            let isLastNAL = (nalIndex == nalUnits.count - 1)
            guard !nal.isEmpty else { continue }

            if nal.count <= maxRTPPayloadBytes {
                packets.append(makeRTPPacket(payload: nal, timestamp: rtpTS, marker: isLastNAL))
            } else {
                // FU-A fragmentation (RFC 6184 §5.8)
                let nalHeader = nal[nal.startIndex]
                let nriAndF = nalHeader & 0xE0
                let nalType = nalHeader & 0x1F
                let fuIndicator = nriAndF | 28 // FU-A type = 28

                let body = nal.dropFirst()
                let maxFragPayload = maxRTPPayloadBytes - 2
                var offset = body.startIndex
                var isFirst = true

                while offset < body.endIndex {
                    let remaining = body.distance(from: offset, to: body.endIndex)
                    let fragLen = min(maxFragPayload, remaining)
                    let next = body.index(offset, offsetBy: fragLen)
                    let isLastFrag = (next == body.endIndex)

                    var fuHeader = nalType
                    if isFirst { fuHeader |= 0x80 }
                    if isLastFrag { fuHeader |= 0x40 }

                    var payload = Data(capacity: 2 + fragLen)
                    payload.append(fuIndicator)
                    payload.append(fuHeader)
                    payload.append(body[offset..<next])

                    packets.append(
                        makeRTPPacket(
                            payload: payload,
                            timestamp: rtpTS,
                            marker: isLastNAL && isLastFrag
                        )
                    )

                    offset = next
                    isFirst = false
                }
            }
        }

        return packets
    }

    private mutating func makeRTPPacket(payload: Data, timestamp: UInt32, marker: Bool) -> Data {
        let seq = sequenceNumber
        sequenceNumber &+= 1
        packetsSent &+= 1
        octetsSent &+= UInt32(payload.count)

        var packet = Data(capacity: 12 + payload.count)
        packet.append(0x80) // V=2, P=0, X=0, CC=0
        packet.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        packet.append(UInt8((seq >> 8) & 0xFF))
        packet.append(UInt8(seq & 0xFF))
        packet.append(UInt8((timestamp >> 24) & 0xFF))
        packet.append(UInt8((timestamp >> 16) & 0xFF))
        packet.append(UInt8((timestamp >> 8) & 0xFF))
        packet.append(UInt8(timestamp & 0xFF))
        packet.append(UInt8((ssrc >> 24) & 0xFF))
        packet.append(UInt8((ssrc >> 16) & 0xFF))
        packet.append(UInt8((ssrc >> 8) & 0xFF))
        packet.append(UInt8(ssrc & 0xFF))
        packet.append(payload)
        return packet
    }
}
