import Foundation

/// Parsed HAP-IP HTTP/1.1 request.
public struct HAPHTTPRequest: Sendable, Equatable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let queryItems: [String: String]
    public let headers: [String: String]
    public let body: Data

    public init(
        method: String,
        rawTarget: String,
        path: String,
        queryItems: [String: String],
        headers: [String: String],
        body: Data
    ) {
        self.method = method
        self.rawTarget = rawTarget
        self.path = path
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// HAP-IP HTTP/1.1 or `EVENT/1.0` response builder.
public struct HAPHTTPResponse: Sendable, Equatable {
    public let protocolVersion: String
    public let statusCode: Int
    public let reasonPhrase: String
    public let contentType: String?
    public let body: Data

    public init(
        protocolVersion: String = "HTTP/1.1",
        statusCode: Int,
        reasonPhrase: String,
        contentType: String? = nil,
        body: Data = Data()
    ) {
        self.protocolVersion = protocolVersion
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.contentType = contentType
        self.body = body
    }

    public static func tlv(_ data: Data, statusCode: Int = 200, reason: String = "OK") -> HAPHTTPResponse {
        HAPHTTPResponse(statusCode: statusCode, reasonPhrase: reason, contentType: "application/pairing+tlv8", body: data)
    }

    public static func hapJSON(_ data: Data, statusCode: Int = 200, reason: String = "OK") -> HAPHTTPResponse {
        HAPHTTPResponse(statusCode: statusCode, reasonPhrase: reason, contentType: "application/hap+json", body: data)
    }

    public static func jpeg(_ data: Data) -> HAPHTTPResponse {
        HAPHTTPResponse(statusCode: 200, reasonPhrase: "OK", contentType: "image/jpeg", body: data)
    }

    public static func eventJSON(_ data: Data) -> HAPHTTPResponse {
        HAPHTTPResponse(
            protocolVersion: "EVENT/1.0",
            statusCode: 200,
            reasonPhrase: "OK",
            contentType: "application/hap+json",
            body: data
        )
    }

    public static let noContent = HAPHTTPResponse(statusCode: 204, reasonPhrase: "No Content")
    public static let badRequest = HAPHTTPResponse(statusCode: 400, reasonPhrase: "Bad Request")
    public static let notFound = HAPHTTPResponse(statusCode: 404, reasonPhrase: "Not Found")
    public static let unprocessableEntity = HAPHTTPResponse(statusCode: 422, reasonPhrase: "Unprocessable Entity")
    public static let internalError = HAPHTTPResponse(statusCode: 500, reasonPhrase: "Internal Server Error")

    public func serialize() -> Data {
        var lines = ["\(protocolVersion) \(statusCode) \(reasonPhrase)"]
        if let contentType {
            lines.append("Content-Type: \(contentType)")
        }
        if statusCode != 204 {
            lines.append("Content-Length: \(body.count)")
        }
        lines.append("")
        lines.append("")
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        return data
    }
}

/// Incremental HAP-IP HTTP/1.1 request parser handling persistent connections,
/// `Content-Length`, and `Transfer-Encoding: chunked`.
public struct HAPHTTPRequestParser: Sendable {
    public enum ParseError: Error, Sendable, Equatable {
        case malformedRequestLine
        case bufferOverflow
        case malformedChunkedBody
    }

    private var buffer = Data()
    private let maxBufferBytes: Int

    public init(maxBufferBytes: Int = 2 * 1024 * 1024) {
        self.maxBufferBytes = maxBufferBytes
    }

    public mutating func append(_ chunk: Data) throws -> [HAPHTTPRequest] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        if buffer.count > maxBufferBytes {
            buffer.removeAll(keepingCapacity: false)
            throw ParseError.bufferOverflow
        }

        var requests: [HAPHTTPRequest] = []
        let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

        while let headerEnd = buffer.range(of: headerDelimiter) {
            let headerBytes = buffer[buffer.startIndex..<headerEnd.lowerBound]
            guard let headerText = String(data: headerBytes, encoding: .utf8) else {
                throw ParseError.malformedRequestLine
            }

            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                throw ParseError.malformedRequestLine
            }

            let parts = requestLine.split(separator: " ")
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

            let bodyStart = headerEnd.upperBound
            let bodyData: Data
            let consumedCount: Int

            if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
                guard let (decoded, bodyBytesConsumed) = try parseChunkedBody(startingAt: bodyStart) else {
                    break // wait for more bytes
                }
                bodyData = decoded
                consumedCount = buffer.distance(from: buffer.startIndex, to: bodyStart) + bodyBytesConsumed
            } else {
                let contentLength = headers["content-length"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
                let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
                guard available >= contentLength else {
                    break // wait for remaining body bytes
                }
                let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
                bodyData = Data(buffer[bodyStart..<bodyEnd])
                consumedCount = buffer.distance(from: buffer.startIndex, to: bodyEnd)
            }

            buffer.removeFirst(consumedCount)

            let (path, queryItems) = splitTarget(rawTarget)
            requests.append(
                HAPHTTPRequest(
                    method: method,
                    rawTarget: rawTarget,
                    path: path,
                    queryItems: queryItems,
                    headers: headers,
                    body: bodyData
                )
            )
        }

        if buffer.isEmpty {
            if buffer.startIndex > 0 {
                buffer = Data()
            }
        } else if buffer.startIndex >= 65_536 {
            buffer = Data(buffer)
        }

        return requests
    }

    private func parseChunkedBody(startingAt start: Data.Index) throws -> (Data, Int)? {
        var out = Data()
        var cursor = start
        let crlf = Data([0x0D, 0x0A])

        while true {
            guard let lineEnd = buffer.range(of: crlf, in: cursor..<buffer.endIndex) else {
                return nil
            }
            guard let sizeLine = String(data: buffer[cursor..<lineEnd.lowerBound], encoding: .utf8) else {
                throw ParseError.malformedChunkedBody
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16) else {
                throw ParseError.malformedChunkedBody
            }

            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                // Expect trailing CRLF (or trailers + CRLFCRLF)
                guard let trailing = buffer.range(of: crlf, in: cursor..<buffer.endIndex) else {
                    return nil
                }
                cursor = trailing.upperBound
                return (out, buffer.distance(from: start, to: cursor))
            }

            let available = buffer.distance(from: cursor, to: buffer.endIndex)
            guard available >= chunkSize + 2 else {
                return nil
            }

            let dataEnd = buffer.index(cursor, offsetBy: chunkSize)
            out.append(buffer[cursor..<dataEnd])
            cursor = buffer.index(dataEnd, offsetBy: 2) // skip \r\n
        }
    }

    private func splitTarget(_ target: String) -> (String, [String: String]) {
        guard let qIndex = target.firstIndex(of: "?") else {
            return (target, [:])
        }
        let path = String(target[..<qIndex])
        let query = String(target[target.index(after: qIndex)...])
        var items: [String: String] = [:]
        for pair in query.split(separator: "&") {
            if let eq = pair.firstIndex(of: "=") {
                let k = String(pair[..<eq]).removingPercentEncoding ?? String(pair[..<eq])
                let v = String(pair[pair.index(after: eq)...]).removingPercentEncoding ?? String(pair[pair.index(after: eq)...])
                items[k] = v
            } else {
                let k = String(pair)
                items[k] = ""
            }
        }
        return (path, items)
    }
}
