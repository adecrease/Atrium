import Foundation

public enum VideoCodec: String, Sendable, Codable, Equatable {
    case h264
    case h265
}

public enum AudioCodec: String, Sendable, Codable, Equatable {
    case aacLC
    case aacELD
    case opus
}

/// H.264 Network Abstraction Layer (NAL) unit types relevant to RTSP depacketization,
/// GOP ring buffering, SRTP packetization, and fMP4 muxing.
public enum H264NALUnitType: UInt8, Sendable, Equatable {
    case nonIDRSlice = 1
    case idrSlice = 5
    case sei = 6
    case sps = 7
    case pps = 8
    case accessUnitDelimiter = 9
    case unknown = 0

    public init(headerByte: UInt8) {
        let rawType = headerByte & 0x1F
        self = H264NALUnitType(rawValue: rawType) ?? .unknown
    }
}

/// A single raw H.264 NAL unit (without Annex-B start code or AVCC length prefix).
public struct H264NALUnit: Sendable, Equatable {
    public let data: Data

    public init(data: Data) {
        self.data = data
    }

    public var type: H264NALUnitType {
        guard let first = data.first else { return .unknown }
        return H264NALUnitType(headerByte: first)
    }

    public var isKeyframe: Bool {
        type == .idrSlice
    }

    public var isParameterSet: Bool {
        type == .sps || type == .pps
    }
}

/// Track-level codec configuration parsed from SDP or in-band parameter sets.
public struct MediaTrackConfig: Sendable, Equatable {
    public let videoCodec: VideoCodec
    public let width: Int
    public let height: Int
    public let sps: Data?
    public let pps: Data?
    public let profileName: String?
    public let levelString: String?
    public let audioCodec: AudioCodec?
    public let audioSampleRate: Int?
    public let audioChannels: Int?
    public let audioSpecificConfig: Data?

    public init(
        videoCodec: VideoCodec,
        width: Int,
        height: Int,
        sps: Data? = nil,
        pps: Data? = nil,
        profileName: String? = nil,
        levelString: String? = nil,
        audioCodec: AudioCodec? = nil,
        audioSampleRate: Int? = nil,
        audioChannels: Int? = nil,
        audioSpecificConfig: Data? = nil
    ) {
        self.videoCodec = videoCodec
        self.width = width
        self.height = height
        self.sps = sps
        self.pps = pps
        self.profileName = profileName
        self.levelString = levelString
        self.audioCodec = audioCodec
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
        self.audioSpecificConfig = audioSpecificConfig
    }
}

/// A single compressed video or audio access unit stored in the in-memory GOP ring buffer.
public struct EncodedAccessUnit: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case video(isKeyframe: Bool)
        case audio
    }

    public let kind: Kind
    /// Presentation timestamp in track timescale ticks (90_000 Hz for H.264 RTP).
    public let pts: UInt64
    /// Decode timestamp in track timescale ticks.
    public let dts: UInt64
    public let timescale: UInt32
    /// Raw payload bytes (for H.264: AVCC 4-byte length-prefixed NALs; for audio: raw frame).
    public let payload: Data

    public init(
        kind: Kind,
        pts: UInt64,
        dts: UInt64? = nil,
        timescale: UInt32,
        payload: Data
    ) {
        self.kind = kind
        self.pts = pts
        self.dts = dts ?? pts
        self.timescale = timescale
        self.payload = payload
    }

    /// Presentation timestamp converted to seconds.
    public var ptsSeconds: Double {
        guard timescale > 0 else { return 0 }
        return Double(pts) / Double(timescale)
    }

    public var isVideo: Bool {
        if case .video = kind { return true }
        return false
    }

    public var isVideoKeyframe: Bool {
        if case .video(let isKeyframe) = kind { return isKeyframe }
        return false
    }

    /// Packs raw H.264 NAL units into AVCC format (`[4-byte big-endian length][NAL]`).
    public static func packAVCC(nalUnits: [Data]) -> Data {
        let total = nalUnits.reduce(0) { $0 + 4 + $1.count }
        var output = Data(capacity: total)
        for nal in nalUnits {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
            output.append(nal)
        }
        return output
    }

    /// Unpacks AVCC 4-byte length-prefixed NAL units back into raw NAL slices.
    public func unpackAVCCNALUnits() -> [Data] {
        var result: [Data] = []
        var offset = payload.startIndex
        while offset + 4 <= payload.endIndex {
            let length =
                (Int(payload[offset]) << 24)
                | (Int(payload[offset + 1]) << 16)
                | (Int(payload[offset + 2]) << 8)
                | Int(payload[offset + 3])
            offset += 4
            guard length > 0, offset + length <= payload.endIndex else { break }
            result.append(Data(payload[offset..<(offset + length)]))
            offset += length
        }
        return result
    }

    /// Converts an AVCC video access unit into Annex-B (`00 00 00 01` start codes),
    /// optionally prepending SPS and PPS parameter sets (recommended before every IDR keyframe).
    public func toAnnexB(prependSPS sps: Data? = nil, pps: Data? = nil) -> Data {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var output = Data()
        if let sps, !sps.isEmpty {
            output.append(contentsOf: startCode)
            output.append(sps)
        }
        if let pps, !pps.isEmpty {
            output.append(contentsOf: startCode)
            output.append(pps)
        }
        for nal in unpackAVCCNALUnits() {
            output.append(contentsOf: startCode)
            output.append(nal)
        }
        return output
    }
}
