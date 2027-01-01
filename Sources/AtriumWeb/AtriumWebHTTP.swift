import CryptoKit
import Darwin
import Foundation

/// Parsed HTTP/1.1 request received by `AtriumWebServer`.
public struct WebHTTPRequest: Sendable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let queryItems: [String: String]
    public let headers: [String: String]
    public let body: Data

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// Incremental HTTP/1.1 request parser with bounded body size and O(1) buffer compaction.
public struct WebHTTPRequestParser: Sendable {
    public enum ParseError: Error, Sendable {
        case malformedRequestLine
        case payloadTooLarge
        case headerTooLarge
    }

    public static let maxHeaderBytes = 64 * 1024
    public static let maxBodyBytes = 32 * 1024 * 1024 // 32 MB for .zip backup restores

    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) throws -> [WebHTTPRequest] {
        buffer.append(chunk)
        var parsed: [WebHTTPRequest] = []
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

        while true {
            guard let headerEnd = buffer.range(of: separator) else {
                if buffer.count > Self.maxHeaderBytes {
                    throw ParseError.headerTooLarge
                }
                break
            }

            let headerData = buffer[buffer.startIndex..<headerEnd.lowerBound]
            guard let headerText = String(data: headerData, encoding: .utf8) else {
                throw ParseError.malformedRequestLine
            }

            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                throw ParseError.malformedRequestLine
            }

            let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2 else {
                throw ParseError.malformedRequestLine
            }

            let method = String(parts[0]).uppercased()
            let rawTarget = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            guard contentLength >= 0 && contentLength <= Self.maxBodyBytes else {
                throw ParseError.payloadTooLarge
            }

            let bodyStart = headerEnd.upperBound
            let totalNeeded = buffer.distance(from: buffer.startIndex, to: bodyStart) + contentLength
            guard buffer.count >= totalNeeded else {
                break
            }

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            let body = Data(buffer[bodyStart..<bodyEnd])

            // Re-slice into a fresh Data when consumed so old backing storage is released promptly.
            if bodyEnd == buffer.endIndex {
                buffer = Data()
            } else {
                buffer = Data(buffer[bodyEnd...])
            }

            let (path, queryItems) = Self.parseTarget(rawTarget)
            parsed.append(
                WebHTTPRequest(
                    method: method,
                    rawTarget: rawTarget,
                    path: path,
                    queryItems: queryItems,
                    headers: headers,
                    body: body
                )
            )
        }

        return parsed
    }

    private static func parseTarget(_ rawTarget: String) -> (String, [String: String]) {
        if let components = URLComponents(string: "http://localhost" + (rawTarget.hasPrefix("/") ? rawTarget : "/\(rawTarget)")) {
            var map: [String: String] = [:]
            for item in components.queryItems ?? [] {
                map[item.name] = item.value ?? ""
            }
            return (components.path, map)
        }
        let split = rawTarget.split(separator: "?", maxSplits: 1)
        let path = String(split.first ?? "/")
        return (path.removingPercentEncoding ?? path, [:])
    }
}

/// Outbound HTTP/1.1 response with hardened default web security headers.
public struct WebHTTPResponse: Sendable {
    public let statusCode: Int
    public let reason: String
    public var headers: [(String, String)]
    public let body: Data

    public init(
        statusCode: Int = 200,
        reason: String = "OK",
        contentType: String,
        body: Data,
        extraHeaders: [(String, String)] = []
    ) {
        self.statusCode = statusCode
        self.reason = reason
        self.body = body
        var hdrs: [(String, String)] = [
            ("Content-Type", contentType),
            ("Content-Length", String(body.count)),
            ("X-Content-Type-Options", "nosniff"),
            ("X-Frame-Options", "DENY"),
            ("Referrer-Policy", "strict-origin-when-cross-origin"),
            ("Cross-Origin-Resource-Policy", "same-origin"),
            ("Permissions-Policy", "camera=(), geolocation=(), microphone=()"),
            ("Vary", "Sec-Fetch-Dest, Sec-Fetch-Mode, Sec-Fetch-Site"),
            ("Connection", "close"),
        ]
        hdrs.append(contentsOf: extraHeaders)
        self.headers = hdrs
    }

