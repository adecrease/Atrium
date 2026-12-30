import Foundation
import Testing
@testable import AtriumProtectPlugin

@Suite("ProtectModels")
struct ProtectModelsTests {
    @Test("Normalizes SHA-256 certificate fingerprints")
    func normalizesFingerprint() {
        let normalized = TLSPinPolicy.normalizeFingerprint(" AA:BB:CC:01 23:ff \n")
        #expect(normalized == "aabbcc0123ff")
    }

    @Test("Detects whether channel resolutions fit HKSV limits")
    func checksHKSVResolutionLimits() {
        let g3High = ProtectStreamChannel(
            id: 0, name: "High", width: 1920, height: 1080, fps: 30, bitrate: 6_000_000, isRTSPEnabled: true
        )
        let g4DoorbellHigh = ProtectStreamChannel(
            id: 0, name: "High", width: 1600, height: 1200, fps: 30, bitrate: 6_000_000, isRTSPEnabled: true
        )
        let g4ProHigh = ProtectStreamChannel(
            id: 0, name: "High", width: 3840, height: 2160, fps: 24, bitrate: 16_000_000, isRTSPEnabled: true
        )

        #expect(g3High.fitsHKSVResolutionLimit)
        #expect(g4DoorbellHigh.fitsHKSVResolutionLimit)
        #expect(!g4ProHigh.fitsHKSVResolutionLimit)
    }

    @Test("Parses ProtectTalkbackSession RTP host and port")
    func parsesTalkbackSessionEndpoint() {
        let session = ProtectTalkbackSession(
            url: "rtp://192.168.0.249:7004",
            codec: "opus",
            samplingRate: 24_000,
            bitsPerSample: 16
        )
        let ep = session.rtpEndpoint
        #expect(ep?.host == "192.168.0.249")
        #expect(ep?.port == 7004)
    }
}
