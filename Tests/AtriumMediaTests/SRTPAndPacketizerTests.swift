import Foundation
import Testing
@testable import AtriumMedia

@Suite("SRTP (RFC 3711), H.264 Packetizer & AAC-ELD Transcoder")
struct SRTPAndPacketizerTests {
    private func hex(_ string: String) -> Data {
        SDPParser.decodeHex(string)!
    }

    @Test("Matches RFC 3711 Appendix B.3 official SRTP key derivation test vectors")
    func matchesRFC3711KeyDerivationVectors() throws {
        let masterKey = hex("E1F97A0D3E018BE0D64FA32C06DE4139")
        let masterSalt = hex("0EC675AD498AFEEBB6960B3AABE6")

        let ctx = try SRTPContext(masterKey: masterKey, masterSalt: masterSalt)
        #expect(ctx.srtpEncryptKey == hex("C61E7A93744F39EE10734AFE3FF7A087"))
        #expect(ctx.srtpSaltKey == hex("30CBBC08863D8C85D49DB34A9AE1"))
        #expect(ctx.srtpAuthKey == hex("CEBE321F6FF7716B6FD4AB49AF256A156D38BAA4"))
    }

    @Test("Protects RTP and RTCP Sender Report packets with AES-CTR and 80-bit HMAC-SHA1 tag")
    func protectsRTPAndRTCP() throws {
        var ctx = try SRTPContext(
            masterKey: hex("E1F97A0D3E018BE0D64FA32C06DE4139"),
            masterSalt: hex("0EC675AD498AFEEBB6960B3AABE6")
        )

        var rtp = Data([
            0x80, 0xE3, 0x00, 0x01, // V=2, M=1, PT=99, seq=1
            0x00, 0x01, 0x5F, 0x90, // ts=90000
            0xDE, 0xAD, 0xBE, 0xEF, // ssrc
        ])
        let plainPayload = Data(repeating: 0x42, count: 64)
        rtp.append(plainPayload)

        let srtp = try ctx.protectRTP(rtp)
        #expect(srtp.count == rtp.count + 10)
        // 12-byte RTP header stays cleartext; payload is encrypted
        #expect(srtp.prefix(12) == rtp.prefix(12))
        #expect(Data(srtp[12..<(12 + 64)]) != plainPayload)

        let sr = SRTPContext.makeRTCPSenderReport(
            ssrc: 0xDEADBEEF,
            rtpTimestamp: 90_000,
            packetCount: 10,
            octetCount: 640
        )
        #expect(sr.count == 28)
        let srtcp = try ctx.protectRTCP(sr)
        // 28B RTCP + 4B (E|index) + 10B auth tag = 42B
        #expect(srtcp.count == 42)
        // E flag (0x80) set on SRTCP index word
        #expect((srtcp[28] & 0x80) == 0x80)
    }

    @Test("H264RTPPacketizer injects SPS/PPS on IDR, fragments large NALs with FU-A, and round-trips through depacketizer")
    func packetizerRoundTripsThroughDepacketizer() throws {
        let sps = Data([0x67, 0x4D, 0x00, 0x28, 0xAA, 0xBB])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let bigIDR = Data([0x65]) + Data((0..<3200).map { UInt8($0 & 0xFF) })

        let avcc = EncodedAccessUnit.packAVCC(nalUnits: [bigIDR])
        let unit = EncodedAccessUnit(kind: .video(isKeyframe: true), pts: 90_000, timescale: 90_000, payload: avcc)

        var packetizer = H264RTPPacketizer(payloadType: 99, ssrc: 0x12345678, mtu: 1378, initialSequenceNumber: 100)
        let rtpPackets = packetizer.packetize(unit: unit, sps: sps, pps: pps)

        // SPS (1) + PPS (1) + 3201-byte IDR fragmented across 3 FU-A packets = 5 packets
        #expect(rtpPackets.count == 5)
        #expect(packetizer.packetsSent == 5)

        var depacketizer = H264RTPDepacketizer(timescale: 90_000)
        var reassembled: [EncodedAccessUnit] = []
        for raw in rtpPackets {
            let parsed = try #require(RTPPacket(parsing: raw))
            #expect(parsed.payloadType == 99)
            #expect(parsed.ssrc == 0x12345678)
            reassembled.append(contentsOf: depacketizer.push(parsed))
        }

        #expect(depacketizer.latestSPS == sps)
        #expect(depacketizer.latestPPS == pps)
        #expect(reassembled.count == 1)
        #expect(reassembled[0].isVideoKeyframe)
        #expect(reassembled[0].unpackAVCCNALUnits() == [bigIDR])
    }

