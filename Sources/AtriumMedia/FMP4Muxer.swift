import Foundation

/// Pure-Swift ISO BMFF Fragmented MP4 (fMP4) muxer for HomeKit Secure Video (HKSV).
///
/// Consumes AVCC H.264 video and raw AAC-LC audio `EncodedAccessUnit`s directly from
/// `GOPRingBuffer` with zero decoding or transcoding, producing `ftyp+moov` initialization
/// segments and GOP-aligned `moof+mdat` media fragments.
public struct FMP4Muxer: Sendable {
    public enum MuxerError: Error, Sendable, Equatable {
        case missingParameterSets
        case emptyFragment
    }

    public let videoTrackID: UInt32 = 1
    public let audioTrackID: UInt32 = 2
    public let videoTimescale: UInt32
    public let audioTimescale: UInt32
    public let includeAudioTrack: Bool

    private let trackConfig: MediaTrackConfig
    private var nextSequenceNumber: UInt32 = 1
    private var videoBaseDecodeTime: UInt64 = 0
    private var audioBaseDecodeTime: UInt64 = 0
    private var defaultVideoSampleDuration: UInt32
    private let defaultAudioSampleDuration: UInt32 = 1024 // AAC-LC frame = 1024 samples

    public init(
        trackConfig: MediaTrackConfig,
        videoTimescale: UInt32 = 90_000,
        defaultFPS: Int = 30,
        includeAudio: Bool = true
    ) {
        self.trackConfig = trackConfig
        self.videoTimescale = videoTimescale
        self.defaultVideoSampleDuration = videoTimescale / UInt32(max(1, defaultFPS))
        let hasAAC = includeAudio && trackConfig.audioCodec == .aacLC && (trackConfig.audioSampleRate ?? 0) > 0
        self.includeAudioTrack = hasAAC
        self.audioTimescale = UInt32(trackConfig.audioSampleRate ?? 48_000)
    }

    // MARK: - Initialization Segment (`ftyp` + `moov`)

    public func makeInitSegment() throws -> Data {
        guard let sps = trackConfig.sps, !sps.isEmpty,
              let pps = trackConfig.pps, !pps.isEmpty
        else {
            throw MuxerError.missingParameterSets
        }

        var out = Data()
        out.append(makeFtypBox())
        out.append(makeMoovBox(sps: sps, pps: pps))
        return out
    }

    // MARK: - Media Fragment (`moof` + `mdat`)

