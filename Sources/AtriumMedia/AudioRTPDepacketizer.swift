import Foundation

/// Audio RTP depacketizer supporting RFC 3640 (`mpeg4-generic` / AAC-hbr) and RFC 7587 (`opus`).
public struct AudioRTPDepacketizer: Sendable {
    public let codec: AudioCodec
    public let timescale: UInt32
    public let sizeLength: Int
    public let indexLength: Int
    public let indexDeltaLength: Int
    public let samplesPerFrame: UInt64

    private var timestampUnwrapper = RTPTimestampUnwrapper()

    public init(
        codec: AudioCodec,
        timescale: UInt32,
        sizeLength: Int = 13,
        indexLength: Int = 3,
        indexDeltaLength: Int = 3,
        samplesPerFrame: UInt64 = 1024
    ) {
        self.codec = codec
        self.timescale = timescale
        self.sizeLength = sizeLength
        self.indexLength = indexLength
        self.indexDeltaLength = indexDeltaLength
        self.samplesPerFrame = samplesPerFrame
    }

    public init?(track: SDPMediaTrack) {
        if track.isAAC {
            let sizeLen = track.fmtpParameters["sizelength"].flatMap(Int.init) ?? 13
            let idxLen = track.fmtpParameters["indexlength"].flatMap(Int.init) ?? 3
            let idxDeltaLen = track.fmtpParameters["indexdeltalength"].flatMap(Int.init) ?? 3
            self.init(
                codec: .aacLC,
                timescale: UInt32(track.clockRate),
                sizeLength: sizeLen,
                indexLength: idxLen,
                indexDeltaLength: idxDeltaLen,
                samplesPerFrame: 1024
            )
        } else if track.isOpus {
            self.init(
                codec: .opus,
                timescale: UInt32(track.clockRate),
                samplesPerFrame: 960 // 20ms at 48kHz
            )
        } else {
            return nil
        }
    }

    public mutating func push(_ packet: RTPPacket) -> [EncodedAccessUnit] {
        guard !packet.payload.isEmpty else { return [] }
        let basePTS = timestampUnwrapper.unwrap(packet.timestamp)

        switch codec {
        case .opus:
            // RFC 7587: each RTP packet carries exactly one Opus packet.
            return [
                EncodedAccessUnit(
                    kind: .audio,
                    pts: basePTS,
                    dts: basePTS,
                    timescale: timescale,
                    payload: packet.payload
                ),
            ]

        case .aacLC, .aacELD:
            // RFC 3640 (AAC-hbr): [AU-headers-length: 16 bits (in bits)][AU-headers...][AU payloads...]
            return depacketizeAAC(payload: packet.payload, basePTS: basePTS)
        }
    }

    private func depacketizeAAC(payload: Data, basePTS: UInt64) -> [EncodedAccessUnit] {
        guard payload.count >= 2 else { return [] }
        let start = payload.startIndex
        let auHeadersLengthBits = (Int(payload[start]) << 8) | Int(payload[start + 1])
        let auHeadersLengthBytes = (auHeadersLengthBits + 7) / 8

        guard payload.count >= 2 + auHeadersLengthBytes else { return [] }

        let firstHeaderBits = sizeLength + indexLength
        let nextHeaderBits = sizeLength + indexDeltaLength
        guard firstHeaderBits > 0 else { return [] }

        var sizes: [Int] = []
        var bitOffset = 0
        let headerBytes = Array(payload[(start + 2)..<(start + 2 + auHeadersLengthBytes)])

        while bitOffset + (sizes.isEmpty ? firstHeaderBits : nextHeaderBits) <= auHeadersLengthBits {
            let currentIdxBits = sizes.isEmpty ? indexLength : indexDeltaLength
            guard let size = readBits(from: headerBytes, bitOffset: bitOffset, count: sizeLength) else {
                break
            }
            bitOffset += sizeLength + currentIdxBits
            sizes.append(size)
        }

        var units: [EncodedAccessUnit] = []
        var dataOffset = start + 2 + auHeadersLengthBytes

        for (index, size) in sizes.enumerated() {
            guard size > 0, dataOffset + size <= payload.endIndex else { break }
            let frameData = Data(payload[dataOffset..<(dataOffset + size)])
            dataOffset += size

            let pts = basePTS + UInt64(index) * samplesPerFrame
            units.append(
                EncodedAccessUnit(
                    kind: .audio,
                    pts: pts,
                    dts: pts,
                    timescale: timescale,
                    payload: frameData
                )
            )
        }

        return units
    }

    private func readBits(from bytes: [UInt8], bitOffset: Int, count: Int) -> Int? {
        guard count > 0, count <= 30, bitOffset + count <= bytes.count * 8 else { return nil }
        var value = 0
        for i in 0..<count {
            let pos = bitOffset + i
            let byte = bytes[pos >> 3]
            let bit = (byte >> (7 - (pos & 7))) & 1
            value = (value << 1) | Int(bit)
        }
        return value
    }
}
