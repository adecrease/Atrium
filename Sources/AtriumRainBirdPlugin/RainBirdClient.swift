import Foundation

/// Transport abstraction for sending encrypted `/stick` POST requests to a Rain Bird LNK/LNK2 module.
public protocol RainBirdTransport: Sendable {
    func postStick(url: URL, body: Data, timeoutSeconds: TimeInterval) async throws -> (statusCode: Int, data: Data)
}

/// Live `URLSession`-backed Rain Bird transport supporting both HTTP (LNK1) and self-signed HTTPS (LNK2).
public final class URLSessionRainBirdTransport: NSObject, RainBirdTransport, URLSessionDelegate, @unchecked Sendable {
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    public override init() {
        super.init()
    }

    public func postStick(url: URL, body: Data, timeoutSeconds: TimeInterval) async throws -> (statusCode: Int, data: Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("close", forHTTPHeaderField: "Connection")
        req.httpBody = body

        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, data)
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        // LNK2 modules use self-signed local TLS certificates on LAN.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust
        {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}

public enum RainBirdClientError: Error, Sendable, LocalizedError {
    case invalidHost(String)
    case httpError(Int)
    case controllerBusy
    case lockoutActive
    case rpcError(code: Int, message: String)
    case malformedJSONRPC

    public var errorDescription: String? {
        switch self {
        case .invalidHost(let host):
            return "Invalid Rain Bird host '\(host)'"
        case .httpError(let status):
            return "Rain Bird HTTP error \(status)"
        case .controllerBusy:
            return "Rain Bird LNK module is busy (another client or app is connected)"
        case .lockoutActive:
            return "Rain Bird controller lockout active (too many wrong password attempts; wait a few minutes)"
        case .rpcError(let code, let message):
            return "Rain Bird RPC error \(code): \(message)"
        case .malformedJSONRPC:
            return "Malformed JSON-RPC response from Rain Bird LNK module"
        }
    }
}

/// Snapshot of a Rain Bird controller polled over local LNK/LNK2 `/stick`.
public struct RainBirdControllerSnapshot: Sendable, Equatable {
    public let model: RainBirdSIP.ModelAndVersion
    public let serialNumber: String
    public let availableZones: [Int]
    public let activeZones: Set<Int>
    public let rainDelayDays: Int
    public let rainSensorTriggered: Bool
    public let isControllerActive: Bool
}

/// Actor-isolated local LAN client for Rain Bird LNK / LNK2 Wi-Fi modules.
/// Serializes all SIP requests one-at-a-time (respecting LNK's 19200-baud serial link)
/// and retries transient `503` / `-32002` controller-busy responses automatically.
public actor RainBirdClient {
    private let host: String
    private let password: String
    private let transport: any RainBirdTransport
    private let retryDelay: Duration
    private var preferredScheme: String = "http"
    private var nextRequestID: Int = Int(Date().timeIntervalSince1970)

    public init(
        host: String,
        password: String,
        transport: any RainBirdTransport = URLSessionRainBirdTransport(),
        retryDelay: Duration = .milliseconds(1500)
    ) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
        self.transport = transport
        self.retryDelay = retryDelay
    }

    /// Sends a single SIP command wrapped in encrypted `tunnelSip` JSON-RPC and returns the hex response data.
    public func sendSIP(_ command: RainBirdSIP.Command, maxAttempts: Int = 3) async throws -> String {
        var lastError: Error = RainBirdClientError.controllerBusy

        for attempt in 1...max(1, maxAttempts) {
            do {
                return try await sendSIPOnce(command)
            } catch RainBirdClientError.controllerBusy {
                lastError = RainBirdClientError.controllerBusy
                if attempt < maxAttempts {
                    try? await Task.sleep(for: retryDelay)
                    continue
                }
            } catch RainBirdClientError.httpError(503) {
                lastError = RainBirdClientError.controllerBusy
                if attempt < maxAttempts {
                    try? await Task.sleep(for: retryDelay)
                    continue
                }
            } catch {
                // On first attempt with HTTP, fall back to HTTPS if LNK2 requires TLS.
                if attempt == 1 && preferredScheme == "http" && shouldTryHTTPSFallback(error) {
                    preferredScheme = "https"
                    continue
                }
                throw error
            }
        }
        throw lastError
    }

    public func fetchModelAndVersion() async throws -> RainBirdSIP.ModelAndVersion {
        let hex = try await sendSIP(RainBirdSIP.modelAndVersionRequest())
        return try RainBirdSIP.decodeModelAndVersion(hex)
    }

    public func fetchSerialNumber() async throws -> String {
        let hex = try await sendSIP(RainBirdSIP.serialNumberRequest())
        return try RainBirdSIP.decodeSerialNumber(hex)
    }

    public func fetchAvailableZones() async throws -> [Int] {
        let hex = try await sendSIP(RainBirdSIP.availableStationsRequest(page: 0))
        return try RainBirdSIP.decodeAvailableStations(hex)
    }

