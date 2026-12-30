import CryptoKit
import Foundation
import Security
import os

/// Utilities for computing normalized SHA-256 certificate fingerprints.
public enum TLSCertificateFingerprint {
    /// Computes lowercase hex SHA-256 over DER-encoded certificate bytes.
    public static func sha256Hex(derData: Data) -> String {
        let digest = SHA256.hash(data: derData)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts the leaf certificate from a `SecTrust` object and returns its SHA-256 hex digest.
    public static func sha256Hex(from serverTrust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leaf = chain.first
        else {
            return nil
        }
        let derData = SecCertificateCopyData(leaf) as Data
        return sha256Hex(derData: derData)
    }
}

/// Evaluates a leaf certificate fingerprint against a `TLSPinPolicy`.
public enum TLSPinEvaluator {
    public enum Decision: Sendable, Equatable {
        case useSystemTrust
        case trust(fingerprint: String)
        case rejectMismatch(expected: String, actual: String)
    }

    public static func evaluate(policy: TLSPinPolicy, actualFingerprint: String) -> Decision {
        let normalizedActual = TLSPinPolicy.normalizeFingerprint(actualFingerprint)
        switch policy {
        case .system:
            return .useSystemTrust
        case .trustOnFirstUse:
            return .trust(fingerprint: normalizedActual)
        case .pinnedSHA256(let expected):
            let normalizedExpected = TLSPinPolicy.normalizeFingerprint(expected)
            if normalizedExpected == normalizedActual {
                return .trust(fingerprint: normalizedActual)
            }
            return .rejectMismatch(expected: normalizedExpected, actual: normalizedActual)
        }
    }
}

/// `URLSessionDelegate` implementing `TLSPinPolicy` (system trust, SHA-256 pin, or TOFU)
/// for both HTTPS REST requests and WSS WebSocket connections to UniFi Protect.
public final class TLSPinningSessionDelegate: NSObject, URLSessionDelegate, URLSessionWebSocketDelegate, @unchecked Sendable {
    private struct State {
        var observedFingerprint: String?
        var lastError: ProtectError?
    }

    public let policy: TLSPinPolicy
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(policy: TLSPinPolicy) {
        self.policy = policy
    }

    /// The most recently observed leaf certificate SHA-256 fingerprint (lowercase hex).
    public var observedFingerprint: String? {
        state.withLock { $0.observedFingerprint }
    }

    /// The last TLS pin validation error encountered during a handshake, if any.
    public var lastTLSError: ProtectError? {
        state.withLock { $0.lastError }
    }

    /// Clears the last recorded TLS error before starting a new request.
    public func clearLastError() {
        state.withLock { $0.lastError = nil }
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if case .system = policy {
            if let fp = TLSCertificateFingerprint.sha256Hex(from: serverTrust) {
                state.withLock { $0.observedFingerprint = fp }
            }
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let actualFingerprint = TLSCertificateFingerprint.sha256Hex(from: serverTrust) else {
            state.withLock { $0.lastError = .tlsCertificateUnavailable }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        state.withLock { $0.observedFingerprint = actualFingerprint }

        switch TLSPinEvaluator.evaluate(policy: policy, actualFingerprint: actualFingerprint) {
        case .useSystemTrust:
            completionHandler(.performDefaultHandling, nil)

        case .trust:
            state.withLock { $0.lastError = nil }
            completionHandler(.useCredential, URLCredential(trust: serverTrust))

        case .rejectMismatch(let expected, let actual):
            state.withLock { $0.lastError = .tlsPinMismatch(expected: expected, actual: actual) }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
