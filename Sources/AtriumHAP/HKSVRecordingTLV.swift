import Foundation

/// Decoded controller write to `SetupDataStreamTransport` (`UUID: 131`).
public struct HAPSetupDataStreamRequest: Sendable, Equatable {
    /// `0x00` = Start Session
    public let sessionCommand: UInt8
    /// `0x00` = HomeKit Data Stream (TCP)
    public let transportType: UInt8
    /// 32-byte random controller salt for HDS HKDF-SHA512 key derivation.
    public let controllerKeySalt: Data
}

/// Accessory response for `SetupDataStreamTransport` (`UUID: 131`).
public struct HAPSetupDataStreamResponse: Sendable, Equatable {
    public let status: UInt8 // 0x00 = Success
    public let tcpPort: UInt16
    public let accessoryKeySalt: Data // 32 bytes

    public init(status: UInt8 = 0x00, tcpPort: UInt16, accessoryKeySalt: Data) {
        self.status = status
        self.tcpPort = tcpPort
        self.accessoryKeySalt = accessoryKeySalt
    }
}

/// Parsed summary of `SelectedCameraRecordingConfiguration` (`UUID: 209`) written by the Home Hub.
public struct HKSVSelectedRecordingConfiguration: Sendable, Equatable {
    public let prebufferLengthMs: UInt32
    public let fragmentLengthMs: UInt32
    public let videoWidth: UInt16
    public let videoHeight: UInt16
    public let videoFrameRate: UInt8
    public let audioEnabled: Bool
}

/// TLV8 encoders & decoders for HomeKit Secure Video (`CameraRecordingManagement` +
/// `DataStreamTransportManagement`), using HAP's `0x00 0x00` list separator convention.
public enum HKSVRecordingTLV {
    // MARK: - DataStreamTransportManagement (UUID 129)