    @Test("AACELDTranscoder initializes native macOS AudioToolbox AAC-LC -> AAC-ELD and Opus converters")
    func initializesNativeAACELDTranscoder() throws {
        let t48to16 = try AACELDTranscoder(inputSampleRate: 48_000, inputChannels: 1, outputSampleRate: 16_000)
        #expect(t48to16.outputFrameSamples == 480)

        let t16to24 = try AACELDTranscoder(inputSampleRate: 16_000, inputChannels: 1, outputSampleRate: 24_000)
        #expect(t16to24.outputSampleRate == 24_000)

        let tOpus24 = try AACELDTranscoder(outputCodec: .opus, inputSampleRate: 48_000, inputChannels: 1, outputSampleRate: 24_000)
        #expect(tOpus24.outputCodec == .opus)
        #expect(tOpus24.outputFrameSamples == 480)
    }

    @Test("SRTP unprotectRTP round-trips encrypted RTP packets and rejects tampered tags")
    func srtpUnprotectRoundTripAndTamperDetection() throws {
        let key = hex("E1F97A0D3E018BE0D64FA32C06DE4139")
        let salt = hex("0EC675AD498AFEEBB6960B3AABE6")
        var sender = try SRTPContext(masterKey: key, masterSalt: salt)
        var receiver = try SRTPContext(masterKey: key, masterSalt: salt)

        var rtp = Data([
            0x80, 0xEE, 0x00, 0x2A, // V=2, M=1, PT=110, seq=42
            0x00, 0x00, 0x03, 0xC0, // ts=960
            0x11, 0x22, 0x33, 0x44, // ssrc
        ])
        rtp.append(Data("hello-homekit-talkback-opus".utf8))

        let protected = try sender.protectRTP(rtp)
        let decrypted = try receiver.unprotectRTP(protected)
        #expect(decrypted == rtp)

        // Flip 1 bit in the ciphertext -> authentication must fail
        var tampered = protected
        tampered[15] ^= 0x01
        #expect(throws: SRTPContext.SRTPError.authenticationFailed) {
            _ = try receiver.unprotectRTP(tampered)
        }
    }

    @Test("TalkbackAudioTranscoder forwards Opus zero-copy to PT=97 RTP and initializes AAC-ELD -> Opus converter")
    func talkbackOpusPassThroughAndAACELDInit() throws {
        let opusRelay = try TalkbackAudioTranscoder(
            inputCodec: .opus,
            inputSampleRate: 24_000,
            targetCodec: .opus,
            targetSampleRate: 24_000,
            targetPayloadType: 97
        )

        let fakeOpus = Data([0xFC, 0xAA, 0xBB, 0xCC, 0xDD])
        var inRTPBytes = Data([0x80, 0xEE, 0x00, 0x01, 0x00, 0x00, 0x01, 0xE0, 0x01, 0x02, 0x03, 0x04])
        inRTPBytes.append(fakeOpus)
        let inRTP = try #require(RTPPacket(parsing: inRTPBytes))

        let outPackets = opusRelay.processInboundRTP(inRTP)
        #expect(outPackets.count == 1)
        let outRTP = try #require(RTPPacket(parsing: outPackets[0]))
        #expect(outRTP.payloadType == 97)
        #expect(outRTP.payload == fakeOpus)

        // Verify native macOS AAC-ELD -> Opus 24kHz transcoder initializes cleanly
        let eldToOpus = try TalkbackAudioTranscoder(
            inputCodec: .aacELD,
            inputSampleRate: 16_000,
            targetCodec: .opus,
            targetSampleRate: 24_000
        )
        #expect(eldToOpus.targetSampleRate == 24_000)
    }
}
