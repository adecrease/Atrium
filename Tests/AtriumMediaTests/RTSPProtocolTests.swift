import Foundation
import Testing
@testable import AtriumMedia

@Suite("RTSP Protocol & SDP Parsing")
struct RTSPProtocolTests {
    @Test("Parses rtsps:// URLs, defaults ports, and strips enableSrtp by default")
    func parsesRTSPSURLs() throws {
        let protectURL = try RTSPURL(parsing: "rtsps://192.168.0.1:7441/AbCd1234?enableSrtp")
        #expect(protectURL.isTLS)
        #expect(protectURL.host == "192.168.0.1")
        #expect(protectURL.port == 7441)
        #expect(protectURL.path == "/AbCd1234")
        #expect(protectURL.query == nil)
        #expect(protectURL.requestURI == "rtsps://192.168.0.1:7441/AbCd1234")

        let defaultRTSPS = try RTSPURL(parsing: "rtsps://cam.local/live")
        #expect(defaultRTSPS.port == 322)
        #expect(defaultRTSPS.requestURI == "rtsps://cam.local/live")

        let defaultRTSP = try RTSPURL(parsing: "rtsp://user:pass@10.0.0.5/stream1?foo=bar&enableSrtp")
        #expect(!defaultRTSP.isTLS)
        #expect(defaultRTSP.port == 554)
        #expect(defaultRTSP.username == "user")
        #expect(defaultRTSP.password == "pass")
        #expect(defaultRTSP.requestURI == "rtsp://10.0.0.5/stream1?foo=bar")
    }

    @Test("Resolves relative and absolute SDP control URLs per RFC 2326")
    func resolvesControlURLs() throws {
        let url = try RTSPURL(parsing: "rtsps://192.168.0.1:7441/token123")
        #expect(url.resolveControl("trackID=0") == "rtsps://192.168.0.1:7441/token123/trackID=0")
        #expect(
            url.resolveControl("trackID=1", contentBase: "rtsps://192.168.0.1:7441/token123/")
                == "rtsps://192.168.0.1:7441/token123/trackID=1"
        )
        #expect(url.resolveControl("rtsps://192.168.0.1:7441/other") == "rtsps://192.168.0.1:7441/other")
        #expect(url.resolveControl("*") == "rtsps://192.168.0.1:7441/token123")
    }

    @Test("Frames interleaved RTP packets mixed with split RTSP text responses")
    func framesMixedRTSPAndInterleaved() throws {
        var framer = RTSPStreamFramer()

        let respText = "RTSP/1.0 200 OK\r\nCSeq: 2\r\nSession: 998877;timeout=60\r\nContent-Length: 5\r\n\r\nhello"
        var packet = Data([0x24, 0x00, 0x00, 0x04, 0x80, 0x60, 0x00, 0x01])
        var combined = Data(respText.utf8)
        combined.append(packet)

        // Feed byte-by-byte / partial chunks to prove incremental reassembly works across any split.
        let chunk1 = combined.prefix(20)
        let chunk2 = combined.dropFirst(20).prefix(combined.count - 22)
        let chunk3 = combined.suffix(2)

        let events1 = try framer.append(Data(chunk1))
        #expect(events1.isEmpty)

        let events2 = try framer.append(Data(chunk2))
        #expect(events2.count == 1)
        if case .response(let resp) = events2[0] {
            #expect(resp.statusCode == 200)
            #expect(resp.cseq == 2)
            #expect(resp.sessionID == "998877")
            #expect(resp.sessionTimeoutSeconds == 60)
            #expect(resp.bodyString == "hello")
        } else {
            Issue.record("Expected RTSP response event")
        }

        let events3 = try framer.append(Data(chunk3))
        #expect(events3 == [.interleaved(channel: 0, payload: Data([0x80, 0x60, 0x00, 0x01]))])
        packet.removeAll()
    }

    @Test("Parses SDP H.264 SPS/PPS and AAC-hbr / Opus audio tracks")
    func parsesSDP() {
        let sdpText = """
        v=0\r
        o=- 12345 1 IN IP4 192.168.0.1\r
        s=UniFi Protect\r
        t=0 0\r
        a=control:*\r
        m=video 0 RTP/AVP 96\r
        a=rtpmap:96 H264/90000\r
        a=fmtp:96 packetization-mode=1; profile-level-id=4D002A; sprop-parameter-sets=Z00AKpWoHgCJ+VA=,aO48gA==\r
        a=control:trackID=0\r
        m=audio 0 RTP/AVP 97\r
        a=rtpmap:97 mpeg4-generic/48000/1\r
        a=fmtp:97 streamtype=5; profile-level-id=15; mode=AAC-hbr; config=1188; sizelength=13; indexlength=3; indexdeltalength=3\r
        a=control:trackID=1\r
        """

        let session = SDPParser.parse(sdpText)
        #expect(session.sessionControl == "*")

        let video = session.h264VideoTrack
        #expect(video != nil)
        #expect(video?.payloadType == 96)
        #expect(video?.clockRate == 90_000)
        #expect(video?.control == "trackID=0")
        #expect(video?.sps?.first == 0x67)
        #expect(video?.pps?.first == 0x68)

        let audio = session.audioTrack
        #expect(audio != nil)
        #expect(audio?.isAAC == true)
        #expect(audio?.clockRate == 48_000)
        #expect(audio?.channels == 1)
        #expect(audio?.audioSpecificConfig == Data([0x11, 0x88]))
    }

    @Test("Decodes exact 1920x1080 dimensions from an H.264 SPS NAL unit with cropping")
    func parsesH264SPSDimensions() throws {
        // Real H.264 Main Profile Level 4.2 1920x1080 SPS (with bottom crop of 8px from 1088 -> 1080)
        let sps = try #require(Data(base64Encoded: "Z00AKpWoHgCJ+VA="))
        let info = try #require(H264SPSParser.parse(sps))
        #expect(info.profileIDC == 77)
        #expect(info.profileName == "Main")
        #expect(info.levelIDC == 42)
        #expect(info.levelString == "4.2")
        #expect(info.width == 1920)
        #expect(info.height == 1080)
        #expect(info.fitsHKSVResolutionLimit)
    }

    @Test("RTSPStreamFramer compacts consumed prefix across sustained split TCP frames")
    func framerCompactsSustainedStream() throws {
        var framer = RTSPStreamFramer()
        let payload = Data(repeating: 0xAB, count: 1200)
        var frame = Data([0x24, 0x00, UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)])
        frame.append(payload)

        // Feed 300 frames split mid-frame so the buffer never fully empties mid-stream (~360 KB total)
        var parsedCount = 0
        var stream = Data()
        for _ in 0..<300 {
            stream.append(frame)
        }
        var offset = 0
        while offset < stream.count {
            let chunkLen = min(977, stream.count - offset) // prime chunk size to straddle boundaries
            let chunk = Data(stream[offset..<(offset + chunkLen)])
            offset += chunkLen
            let events = try framer.append(chunk)
            parsedCount += events.count
        }
        #expect(parsedCount == 300)
    }
}
