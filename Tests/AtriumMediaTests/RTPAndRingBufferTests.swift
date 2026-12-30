import Foundation
import Testing
@testable import AtriumMedia

@Suite("RTP Depacketizers & GOPRingBuffer")
struct RTPAndRingBufferTests {
    private func makeRTPBytes(
        marker: Bool = true,
        payloadType: UInt8 = 96,
        seq: UInt16,
        timestamp: UInt32,
        payload: Data
    ) -> Data {
        var data = Data(capacity: 12 + payload.count)
        data.append(0x80) // V=2, P=0, X=0, CC=0
        data.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        data.append(UInt8((seq >> 8) & 0xFF))
        data.append(UInt8(seq & 0xFF))
        data.append(UInt8((timestamp >> 24) & 0xFF))
        data.append(UInt8((timestamp >> 16) & 0xFF))
        data.append(UInt8((timestamp >> 8) & 0xFF))
        data.append(UInt8(timestamp & 0xFF))
        data.append(contentsOf: [0x11, 0x22, 0x33, 0x44]) // SSRC
        data.append(payload)
        return data
    }

    @Test("Unwraps 32-bit RTP timestamps cleanly across wrap-around")
    func unwrapsTimestamps() {
        var unwrapper = RTPTimestampUnwrapper()
        #expect(unwrapper.unwrap(0xFFFF_F000) == 0)
        #expect(unwrapper.unwrap(0x0000_1000) == 0x2000)
        #expect(unwrapper.unwrap(0x0000_4000) == 0x5000)
    }

    @Test("Depacketizes STAP-A SPS/PPS, FU-A IDR keyframe, and Single NAL P-frame")
    func depacketizesH264Modes() throws {
        var depack = H264RTPDepacketizer(timescale: 90_000)

        // 1. STAP-A containing SPS + PPS
        let sps = Data([0x67, 0x4D, 0x00, 0x2A])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        var stapA = Data([0x78]) // NRI=3, type=24 (STAP-A)
        stapA.append(contentsOf: [0x00, UInt8(sps.count)])
        stapA.append(sps)
        stapA.append(contentsOf: [0x00, UInt8(pps.count)])
        stapA.append(pps)

        let p1 = try #require(RTPPacket(parsing: makeRTPBytes(marker: false, seq: 1, timestamp: 1000, payload: stapA)))
        #expect(depack.push(p1).isEmpty)
        #expect(depack.latestSPS == sps)
        #expect(depack.latestPPS == pps)

        // 2. FU-A fragmented IDR slice across two RTP packets
        // Original NAL header = 0x65 (NRI=3, type=5 IDR), payload = [0xAA, 0xBB, 0xCC, 0xDD]
        let fu1 = Data([0x7C, 0x85, 0xAA, 0xBB]) // Start=1, End=0, type=5
        let fu2 = Data([0x7C, 0x45, 0xCC, 0xDD]) // Start=0, End=1, type=5

        let p2 = try #require(RTPPacket(parsing: makeRTPBytes(marker: false, seq: 2, timestamp: 1000, payload: fu1)))
        let p3 = try #require(RTPPacket(parsing: makeRTPBytes(marker: true, seq: 3, timestamp: 1000, payload: fu2)))

        #expect(depack.push(p2).isEmpty)
        let idrUnits = depack.push(p3)
        #expect(idrUnits.count == 1)
        #expect(idrUnits[0].isVideoKeyframe)
        #expect(idrUnits[0].unpackAVCCNALUnits() == [Data([0x65, 0xAA, 0xBB, 0xCC, 0xDD])])

        // Verify Annex-B conversion prepends SPS and PPS
        let annexB = idrUnits[0].toAnnexB(prependSPS: depack.latestSPS, pps: depack.latestPPS)
        #expect(annexB.starts(with: Data([0x00, 0x00, 0x00, 0x01, 0x67])))

        // 3. Single NAL P-frame
        let pSlice = Data([0x41, 0x9A, 0x01, 0x02])
        let p4 = try #require(RTPPacket(parsing: makeRTPBytes(marker: true, seq: 4, timestamp: 4000, payload: pSlice)))
        let pUnits = depack.push(p4)
        #expect(pUnits.count == 1)
        #expect(!pUnits[0].isVideoKeyframe)
        #expect(pUnits[0].pts == 3000)
        #expect(pUnits[0].unpackAVCCNALUnits() == [pSlice])
    }

