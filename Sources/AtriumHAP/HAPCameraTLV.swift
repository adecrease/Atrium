import Foundation

/// Video resolution + frame rate tier advertised to Apple Home.
public struct HAPVideoResolution: Sendable, Equatable {
    public let width: UInt16
    public let height: UInt16
    public let frameRate: UInt8

    public init(width: UInt16, height: UInt16, frameRate: UInt8) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }
}

/// Capabilities advertised by `CameraRTPStreamManagement` for H.264 + AAC-ELD SRTP live view.
public struct HAPCameraStreamingProfile: Sendable, Equatable {
    /// H.264 profiles: 0 = Constrained Baseline, 1 = Main, 2 = High.
    public let h264Profiles: [UInt8]
    /// H.264 levels: 0 = 3.1, 1 = 3.2, 2 = 4.0.
    public let h264Levels: [UInt8]
    public let resolutions: [HAPVideoResolution]
    /// Audio sample rates: 1 = 16 kHz, 2 = 24 kHz.
    public let audioSampleRates: [UInt8]

    public init(
        h264Profiles: [UInt8] = [0, 1, 2],
        h264Levels: [UInt8] = [0, 1, 2],
        resolutions: [HAPVideoResolution],
        audioSampleRates: [UInt8] = [1, 2]
    ) {
        self.h264Profiles = h264Profiles
        self.h264Levels = h264Levels
        self.resolutions = resolutions
        self.audioSampleRates = audioSampleRates
    }

    /// Builds an aspect-matched resolution ladder for a camera's native dimensions
    /// (supports both 16:9 cameras and 4:3 doorbells like the 1600x1200 G4 Doorbell).
    public static func forNativeResolution(width: Int, height: Int, maxFPS: Int = 30) -> HAPCameraStreamingProfile {
        let fps = UInt8(max(15, min(30, maxFPS)))
        let aspect = (height > 0) ? Double(width) / Double(height) : (16.0 / 9.0)

        let ladder: [(Int, Int)]
        if abs(aspect - (4.0 / 3.0)) < 0.08 {
            // 4:3 (e.g. G4 Doorbell 1600x1200)
            ladder = [
                (width, height),
                (1600, 1200),
                (1280, 960),
                (1024, 768),
                (640, 480),
                (480, 360),
                (320, 240),
            ]
        } else {
            // 16:9 (G3 Instant, G4 Instant, G4 Pro, G4 Dome)
            ladder = [
                (width, height),
                (1920, 1080),
                (1280, 720),
                (1024, 576),
                (640, 360),
                (480, 270),
                (320, 180),
            ]
        }

        var unique: [HAPVideoResolution] = []
        var seen: Set<String> = []
        for (w, h) in ladder where w >= 320 && h >= 180 && w <= 1920 && h <= 1200 {
            let key = "\(w)x\(h)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            unique.append(HAPVideoResolution(width: UInt16(w), height: UInt16(h), frameRate: fps))
        }

        if unique.isEmpty {
            unique = [
                HAPVideoResolution(width: 1280, height: 720, frameRate: fps),
                HAPVideoResolution(width: 640, height: 360, frameRate: fps),
                HAPVideoResolution(width: 320, height: 180, frameRate: 15),
            ]
        }

        return HAPCameraStreamingProfile(resolutions: unique)
    }
}

/// HAP `StreamingStatus` values (HAP Spec R2 Table 9-86).
public enum HAPStreamingStatus: UInt8, Sendable, Equatable {
    case available = 0x00
    case inUse = 0x01
    case unavailable = 0x02
}

/// SRTP key/salt bundle exchanged in `SetupEndpoints`.
public struct HAPSRTPParameters: Sendable, Equatable {
    /// `0x00` = AES_CM_128_HMAC_SHA1_80, `0x01` = AES_256_CM_HMAC_SHA1_80, `0x02` = Disabled.
    public let cryptoSuite: UInt8
    public let masterKey: Data
    public let masterSalt: Data

