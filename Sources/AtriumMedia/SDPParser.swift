import Foundation

/// Parsed SDP track description extracted from an RTSP `DESCRIBE` response.
public struct SDPMediaTrack: Sendable, Equatable {
    public enum MediaKind: String, Sendable, Equatable {
        case video
        case audio
        case other
    }

    public let kind: MediaKind
    public let payloadType: UInt8
    public let encodingName: String
    public let clockRate: Int
    public let channels: Int?
    public let control: String?
    public let fmtpParameters: [String: String]
    public let sps: Data?
    public let pps: Data?
    public let audioSpecificConfig: Data?

    public init(
        kind: MediaKind,
        payloadType: UInt8,
        encodingName: String,
        clockRate: Int,
        channels: Int? = nil,
        control: String? = nil,
        fmtpParameters: [String: String] = [:],
        sps: Data? = nil,
        pps: Data? = nil,
        audioSpecificConfig: Data? = nil
    ) {
        self.kind = kind
        self.payloadType = payloadType
        self.encodingName = encodingName
        self.clockRate = clockRate
        self.channels = channels
        self.control = control
        self.fmtpParameters = fmtpParameters
        self.sps = sps
        self.pps = pps
        self.audioSpecificConfig = audioSpecificConfig
    }

    /// True if this is an H.264 video track.
    public var isH264: Bool {
        kind == .video && encodingName.uppercased() == "H264"
    }

    /// True if this is an AAC (`mpeg4-generic`) audio track.
    public var isAAC: Bool {
        kind == .audio && encodingName.lowercased() == "mpeg4-generic"
    }

    /// True if this is an Opus audio track.
    public var isOpus: Bool {
        kind == .audio && encodingName.lowercased() == "opus"
    }
}

/// Parsed SDP session description.
public struct SDPSession: Sendable, Equatable {
    public let sessionControl: String?
    public let tracks: [SDPMediaTrack]

    public var h264VideoTrack: SDPMediaTrack? {
        tracks.first(where: \.isH264)
    }

    public var audioTrack: SDPMediaTrack? {
        tracks.first(where: { $0.isAAC || $0.isOpus })
            ?? tracks.first(where: { $0.kind == .audio })
    }
}

/// RFC 4566 SDP parser tailored for RTSP `DESCRIBE` payloads (H.264, AAC-hbr, Opus).
public enum SDPParser {
    private struct MutableTrack {
        var kind: SDPMediaTrack.MediaKind
        var defaultPayloadType: UInt8
        var payloadType: UInt8
        var encodingName: String = ""
        var clockRate: Int = 90_000
        var channels: Int?
        var control: String?
        var fmtp: [String: String] = [:]
    }

    public static func parse(_ sdpText: String) -> SDPSession {
        let lines = sdpText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)

        var sessionControl: String?
        var builders: [MutableTrack] = []
        var currentIndex: Int?

        for line in lines {
            if line.hasPrefix("m=") {
                // m=video 0 RTP/AVP 96
                let parts = line.dropFirst(2).split(separator: " ")
                guard parts.count >= 4 else { continue }
                let mediaType = parts[0].lowercased()
                let kind: SDPMediaTrack.MediaKind = switch mediaType {
                case "video": .video
                case "audio": .audio
                default: .other
                }
                let pt = UInt8(parts[3]) ?? 96
                builders.append(
                    MutableTrack(
                        kind: kind,
                        defaultPayloadType: pt,
                        payloadType: pt,
                        clockRate: kind == .video ? 90_000 : 48_000
                    )
                )
                currentIndex = builders.count - 1
                continue
            }

            guard line.hasPrefix("a=") else { continue }
            let attr = String(line.dropFirst(2))

            if attr.hasPrefix("control:") {
                let value = String(attr.dropFirst("control:".count)).trimmingCharacters(in: .whitespaces)
                if let idx = currentIndex {
                    builders[idx].control = value
                } else {
                    sessionControl = value
                }
                continue
            }

            guard let idx = currentIndex else { continue }

            if attr.hasPrefix("rtpmap:") {
                // a=rtpmap:96 H264/90000  OR  a=rtpmap:97 mpeg4-generic/48000/1  OR  a=rtpmap:97 opus/48000/2
                let rest = attr.dropFirst("rtpmap:".count)
                let spaceParts = rest.split(separator: " ", maxSplits: 1)
                guard spaceParts.count == 2,
                      let pt = UInt8(spaceParts[0])
                else { continue }

                // Prefer the first/default payload type advertised on the m= line.
                if !builders[idx].encodingName.isEmpty && pt != builders[idx].defaultPayloadType {
                    continue
                }

                let codecParts = spaceParts[1].split(separator: "/")
                guard let encoding = codecParts.first else { continue }
                builders[idx].payloadType = pt
                builders[idx].encodingName = String(encoding)
                if codecParts.count >= 2, let rate = Int(codecParts[1]) {
                    builders[idx].clockRate = rate
                }
                if codecParts.count >= 3, let ch = Int(codecParts[2]) {
                    builders[idx].channels = ch
                }
                continue
            }

            if attr.hasPrefix("fmtp:") {
                // a=fmtp:96 packetization-mode=1; sprop-parameter-sets=Z0...,aM...; profile-level-id=4D002A
                let rest = attr.dropFirst("fmtp:".count)
                let spaceParts = rest.split(separator: " ", maxSplits: 1)
                guard spaceParts.count == 2,
                      let pt = UInt8(spaceParts[0]),
                      pt == builders[idx].payloadType || pt == builders[idx].defaultPayloadType
                else { continue }

                let params = parseFMTP(String(spaceParts[1]))
                for (k, v) in params {
                    builders[idx].fmtp[k] = v
                }
            }
        }

        let tracks = builders.map { b -> SDPMediaTrack in
            var sps: Data?
            var pps: Data?
            if let sprop = b.fmtp["sprop-parameter-sets"] {
                let parts = sprop.split(separator: ",")
                for rawPart in parts {
                    guard let nal = Data(base64Encoded: String(rawPart).trimmingCharacters(in: .whitespaces)),
                          let first = nal.first
                    else { continue }
                    let nalType = first & 0x1F
                    if nalType == 7 {
                        sps = nal
                    } else if nalType == 8 {
                        pps = nal
                    }
                }
            }

            let audioConfig = b.fmtp["config"].flatMap(decodeHex)

            return SDPMediaTrack(
                kind: b.kind,
                payloadType: b.payloadType,
                encodingName: b.encodingName,
                clockRate: b.clockRate,
                channels: b.channels,
                control: b.control,
                fmtpParameters: b.fmtp,
                sps: sps,
                pps: pps,
                audioSpecificConfig: audioConfig
            )
        }

        return SDPSession(sessionControl: sessionControl, tracks: tracks)
    }

    private static func parseFMTP(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        for item in raw.split(separator: ";") {
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let eq = trimmed.firstIndex(of: "=") {
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                result[key] = value
            }
        }
        return result
    }

    internal static func decodeHex(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 2, clean.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
