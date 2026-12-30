import AVFoundation
import Foundation
import Testing
@testable import AtriumMedia

@Suite("FMP4Muxer (ISO BMFF for HKSV)")
struct FMP4MuxerTests {
    private func parseTopLevelBoxes(_ data: Data) -> [(type: String, size: Int)] {
        var result: [(String, Int)] = []
        var offset = data.startIndex
        while offset + 8 <= data.endIndex {
            let size =
                (Int(data[offset]) << 24)
                | (Int(data[offset + 1]) << 16)
                | (Int(data[offset + 2]) << 8)
                | Int(data[offset + 3])
            let type = String(data: data[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? "????"
            guard size >= 8, offset + size <= data.endIndex else { break }
            result.append((type, size))
            offset += size
        }
        return result
    }

    @Test("Produces valid ftyp+moov init segment and multi-fragment moof+mdat playable by AVFoundation")
    func buildsValidFMP4PlayableByAVFoundation() async throws {
        // Real 1920x1080 Main L4.2 SPS + PPS
        let sps = try #require(Data(base64Encoded: "Z00AKpWoHgCJ+VA="))
        let pps = try #require(Data(base64Encoded: "aO48gA=="))

        let config = MediaTrackConfig(
            videoCodec: .h264,
            width: 1920,
            height: 1080,
            sps: sps,
            pps: pps,
            audioCodec: .aacLC,
            audioSampleRate: 48_000,
            audioChannels: 1,
            audioSpecificConfig: Data([0x11, 0x88])
        )

        var muxer = FMP4Muxer(trackConfig: config, defaultFPS: 30, includeAudio: true)
        let initSeg = try muxer.makeInitSegment()

        let initBoxes = parseTopLevelBoxes(initSeg)
        #expect(initBoxes.map(\.type) == ["ftyp", "moov"])
        #expect(initBoxes.reduce(0) { $0 + $1.size } == initSeg.count)

        // Two synthetic GOP fragments with H.264 IDR + P-frame and AAC-LC frames
        let idrAVCC = EncodedAccessUnit.packAVCC(nalUnits: [Data([0x65, 0x88, 0x84, 0x21, 0xA0])])
        let pAVCC = EncodedAccessUnit.packAVCC(nalUnits: [Data([0x41, 0x9A, 0x01, 0x02])])
        let aacFrame = Data([0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C])

        let frag1 = try muxer.makeMediaFragment(
            videoUnits: [
                EncodedAccessUnit(kind: .video(isKeyframe: true), pts: 0, timescale: 90_000, payload: idrAVCC),
                EncodedAccessUnit(kind: .video(isKeyframe: false), pts: 3000, timescale: 90_000, payload: pAVCC),
            ],
            audioUnits: [
                EncodedAccessUnit(kind: .audio, pts: 0, timescale: 48_000, payload: aacFrame),
                EncodedAccessUnit(kind: .audio, pts: 1024, timescale: 48_000, payload: aacFrame),
            ]
        )

        let frag2 = try muxer.makeMediaFragment(
            videoUnits: [
                EncodedAccessUnit(kind: .video(isKeyframe: true), pts: 6000, timescale: 90_000, payload: idrAVCC),
                EncodedAccessUnit(kind: .video(isKeyframe: false), pts: 9000, timescale: 90_000, payload: pAVCC),
            ],
            audioUnits: [
                EncodedAccessUnit(kind: .audio, pts: 2048, timescale: 48_000, payload: aacFrame),
            ]
        )

        #expect(parseTopLevelBoxes(frag1).map(\.type) == ["moof", "mdat"])
        #expect(parseTopLevelBoxes(frag2).map(\.type) == ["moof", "mdat"])

        // Write combined fMP4 to a temp file and verify Apple's AVFoundation recognizes both tracks!
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-fmp4-test-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var combined = Data()
        combined.append(initSeg)
        combined.append(frag1)
        combined.append(frag2)
        try combined.write(to: tempURL)

        let asset = AVURLAsset(url: tempURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)

        let naturalSize = try await videoTracks[0].load(.naturalSize)
        #expect(Int(naturalSize.width) == 1920)
        #expect(Int(naturalSize.height) == 1080)
    }

    @Test("Computes standard MPEG-4 AAC-LC AudioSpecificConfig bytes")
    func computesAACAudioSpecificConfig() {
        // 48kHz (idx 3) mono -> objectType=2 (00010), freq=3 (0011), ch=1 (0001) -> 0x11 0x88
        #expect(FMP4Muxer.makeAACAudioSpecificConfig(sampleRate: 48_000, channels: 1) == Data([0x11, 0x88]))
        // 16kHz (idx 8) mono -> objectType=2 (00010), freq=8 (1000), ch=1 (0001) -> 0x14 0x08
        #expect(FMP4Muxer.makeAACAudioSpecificConfig(sampleRate: 16_000, channels: 1) == Data([0x14, 0x08]))
    }
}
