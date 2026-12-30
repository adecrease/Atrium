import AtriumSDK
import Foundation

/// JSON-RPC 2.0 request/response identifier (integer or string).
public enum JSONRPCID: Sendable, Hashable, Codable {
    case int(Int)
    case string(String)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) {
            self = .int(i)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.typeMismatch(
                JSONRPCID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected int or string id")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        }
    }
}

/// JSON-RPC 2.0 error object.
public struct JSONRPCError: Error, Sendable, Codable, Equatable, LocalizedError {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var errorDescription: String? {
        "JSON-RPC error \(code): \(message)"
    }

    public static let parseError = JSONRPCError(code: -32700, message: "Parse error")
    public static let invalidRequest = JSONRPCError(code: -32600, message: "Invalid Request")
    public static func methodNotFound(_ method: String) -> JSONRPCError {
        JSONRPCError(code: -32601, message: "Method not found: \(method)")
    }
    public static func invalidParams(_ detail: String) -> JSONRPCError {
        JSONRPCError(code: -32602, message: "Invalid params: \(detail)")
    }
    public static func internalError(_ detail: String) -> JSONRPCError {
        JSONRPCError(code: -32603, message: detail)
    }
    public static let unauthorized = JSONRPCError(code: -32001, message: "Unauthorized session token")
}

/// JSON-RPC 2.0 request or notification (notification when `id == nil`).
public struct JSONRPCRequest: Sendable, Codable, Equatable {
    public let jsonrpc: String
    public let id: JSONRPCID?
    public let method: String
    public let params: JSONValue?

    public init(id: JSONRPCID? = nil, method: String, params: JSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

/// JSON-RPC 2.0 response.
public struct JSONRPCResponse: Sendable, Codable, Equatable {
    public let jsonrpc: String
    public let id: JSONRPCID?
    public let result: JSONValue?
    public let error: JSONRPCError?

    public init(id: JSONRPCID?, result: JSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: JSONRPCID?, error: JSONRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }
}

/// Decoded inbound NDJSON message (either a request/notification or a response to an outbound request).
public enum JSONRPCMessage: Sendable, Equatable {
    case request(JSONRPCRequest)
    case response(JSONRPCResponse)

    public static func decode(from lineData: Data) throws -> JSONRPCMessage {
        guard let raw = try JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            throw JSONRPCError.parseError
        }
        let decoder = JSONDecoder()
        if raw["method"] != nil {
            return .request(try decoder.decode(JSONRPCRequest.self, from: lineData))
        } else if raw["result"] != nil || raw["error"] != nil {
            return .response(try decoder.decode(JSONRPCResponse.self, from: lineData))
        } else {
            throw JSONRPCError.invalidRequest
        }
    }
}