    public init(cryptoSuite: UInt8 = 0x00, masterKey: Data, masterSalt: Data) {
        self.cryptoSuite = cryptoSuite
        self.masterKey = masterKey
        self.masterSalt = masterSalt
    }
}

/// Controller/Accessory network address block inside `SetupEndpoints`.
public struct HAPStreamEndpointAddress: Sendable, Equatable {
    /// `0x00` = IPv4, `0x01` = IPv6.
    public let ipVersion: UInt8
    public let address: String
    public let videoPort: UInt16
    public let audioPort: UInt16

    public init(ipVersion: UInt8 = 0x00, address: String, videoPort: UInt16, audioPort: UInt16) {
        self.ipVersion = ipVersion
        self.address = address
        self.videoPort = videoPort
        self.audioPort = audioPort
    }
}

/// Decoded controller write to `SetupEndpoints` (`UUID: 118`).
public struct HAPSetupEndpointsRequest: Sendable, Equatable {
    public let sessionID: Data // 16-byte UUID
    public let controllerAddress: HAPStreamEndpointAddress
    public let videoSRTP: HAPSRTPParameters
    public let audioSRTP: HAPSRTPParameters
}

/// Accessory response returned for `SetupEndpoints` (`UUID: 118`).
public struct HAPSetupEndpointsResponse: Sendable, Equatable {
    public let sessionID: Data
    public let status: UInt8 // 0x00 = Success
    public let accessoryAddress: HAPStreamEndpointAddress
    public let videoSRTP: HAPSRTPParameters
    public let audioSRTP: HAPSRTPParameters
    public let videoSSRC: UInt32
    public let audioSSRC: UInt32

    public init(
        sessionID: Data,
        status: UInt8 = 0x00,
        accessoryAddress: HAPStreamEndpointAddress,
        videoSRTP: HAPSRTPParameters,
        audioSRTP: HAPSRTPParameters,
        videoSSRC: UInt32,
        audioSSRC: UInt32
    ) {
        self.sessionID = sessionID
        self.status = status
        self.accessoryAddress = accessoryAddress
        self.videoSRTP = videoSRTP
        self.audioSRTP = audioSRTP
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
    }
}

/// Session control command inside `SelectedRTPStreamConfiguration` (`UUID: 117`).
public enum HAPStreamCommand: UInt8, Sendable, Equatable {
    case end = 0x00
    case start = 0x01
    case suspend = 0x02
    case resume = 0x03
    case reconfigure = 0x04
}

/// Selected video streaming parameters written by the Home controller.
public struct HAPSelectedVideoParameters: Sendable, Equatable {
    public let width: UInt16
    public let height: UInt16
    public let frameRate: UInt8
    public let payloadType: UInt8
    public let ssrc: UInt32
    public let maxBitrateKbps: UInt16
    public let minRTCPInterval: Float
    public let maxMTU: UInt16
}

/// Selected audio streaming parameters written by the Home controller.
public struct HAPSelectedAudioParameters: Sendable, Equatable {
    /// 2 = AAC-ELD, 3 = Opus
    public let codecType: UInt8
    public let channels: UInt8
    /// 0 = 8kHz, 1 = 16kHz, 2 = 24kHz
    public let sampleRateCode: UInt8
    public let rtpTimeMs: UInt8
    public let payloadType: UInt8
    public let ssrc: UInt32
    public let maxBitrateKbps: UInt16
    public let minRTCPInterval: Float

    public var sampleRateHz: Double {
        switch sampleRateCode {
        case 0: 8_000
        case 1: 16_000
        case 2: 24_000
        default: 16_000
        }
    }
}

/// Decoded controller write to `SelectedRTPStreamConfiguration` (`UUID: 117`).
public struct HAPSelectedRTPStreamConfiguration: Sendable, Equatable {
    public let sessionID: Data
    public let command: HAPStreamCommand
    public let video: HAPSelectedVideoParameters?
    public let audio: HAPSelectedAudioParameters?
}

/// TLV8 encoders & decoders for HAP-IP Camera Live View (`CameraRTPStreamManagement`).
public enum HAPCameraTLV {
    // MARK: - Encoders

