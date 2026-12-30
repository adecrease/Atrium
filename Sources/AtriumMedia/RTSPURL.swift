import Foundation

/// Errors thrown by the pure-Swift RTSP/RTSPS media ingest pipeline.
public enum MediaError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case connectionFailed(String)
    case tlsPinMismatch(expected: String, actual: String)
    case rtspProtocolError(String)
    case rtspStatusError(code: Int, reason: String)
    case authenticationRequired
    case noVideoTrackFound
    case unsupportedCodec(String)
    case timeout(String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid RTSP/RTSPS URL: \(raw)"
        case .connectionFailed(let detail):
            return "RTSP connection failed: \(detail)"
        case .tlsPinMismatch(let expected, let actual):
            return "RTSPS TLS certificate pin mismatch (expected \(expected), got \(actual))."
        case .rtspProtocolError(let detail):
            return "RTSP protocol error: \(detail)"
        case .rtspStatusError(let code, let reason):
            return "RTSP server returned \(code) \(reason)"
        case .authenticationRequired:
            return "RTSP server requires authentication (401)."
        case .noVideoTrackFound:
            return "SDP response did not contain a supported H.264 video track."
        case .unsupportedCodec(let codec):
            return "Unsupported media codec: \(codec)"
        case .timeout(let step):
            return "Timed out waiting for RTSP \(step)."
        case .disconnected:
            return "RTSP connection closed."
        }
    }
}

/// TLS verification policy for `rtsps://` connections over `Network.framework`.
public enum RTSPTLSPolicy: Sendable, Equatable {
    /// Use the macOS system trust store.
    case system
    /// Require the leaf certificate DER SHA-256 fingerprint to match (lowercase hex, no colons).
    case pinnedSHA256(String)
    /// Trust on first use (leaf SHA-256 is captured and exposed via `observedFingerprint`).
    case trustOnFirstUse
}

/// Parsed RFC 2326 `rtsp://` or `rtsps://` URL with UniFi Protect `?enableSrtp` normalization.
public struct RTSPURL: Sendable, Equatable, CustomStringConvertible {
    public let isTLS: Bool
    public let host: String
    public let port: UInt16
    public let path: String
    public let query: String?
    public let username: String?
    public let password: String?

    public var scheme: String { isTLS ? "rtsps" : "rtsp" }
    public var defaultPort: UInt16 { isTLS ? 322 : 554 }

    /// Request URI suitable for RTSP `OPTIONS` / `DESCRIBE` / `PLAY` lines (credentials stripped).
    public var requestURI: String {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        let portPart = port == defaultPort ? "" : ":\(port)"
        let queryPart = query.map { "?\($0)" } ?? ""
        return "\(scheme)://\(hostPart)\(portPart)\(path)\(queryPart)"
    }

    /// Base URI without query string, used when resolving relative SDP `a=control:` attributes.
    public var baseURIWithoutQuery: String {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        let portPart = port == defaultPort ? "" : ":\(port)"
        return "\(scheme)://\(hostPart)\(portPart)\(path)"
    }

    public var description: String { requestURI }

    /// Parses an `rtsp://` or `rtsps://` URL.
    ///
    /// When `stripEnableSrtp` is true (default), UniFi Protect's `?enableSrtp` query flag is
    /// removed so the camera delivers standard TCP-interleaved RTP inside the TLS tunnel
    /// without redundant SRTP layering.
    public init(parsing rawString: String, stripEnableSrtp: Bool = true) throws {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "rtsp" || rawScheme == "rtsps",
              let host = components.host,
              !host.isEmpty
        else {
            throw MediaError.invalidURL(rawString)
        }

        let isTLS = (rawScheme == "rtsps")
        let defaultPort: UInt16 = isTLS ? 322 : 554
        let port: UInt16
        if let explicitPort = components.port {
            guard explicitPort > 0 && explicitPort <= Int(UInt16.max) else {
                throw MediaError.invalidURL(rawString)
            }
            port = UInt16(explicitPort)
        } else {
            port = defaultPort
        }

        let normalizedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath

        var resolvedQuery: String?
        if let items = components.queryItems, !items.isEmpty {
            let filtered = stripEnableSrtp
                ? items.filter { $0.name.caseInsensitiveCompare("enableSrtp") != .orderedSame }
                : items
            if !filtered.isEmpty {
                var queryComponents = URLComponents()
                queryComponents.queryItems = filtered
                resolvedQuery = queryComponents.percentEncodedQuery
            }
        }

        self.isTLS = isTLS
        self.host = host
        self.port = port
        self.path = normalizedPath
        self.query = resolvedQuery
        self.username = components.user
        self.password = components.password
    }

    /// Resolves an SDP `a=control:` attribute against `Content-Base` / `Content-Location` or this URL.
    public func resolveControl(_ control: String, contentBase: String? = nil) -> String {
        let trimmed = control.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "*" {
            return contentBase ?? requestURI
        }
        if trimmed.lowercased().hasPrefix("rtsp://") || trimmed.lowercased().hasPrefix("rtsps://") {
            return trimmed
        }

        // RFC 2326 §C.1.1: resolve relative control URLs against Content-Base or request base.
        let rawBase = contentBase ?? baseURIWithoutQuery
        let baseWithoutQuery: String
        if let qIndex = rawBase.firstIndex(of: "?") {
            baseWithoutQuery = String(rawBase[..<qIndex])
        } else {
            baseWithoutQuery = rawBase
        }

        if trimmed.hasPrefix("/") {
            let hostPart = host.contains(":") ? "[\(host)]" : host
            let portPart = port == defaultPort ? "" : ":\(port)"
            return "\(scheme)://\(hostPart)\(portPart)\(trimmed)"
        }

        if baseWithoutQuery.hasSuffix("/") {
            return baseWithoutQuery + trimmed
        }
        return baseWithoutQuery + "/" + trimmed
    }
}
