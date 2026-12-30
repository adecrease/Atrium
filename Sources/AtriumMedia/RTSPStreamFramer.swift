import Foundation

/// Parsed RFC 2326 RTSP text response.
public struct RTSPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, reasonPhrase: String, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.headers = headers
        self.body = body
    }

    /// Case-insensitive header lookup.
    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// Parsed `CSeq` integer header.
    public var cseq: Int? {
        header("cseq").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Session identifier stripped of any `;timeout=...` parameter.
    public var sessionID: String? {
        guard let raw = header("session") else { return nil }
        return raw.split(separator: ";", maxSplits: 1).first
            .map { String($0).trimmingCharacters(in: .whitespaces) }
    }

    /// Optional session timeout in seconds advertised in `Session: <id>;timeout=<sec>`.
    public var sessionTimeoutSeconds: Int? {
        guard let raw = header("session") else { return nil }
        for part in raw.split(separator: ";").dropFirst() {
            let trimmed = part.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed.hasPrefix("timeout="),
               let value = Int(trimmed.dropFirst("timeout=".count))
            {
                return value
            }
        }
        return nil
    }

    public var bodyString: String? {
        String(data: body, encoding: .utf8)
    }
}

/// A framed element extracted from a TCP-interleaved RTSP byte stream.
public enum RTSPStreamEvent: Sendable, Equatable {
    case response(RTSPResponse)
    case interleaved(channel: UInt8, payload: Data)
}

/// Stateful incremental parser that separates RTSP/1.0 text responses from RFC 2326 §10.12
/// TCP-interleaved RTP/RTCP binary packets (`$ <channel:1> <length:2> <payload>`).
public struct RTSPStreamFramer: Sendable {
    private var buffer = Data()
    private let maxBufferBytes: Int

    public init(maxBufferBytes: Int = 4 * 1024 * 1024) {
        self.maxBufferBytes = maxBufferBytes
    }

    /// Appends newly received TCP bytes and returns all complete events parsed so far.
    public mutating func append(_ chunk: Data) throws -> [RTSPStreamEvent] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        if buffer.count > maxBufferBytes {
            buffer.removeAll(keepingCapacity: false)
            throw MediaError.rtspProtocolError("RTSP receive buffer exceeded \(maxBufferBytes) bytes")
        }

        var events: [RTSPStreamEvent] = []

        while !buffer.isEmpty {
            // Skip stray CR/LF padding between responses or interleaved packets.
            while let first = buffer.first, first == 0x0D || first == 0x0A {
                buffer.removeFirst()
            }
            guard let firstByte = buffer.first else { break }

            if firstByte == 0x24 { // '$' TCP-interleaved RTP/RTCP frame
                guard buffer.count >= 4 else { break }
                let start = buffer.startIndex
                let channel = buffer[start + 1]
                let length = (Int(buffer[start + 2]) << 8) | Int(buffer[start + 3])
                let totalNeeded = 4 + length
                guard buffer.count >= totalNeeded else { break }

                let payload = Data(buffer[(start + 4)..<(start + totalNeeded)])
                buffer.removeFirst(totalNeeded)
                events.append(.interleaved(channel: channel, payload: payload))
                continue
            }

            // Otherwise expect an RTSP/1.0 response header block terminated by \r\n\r\n.
            let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            guard let headerEndRange = buffer.range(of: headerDelimiter) else {
                // Wait for more bytes unless the buffer clearly has garbage before any header.
                if buffer.count > 64 * 1024 {
                    throw MediaError.rtspProtocolError("RTSP header exceeded 64 KB without CRLFCRLF")
                }
                break
            }

            let headerData = buffer[buffer.startIndex..<headerEndRange.lowerBound]
            guard let headerText = String(data: headerData, encoding: .utf8) else {
                throw MediaError.rtspProtocolError("Non-UTF8 RTSP response headers")
            }

            let (statusCode, reason, headers) = try parseHeaderBlock(headerText)
            let contentLength = headers["content-length"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
            let bodyStart = headerEndRange.upperBound
            let totalNeeded = buffer.distance(from: buffer.startIndex, to: bodyStart) + contentLength

            guard buffer.count >= totalNeeded else {
                // Wait for the rest of the response body (e.g., SDP payload).
                break
            }

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            let body = Data(buffer[bodyStart..<bodyEnd])
            buffer.removeFirst(totalNeeded)

            events.append(
                .response(
                    RTSPResponse(
                        statusCode: statusCode,
                        reasonPhrase: reason,
                        headers: headers,
                        body: body
                    )
                )
            )
        }

        // Reclaim consumed prefix storage: Foundation.Data.removeFirst advances startIndex
        // without releasing leading bytes, which otherwise causes unbounded buffer growth on continuous streams.
        if buffer.isEmpty {
            if buffer.startIndex > 0 {
                buffer = Data()
            }
        } else if buffer.startIndex >= 65_536 {
            buffer = Data(buffer)
        }

        return events
    }

    private func parseHeaderBlock(_ text: String) throws -> (Int, String, [String: String]) {
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            throw MediaError.rtspProtocolError("Empty RTSP status line")
        }

        // Expected: "RTSP/1.0 200 OK"
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2,
              parts[0].uppercased().hasPrefix("RTSP/"),
              let statusCode = Int(parts[1])
        else {
            throw MediaError.rtspProtocolError("Malformed RTSP status line: \(statusLine)")
        }

        let reason = parts.count >= 3 ? String(parts[2]) : ""
        var headers: [String: String] = [:]

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        return (statusCode, reason, headers)
    }
}
