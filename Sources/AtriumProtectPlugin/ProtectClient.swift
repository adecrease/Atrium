import Foundation
import OSLog

/// Configuration required to connect `ProtectClient` to a local UniFi Protect console.
public struct ProtectClientConfiguration: Sendable, Equatable {
    public let host: String
    public let port: Int
    public let apiKey: String
    public let tlsPolicy: TLSPinPolicy
    public let requestTimeout: TimeInterval

    public init(
        host: String,
        port: Int = 443,
        apiKey: String,
        tlsPolicy: TLSPinPolicy = .trustOnFirstUse,
        requestTimeout: TimeInterval = 15
    ) {
        self.host = host
        self.port = port
        self.apiKey = apiKey
        self.tlsPolicy = tlsPolicy
        self.requestTimeout = requestTimeout
    }
}

/// Async UniFi Protect Integration API v1 client supporting REST queries, snapshots,
/// RTSPS stream discovery/creation, TOFU/pinned TLS, and auto-reconnecting WebSocket events.
public final class ProtectClient: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "protect")
    private static let integrationBasePath = "/proxy/protect/integration/v1"

    public let configuration: ProtectClientConfiguration
    private let tlsDelegate: TLSPinningSessionDelegate
    private let session: URLSession

    public init(
        configuration: ProtectClientConfiguration,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.configuration = configuration
        self.tlsDelegate = TLSPinningSessionDelegate(policy: configuration.tlsPolicy)

        let urlConfig = sessionConfiguration ?? {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = configuration.requestTimeout
            cfg.timeoutIntervalForResource = max(configuration.requestTimeout * 2, 60)
            cfg.waitsForConnectivity = false
            return cfg
        }()

        self.session = URLSession(
            configuration: urlConfig,
            delegate: tlsDelegate,
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Cancels all active tasks and releases the underlying `URLSession`.
    public func close() {
        session.invalidateAndCancel()
    }

    /// The leaf TLS certificate SHA-256 fingerprint observed from the Protect console, if any.
    public var observedServerFingerprint: String? {
        tlsDelegate.observedFingerprint
    }

    // MARK: - REST Endpoints

    /// Fetches UniFi Protect application metadata (`GET /v1/meta/info`).
    public func fetchMetaInfo() async throws -> ProtectMetaInfo {
        let data = try await sendREST(method: "GET", path: "/meta/info")
        return try ProtectPayloadParser.decodeMetaInfo(from: data)
    }

    /// Lists all cameras and doorbells adopted on the console (`GET /v1/cameras`).
    public func fetchCameras() async throws -> [ProtectCamera] {
        let data = try await sendREST(method: "GET", path: "/cameras")
        return try ProtectPayloadParser.decodeCameras(from: data)
    }

    /// Fetches raw JSON data for `GET /v1/cameras` (useful for CLI diagnostics).
    public func fetchCamerasRawJSON() async throws -> Data {
        try await sendREST(method: "GET", path: "/cameras")
    }

    /// Fetches detailed state for a single camera (`GET /v1/cameras/{id}`).
    public func fetchCamera(id: String) async throws -> ProtectCamera {
        let encodedID = try encodePathSegment(id)
        let data = try await sendREST(method: "GET", path: "/cameras/\(encodedID)")
        return try ProtectPayloadParser.decodeCamera(from: data)
    }

    /// Turns a camera's physical status LED on or off (`PATCH /v1/cameras/{id}` with `ledSettings.isEnabled`).
    @discardableResult
    public func setStatusLight(cameraID: String, enabled: Bool) async throws -> ProtectCamera {
        struct PatchBody: Encodable {
            struct LEDSettings: Encodable {
                let isEnabled: Bool
            }
            let ledSettings: LEDSettings
        }
        let encodedID = try encodePathSegment(cameraID)
        let body = try JSONEncoder().encode(PatchBody(ledSettings: .init(isEnabled: enabled)))
        let data = try await sendREST(
            method: "PATCH",
            path: "/cameras/\(encodedID)",
            body: body,
            contentType: "application/json"
        )
        return try ProtectPayloadParser.decodeCamera(from: data)
    }

    /// Fetches currently enabled RTSPS stream URLs (`GET /v1/cameras/{id}/rtsps-stream`).
    public func fetchRTSPSStreams(cameraID: String) async throws -> ProtectRTSPSStreams {
        let encodedID = try encodePathSegment(cameraID)
        let data = try await sendREST(method: "GET", path: "/cameras/\(encodedID)/rtsps-stream")
        return try ProtectPayloadParser.decodeRTSPSStreams(from: data)
    }

    /// Creates or enables RTSPS stream URLs for the specified qualities (`POST /v1/cameras/{id}/rtsps-stream`).
    public func createRTSPSStreams(
        cameraID: String,
        qualities: [ProtectStreamQuality]
    ) async throws -> ProtectRTSPSStreams {
        let encodedID = try encodePathSegment(cameraID)
        let body = try JSONEncoder().encode(["qualities": qualities.map(\.rawValue)])
        let data = try await sendREST(
            method: "POST",
            path: "/cameras/\(encodedID)/rtsps-stream",
            body: body,
            contentType: "application/json"
        )
        return try ProtectPayloadParser.decodeRTSPSStreams(from: data)
    }

    /// Initiates a two-way audio talkback session (`POST /v1/cameras/{id}/talkback-session`),
    /// returning the camera's local RTP endpoint (e.g., `rtp://<camera-ip>:7004`) and audio format.
    public func createTalkbackSession(cameraID: String) async throws -> ProtectTalkbackSession {
        let encodedID = try encodePathSegment(cameraID)
        let data = try await sendREST(
            method: "POST",
            path: "/cameras/\(encodedID)/talkback-session",
            accept: "application/json"
        )
        do {
            return try JSONDecoder().decode(ProtectTalkbackSession.self, from: data)
        } catch {
            throw ProtectError.decodingFailed("talkback-session: \(error.localizedDescription)")
        }
    }

    /// Fetches a live JPEG snapshot for a camera (`GET /v1/cameras/{id}/snapshot`).
    public func fetchSnapshot(cameraID: String, highQuality: Bool = false) async throws -> Data {
        let encodedID = try encodePathSegment(cameraID)
        var queryItems: [URLQueryItem] = []
        if highQuality {
            queryItems.append(URLQueryItem(name: "highQuality", value: "true"))
        }
        let data = try await sendREST(
            method: "GET",
            path: "/cameras/\(encodedID)/snapshot",
            queryItems: queryItems,
            accept: "image/jpeg"
        )
        guard ProtectPayloadParser.isValidJPEG(data) else {
            throw ProtectError.invalidSnapshotData
        }
        return data
    }

    // MARK: - WebSocket Real-Time Event Subscription

    /// Subscribes to real-time motion, doorbell ring, and smart detection events via
    /// `wss://{host}/proxy/protect/integration/v1/subscribe/events`.
    ///
    /// Automatically reconnects with exponential backoff when the connection drops.
    /// Cancel the consuming `Task` to close the socket cleanly.
    public func subscribeEvents(
        onRawMessage: (@Sendable (String) -> Void)? = nil
    ) -> AsyncThrowingStream<ProtectEvent, Error> {
        subscribeWebSocket(
            path: "/subscribe/events",
            parser: ProtectPayloadParser.parseEventMessage,
            onRawMessage: onRawMessage
        )
    }

    /// Subscribes to real-time device status updates via
    /// `wss://{host}/proxy/protect/integration/v1/subscribe/devices`.
    public func subscribeDeviceUpdates(
        onRawMessage: (@Sendable (String) -> Void)? = nil
    ) -> AsyncThrowingStream<ProtectEvent, Error> {
        subscribeWebSocket(
            path: "/subscribe/devices",
            parser: ProtectPayloadParser.parseDeviceMessage,
            onRawMessage: onRawMessage
        )
    }

    private func subscribeWebSocket(
        path: String,
        parser: @escaping @Sendable (Data) throws -> [ProtectEvent],
        onRawMessage: (@Sendable (String) -> Void)?
    ) -> AsyncThrowingStream<ProtectEvent, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task { [weak self] in
                var backoffSeconds: Double = 1.0

                while !Task.isCancelled {
                    guard let self else { break }

                    do {
                        let url = try self.makeURL(scheme: "wss", path: path)
                        var request = URLRequest(url: url)
                        request.setValue(self.configuration.apiKey, forHTTPHeaderField: "X-API-Key")
                        request.setValue("application/json", forHTTPHeaderField: "Accept")

                        self.tlsDelegate.clearLastError()
                        let socket = self.session.webSocketTask(with: request)
                        socket.resume()

                        Self.logger.info("Connecting Protect WebSocket \(path, privacy: .public) on \(self.configuration.host, privacy: .public)")

                        // Keepalive ping loop to detect silent TCP drops.
                        let pingTask = Task {
                            while !Task.isCancelled {
                                try? await Task.sleep(for: .seconds(20))
                                guard !Task.isCancelled else { break }
                                do {
                                    try await withCheckedThrowingContinuation { (pingCont: CheckedContinuation<Void, Error>) in
                                        socket.sendPing { error in
                                            if let error {
                                                pingCont.resume(throwing: error)
                                            } else {
                                                pingCont.resume()
                                            }
                                        }
                                    }
                                } catch {
                                    socket.cancel(with: .goingAway, reason: nil)
                                    break
                                }
                            }
                        }

                        defer {
                            pingTask.cancel()
                            socket.cancel(with: .normalClosure, reason: nil)
                        }

                        var receivedAnyMessage = false

                        while !Task.isCancelled {
                            let message = try await socket.receive()
                            if !receivedAnyMessage {
                                receivedAnyMessage = true
                                backoffSeconds = 1.0
                            }

                            let payloadData: Data
                            switch message {
                            case .string(let text):
                                onRawMessage?(text)
                                payloadData = Data(text.utf8)
                            case .data(let data):
                                if let text = String(data: data, encoding: .utf8) {
                                    onRawMessage?(text)
                                }
                                payloadData = data
                            @unknown default:
                                continue
                            }

                            do {
                                let events = try parser(payloadData)
                                for event in events {
                                    continuation.yield(event)
                                }
                            } catch {
                                Self.logger.warning("Skipping unrecognized Protect WS frame: \(error.localizedDescription, privacy: .public)")
                            }
                        }
                    } catch {
                        if Task.isCancelled {
                            break
                        }

                        if let tlsError = self.tlsDelegate.lastTLSError {
                            // Do not silently retry on a TLS pin mismatch — fail loudly.
                            continuation.finish(throwing: tlsError)
                            return
                        }

                        Self.logger.warning(
                            "Protect WebSocket disconnected (\(error.localizedDescription, privacy: .public)); reconnecting in \(backoffSeconds, format: .fixed(precision: 1))s"
                        )
                        try? await Task.sleep(for: .seconds(backoffSeconds))
                        backoffSeconds = min(backoffSeconds * 2.0, 30.0)
                    }
                }

                continuation.finish()
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }

    // MARK: - HTTP Transport

    internal func makeURL(
        scheme: String,
        path: String,
        queryItems: [URLQueryItem] = []
    ) throws -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = configuration.host
        if configuration.port != 443 {
            components.port = configuration.port
        }
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = Self.integrationBasePath + normalizedPath
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }

        guard let url = components.url else {
            throw ProtectError.invalidURL("\(scheme)://\(configuration.host):\(configuration.port)\(Self.integrationBasePath)\(normalizedPath)")
        }
        return url
    }

    private func encodePathSegment(_ raw: String) throws -> String {
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encoded.isEmpty,
              !raw.contains("/")
        else {
            throw ProtectError.invalidURL(raw)
        }
        return encoded
    }

    private func sendREST(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        accept: String = "application/json"
    ) async throws -> Data {
        let url = try makeURL(scheme: "https", path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = configuration.requestTimeout
        request.setValue(configuration.apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(accept, forHTTPHeaderField: "Accept")

        if let body {
            request.httpBody = body
            if let contentType {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
        }

        let maxRateLimitRetries = 4
        var attempt = 0

        while true {
            tlsDelegate.clearLastError()

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if let tlsError = tlsDelegate.lastTLSError {
                    throw tlsError
                }
                throw ProtectError.networkError(error.localizedDescription)
            }

            guard let http = response as? HTTPURLResponse else {
                throw ProtectError.networkError("Received non-HTTP response from \(url.absoluteString)")
            }

            switch http.statusCode {
            case 200..<300:
                return data
            case 401:
                throw ProtectError.unauthorized
            case 403:
                throw ProtectError.forbidden(extractErrorMessage(from: data))
            case 404:
                throw ProtectError.notFound(path)
            case 429 where attempt < maxRateLimitRetries:
                attempt += 1
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                    .flatMap(Double.init)
                let delaySeconds = min(max(retryAfter ?? (0.4 * pow(2.0, Double(attempt - 1))), 0.2), 5.0)
                Self.logger.debug("Protect API rate-limited (429) on \(path, privacy: .public); retrying in \(delaySeconds, format: .fixed(precision: 2))s (attempt \(attempt)/\(maxRateLimitRetries))")
                try? await Task.sleep(for: .seconds(delaySeconds))
                continue
            default:
                throw ProtectError.httpError(statusCode: http.statusCode, message: extractErrorMessage(from: data))
            }
        }
    }

    private func extractErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = json["message"] as? String { return message }
            if let error = json["error"] as? String { return error }
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