    public static func encodeStreamingStatus(_ status: HAPStreamingStatus) -> Data {
        HAPTLV8.encode([HAPTLVItem(tag: 0x01, value: Data([status.rawValue]))])
    }

    public static func encodeSupportedRTPConfiguration() -> Data {
        // 0x02: SRTP Crypto Suite = 0x00 (AES_CM_128_HMAC_SHA1_80)
        HAPTLV8.encode([HAPTLVItem(tag: 0x02, value: Data([0x00]))])
    }

    public static func encodeSupportedVideoStreamConfiguration(_ profile: HAPCameraStreamingProfile) -> Data {
        var params = encodeSeparatedList(tag: 0x01, values: profile.h264Profiles.map { Data([$0]) })
        params.append(encodeSeparatedList(tag: 0x02, values: profile.h264Levels.map { Data([$0]) }))
        params.append(HAPTLV8.encode([HAPTLVItem(tag: 0x03, value: Data([0x00]))])) // Non-interleaved packetization

        let videoAttrsList = encodeSeparatedList(
            tag: 0x03,
            values: profile.resolutions.map { res in
                HAPTLV8.encode([
                    HAPTLVItem(tag: 0x01, value: uint16LE(res.width)),
                    HAPTLVItem(tag: 0x02, value: uint16LE(res.height)),
                    HAPTLVItem(tag: 0x03, value: Data([res.frameRate])),
                ])
            }
        )

        var codecConfig = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])), // H.264
            HAPTLVItem(tag: 0x02, value: params),
        ])
        codecConfig.append(videoAttrsList)

        return HAPTLV8.encode([HAPTLVItem(tag: 0x01, value: codecConfig)])
    }

    public static func encodeSupportedAudioStreamConfiguration(_ profile: HAPCameraStreamingProfile) -> Data {
        // Advertise Opus (0x03) first (enables zero-transcode return talkback to UniFi Protect!)
        // and AAC-ELD (0x02) second — both natively supported via Apple AudioToolbox.
        var opusParams = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x01])), // 1 channel (mono)
            HAPTLVItem(tag: 0x02, value: Data([0x00])), // Variable bitrate
        ])
        opusParams.append(encodeSeparatedList(tag: 0x03, values: [Data([0x02]), Data([0x01])])) // 24 kHz, 16 kHz

        let opusConfig = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x03])), // Opus
            HAPTLVItem(tag: 0x02, value: opusParams),
        ])

        var eldParams = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x01])), // 1 channel (mono)
            HAPTLVItem(tag: 0x02, value: Data([0x00])), // Variable bitrate
        ])
        eldParams.append(encodeSeparatedList(tag: 0x03, values: profile.audioSampleRates.map { Data([$0]) }))

        let eldConfig = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x02])), // AAC-ELD
            HAPTLVItem(tag: 0x02, value: eldParams),
        ])

        var out = encodeSeparatedList(tag: 0x01, values: [opusConfig, eldConfig])
        out.append(HAPTLV8.encode([HAPTLVItem(tag: 0x02, value: Data([0x00]))])) // Comfort noise: disabled
        return out
    }

    public static func encodeSetupEndpointsResponse(_ resp: HAPSetupEndpointsResponse) -> Data {
        HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: resp.sessionID),
            HAPTLVItem(tag: 0x02, value: Data([resp.status])),
            HAPTLVItem(tag: 0x03, value: encodeAddress(resp.accessoryAddress)),
            HAPTLVItem(tag: 0x04, value: encodeSRTP(resp.videoSRTP)),
            HAPTLVItem(tag: 0x05, value: encodeSRTP(resp.audioSRTP)),
            HAPTLVItem(tag: 0x06, value: uint32LE(resp.videoSSRC)),
            HAPTLVItem(tag: 0x07, value: uint32LE(resp.audioSSRC)),
        ])
    }

    // MARK: - Decoders

    public static func decodeSetupEndpointsRequest(_ data: Data) throws -> HAPSetupEndpointsRequest? {
        let top = try decodeCameraDictionary(data)
        guard let sessionID = top[0x01],
              let addrData = top[0x03],
              let videoSRTPData = top[0x04],
              let audioSRTPData = top[0x05],
              let addr = try decodeAddress(addrData),
              let videoSRTP = try decodeSRTP(videoSRTPData),
              let audioSRTP = try decodeSRTP(audioSRTPData)
        else {
            return nil
        }

        return HAPSetupEndpointsRequest(
            sessionID: sessionID,
            controllerAddress: addr,
            videoSRTP: videoSRTP,
            audioSRTP: audioSRTP
        )
    }

    public static func decodeSelectedRTPStreamConfiguration(_ data: Data) throws -> HAPSelectedRTPStreamConfiguration? {
        let top = try decodeCameraDictionary(data)
        guard let controlData = top[0x01] else { return nil }
        let control = try decodeCameraDictionary(controlData)
        guard let sessionID = control[0x01],
              let cmdByte = control[0x02]?.first,
              let command = HAPStreamCommand(rawValue: cmdByte)
        else {
            return nil
        }

        let videoParams = try top[0x02].flatMap(decodeSelectedVideo)
        let audioParams = try top[0x03].flatMap(decodeSelectedAudio)

        return HAPSelectedRTPStreamConfiguration(
            sessionID: sessionID,
            command: command,
            video: videoParams,
            audio: audioParams
        )
    }

    // MARK: - Nested Struct Helpers

    private static func decodeSelectedVideo(_ data: Data) throws -> HAPSelectedVideoParameters? {
        let dict = try decodeCameraDictionary(data)
        let attrs = try dict[0x03].map(decodeCameraDictionary) ?? [:]
        let rtp = try dict[0x04].map(decodeCameraDictionary) ?? [:]

        let width = attrs[0x01].flatMap(readUInt16LE) ?? 1280
        let height = attrs[0x02].flatMap(readUInt16LE) ?? 720
        let fps = attrs[0x03]?.first ?? 30
        let pt = rtp[0x01]?.first ?? 99
        let ssrc = rtp[0x02].flatMap(readUInt32LE) ?? 0
        let maxBitrate = rtp[0x03].flatMap(readUInt16LE) ?? 800
        let minRTCP = rtp[0x04].flatMap(readFloatLE) ?? 0.5
        let maxMTU = rtp[0x05].flatMap(readUInt16LE) ?? 1378

        return HAPSelectedVideoParameters(
            width: width,
            height: height,
            frameRate: fps,
            payloadType: pt,
            ssrc: ssrc,
            maxBitrateKbps: maxBitrate,
            minRTCPInterval: minRTCP,
            maxMTU: maxMTU
        )
    }

    private static func decodeSelectedAudio(_ data: Data) throws -> HAPSelectedAudioParameters? {
        let dict = try decodeCameraDictionary(data)
        let codecType = dict[0x01]?.first ?? 2
        let params = try dict[0x02].map(decodeCameraDictionary) ?? [:]
        let rtp = try dict[0x03].map(decodeCameraDictionary) ?? [:]

        let channels = params[0x01]?.first ?? 1
        let sampleRateCode = params[0x03]?.first ?? 1
        let rtpTime = params[0x04]?.first ?? 30
        let pt = rtp[0x01]?.first ?? 110
        let ssrc = rtp[0x02].flatMap(readUInt32LE) ?? 0
        let maxBitrate = rtp[0x03].flatMap(readUInt16LE) ?? 24
        let minRTCP = rtp[0x04].flatMap(readFloatLE) ?? 5.0

        return HAPSelectedAudioParameters(
            codecType: codecType,
            channels: channels,
            sampleRateCode: sampleRateCode,
            rtpTimeMs: rtpTime,
            payloadType: pt,
            ssrc: ssrc,
            maxBitrateKbps: maxBitrate,
            minRTCPInterval: minRTCP
        )
    }

    private static func encodeAddress(_ addr: HAPStreamEndpointAddress) -> Data {
        HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([addr.ipVersion])),
            HAPTLVItem(tag: 0x02, value: Data(addr.address.utf8)),
            HAPTLVItem(tag: 0x03, value: uint16LE(addr.videoPort)),
            HAPTLVItem(tag: 0x04, value: uint16LE(addr.audioPort)),
        ])
    }

    private static func decodeAddress(_ data: Data) throws -> HAPStreamEndpointAddress? {
        let dict = try decodeCameraDictionary(data)
        guard let ipVersion = dict[0x01]?.first,
              let ipData = dict[0x02],
              let ip = String(data: ipData, encoding: .utf8),
              let videoPort = dict[0x03].flatMap(readUInt16LE),
              let audioPort = dict[0x04].flatMap(readUInt16LE)
        else {
            return nil
        }
        return HAPStreamEndpointAddress(ipVersion: ipVersion, address: ip, videoPort: videoPort, audioPort: audioPort)
    }

    private static func encodeSRTP(_ srtp: HAPSRTPParameters) -> Data {
        HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([srtp.cryptoSuite])),
            HAPTLVItem(tag: 0x02, value: srtp.masterKey),
            HAPTLVItem(tag: 0x03, value: srtp.masterSalt),
        ])
    }

    private static func decodeSRTP(_ data: Data) throws -> HAPSRTPParameters? {
        let dict = try decodeCameraDictionary(data)
        guard let suite = dict[0x01]?.first,
              let key = dict[0x02],
              let salt = dict[0x03]
        else {
            return nil
        }
        return HAPSRTPParameters(cryptoSuite: suite, masterKey: key, masterSalt: salt)
    }

    /// Encodes a list of identical-tag TLV items separated by HAP camera `0x00 0x00` delimiters.
    private static func encodeSeparatedList(tag: UInt8, values: [Data]) -> Data {
        var items: [HAPTLVItem] = []
        for (idx, val) in values.enumerated() {
            if idx > 0 {
                items.append(HAPTLVItem(tag: 0x00, value: Data()))
            }
            items.append(HAPTLVItem(tag: tag, value: val))
        }
        return HAPTLV8.encode(items)
    }

    /// Camera TLV dictionary decoder that respects `0x00` as separator instead of merging across it.
    private static func decodeCameraDictionary(_ data: Data) throws -> [UInt8: Data] {
        var dict: [UInt8: Data] = [:]
        var offset = data.startIndex
        var lastTag: UInt8?

        while offset < data.endIndex {
            guard data.distance(from: offset, to: data.endIndex) >= 2 else {
                throw HAPTLV8.DecodeError.truncatedHeader
            }
            let tag = data[offset]
            let length = Int(data[data.index(after: offset)])
            offset = data.index(offset, offsetBy: 2)
            let remaining = data.distance(from: offset, to: data.endIndex)
            guard remaining >= length else {
                throw HAPTLV8.DecodeError.truncatedValue(tag: tag, expected: length, remaining: remaining)
            }
            let next = data.index(offset, offsetBy: length)
            let chunk = Data(data[offset..<next])
            offset = next

            if tag == 0x00 && length == 0 {
                lastTag = nil
                continue
            }
            if lastTag == tag, var existing = dict[tag] {
                existing.append(chunk)
                dict[tag] = existing
            } else {
                dict[tag] = chunk
            }
            lastTag = tag
        }
        return dict
    }

    private static func uint16LE(_ v: UInt16) -> Data {
        var le = v.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    private static func uint32LE(_ v: UInt32) -> Data {
        var le = v.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    private static func readUInt16LE(_ data: Data) -> UInt16? {
        guard data.count == 2 else { return nil }
        let s = data.startIndex
        return UInt16(data[s]) | (UInt16(data[s + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data) -> UInt32? {
        guard data.count == 4 else { return nil }
        let s = data.startIndex
        return UInt32(data[s])
            | (UInt32(data[s + 1]) << 8)
            | (UInt32(data[s + 2]) << 16)
            | (UInt32(data[s + 3]) << 24)
    }

    private static func readFloatLE(_ data: Data) -> Float? {
        guard let bits = readUInt32LE(data) else { return nil }
        return Float(bitPattern: bits)
    }
}
