import Foundation

/// Policy controlling how AtriumProtectPlugin validates TLS certificates for UniFi Protect
/// HTTPS, WebSocket, and RTSPS endpoints (which commonly use self-signed LAN certs).
public enum TLSPinPolicy: Sendable, Codable, Equatable {
    /// Validate against the macOS system trust store.
    case system
    /// Trust a specific leaf certificate whose SHA-256 fingerprint matches (lowercase hex, no colons).
    case pinnedSHA256(String)
    /// Trust on first use (caller captures and persists the presented SHA-256 fingerprint).
    case trustOnFirstUse

    /// Normalizes a SHA-256 fingerprint string by stripping colons/whitespace and lowercasing.
    public static func normalizeFingerprint(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Formats a lowercase hex SHA-256 fingerprint as colon-separated uppercase pairs for display.
    public static func formatFingerprint(_ normalized: String) -> String {
        let clean = normalizeFingerprint(normalized).uppercased()
        var pairs: [String] = []
        pairs.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
            pairs.append(String(clean[index..<next]))
            index = next
        }
        return pairs.joined(separator: ":")
    }
}

/// Application metadata returned by `GET /v1/meta/info`.
public struct ProtectMetaInfo: Sendable, Codable, Equatable {
    public let applicationVersion: String?

    public init(applicationVersion: String? = nil) {
        self.applicationVersion = applicationVersion
    }
}

/// Quality tier names used by the UniFi Protect Integration API RTSPS stream endpoint.
public enum ProtectStreamQuality: String, Sendable, Codable, CaseIterable, Equatable {
    case high
    case medium
    case low
    case package
}

/// Secure RTSPS stream URLs returned by `GET`/`POST /v1/cameras/{id}/rtsps-stream`.
public struct ProtectRTSPSStreams: Sendable, Codable, Equatable {
    public let high: String?
    public let medium: String?
    public let low: String?
    public let package: String?

    public init(
        high: String? = nil,
        medium: String? = nil,
        low: String? = nil,
        package: String? = nil
    ) {
        self.high = high
        self.medium = medium
        self.low = low
        self.package = package
    }

    /// Returns the URL for a specific quality tier if available.
    public func url(for quality: ProtectStreamQuality) -> String? {
        switch quality {
        case .high: high
        case .medium: medium
        case .low: low
        case .package: package
        }
    }

    /// All non-nil quality/URL pairs in descending quality order.
    public var availableStreams: [(quality: ProtectStreamQuality, url: String)] {
        [
            (.high, high),
            (.medium, medium),
            (.low, low),
            (.package, package),
        ].compactMap { quality, url in
            guard let url, !url.isEmpty else { return nil }
            return (quality, url)
        }
    }

    /// Redacts the stream alias token from an RTSPS URL for safe logging/display.
    public static func redactToken(in rtspsURL: String) -> String {
        guard let components = URLComponents(string: rtspsURL) else {
            return rtspsURL
        }
        var redacted = components
        if !components.path.isEmpty && components.path != "/" {
            let trimmed = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed.count > 6 {
                redacted.path = "/\(trimmed.prefix(4))...\(trimmed.suffix(2))"
            } else {
                redacted.path = "/redacted"
            }
        }
        return redacted.string ?? rtspsURL
    }
}

/// Resolution and bitrate profile for a single UniFi Protect RTSPS stream channel.
public struct ProtectStreamChannel: Sendable, Codable, Equatable, Identifiable {
    public let id: Int
    public let name: String
    public let width: Int
    public let height: Int
    public let fps: Int
    public let bitrate: Int
    public let isRTSPEnabled: Bool
    public let rtspAlias: String?

    public init(
        id: Int,
        name: String,
        width: Int,
        height: Int,
        fps: Int,
        bitrate: Int,
        isRTSPEnabled: Bool,
        rtspAlias: String? = nil
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.isRTSPEnabled = isRTSPEnabled
        self.rtspAlias = rtspAlias
    }