    public func serialize() -> Data {
        var head = "HTTP/1.1 \(statusCode) \(reason)\r\n"
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    public static func html(_ htmlString: String, cspNonce: String) -> WebHTTPResponse {
        let csp = [
            "default-src 'self'",
            "script-src 'nonce-\(cspNonce)' 'self'",
            "style-src 'self'",
            "img-src 'self' data: blob:",
            "connect-src 'self'",
            "object-src 'none'",
            "base-uri 'none'",
            "frame-ancestors 'none'",
            "form-action 'self'",
        ].joined(separator: "; ")

        return WebHTTPResponse(
            statusCode: 200,
            reason: "OK",
            contentType: "text/html; charset=utf-8",
            body: Data(htmlString.utf8),
            extraHeaders: [
                ("Content-Security-Policy", csp),
                ("Cache-Control", "no-store"),
            ]
        )
    }

    public static func asset(_ text: String, contentType: String) -> WebHTTPResponse {
        WebHTTPResponse(
            statusCode: 200,
            reason: "OK",
            contentType: contentType,
            body: Data(text.utf8),
            extraHeaders: [
                ("Cache-Control", "no-cache"),
            ]
        )
    }

    public static func json(_ data: Data, statusCode: Int = 200, reason: String = "OK") -> WebHTTPResponse {
        WebHTTPResponse(
            statusCode: statusCode,
            reason: reason,
            contentType: "application/json; charset=utf-8",
            body: data,
            extraHeaders: [
                ("Cache-Control", "no-store"),
            ]
        )
    }

    public static func jsonEncodable<T: Encodable>(_ value: T, statusCode: Int = 200, reason: String = "OK") -> WebHTTPResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else {
            return .error(statusCode: 500, reason: "Internal Server Error", message: "Failed to encode response JSON.")
        }
        return .json(data, statusCode: statusCode, reason: reason)
    }

    public static func error(statusCode: Int, reason: String, message: String) -> WebHTTPResponse {
        struct ErrorPayload: Encodable {
            let ok = false
            let error: String
        }
        return .jsonEncodable(ErrorPayload(error: message), statusCode: statusCode, reason: reason)
    }

    public static func binary(
        _ data: Data,
        contentType: String,
        downloadFilename: String? = nil,
        cacheControl: String = "no-store"
    ) -> WebHTTPResponse {
        var extra: [(String, String)] = [("Cache-Control", cacheControl)]
        if let downloadFilename {
            let safeName = downloadFilename.replacingOccurrences(of: "\"", with: "")
            extra.append(("Content-Disposition", "attachment; filename=\"\(safeName)\""))
        }
        return WebHTTPResponse(
            statusCode: 200,
            reason: "OK",
            contentType: contentType,
            body: data,
            extraHeaders: extra
        )
    }

    /// Generates a cryptographically random base64 CSP nonce per HTML response.
    public static func generateCSPNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }
}

/// Discovers reachable URLs for Atrium's built-in Web Dashboard (Bonjour `.local`, LAN IPv4, loopback).
public enum AtriumNetworkAddresses {
    public static func dashboardURLs(port: UInt16, bindAllInterfaces: Bool) -> [String] {
        var urls: [String] = []
        if bindAllInterfaces {
            let host = ProcessInfo.processInfo.hostName
            if !host.isEmpty {
                let normalized = host.hasSuffix(".local") ? host : "\(host).local"
                urls.append("http://\(normalized):\(port)")
            }
            for ip in activeIPv4Addresses() {
                let url = "http://\(ip):\(port)"
                if !urls.contains(url) {
                    urls.append(url)
                }
            }
        }
        let local = "http://127.0.0.1:\(port)"
        if !urls.contains(local) {
            urls.append(local)
        }
        return urls
    }

    public static func primaryURL(port: UInt16, bindAllInterfaces: Bool) -> URL? {
        guard let first = dashboardURLs(port: port, bindAllInterfaces: bindAllInterfaces).first else {
            return nil
        }
        return URL(string: first)
    }

    public static func activeIPv4Addresses() -> [String] {
        var results: [String] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return results
        }
        defer { freeifaddrs(first) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET)
            else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            // Prefer Ethernet/Wi-Fi (en*) and Tailscale/VPN tunnels (utun*)
            guard name.hasPrefix("en") || name.hasPrefix("utun") || name.hasPrefix("bridge") else {
                continue
            }
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuf,
                socklen_t(hostBuf.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if status == 0 {
                let rawBytes = hostBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let ip = String(decoding: rawBytes, as: UTF8.self)
                // Ignore link-local 169.254.x.x
                if !ip.hasPrefix("169.254.") && !results.contains(ip) {
                    results.append(ip)
                }
            }
        }
        return results
    }
}
