import Foundation

/// RFC 6184 H.264 RTP depacketizer supporting Single NAL, STAP-A (24), and FU-A (28).
///
/// Groups NAL units sharing the same RTP timestamp into AVCC-formatted `EncodedAccessUnit`
/// video frames and caches the latest SPS/PPS parameter sets observed from SDP or in-band.
public struct H264RTPDepacketizer: Sendable {
    public let timescale: UInt32
    public private(set) var latestSPS: Data?
    public private(set) var latestPPS: Data?
    public private(set) var spsInfo: H264SPSInfo?

    private var timestampUnwrapper = RTPTimestampUnwrapper()

    // In-progress FU-A fragment reassembly state
    private var fragmentBuffer = Data()
    private var isAssemblingFragment = false
    private var expectedFragmentSeq: UInt16 = 0
    private var fragmentTimestamp: UInt32 = 0

    // Access unit accumulator for the current RTP timestamp
    private var currentAUTimestamp: UInt32?
    private var currentAUNALs: [Data] = []
    private var currentAUIsKeyframe = false

    public init(timescale: UInt32 = 90_000, initialSPS: Data? = nil, initialPPS: Data? = nil) {
        self.timescale = timescale
        self.latestSPS = initialSPS
        self.latestPPS = initialPPS
        if let initialSPS {
            self.spsInfo = H264SPSParser.parse(initialSPS)
        }
    }

    /// Feeds one H.264 RTP packet and returns zero or more completed video `EncodedAccessUnit`s.
    public mutating func push(_ packet: RTPPacket) -> [EncodedAccessUnit] {
        guard !packet.payload.isEmpty else { return [] }

        var emitted: [EncodedAccessUnit] = []

        // If the RTP timestamp advanced before we saw a marker bit on the previous AU, flush it.
        if let activeTS = currentAUTimestamp, activeTS != packet.timestamp {
            if let flushed = flushCurrentAU() {
                emitted.append(flushed)
            }
        }

        let payload = packet.payload
        let start = payload.startIndex
        let nalHeader = payload[start]
        let nalType = nalHeader & 0x1F

        switch nalType {
        case 1...23:
            // Single NAL Unit packet
            resetFragmentState()
            appendNAL(payload, timestamp: packet.timestamp)

        case 24:
            // STAP-A: [header:1] followed by repeated [size:2][NAL bytes]
            resetFragmentState()
            var offset = start + 1
            while offset + 2 <= payload.endIndex {
                let nalLength = (Int(payload[offset]) << 8) | Int(payload[offset + 1])
                offset += 2
                guard nalLength > 0, offset + nalLength <= payload.endIndex else { break }
                let nal = Data(payload[offset..<(offset + nalLength)])
                appendNAL(nal, timestamp: packet.timestamp)
                offset += nalLength
            }

        case 28:
            // FU-A: [FU indicator:1][FU header:1][fragment payload...]
            guard payload.count >= 2 else { return emitted }
            let fuIndicator = payload[start]
            let fuHeader = payload[start + 1]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let originalNALType = fuHeader & 0x1F
            let reconstructedHeader = (fuIndicator & 0xE0) | originalNALType
            let fragmentPayload = payload[(start + 2)...]

            if isStart {
                fragmentBuffer.removeAll(keepingCapacity: true)
                fragmentBuffer.append(reconstructedHeader)
                fragmentBuffer.append(contentsOf: fragmentPayload)
                isAssemblingFragment = true
                fragmentTimestamp = packet.timestamp
                expectedFragmentSeq = packet.sequenceNumber &+ 1
            } else if isAssemblingFragment {
                if packet.sequenceNumber != expectedFragmentSeq || packet.timestamp != fragmentTimestamp {
                    // Sequence discontinuity — drop the corrupted partial NAL cleanly.
                    resetFragmentState()
                } else {
                    fragmentBuffer.append(contentsOf: fragmentPayload)
                    expectedFragmentSeq = packet.sequenceNumber &+ 1
                }
            }

            if isAssemblingFragment && isEnd {
                let completeNAL = fragmentBuffer
                resetFragmentState()
                appendNAL(completeNAL, timestamp: packet.timestamp)
            }

        default:
            // Unsupported/reserved packetization type (e.g., STAP-B, MTAP, FU-B) — ignore safely.
            resetFragmentState()
        }

        if packet.marker, !isAssemblingFragment {
            if let flushed = flushCurrentAU() {
                emitted.append(flushed)
            }
        }

        return emitted
    }

    private mutating func resetFragmentState() {
        isAssemblingFragment = false
        fragmentBuffer.removeAll(keepingCapacity: true)
    }

    private mutating func appendNAL(_ nal: Data, timestamp: UInt32) {
        guard let header = nal.first else { return }
        let nalType = header & 0x1F

        if nalType == 7 {
            latestSPS = nal
            if let parsed = H264SPSParser.parse(nal) {
                spsInfo = parsed
            }
            return
        }
        if nalType == 8 {
            latestPPS = nal
            return
        }
        // Skip Access Unit Delimiters (type 9) so AVCC payloads stay clean for fMP4/SRTP.
        if nalType == 9 {
            return
        }

        if currentAUTimestamp == nil {
            currentAUTimestamp = timestamp
        }
        if nalType == 5 {
            currentAUIsKeyframe = true
        }
        currentAUNALs.append(nal)
    }

    private mutating func flushCurrentAU() -> EncodedAccessUnit? {
        guard let rawTS = currentAUTimestamp, !currentAUNALs.isEmpty else {
            currentAUTimestamp = nil
            currentAUNALs.removeAll(keepingCapacity: true)
            currentAUIsKeyframe = false
            return nil
        }

        let avccPayload = EncodedAccessUnit.packAVCC(nalUnits: currentAUNALs)
        let pts = timestampUnwrapper.unwrap(rawTS)
        let isKeyframe = currentAUIsKeyframe

        currentAUTimestamp = nil
        currentAUNALs.removeAll(keepingCapacity: true)
        currentAUIsKeyframe = false

        return EncodedAccessUnit(
            kind: .video(isKeyframe: isKeyframe),
            pts: pts,
            dts: pts,
            timescale: timescale,
            payload: avccPayload
        )
    }
}
