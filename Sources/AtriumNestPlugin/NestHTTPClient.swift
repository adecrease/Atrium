import AtriumSDK
import Foundation

// MARK: - Errors & Injectable HTTP Transport

public enum NestSDMError: Error, LocalizedError, Sendable, Equatable {
    case missingCredentials(String)
    case oauthError(statusCode: Int, message: String)
    case unauthorized
    case rateLimited
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let msg): return msg
        case .oauthError(let code, let msg): return "Google OAuth failed (HTTP \(code)): \(msg)"
        case .unauthorized: return "Google SDM access token expired or unauthorized (HTTP 401)."
        case .rateLimited: return "Google SDM rate limit reached (HTTP 429). Backing off."
        case .httpError(let code, let msg): return "Google SDM API error (HTTP \(code)): \(msg)"
        case .invalidResponse(let msg): return "Unexpected Google SDM response: \(msg)"
        }
    }
}

public protocol NestHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionNestHTTPTransport: NestHTTPTransport {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: config)
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NestSDMError.invalidResponse("Non-HTTP response received")
        }
        return (data, http)
    }
}

// MARK: - Official Google Smart Device Management (SDM) API Client

/// Official Google Smart Device Management (SDM) API v1 client for Nest Thermostats:
/// - Standard Google OAuth 2.0 (`authorization_code` -> `refresh_token` -> auto-refreshed `access_token`)
/// - Device inventory & state sync (`GET /v1/enterprises/{projectId}/devices`)
/// - Command execution (`POST /v1/{deviceName}:executeCommand`) with debounced setpoint writes & 1.5°C deadband enforcement
/// - Optional real-time Google Cloud Pub/Sub pull subscription (`pubsub.googleapis.com/v1/{sub}:pull`)
public actor NestSDMClient {
    private enum Constants {
        static let oauthTokenURL = URL(string: "https://oauth2.googleapis.com/token")!
        static let sdmBaseURL = "https://smartdevicemanagement.googleapis.com/v1"
        static let pubsubBaseURL = "https://pubsub.googleapis.com/v1"
        static let standardTimeoutSeconds: TimeInterval = 30
        static let pubsubPullTimeoutSeconds: TimeInterval = 40
        /// Google SDM requires at least ~1.5°C separation between heatCelsius and coolCelsius in HEATCOOL mode.
        static let minimumRangeDeadbandCelsius: Double = 1.5
    }

    private struct PendingSetpointWrite {
        var heatCelsius: Double?
        var coolCelsius: Double?
    }

    private let credentials: NestSDMCredentials
    private let transport: any NestHTTPTransport
    private let pollIntervalSeconds: Int
    private let debugLogging: Bool
    private let writeDebounceDuration: Duration
    private let onRefreshTokenAcquired: (@Sendable (String) async -> Void)?
    private let onLog: (@Sendable (PluginLogLevel, String) -> Void)?

    private var activeRefreshToken: String?
    private var pendingAuthorizationCode: String?
    private var cachedToken: NestOAuthToken?
    private var stateStore = NestSDMStateStore()
    private var pendingSetpoints: [String: PendingSetpointWrite] = [:]
    private var debounceTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private var pollTask: Task<Void, Never>?
    private var pubsubTask: Task<Void, Never>?
    private var onThermostatsUpdated: (@Sendable ([NestThermostat]) -> Void)?

    public init(
        credentials: NestSDMCredentials,
        transport: any NestHTTPTransport = URLSessionNestHTTPTransport(),
        pollIntervalSeconds: Int = 30,
        debugLogging: Bool = false,
        writeDebounceDuration: Duration = .milliseconds(1000),
        onRefreshTokenAcquired: (@Sendable (String) async -> Void)? = nil,
        onLog: (@Sendable (PluginLogLevel, String) -> Void)? = nil
    ) {
        self.credentials = credentials
        self.activeRefreshToken = credentials.refreshToken
        self.pendingAuthorizationCode = credentials.authorizationCode
        self.transport = transport
        self.pollIntervalSeconds = max(10, min(pollIntervalSeconds, 300))
        self.debugLogging = debugLogging
        self.writeDebounceDuration = writeDebounceDuration
        self.onRefreshTokenAcquired = onRefreshTokenAcquired
        self.onLog = onLog
    }

    public func currentThermostats() -> [NestThermostat] {
        stateStore.buildThermostats()
    }

    public func thermostat(forDeviceID deviceID: String) -> NestThermostat? {
        stateStore.buildThermostats().first(where: { $0.deviceID == deviceID })
    }

    // MARK: - OAuth 2.0 Authentication

    @discardableResult
    public func ensureValidAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let token = cachedToken, !token.isExpired() {
            return token.accessToken
        }

        guard credentials.hasCoreProjectCredentials else {
            throw NestSDMError.missingCredentials("Enter your Google Device Access Project ID, OAuth Client ID, and Client Secret.")
        }

        // If the user pasted a fresh one-time Authorization Code (e.g. when re-authorizing to add Pub/Sub scope),
        // always exchange it first so the upgraded refresh token replaces any previous one.
        if let authCode = pendingAuthorizationCode, !authCode.isEmpty {
            pendingAuthorizationCode = nil
            let token = try await exchangeAuthorizationCode(authCode)
            cachedToken = token
            if let newRefresh = token.refreshToken, !newRefresh.isEmpty {
                activeRefreshToken = newRefresh
                await onRefreshTokenAcquired?(newRefresh)
                log(.info, "Exchanged Google OAuth authorization code and saved long-lived refresh token.")
            }
            return token.accessToken
        }

        if let refresh = activeRefreshToken, !refresh.isEmpty {
            let token = try await requestAccessToken(usingRefreshToken: refresh)
            cachedToken = token
            return token.accessToken
        }

        throw NestSDMError.missingCredentials(
            "Missing Google OAuth Refresh Token or Authorization Code. Click 'Generate Google Auth URL' to sign in."
        )
    }

    private func exchangeAuthorizationCode(_ code: String) async throws -> NestOAuthToken {
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client_id", value: credentials.clientID),
            URLQueryItem(name: "client_secret", value: credentials.clientSecret),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "redirect_uri", value: credentials.redirectURI),
        ]
        return try await postOAuthTokenRequest(formBody: form.percentEncodedQuery ?? "")
    }

    private func requestAccessToken(usingRefreshToken refreshToken: String) async throws -> NestOAuthToken {
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client_id", value: credentials.clientID),
            URLQueryItem(name: "client_secret", value: credentials.clientSecret),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
        ]
        return try await postOAuthTokenRequest(formBody: form.percentEncodedQuery ?? "")
    }

    private func postOAuthTokenRequest(formBody: String) async throws -> NestOAuthToken {
        var req = URLRequest(url: Constants.oauthTokenURL, timeoutInterval: Constants.standardTimeoutSeconds)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody.data(using: .utf8)

        let (data, http) = try await transport.send(req)
        guard (200..<300).contains(http.statusCode) else {
            let detail = Self.extractErrorDetail(from: data) ?? "OAuth token request rejected"
            throw NestSDMError.oauthError(statusCode: http.statusCode, message: detail)
        }

        struct TokenResponse: Decodable {
            let accessToken: String
            let refreshToken: String?
            let expiresIn: Int?
            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case refreshToken = "refresh_token"
                case expiresIn = "expires_in"
            }
        }
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        let ttl = TimeInterval(decoded.expiresIn ?? 3600)
        return NestOAuthToken(
            accessToken: decoded.accessToken,
            refreshToken: decoded.refreshToken,
            expiresAt: Date().addingTimeInterval(ttl)
        )
    }

    // MARK: - Device Discovery & Polling

    @discardableResult
    public func listThermostats() async throws -> [NestThermostat] {
        guard let url = URL(string: "\(Constants.sdmBaseURL)/enterprises/\(credentials.projectID)/devices") else {
            throw NestSDMError.invalidResponse("Malformed SDM devices URL")
        }

        let (data, _) = try await sendAuthorizedJSONRequest(method: "GET", url: url, body: nil)

        struct DevicesResponse: Decodable {
            let devices: [SDMDevicePayload]?
        }
        let decoded = try JSONDecoder().decode(DevicesResponse.self, from: data)
        let devices = decoded.devices ?? []
        stateStore.replaceDevices(devices)

        let thermostats = stateStore.buildThermostats()
        if debugLogging {
            log(.debug, "SDM devices.list returned \(devices.count) device(s), \(thermostats.count) thermostat(s)")
        }
        onThermostatsUpdated?(thermostats)
        return thermostats
    }

    /// Starts periodic SDM device sync and (if configured) a real-time Google Cloud Pub/Sub pull loop.
    public func startMonitoring(
        onUpdate: @escaping @Sendable ([NestThermostat]) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        stopMonitoring()
        onThermostatsUpdated = onUpdate

        let effectivePollInterval = (credentials.pubsubSubscription != nil)
            ? max(pollIntervalSeconds, 180)
            : pollIntervalSeconds

        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.runPollLoop(intervalSeconds: effectivePollInterval, onError: onError)
        }

        if let sub = credentials.pubsubSubscription {
            pubsubTask = Task { [weak self] in
                guard let self else { return }
                await self.runPubSubPullLoop(subscription: sub)
            }
        }
    }

    public func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
        pubsubTask?.cancel()
        pubsubTask = nil
        for entry in debounceTasks.values {
            entry.task.cancel()
        }
        debounceTasks.removeAll()
        pendingSetpoints.removeAll()
    }

    private func runPollLoop(
        intervalSeconds: Int,
        onError: @escaping @Sendable (String) -> Void
    ) async {
        var backoffSeconds: UInt64 = 10

        while !Task.isCancelled {
            do {
                _ = try await listThermostats()
                backoffSeconds = 10
                try? await Task.sleep(for: .seconds(intervalSeconds))
            } catch is CancellationError {
                break
            } catch NestSDMError.rateLimited {
                onError("Google SDM rate limit reached (HTTP 429); slowing down polling.")
                log(.warning, "Google SDM rate limit reached (HTTP 429); waiting 60s")
                try? await Task.sleep(for: .seconds(60))
            } catch {
                onError(error.localizedDescription)
                log(.warning, "Google SDM sync error: \(error.localizedDescription); retrying in \(backoffSeconds)s")
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(backoffSeconds * 2, 180)
            }
        }
    }

    // MARK: - Optional Google Cloud Pub/Sub Real-Time Event Pull

    private func runPubSubPullLoop(subscription: String) async {
        let normalizedSub = subscription.hasPrefix("/") ? String(subscription.dropFirst()) : subscription
        guard let pullURL = URL(string: "\(Constants.pubsubBaseURL)/\(normalizedSub):pull"),
              let ackURL = URL(string: "\(Constants.pubsubBaseURL)/\(normalizedSub):acknowledge")
        else {
            log(.error, "Invalid Pub/Sub subscription path '\(subscription)'")
            return
        }

        log(.info, "Started Google Cloud Pub/Sub real-time event pull on '\(normalizedSub)'")
        var backoffSeconds: UInt64 = 5

        while !Task.isCancelled {
            do {
                let pullBody: [String: JSONValue] = ["maxMessages": .int(20)]
                let (data, _) = try await sendAuthorizedJSONRequest(
                    method: "POST",
                    url: pullURL,
                    body: try JSONEncoder().encode(pullBody),
                    timeout: Constants.pubsubPullTimeoutSeconds
                )

                struct PubSubMessage: Decodable {
                    let data: String?
                }
                struct ReceivedMessage: Decodable {
                    let ackId: String
                    let message: PubSubMessage?
                }
                struct PullResponse: Decodable {
                    let receivedMessages: [ReceivedMessage]?
                }

                let decoded = try JSONDecoder().decode(PullResponse.self, from: data)
                let messages = decoded.receivedMessages ?? []
                if !messages.isEmpty {
                    var ackIDs: [String] = []
                    var anyDeviceUpdated = false
                    var needsFullRefresh = false

                    for item in messages {
                        ackIDs.append(item.ackId)
                        guard let b64 = item.message?.data,
                              let raw = Data(base64Encoded: b64)
                        else { continue }
                        let applied = applyPubSubEventPayload(raw)
                        if applied.merged { anyDeviceUpdated = true }
                        if applied.unknownDevice { needsFullRefresh = true }
                    }

                    // Acknowledge received messages so Pub/Sub doesn't redeliver them
                    let ackBody: [String: JSONValue] = ["ackIds": .array(ackIDs.map { .string($0) })]
                    _ = try? await sendAuthorizedJSONRequest(
                        method: "POST",
                        url: ackURL,
                        body: try JSONEncoder().encode(ackBody)
                    )

                    if needsFullRefresh {
                        _ = try? await listThermostats()
                    } else if anyDeviceUpdated {
                        onThermostatsUpdated?(stateStore.buildThermostats())
                    }
                }
                backoffSeconds = 5
            } catch is CancellationError {
                break
            } catch let urlError as URLError where urlError.code == .timedOut {
                // Normal end of a long-poll Pub/Sub pull; immediately issue the next pull.
            } catch {
                log(.warning, "Pub/Sub pull error: \(error.localizedDescription); retrying in \(backoffSeconds)s")
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(backoffSeconds * 2, 120)
            }
        }
    }

    /// Parses an SDM Pub/Sub event JSON payload and merges any `resourceUpdate.traits` directly into state.
    public func applyPubSubEventPayload(_ data: Data) -> (merged: Bool, unknownDevice: Bool) {
        struct ResourceUpdate: Decodable {
            let name: String
            let traits: [String: [String: JSONValue]]?
        }
        struct SDMEvent: Decodable {
            let resourceUpdate: ResourceUpdate?
        }

        guard let event = try? JSONDecoder().decode(SDMEvent.self, from: data),
              let update = event.resourceUpdate,
              let traits = update.traits
        else {
            return (false, false)
        }

        if debugLogging {
            log(.debug, "Pub/Sub resourceUpdate for \(update.name): \(traits.keys.sorted().joined(separator: ", "))")
        }
        if stateStore.mergeTraits(resourceName: update.name, updatedTraits: traits) {
            return (true, false)
        }
        return (false, true)
    }

    // MARK: - Official SDM Thermostat Commands

    public func setHVACMode(deviceID: String, mode: NestHVACMode) async throws {
        guard let current = thermostat(forDeviceID: deviceID) else { return }

        if mode == .eco {
            try await setEcoMode(deviceID: deviceID, enabled: true)
            return
        }

        // Clamp Auto/HEATCOOL if thermostat only supports Heat or Cool
        let targetMode: NestHVACMode
        switch mode {
        case .heatCool:
            if current.canHeat && current.canCool {
                targetMode = .heatCool
            } else if current.canCool {
                targetMode = .cool
            } else {
                targetMode = .heat
            }
        default:
            targetMode = mode
        }

        if current.isEcoActive {
            try await executeCommand(
                resourceName: current.resourceName,
                command: "sdm.devices.commands.ThermostatEco.SetMode",
                params: ["mode": .string("OFF")]
            )
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatEco",
                fields: ["mode": .string("OFF")]
            )
        }

        stateStore.recordOptimisticOverlay(
            resourceName: current.resourceName,
            traitName: "sdm.devices.traits.ThermostatMode",
            fields: ["mode": .string(targetMode.rawValue)]
        )
        onThermostatsUpdated?(stateStore.buildThermostats())

        try await executeCommand(
            resourceName: current.resourceName,
            command: "sdm.devices.commands.ThermostatMode.SetMode",
            params: ["mode": .string(targetMode.rawValue)]
        )
    }

    public func setEcoMode(deviceID: String, enabled: Bool) async throws {
        guard let current = thermostat(forDeviceID: deviceID) else { return }
        let ecoValue = enabled ? "MANUAL_ECO" : "OFF"
        stateStore.recordOptimisticOverlay(
            resourceName: current.resourceName,
            traitName: "sdm.devices.traits.ThermostatEco",
            fields: ["mode": .string(ecoValue)]
        )
        onThermostatsUpdated?(stateStore.buildThermostats())

        try await executeCommand(
            resourceName: current.resourceName,
            command: "sdm.devices.commands.ThermostatEco.SetMode",
            params: ["mode": .string(ecoValue)]
        )
    }

    public func setTargetTemperature(deviceID: String, celsius: Double) async throws {
        guard let current = thermostat(forDeviceID: deviceID) else { return }
        if current.thermostatMode == .heatCool || current.thermostatMode == .off { return }

        if current.isEcoActive {
            try await setEcoMode(deviceID: deviceID, enabled: false)
        }

        let rounded = (celsius * 10.0).rounded() / 10.0
        var pending = pendingSetpoints[deviceID] ?? PendingSetpointWrite()
        if current.thermostatMode == .heat {
            pending.heatCelsius = rounded
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatTemperatureSetpoint",
                fields: ["heatCelsius": .double(rounded)]
            )
        } else if current.thermostatMode == .cool {
            pending.coolCelsius = rounded
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatTemperatureSetpoint",
                fields: ["coolCelsius": .double(rounded)]
            )
        }
        pendingSetpoints[deviceID] = pending
        onThermostatsUpdated?(stateStore.buildThermostats())
        scheduleSetpointFlush(deviceID: deviceID)
    }

    public func setHeatingThreshold(deviceID: String, celsius: Double) async throws {
        guard let current = thermostat(forDeviceID: deviceID) else { return }
        if current.isEcoActive {
            try await setEcoMode(deviceID: deviceID, enabled: false)
        }

        let rounded = (celsius * 10.0).rounded() / 10.0
        var pending = pendingSetpoints[deviceID] ?? PendingSetpointWrite()
        if current.thermostatMode == .cool {
            // Siri quirk workaround when thermostat is in COOL mode
            pending.coolCelsius = rounded
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatTemperatureSetpoint",
                fields: ["coolCelsius": .double(rounded)]
            )
        } else {
            pending.heatCelsius = rounded
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatTemperatureSetpoint",
                fields: ["heatCelsius": .double(rounded)]
            )
        }
        pendingSetpoints[deviceID] = pending
        onThermostatsUpdated?(stateStore.buildThermostats())
        scheduleSetpointFlush(deviceID: deviceID)
    }

    public func setCoolingThreshold(deviceID: String, celsius: Double) async throws {
        guard let current = thermostat(forDeviceID: deviceID) else { return }
        if current.isEcoActive {
            try await setEcoMode(deviceID: deviceID, enabled: false)
        }

        let rounded = (celsius * 10.0).rounded() / 10.0
        var pending = pendingSetpoints[deviceID] ?? PendingSetpointWrite()
        if current.thermostatMode == .heat {
            // Siri quirk workaround when thermostat is in HEAT mode
            pending.heatCelsius = rounded
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatTemperatureSetpoint",
                fields: ["heatCelsius": .double(rounded)]
            )
        } else {
            pending.coolCelsius = rounded
            stateStore.recordOptimisticOverlay(
                resourceName: current.resourceName,
                traitName: "sdm.devices.traits.ThermostatTemperatureSetpoint",
                fields: ["coolCelsius": .double(rounded)]
            )
        }
        pendingSetpoints[deviceID] = pending
        onThermostatsUpdated?(stateStore.buildThermostats())
        scheduleSetpointFlush(deviceID: deviceID)
    }

    public func setFanActive(deviceID: String, active: Bool, durationMinutes: Int = 15) async throws {
        guard let current = thermostat(forDeviceID: deviceID) else { return }
        var params: [String: JSONValue] = [
            "timerMode": .string(active ? "ON" : "OFF"),
        ]
        if active {
            let clampedSeconds = min(max(durationMinutes, 5) * 60, 43_200)
            params["duration"] = .string("\(clampedSeconds)s")
        }

        stateStore.recordOptimisticOverlay(
            resourceName: current.resourceName,
            traitName: "sdm.devices.traits.Fan",
            fields: ["timerMode": .string(active ? "ON" : "OFF")],
            ttl: active ? 10.0 : 20.0
        )
        onThermostatsUpdated?(stateStore.buildThermostats())

        try await executeCommand(
            resourceName: current.resourceName,
            command: "sdm.devices.commands.Fan.SetTimer",
            params: params
        )
    }

    /// Flushes any debounced setpoint command for a device immediately (also handy in tests).
    public func flushPendingSetpoints(forDeviceID deviceID: String) async throws {
        debounceTasks[deviceID]?.task.cancel()
        debounceTasks.removeValue(forKey: deviceID)
        try await executePendingSetpoints(forDeviceID: deviceID)
    }

    /// Executes the latest queued setpoint command for `deviceID` without cancelling the calling task.
    private func executePendingSetpoints(forDeviceID deviceID: String, debounceToken: UUID? = nil) async throws {
        if let debounceToken, debounceTasks[deviceID]?.token == debounceToken {
            debounceTasks.removeValue(forKey: deviceID)
        }
        guard let pending = pendingSetpoints.removeValue(forKey: deviceID),
              let current = thermostat(forDeviceID: deviceID)
        else { return }

        switch current.thermostatMode {
        case .heat:
            if let heat = pending.heatCelsius {
                try await executeCommand(
                    resourceName: current.resourceName,
                    command: "sdm.devices.commands.ThermostatTemperatureSetpoint.SetHeat",
                    params: ["heatCelsius": .double(heat)]
                )
            }
        case .cool:
            if let cool = pending.coolCelsius {
                try await executeCommand(
                    resourceName: current.resourceName,
                    command: "sdm.devices.commands.ThermostatTemperatureSetpoint.SetCool",
                    params: ["coolCelsius": .double(cool)]
                )
            }
        case .heatCool:
            var heat = pending.heatCelsius ?? current.heatSetpointCelsius ?? current.hapHeatingThresholdTemperature
            var cool = pending.coolCelsius ?? current.coolSetpointCelsius ?? current.hapCoolingThresholdTemperature
            // Enforce SDM's minimum 1.5°C deadband so SetRange never fails with HTTP 400
            if cool - heat < Constants.minimumRangeDeadbandCelsius {
                if pending.heatCelsius != nil && pending.coolCelsius == nil {
                    cool = min(heat + Constants.minimumRangeDeadbandCelsius, current.temperatureScale.maxSetCelsius)
                } else {
                    heat = max(cool - Constants.minimumRangeDeadbandCelsius, current.temperatureScale.minSetCelsius)
                }
            }
            try await executeCommand(
                resourceName: current.resourceName,
                command: "sdm.devices.commands.ThermostatTemperatureSetpoint.SetRange",
                params: [
                    "heatCelsius": .double((heat * 10.0).rounded() / 10.0),
                    "coolCelsius": .double((cool * 10.0).rounded() / 10.0),
                ]
            )
        case .off, .eco:
            break
        }
    }

    private func scheduleSetpointFlush(deviceID: String) {
        debounceTasks[deviceID]?.task.cancel()
        let token = UUID()
        let delay = writeDebounceDuration
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            do {
                try await self.executePendingSetpoints(forDeviceID: deviceID, debounceToken: token)
            } catch is CancellationError {
                // Superseded by a newer slider adjustment.
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                // Superseded by a newer slider adjustment.
            } catch {
                await self.log(.error, "Failed to execute SDM setpoint command: \(error.localizedDescription)")
            }
        }
        debounceTasks[deviceID] = (token: token, task: task)
    }

    private func executeCommand(
        resourceName: String,
        command: String,
        params: [String: JSONValue]
    ) async throws {
        guard let url = URL(string: "\(Constants.sdmBaseURL)/\(resourceName):executeCommand") else {
            throw NestSDMError.invalidResponse("Malformed executeCommand URL for '\(resourceName)'")
        }
        let body: [String: JSONValue] = [
            "command": .string(command),
            "params": .object(params),
        ]
        if debugLogging {
            log(.debug, "SDM executeCommand \(command) on \(resourceName)")
        }
        _ = try await sendAuthorizedJSONRequest(
            method: "POST",
            url: url,
            body: try JSONEncoder().encode(body)
        )
    }

    // MARK: - Authorized Request Helper (with automatic 401 refresh & retry)

    private func sendAuthorizedJSONRequest(
        method: String,
        url: URL,
        body: Data?,
        timeout: TimeInterval = Constants.standardTimeoutSeconds
    ) async throws -> (Data, HTTPURLResponse) {
        let token = try await ensureValidAccessToken()
        let first = try await performHTTPRequest(method: method, url: url, body: body, bearerToken: token, timeout: timeout)
        if first.1.statusCode == 401 {
            log(.info, "Google SDM returned 401; refreshing OAuth access token and retrying...")
            let freshToken = try await ensureValidAccessToken(forceRefresh: true)
            let retry = try await performHTTPRequest(method: method, url: url, body: body, bearerToken: freshToken, timeout: timeout)
            return try validateHTTPResponse(retry)
        }
        return try validateHTTPResponse(first)
    }

    private func performHTTPRequest(
        method: String,
        url: URL,
        body: Data?,
        bearerToken: String,
        timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.httpBody = body
        return try await transport.send(req)
    }

    private func validateHTTPResponse(_ pair: (Data, HTTPURLResponse)) throws -> (Data, HTTPURLResponse) {
        let (data, http) = pair
        if http.statusCode == 401 {
            throw NestSDMError.unauthorized
        }
        if http.statusCode == 429 {
            throw NestSDMError.rateLimited
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = Self.extractErrorDetail(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw NestSDMError.httpError(statusCode: http.statusCode, message: detail)
        }
        return (data, http)
    }

    private static func extractErrorDetail(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
            return msg
        }
        if let desc = obj["error_description"] as? String {
            return desc
        }
        if let errStr = obj["error"] as? String {
            return errStr
        }
        return nil
    }

    private func log(_ level: PluginLogLevel, _ message: String) {
        onLog?(level, message)
    }
}