    /// Builds a single self-contained fMP4 media fragment (`moof` + `mdat`) from one GOP's
    /// video units and accompanying audio units.
    public mutating func makeMediaFragment(
        videoUnits: [EncodedAccessUnit],
        audioUnits: [EncodedAccessUnit]
    ) throws -> Data {
        guard !videoUnits.isEmpty else {
            throw MuxerError.emptyFragment
        }

        let seqNum = nextSequenceNumber
        nextSequenceNumber &+= 1

        // Calculate per-sample durations from PTS deltas (falling back to defaultVideoSampleDuration on last frame).
        var videoDurations: [UInt32] = []
        videoDurations.reserveCapacity(videoUnits.count)
        for i in 0..<videoUnits.count {
            if i + 1 < videoUnits.count, videoUnits[i + 1].dts > videoUnits[i].dts {
                let delta = videoUnits[i + 1].dts - videoUnits[i].dts
                let clamped = UInt32(min(delta, UInt64(videoTimescale)))
                videoDurations.append(clamped)
                defaultVideoSampleDuration = clamped
            } else {
                videoDurations.append(defaultVideoSampleDuration)
            }
        }

        let videoData = videoUnits.reduce(into: Data()) { $0.append($1.payload) }
        let effectiveAudioUnits = includeAudioTrack ? audioUnits : []
        let audioData = effectiveAudioUnits.reduce(into: Data()) { $0.append($1.payload) }

        var audioDurations: [UInt32] = []
        if !effectiveAudioUnits.isEmpty {
            audioDurations.reserveCapacity(effectiveAudioUnits.count)
            for i in 0..<effectiveAudioUnits.count {
                if i + 1 < effectiveAudioUnits.count, effectiveAudioUnits[i + 1].dts > effectiveAudioUnits[i].dts {
                    let delta = effectiveAudioUnits[i + 1].dts - effectiveAudioUnits[i].dts
                    audioDurations.append(UInt32(min(delta, UInt64(audioTimescale))))
                } else {
                    audioDurations.append(defaultAudioSampleDuration)
                }
            }
        }

        // First pass: measure moof size with placeholder data_offsets (0) so we can compute exact offsets.
        let placeholderMoof = makeMoofBox(
            sequenceNumber: seqNum,
            videoUnits: videoUnits,
            videoDurations: videoDurations,
            videoBaseTime: videoBaseDecodeTime,
            videoDataOffset: 0,
            audioUnits: effectiveAudioUnits,
            audioDurations: audioDurations,
            audioBaseTime: audioBaseDecodeTime,
            audioDataOffset: 0
        )

        let mdatHeaderSize = 8
        let videoOffset = Int32(placeholderMoof.count + mdatHeaderSize)
        let audioOffset = Int32(placeholderMoof.count + mdatHeaderSize + videoData.count)

        let finalMoof = makeMoofBox(
            sequenceNumber: seqNum,
            videoUnits: videoUnits,
            videoDurations: videoDurations,
            videoBaseTime: videoBaseDecodeTime,
            videoDataOffset: videoOffset,
            audioUnits: effectiveAudioUnits,
            audioDurations: audioDurations,
            audioBaseTime: audioBaseDecodeTime,
            audioDataOffset: audioOffset
        )

        videoBaseDecodeTime += videoDurations.reduce(0) { $0 + UInt64($1) }
        audioBaseDecodeTime += audioDurations.reduce(0) { $0 + UInt64($1) }

        var mdatPayload = Data(capacity: videoData.count + audioData.count)
        mdatPayload.append(videoData)
        mdatPayload.append(audioData)

        var fragment = Data(capacity: finalMoof.count + 8 + mdatPayload.count)
        fragment.append(finalMoof)
        fragment.append(box("mdat", payload: mdatPayload))
        return fragment
    }

    // MARK: - Box Builders (Init Segment)

    private func makeFtypBox() -> Data {
        var payload = Data()
        payload.append(fourCC("iso5")) // major_brand
        appendUInt32BE(512, to: &payload) // minor_version
        payload.append(fourCC("iso5"))
        payload.append(fourCC("iso6"))
        payload.append(fourCC("mp41"))
        payload.append(fourCC("avc1"))
        return box("ftyp", payload: payload)
    }

    private func makeMoovBox(sps: Data, pps: Data) -> Data {
        var children = Data()
        children.append(makeMvhdBox(nextTrackID: includeAudioTrack ? 3 : 2))
        children.append(makeVideoTrakBox(sps: sps, pps: pps))
        if includeAudioTrack {
            children.append(makeAudioTrakBox())
        }
        children.append(makeMvexBox())
        return box("moov", payload: children)
    }

    private func makeMvhdBox(nextTrackID: UInt32) -> Data {
        var p = Data()
        appendUInt32BE(0, to: &p) // creation_time
        appendUInt32BE(0, to: &p) // modification_time
        appendUInt32BE(1000, to: &p) // timescale
        appendUInt32BE(0, to: &p) // duration
        appendUInt32BE(0x0001_0000, to: &p) // rate = 1.0
        appendUInt16BE(0x0100, to: &p) // volume = 1.0
        p.append(Data(repeating: 0, count: 10)) // reserved
        appendIdentityMatrix(to: &p)
        p.append(Data(repeating: 0, count: 24)) // pre_defined
        appendUInt32BE(nextTrackID, to: &p)
        return fullBox("mvhd", version: 0, flags: 0, payload: p)
    }

