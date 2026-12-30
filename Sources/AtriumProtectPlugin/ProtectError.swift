import Foundation

/// Errors thrown by `ProtectClient` when communicating with a UniFi Protect console.
public enum ProtectError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case unauthorized
    case forbidden(String?)
    case notFound(String)
    case httpError(statusCode: Int, message: String?)
    case tlsPinMismatch(expected: String, actual: String)
    case tlsCertificateUnavailable
    case decodingFailed(String)
    case invalidSnapshotData
    case webSocketClosed(code: Int, reason: String?)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid UniFi Protect URL: \(raw)"
        case .unauthorized:
            return "UniFi Protect rejected the API key (HTTP 401 Unauthorized). Check your X-API-Key."
        case .forbidden(let message):
            if let message, !message.isEmpty {
                return "UniFi Protect denied access (HTTP 403 Forbidden): \(message)"
            }
            return "UniFi Protect denied access (HTTP 403 Forbidden)."
        case .notFound(let path):
            return "UniFi Protect endpoint or resource not found (HTTP 404): \(path)"
        case .httpError(let statusCode, let message):
            if let message, !message.isEmpty {
                return "UniFi Protect HTTP \(statusCode): \(message)"
            }
            return "UniFi Protect HTTP \(statusCode)."
        case .tlsPinMismatch(let expected, let actual):
            return "TLS certificate SHA-256 pin mismatch! Expected \(expected), but server presented \(actual)."
        case .tlsCertificateUnavailable:
            return "Server did not present a readable TLS leaf certificate."
        case .decodingFailed(let detail):
            return "Failed to decode UniFi Protect API payload: \(detail)"
        case .invalidSnapshotData:
            return "UniFi Protect snapshot response was empty or not valid JPEG data."
        case .webSocketClosed(let code, let reason):
            if let reason, !reason.isEmpty {
                return "UniFi Protect WebSocket closed (code \(code)): \(reason)"
            }
            return "UniFi Protect WebSocket closed (code \(code))."
        case .networkError(let detail):
            return "Network error communicating with UniFi Protect: \(detail)"
        }
    }
}