    @Test("Depacketizes RFC 3640 AAC-hbr multi-frame packets and RFC 7587 Opus packets")
    func depacketizesAudio() throws {
        // Two AAC frames of length 3 and 2 bytes
        // AU-headers-length = 32 bits (0x00, 0x20)
        // Header 1: size=3 (13 bits) | idx=0 (3 bits) -> (3 << 3) = 0x0018
        // Header 2: size=2 (13 bits) | idxDelta=0 (3 bits) -> (2 << 3) = 0x0010
        var aacPayload = Data([0x00, 0x20, 0x00, 0x18, 0x00, 0x10])
        aacPayload.append(contentsOf: [0xDE, 0xAD, 0xBE])
        aacPayload.append(contentsOf: [0xEF, 0x01])

        var aacDepack = AudioRTPDepacketizer(codec: .aacLC, timescale: 48_000)
        let rtpAAC = try #require(RTPPacket(parsing: makeRTPBytes(payloadType: 97, seq: 10, timestamp: 48_000, payload: aacPayload)))
        let aacUnits = aacDepack.push(rtpAAC)
        #expect(aacUnits.count == 2)
        #expect(aacUnits[0].payload == Data([0xDE, 0xAD, 0xBE]))
        #expect(aacUnits[0].pts == 0)
        #expect(aacUnits[1].payload == Data([0xEF, 0x01]))
        #expect(aacUnits[1].pts == 1024)

        var opusDepack = AudioRTPDepacketizer(codec: .opus, timescale: 48_000)
        let rtpOpus = try #require(RTPPacket(parsing: makeRTPBytes(payloadType: 111, seq: 1, timestamp: 960, payload: Data([0xFC, 0x01, 0x02]))))
        let opusUnits = opusDepack.push(rtpOpus)
        #expect(opusUnits.count == 1)
        #expect(opusUnits[0].payload == Data([0xFC, 0x01, 0x02]))
    }

    @Test("GOPRingBuffer drops leading P-frames, retains complete GOPs, evicts old GOPs, and fans out")
    func ringBufferRetainsAndEvictsGOPs() async {
        let buffer = GOPRingBuffer(maxDurationSeconds: 4.0)

        // Leading P-frame before any IDR should be dropped
        await buffer.append(EncodedAccessUnit(kind: .video(isKeyframe: false), pts: 0, timescale: 90_000, payload: Data([1])))
        #expect(await buffer.snapshot().isEmpty)

        // Push 4 two-second GOPs (at t = 0s, 2s, 4s, 6s)
        for gopIndex in 0..<4 {
            let basePTS = UInt64(gopIndex * 2 * 90_000)
            await buffer.append(EncodedAccessUnit(kind: .video(isKeyframe: true), pts: basePTS, timescale: 90_000, payload: Data(repeating: UInt8(gopIndex), count: 100)))
            await buffer.append(EncodedAccessUnit(kind: .video(isKeyframe: false), pts: basePTS + 90_000, timescale: 90_000, payload: Data(repeating: 0x55, count: 40)))
        }

        let full = await buffer.snapshot(start: .fullPrebuffer)
        let latest = await buffer.snapshot(start: .latestKeyframe)
        let stats = await buffer.stats()

        // Latest GOP has 2 units (IDR + P) starting at t=6s
        #expect(latest.count == 2)
        #expect(latest[0].isVideoKeyframe)
        #expect(latest[0].pts == 6 * 90_000)

        // Eviction trimmed the oldest GOP while keeping >= 2 GOPs within 4s window
        #expect(stats.gopCount >= 2 && stats.gopCount <= 3)
        #expect(full.first?.isVideoKeyframe == true)
        #expect(stats.keyframeIntervalSeconds == 2.0)

        // Verify subscriber gets latest keyframe immediately plus newly appended live frame
        let stream = await buffer.subscribe(start: .latestKeyframe)
        await buffer.append(EncodedAccessUnit(kind: .video(isKeyframe: false), pts: 7 * 90_000 + 3000, timescale: 90_000, payload: Data([0x99])))
        await buffer.finishAllSubscribers()

        var received: [EncodedAccessUnit] = []
        for await unit in stream {
            received.append(unit)
        }
        #expect(received.count == 3)
        #expect(received.first?.isVideoKeyframe == true)
        #expect(received.last?.payload == Data([0x99]))
    }
}