    private func makeVideoTrakBox(sps: Data, pps: Data) -> Data {
        let width = UInt16(max(16, trackConfig.width))
        let height = UInt16(max(16, trackConfig.height))

        var children = Data()
        children.append(makeTkhdBox(trackID: videoTrackID, width: width, height: height, volume: 0))

        var mdia = Data()
        mdia.append(makeMdhdBox(timescale: videoTimescale))
        mdia.append(makeHdlrBox(handlerType: "vide", name: "VideoHandler"))

        var minf = Data()
        minf.append(fullBox("vmhd", version: 0, flags: 1, payload: Data(repeating: 0, count: 8)))
        minf.append(makeDinfBox())
        minf.append(makeVideoStblBox(width: width, height: height, sps: sps, pps: pps))

        mdia.append(box("minf", payload: minf))
        children.append(box("mdia", payload: mdia))
        return box("trak", payload: children)
    }

    private func makeAudioTrakBox() -> Data {
        var children = Data()
        children.append(makeTkhdBox(trackID: audioTrackID, width: 0, height: 0, volume: 0x0100))

        var mdia = Data()
        mdia.append(makeMdhdBox(timescale: audioTimescale))
        mdia.append(makeHdlrBox(handlerType: "soun", name: "SoundHandler"))

        var minf = Data()
        minf.append(fullBox("smhd", version: 0, flags: 0, payload: Data(repeating: 0, count: 4)))
        minf.append(makeDinfBox())
        minf.append(makeAudioStblBox())

        mdia.append(box("minf", payload: minf))
        children.append(box("mdia", payload: mdia))
        return box("trak", payload: children)
    }

    private func makeTkhdBox(trackID: UInt32, width: UInt16, height: UInt16, volume: UInt16) -> Data {
        var p = Data()
        appendUInt32BE(0, to: &p) // creation_time
        appendUInt32BE(0, to: &p) // modification_time
        appendUInt32BE(trackID, to: &p)
        appendUInt32BE(0, to: &p) // reserved
        appendUInt32BE(0, to: &p) // duration
        p.append(Data(repeating: 0, count: 8)) // reserved
        appendUInt16BE(0, to: &p) // layer
        appendUInt16BE(0, to: &p) // alternate_group
        appendUInt16BE(volume, to: &p)
        appendUInt16BE(0, to: &p) // reserved
        appendIdentityMatrix(to: &p)
        appendUInt32BE(UInt32(width) << 16, to: &p) // 16.16 fixed point
        appendUInt32BE(UInt32(height) << 16, to: &p)
        // flags = 0x03 (track_enabled | track_in_movie)
        return fullBox("tkhd", version: 0, flags: 0x000003, payload: p)
    }

    private func makeMdhdBox(timescale: UInt32) -> Data {
        var p = Data()
        appendUInt32BE(0, to: &p) // creation_time
        appendUInt32BE(0, to: &p) // modification_time
        appendUInt32BE(timescale, to: &p)
        appendUInt32BE(0, to: &p) // duration
        appendUInt16BE(0x55C4, to: &p) // language = "und"
        appendUInt16BE(0, to: &p) // pre_defined
        return fullBox("mdhd", version: 0, flags: 0, payload: p)
    }

    private func makeHdlrBox(handlerType: String, name: String) -> Data {
        var p = Data()
        appendUInt32BE(0, to: &p) // pre_defined
        p.append(fourCC(handlerType))
        p.append(Data(repeating: 0, count: 12)) // reserved
        p.append(Data(name.utf8))
        p.append(0x00) // null terminator
        return fullBox("hdlr", version: 0, flags: 0, payload: p)
    }

    private func makeDinfBox() -> Data {
        let urlBox = fullBox("url ", version: 0, flags: 1, payload: Data()) // self-contained
        var drefPayload = Data()
        appendUInt32BE(1, to: &drefPayload) // entry_count
        drefPayload.append(urlBox)
        return box("dinf", payload: fullBox("dref", version: 0, flags: 0, payload: drefPayload))
    }