    /// `SupportedDataStreamTransportConfiguration` (`130`): HomeKit Data Stream over TCP (`0x00`).
    public static func encodeSupportedDataStreamTransport() -> Data {
        let transportConfig = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])), // Transport Type: HomeKit Data Stream
        ])
        return HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: transportConfig),
        ])
    }

    public static func decodeSetupDataStreamRequest(_ data: Data) throws -> HAPSetupDataStreamRequest? {
        let dict = try decodeDict(data)
        guard let cmd = dict[0x01]?.first,
              let transport = dict[0x02]?.first,
              let salt = dict[0x03],
              salt.count == 32
        else {
            return nil
        }
        return HAPSetupDataStreamRequest(sessionCommand: cmd, transportType: transport, controllerKeySalt: salt)
    }

    public static func encodeSetupDataStreamResponse(_ resp: HAPSetupDataStreamResponse) -> Data {
        let params = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: uint16LE(resp.tcpPort)),
        ])
        return HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([resp.status])),
            HAPTLVItem(tag: 0x02, value: params),
            HAPTLVItem(tag: 0x03, value: resp.accessoryKeySalt),
        ])
    }

    // MARK: - CameraRecordingManagement (UUID 204)

    /// `SupportedCameraRecordingConfiguration` (`205`):
    /// Prebuffer = 4000 ms, EventTrigger = Motion (`0x01`), Fragmented MP4 (`0x00`) with 4000 ms fragments.
    public static func encodeSupportedCameraRecordingConfiguration(
        prebufferLengthMs: UInt32 = 4_000,
        fragmentLengthMs: UInt32 = 4_000
    ) -> Data {
        let containerParams = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: uint32LE(fragmentLengthMs)),
        ])
        let containerConfig = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])), // Fragmented MP4
            HAPTLVItem(tag: 0x02, value: containerParams),
        ])
        return HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: uint32LE(prebufferLengthMs)),
            HAPTLVItem(tag: 0x02, value: uint64LE(0x01)), // Motion trigger
            HAPTLVItem(tag: 0x03, value: containerConfig),
        ])
    }

    /// `SupportedVideoRecordingConfiguration` (`206`): H.264 with camera's HKSV-eligible resolutions.
    public static func encodeSupportedVideoRecordingConfiguration(
        _ profile: HAPCameraStreamingProfile
    ) -> Data {
        var params = encodeSeparatedList(tag: 0x01, values: profile.h264Profiles.map { Data([$0]) })
        params.append(encodeSeparatedList(tag: 0x02, values: profile.h264Levels.map { Data([$0]) }))

        let attrs = encodeSeparatedList(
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
        codecConfig.append(attrs)

        return HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: codecConfig),
        ])
    }

    /// `SupportedAudioRecordingConfiguration` (`207`): AAC-LC mono supporting 16/24/32/44.1/48 kHz.
    public static func encodeSupportedAudioRecordingConfiguration(
        sampleRateHz: Int? = nil
    ) -> Data {
        // HAP Recording Audio Sample Rate codes:
        // 0 = 8kHz, 1 = 16kHz, 2 = 24kHz, 3 = 32kHz, 4 = 44.1kHz, 5 = 48kHz
        let rateCodes: [UInt8]
        switch sampleRateHz {
        case 16_000: rateCodes = [1, 2]
        case 24_000: rateCodes = [2, 1]
        case 48_000: rateCodes = [5, 2, 1]
        default: rateCodes = [1, 2, 5]
        }

        var params = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x01])), // 1 channel
            HAPTLVItem(tag: 0x02, value: Data([0x00])), // Variable bitrate
        ])
        params.append(encodeSeparatedList(tag: 0x03, values: rateCodes.map { Data([$0]) }))

        let codecConfig = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])), // AAC-LC
            HAPTLVItem(tag: 0x02, value: params),
        ])

        return HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: codecConfig),
        ])
    }

    /// Decodes `SelectedCameraRecordingConfiguration` (`209`) written by the Apple Home Hub.
    public static func decodeSelectedCameraRecordingConfiguration(_ data: Data) throws -> HKSVSelectedRecordingConfiguration? {
        guard !data.isEmpty else { return nil }
        let top = try decodeDict(data)

        var prebufferMs: UInt32 = 4_000
        var fragmentMs: UInt32 = 4_000
        if let generalData = top[0x01] {
            let general = try decodeDict(generalData)
            if let pre = general[0x01].flatMap(readUInt32LE) { prebufferMs = pre }
            if let containerData = general[0x02] {
                let container = try decodeDict(containerData)
                if let paramsData = container[0x02] {
                    let params = try decodeDict(paramsData)
                    if let frag = params[0x01].flatMap(readUInt32LE) { fragmentMs = frag }
                }
            }
        }

        var width: UInt16 = 1280
        var height: UInt16 = 720
        var fps: UInt8 = 30
        if let videoData = top[0x02] {
            let video = try decodeDict(videoData)
            if let attrData = video[0x03] {
                let attr = try decodeDict(attrData)
                if let w = attr[0x01].flatMap(readUInt16LE) { width = w }
                if let h = attr[0x02].flatMap(readUInt16LE) { height = h }
                if let f = attr[0x03]?.first { fps = f }
            }
        }

        let audioEnabled = (top[0x03] != nil)
        return HKSVSelectedRecordingConfiguration(
            prebufferLengthMs: prebufferMs,
            fragmentLengthMs: fragmentMs,
            videoWidth: width,
            videoHeight: height,
            videoFrameRate: fps,
            audioEnabled: audioEnabled
        )
    }

    // MARK: - Helpers

    private static func encodeSeparatedList(tag: UInt8, values: [Data]) -> Data {
        var items: [HAPTLVItem] = []
        for (idx, val) in values.enumerated() {
            if idx > 0 { items.append(HAPTLVItem(tag: 0x00, value: Data())) }
            items.append(HAPTLVItem(tag: tag, value: val))
        }
        return HAPTLV8.encode(items)
    }

    private static func decodeDict(_ data: Data) throws -> [UInt8: Data] {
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

    private static func uint64LE(_ v: UInt64) -> Data {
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
}