    public func fetchActiveZones() async throws -> Set<Int> {
        let hex = try await sendSIP(RainBirdSIP.currentStationsActiveRequest(page: 0))
        return Set(try RainBirdSIP.decodeActiveStations(hex))
    }

    public func fetchRainDelayDays() async throws -> Int {
        let hex = try await sendSIP(RainBirdSIP.rainDelayGetRequest())
        return try RainBirdSIP.decodeRainDelay(hex)
    }

    public func setRainDelayDays(_ days: Int) async throws {
        let hex = try await sendSIP(RainBirdSIP.rainDelaySetRequest(days: days))
        try RainBirdSIP.decodeAck(hex, expectedCommandEcho: 0x37)
    }

    public func fetchRainSensorTriggered() async throws -> Bool {
        let hex = try await sendSIP(RainBirdSIP.rainSensorStateRequest())
        return try RainBirdSIP.decodeRainSensor(hex)
    }

    public func fetchControllerActive() async throws -> Bool {
        let hex = try await sendSIP(RainBirdSIP.currentIrrigationStateRequest())
        return try RainBirdSIP.decodeIrrigationState(hex)
    }

    public func startZone(_ zone: Int, minutes: Int) async throws {
        let hex = try await sendSIP(RainBirdSIP.manuallyRunStationRequest(zone: zone, minutes: minutes))
        try RainBirdSIP.decodeAck(hex, expectedCommandEcho: 0x39)
    }

    public func stopAllIrrigation() async throws {
        let hex = try await sendSIP(RainBirdSIP.stopIrrigationRequest())
        try RainBirdSIP.decodeAck(hex, expectedCommandEcho: 0x40)
    }

    /// Performs an initial discovery handshake returning model, serial, zones, and live state.
    public func discoverAndPoll() async throws -> RainBirdControllerSnapshot {
        let model = try await fetchModelAndVersion()
        let serial = (try? await fetchSerialNumber()) ?? "RAINBIRD-\(host)"
        let zones = try await fetchAvailableZones()
        let active = try await fetchActiveZones()
        let delayDays = (try? await fetchRainDelayDays()) ?? 0
        let rainSensor = (try? await fetchRainSensorTriggered()) ?? false
        let controllerActive = (try? await fetchControllerActive()) ?? true
        return RainBirdControllerSnapshot(
            model: model,
            serialNumber: serial,
            availableZones: zones,
            activeZones: active,
            rainDelayDays: delayDays,
            rainSensorTriggered: rainSensor,
            isControllerActive: controllerActive
        )
    }

    // MARK: - Internals

    private func sendSIPOnce(_ command: RainBirdSIP.Command) async throws -> String {
        guard let url = buildStickURL() else {
            throw RainBirdClientError.invalidHost(host)
        }

        nextRequestID += 1
        let payloadObj: [String: Any] = [
            "id": nextRequestID,
            "jsonrpc": "2.0",
            "method": "tunnelSip",
            "params": [
                "data": command.hexData,
                "length": command.byteLength,
            ],
        ]
        let plaintext = try JSONSerialization.data(withJSONObject: payloadObj, options: [])
        let encrypted = try RainBirdCrypto.encrypt(plaintext: plaintext, password: password)

        let (status, responseBytes) = try await transport.postStick(url: url, body: encrypted, timeoutSeconds: 12)
        if status == 503 {
            throw RainBirdClientError.httpError(503)
        }
        guard (200...299).contains(status) else {
            throw RainBirdClientError.httpError(status)
        }

        let decrypted = try RainBirdCrypto.decrypt(payload: responseBytes, password: password)
        guard let root = try JSONSerialization.jsonObject(with: decrypted) as? [String: Any] else {
            throw RainBirdClientError.malformedJSONRPC
        }

        if let err = root["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -1
            let msg = err["message"] as? String ?? "Unknown controller error"
            if code == -32002 { throw RainBirdClientError.controllerBusy }
            if code == -32001 { throw RainBirdClientError.lockoutActive }
            throw RainBirdClientError.rpcError(code: code, message: msg)
        }

        guard let result = root["result"] as? [String: Any],
              let dataHex = result["data"] as? String,
              !dataHex.isEmpty
        else {
            throw RainBirdClientError.malformedJSONRPC
        }
        return dataHex
    }

    private func buildStickURL() -> URL? {
        if host.hasPrefix("http://") || host.hasPrefix("https://") {
            let trimmed = host.hasSuffix("/") ? String(host.dropLast()) : host
            return URL(string: trimmed.hasSuffix("/stick") ? trimmed : "\(trimmed)/stick")
        }
        return URL(string: "\(preferredScheme)://\(host)/stick")
    }

    private func shouldTryHTTPSFallback(_ error: Error) -> Bool {
        if case RainBirdClientError.httpError(let code) = error, code == 400 || code == 403 || code == 426 {
            return true
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .cannotConnectToHost, .networkConnectionLost, .secureConnectionFailed:
                return true
            default:
                return false
            }
        }
        return false
    }
}