    private func makeVideoStblBox(width: UInt16, height: UInt16, sps: Data, pps: Data) -> Data {
        // avcC (ISO 14496-15)
        let profile = sps.count >= 2 ? sps[sps.startIndex + 1] : 0x4D
        let compat = sps.count >= 3 ? sps[sps.startIndex + 2] : 0x00
        let level = sps.count >= 4 ? sps[sps.startIndex + 3] : 0x28

        var avcC = Data()
        avcC.append(1) // configurationVersion
        avcC.append(profile)
        avcC.append(compat)
        avcC.append(level)
        avcC.append(0xFF) // lengthSizeMinusOne = 3 (4-byte AVCC NAL lengths)
        avcC.append(0xE1) // numOfSequenceParameterSets = 1
        appendUInt16BE(UInt16(sps.count), to: &avcC)
        avcC.append(sps)
        avcC.append(0x01) // numOfPictureParameterSets = 1
        appendUInt16BE(UInt16(pps.count), to: &avcC)
        avcC.append(pps)

        // avc1 visual sample entry
        var avc1 = Data()
        avc1.append(Data(repeating: 0, count: 6)) // reserved
        appendUInt16BE(1, to: &avc1) // data_reference_index
        avc1.append(Data(repeating: 0, count: 16)) // pre_defined + reserved
        appendUInt16BE(width, to: &avc1)
        appendUInt16BE(height, to: &avc1)
        appendUInt32BE(0x0048_0000, to: &avc1) // horizresolution = 72 dpi
        appendUInt32BE(0x0048_0000, to: &avc1) // vertresolution = 72 dpi
        appendUInt32BE(0, to: &avc1) // reserved
        appendUInt16BE(1, to: &avc1) // frame_count
        avc1.append(Data(repeating: 0, count: 32)) // compressorname
        appendUInt16BE(0x0018, to: &avc1) // depth = 24
        appendUInt16BE(0xFFFF, to: &avc1) // pre_defined = -1
        avc1.append(box("avcC", payload: avcC))

        var stsdPayload = Data()
        appendUInt32BE(1, to: &stsdPayload)
        stsdPayload.append(box("avc1", payload: avc1))

        return makeStblContainer(stsdPayload: stsdPayload)
    }

    private func makeAudioStblBox() -> Data {
        let channels = UInt16(max(1, trackConfig.audioChannels ?? 1))
        let asc = trackConfig.audioSpecificConfig ?? Self.makeAACAudioSpecificConfig(
            sampleRate: Int(audioTimescale),
            channels: Int(channels)
        )

        // esds (ISO 14496-14)
        var decSpecInfo = Data([0x05, UInt8(asc.count)])
        decSpecInfo.append(asc)

        var decConfig = Data([0x04, UInt8(13 + decSpecInfo.count)])
        decConfig.append(0x40) // objectTypeIndication = MPEG-4 Audio (AAC)
        decConfig.append(0x15) // streamType = 5 (Audio) << 2 | 1
        decConfig.append(contentsOf: [0x00, 0x00, 0x00]) // bufferSizeDB
        appendUInt32BE(128_000, to: &decConfig) // maxBitrate
        appendUInt32BE(64_000, to: &decConfig)  // avgBitrate
        decConfig.append(decSpecInfo)

        let slConfig = Data([0x06, 0x01, 0x02])

        var esDescr = Data([0x03, UInt8(3 + decConfig.count + slConfig.count)])
        appendUInt16BE(UInt16(audioTrackID), to: &esDescr) // ES_ID
        esDescr.append(0x00) // flags
        esDescr.append(decConfig)
        esDescr.append(slConfig)

        let esdsBox = fullBox("esds", version: 0, flags: 0, payload: esDescr)

        var mp4a = Data()
        mp4a.append(Data(repeating: 0, count: 6)) // reserved
        appendUInt16BE(1, to: &mp4a) // data_reference_index
        mp4a.append(Data(repeating: 0, count: 8)) // reserved
        appendUInt16BE(channels, to: &mp4a)
        appendUInt16BE(16, to: &mp4a) // sampleSize
        appendUInt16BE(0, to: &mp4a)  // pre_defined
        appendUInt16BE(0, to: &mp4a)  // reserved
        appendUInt32BE(audioTimescale << 16, to: &mp4a) // 16.16 fixed point
        mp4a.append(esdsBox)

        var stsdPayload = Data()
        appendUInt32BE(1, to: &stsdPayload)
        stsdPayload.append(box("mp4a", payload: mp4a))

        return makeStblContainer(stsdPayload: stsdPayload)
    }