    /// True if this channel fits within Apple HomeKit Secure Video's 1080p ceiling
    /// (including 4:3 doorbells like 1600x1200).
    public var fitsHKSVResolutionLimit: Bool {
        max(width, height) <= 1920 && min(width, height) <= 1200
    }
}

/// Hardware capability flags advertised by a UniFi Protect camera.
public struct ProtectCameraFeatureFlags: Sendable, Codable, Equatable {
    public let isDoorbell: Bool
    public let hasPackageCamera: Bool
    public let hasMic: Bool
    public let hasSpeaker: Bool
    public let smartDetectTypes: [String]
    public let audio: [String]

    public init(
        isDoorbell: Bool = false,
        hasPackageCamera: Bool = false,
        hasMic: Bool = false,
        hasSpeaker: Bool = false,
        smartDetectTypes: [String] = [],
        audio: [String] = []
    ) {
        self.isDoorbell = isDoorbell
        self.hasPackageCamera = hasPackageCamera
        self.hasMic = hasMic
        self.hasSpeaker = hasSpeaker
        self.smartDetectTypes = smartDetectTypes
        self.audio = audio
    }
}

/// A camera or doorbell discovered from a UniFi Protect console.
public struct ProtectCamera: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let model: String
    public let macAddress: String?
    public let state: String?
    public let isConnected: Bool
    public let isDoorbell: Bool
    public let videoCodec: String?
    public let statusLightEnabled: Bool?
    public let featureFlags: ProtectCameraFeatureFlags?
    public let channels: [ProtectStreamChannel]

    public init(
        id: String,
        name: String,
        model: String,
        macAddress: String? = nil,
        state: String? = nil,
        isConnected: Bool,
        isDoorbell: Bool,
        videoCodec: String? = nil,
        statusLightEnabled: Bool? = nil,
        featureFlags: ProtectCameraFeatureFlags? = nil,
        channels: [ProtectStreamChannel] = []
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.macAddress = macAddress
        self.state = state
        self.isConnected = isConnected
        self.isDoorbell = isDoorbell
        self.videoCodec = videoCodec
        self.statusLightEnabled = statusLightEnabled
        self.featureFlags = featureFlags
        self.channels = channels
    }
}

/// Two-way audio talkback session returned by `POST /v1/cameras/{id}/talkback-session`.
public struct ProtectTalkbackSession: Sendable, Codable, Equatable {
    public let url: String
    public let codec: String
    public let samplingRate: Int
    public let bitsPerSample: Int

    public init(url: String, codec: String, samplingRate: Int, bitsPerSample: Int = 16) {
        self.url = url
        self.codec = codec
        self.samplingRate = samplingRate
        self.bitsPerSample = bitsPerSample
    }

    /// Parses `rtp://<camera-ip>:<port>` (e.g. `rtp://192.168.0.249:7004`) into `(host, port)`.
    public var rtpEndpoint: (host: String, port: UInt16)? {
        guard let comps = URLComponents(string: url),
              let host = comps.host,
              !host.isEmpty,
              let portInt = comps.port,
              portInt > 0, portInt <= Int(UInt16.max)
        else {
            return nil
        }
        return (host, UInt16(portInt))
    }
}

/// Real-time events emitted by UniFi Protect that drive HomeKit sensors and HKSV recordings.
public enum ProtectEvent: Sendable, Equatable {
    case motionChanged(cameraID: String, isActive: Bool, timestamp: Date)
    case doorbellRing(cameraID: String, timestamp: Date)
    case smartDetection(cameraID: String, types: [String], timestamp: Date)
    case cameraConnectivityChanged(cameraID: String, isConnected: Bool, timestamp: Date)
    case statusLightChanged(cameraID: String, isEnabled: Bool, timestamp: Date)
    case other(eventType: String, deviceID: String?, action: String, timestamp: Date)
}