    private func makeStblContainer(stsdPayload: Data) -> Data {
        var stbl = Data()
        stbl.append(fullBox("stsd", version: 0, flags: 0, payload: stsdPayload))
        stbl.append(fullBox("stts", version: 0, flags: 0, payload: Data(repeating: 0, count: 4)))
        stbl.append(fullBox("stsc", version: 0, flags: 0, payload: Data(repeating: 0, count: 4)))
        stbl.append(fullBox("stsz", version: 0, flags: 0, payload: Data(repeating: 0, count: 8)))
        stbl.append(fullBox("stco", version: 0, flags: 0, payload: Data(repeating: 0, count: 4)))
        return box("stbl", payload: stbl)
    }

    private func makeMvexBox() -> Data {
        var payload = Data()
        payload.append(makeTrexBox(trackID: videoTrackID))
        if includeAudioTrack {
            payload.append(makeTrexBox(trackID: audioTrackID))
        }
        return box("mvex", payload: payload)
    }

    private func makeTrexBox(trackID: UInt32) -> Data {
        var p = Data()
        appendUInt32BE(trackID, to: &p)
        appendUInt32BE(1, to: &p) // default_sample_description_index
        appendUInt32BE(0, to: &p) // default_sample_duration
        appendUInt32BE(0, to: &p) // default_sample_size
        appendUInt32BE(0, to: &p) // default_sample_flags
        return fullBox("trex", version: 0, flags: 0, payload: p)
    }

    // MARK: - Box Builders (Media Fragment)

    private func makeMoofBox(
        sequenceNumber: UInt32,
        videoUnits: [EncodedAccessUnit],
        videoDurations: [UInt32],
        videoBaseTime: UInt64,
        videoDataOffset: Int32,
        audioUnits: [EncodedAccessUnit],
        audioDurations: [UInt32],
        audioBaseTime: UInt64,
        audioDataOffset: Int32
    ) -> Data {
        var children = Data()

        var mfhd = Data()
        appendUInt32BE(sequenceNumber, to: &mfhd)
        children.append(fullBox("mfhd", version: 0, flags: 0, payload: mfhd))

        children.append(
            makeVideoTrafBox(
                units: videoUnits,
                durations: videoDurations,
                baseDecodeTime: videoBaseTime,
                dataOffset: videoDataOffset
            )
        )

        if !audioUnits.isEmpty {
            children.append(
                makeAudioTrafBox(
                    units: audioUnits,
                    durations: audioDurations,
                    baseDecodeTime: audioBaseTime,
                    dataOffset: audioDataOffset
                )
            )
        }

        return box("moof", payload: children)
    }

    private func makeVideoTrafBox(
        units: [EncodedAccessUnit],
        durations: [UInt32],
        baseDecodeTime: UInt64,
        dataOffset: Int32
    ) -> Data {
        var traf = Data()

        // tfhd: flags = 0x020000 (default-base-is-moof)
        var tfhd = Data()
        appendUInt32BE(videoTrackID, to: &tfhd)
        traf.append(fullBox("tfhd", version: 0, flags: 0x020000, payload: tfhd))

        // tfdt version 1 (64-bit baseMediaDecodeTime)
        var tfdt = Data()
        appendUInt64BE(baseDecodeTime, to: &tfdt)
        traf.append(fullBox("tfdt", version: 1, flags: 0, payload: tfdt))

        // trun: flags = 0x000701 (data-offset | sample-duration | sample-size | sample-flags)
        var trun = Data()
        appendUInt32BE(UInt32(units.count), to: &trun)
        appendUInt32BE(UInt32(bitPattern: dataOffset), to: &trun)
        for i in 0..<units.count {
            appendUInt32BE(durations[i], to: &trun)
            appendUInt32BE(UInt32(units[i].payload.count), to: &trun)
            // Sync/IDR sample: depends_on=2 (does not depend) -> 0x02000000
            // Non-IDR sample:  depends_on=1 + is_non_sync=1   -> 0x01010000
            let flags: UInt32 = units[i].isVideoKeyframe ? 0x0200_0000 : 0x0101_0000
            appendUInt32BE(flags, to: &trun)
        }
        traf.append(fullBox("trun", version: 0, flags: 0x000701, payload: trun))

        return box("traf", payload: traf)
    }

    private func makeAudioTrafBox(
        units: [EncodedAccessUnit],
        durations: [UInt32],
        baseDecodeTime: UInt64,
        dataOffset: Int32
    ) -> Data {
        var traf = Data()

        var tfhd = Data()
        appendUInt32BE(audioTrackID, to: &tfhd)
        traf.append(fullBox("tfhd", version: 0, flags: 0x020000, payload: tfhd))

        var tfdt = Data()
        appendUInt64BE(baseDecodeTime, to: &tfdt)
        traf.append(fullBox("tfdt", version: 1, flags: 0, payload: tfdt))

        // trun: flags = 0x000301 (data-offset | sample-duration | sample-size)
        var trun = Data()
        appendUInt32BE(UInt32(units.count), to: &trun)
        appendUInt32BE(UInt32(bitPattern: dataOffset), to: &trun)
        for i in 0..<units.count {
            appendUInt32BE(durations[i], to: &trun)
            appendUInt32BE(UInt32(units[i].payload.count), to: &trun)
        }
        traf.append(fullBox("trun", version: 0, flags: 0x000301, payload: trun))

        return box("traf", payload: traf)
    }

    // MARK: - Helpers

    /// Generates a 2-byte MPEG-4 AAC-LC `AudioSpecificConfig` (audioObjectType = 2).
    public static func makeAACAudioSpecificConfig(sampleRate: Int, channels: Int) -> Data {
        let freqTable = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        let freqIdx = freqTable.firstIndex(of: sampleRate) ?? 3 // default 48kHz
        let objectType = 2 // AAC-LC
        let ch = max(1, min(channels, 7))
        let b0 = UInt8((objectType << 3) | (freqIdx >> 1))
        let b1 = UInt8(((freqIdx & 1) << 7) | (ch << 3))
        return Data([b0, b1])
    }

    private func box(_ type: String, payload: Data) -> Data {
        var out = Data(capacity: 8 + payload.count)
        appendUInt32BE(UInt32(8 + payload.count), to: &out)
        out.append(fourCC(type))
        out.append(payload)
        return out
    }

    private func fullBox(_ type: String, version: UInt8, flags: UInt32, payload: Data) -> Data {
        var body = Data(capacity: 4 + payload.count)
        let vf = (UInt32(version) << 24) | (flags & 0x00FF_FFFF)
        appendUInt32BE(vf, to: &body)
        body.append(payload)
        return box(type, payload: body)
    }

    private func fourCC(_ s: String) -> Data {
        let bytes = Array(s.utf8.prefix(4))
        precondition(bytes.count == 4, "FourCC must be 4 ASCII chars")
        return Data(bytes)
    }

    private func appendIdentityMatrix(to data: inout Data) {
        let matrix: [UInt32] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000]
        for v in matrix { appendUInt32BE(v, to: &data) }
    }

    private func appendUInt16BE(_ v: UInt16, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func appendUInt32BE(_ v: UInt32, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func appendUInt64BE(_ v: UInt64, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
