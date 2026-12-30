import AtriumSDK
import Foundation
import Network
import os

// MARK: - Errors & Injectable Line Transport

public enum LutronLEAPError: Error, LocalizedError, Sendable {
    case notConfigured(String)
    case connectionFailed(String)
    case timeout(String)
    case pairingFailed(String)
    case protocolError(String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let m): return m
        case .connectionFailed(let m): return "Lutron hub connection failed: \(m)"
        case .timeout(let m): return "Lutron hub timed out: \(m)"
        case .pairingFailed(let m): return "Lutron hub pairing failed: \(m)"
        case .protocolError(let m): return "Lutron LEAP protocol error: \(m)"
        case .disconnected: return "Disconnected from Lutron hub."
        }
    }
}

/// Abstract CRLF-framed JSON line connection (backed by `NWConnection` mTLS in production,
/// injectable in unit tests).
public protocol LutronLineConnection: Sendable {
    func sendJSON(_ object: [String: JSONValue]) async throws
    func readJSON(timeoutSeconds: TimeInterval) async throws -> [String: JSONValue]
    func close() async
}

public protocol LutronConnectionFactory: Sendable {
    func connect(
        host: String,
        port: UInt16,
        certificatePEM: String,
        privateKeyPEM: String,
        caCertificatesPEM: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> any LutronLineConnection
}

// MARK: - Production Network.framework mTLS Line Connection

public final class NWLutronLineConnection: LutronLineConnection, @unchecked Sendable {
    private let connection: NWConnection
    private let identity: LutronTLSIdentity
    private let queue: DispatchQueue

    private struct BufferState {
        var buffer = Data()
        var queuedLines: [Data] = []
        var waiters: [(id: UUID, continuation: CheckedContinuation<Data, any Error>)] = []
        var terminalError: (any Error)?
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: BufferState())

    public init(
        connection: NWConnection,
        identity: LutronTLSIdentity,
        queue: DispatchQueue
    ) {
        self.connection = connection
        self.identity = identity
        self.queue = queue
        startReceiveLoop()
    }

    public func sendJSON(_ object: [String: JSONValue]) async throws {
        var data = try JSONEncoder().encode(object)
        data.append(contentsOf: [0x0D, 0x0A]) // \r\n
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: LutronLEAPError.connectionFailed(error.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    public func readJSON(timeoutSeconds: TimeInterval) async throws -> [String: JSONValue] {
        let lineData = try await readLine(timeoutSeconds: timeoutSeconds)
        guard let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: lineData) else {
            throw LutronLEAPError.protocolError("Invalid JSON line received from Lutron hub")
        }
        return decoded
    }

    public func close() async {
        let pendingWaiters = state.withLock { st -> [CheckedContinuation<Data, any Error>] in
            st.closed = true
            st.terminalError = st.terminalError ?? LutronLEAPError.disconnected
            let w = st.waiters.map(\.continuation)
            st.waiters.removeAll()
            return w
        }
        for cont in pendingWaiters {
            cont.resume(throwing: LutronLEAPError.disconnected)
        }
        connection.cancel()
    }

    private func readLine(timeoutSeconds: TimeInterval) async throws -> Data {
        let waiterID = UUID()
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
                    let immediate: Result<Data, any Error>? = self.state.withLock { st in
                        if !st.queuedLines.isEmpty {
                            return .success(st.queuedLines.removeFirst())
                        }
                        if let err = st.terminalError {
                            return .failure(err)
                        }
                        if st.closed {
                            return .failure(LutronLEAPError.disconnected)
                        }
                        st.waiters.append((waiterID, cont))
                        return nil
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                let timedOutCont = self.state.withLock { st -> CheckedContinuation<Data, any Error>? in
                    if let idx = st.waiters.firstIndex(where: { $0.id == waiterID }) {
                        return st.waiters.remove(at: idx).continuation
                    }
                    return nil
                }
                timedOutCont?.resume(throwing: LutronLEAPError.timeout("No response within \(Int(timeoutSeconds))s"))
                throw LutronLEAPError.timeout("No response within \(Int(timeoutSeconds))s")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    private func startReceiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                let toResume = self.state.withLock { st -> [(CheckedContinuation<Data, any Error>, Data)] in
                    var resumed: [(CheckedContinuation<Data, any Error>, Data)] = []
                    st.buffer.append(data)
                    while let nlIndex = st.buffer.firstIndex(of: 0x0A) {
                        var line = st.buffer[st.buffer.startIndex..<nlIndex]
                        if line.last == 0x0D {
                            line = line.dropLast()
                        }
                        st.buffer.removeSubrange(st.buffer.startIndex...nlIndex)
                        let lineData = Data(line)
                        if lineData.isEmpty { continue }
                        if !st.waiters.isEmpty {
                            let waiter = st.waiters.removeFirst()
                            resumed.append((waiter.continuation, lineData))
                        } else {
                            st.queuedLines.append(lineData)
                        }
                    }
                    return resumed
                }
                for (cont, line) in toResume {
                    cont.resume(returning: line)
                }
            }

            if let error {
                self.failAll(LutronLEAPError.connectionFailed(error.localizedDescription))
                return
            }
            if isComplete {
                self.failAll(LutronLEAPError.disconnected)
                return
            }
            self.startReceiveLoop()
        }
    }

    private func failAll(_ error: any Error) {
        let pending = state.withLock { st -> [CheckedContinuation<Data, any Error>] in
            st.terminalError = st.terminalError ?? error
            let w = st.waiters.map(\.continuation)
            st.waiters.removeAll()
            return w
        }
        for cont in pending {
            cont.resume(throwing: error)
        }
    }
}

public struct NWLutronConnectionFactory: LutronConnectionFactory {
    public init() {}

    public func connect(
        host: String,
        port: UInt16,
        certificatePEM: String,
        privateKeyPEM: String,
        caCertificatesPEM: [String],
        timeoutSeconds: TimeInterval = 10
    ) async throws -> any LutronLineConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw LutronLEAPError.connectionFailed("Invalid TCP port \(port)")
        }

        let identity = try LutronTLSIdentity(
            certificatePEM: certificatePEM,
            privateKeyPEM: privateKeyPEM,
            caCertificatesPEM: caCertificatesPEM
        )

        let queue = DispatchQueue(label: "dev.atrium.lutron.tls.\(UUID().uuidString)")
        let tlsOptions = identity.makeTLSOptions(verifyQueue: queue)
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(5, Int(timeoutSeconds))
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 30

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        try await withThrowingTaskGroup(of: Void.self) { group in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    conn.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            let shouldResume = resumed.withLock { flag -> Bool in
                                guard !flag else { return false }
                                flag = true
                                return true
                            }
                            if shouldResume { cont.resume() }
                        case .failed(let err):
                            let shouldResume = resumed.withLock { flag -> Bool in
                                guard !flag else { return false }
                                flag = true
                                return true
                            }
                            if shouldResume {
                                cont.resume(throwing: LutronLEAPError.connectionFailed(err.localizedDescription))
                            }
                        case .cancelled:
                            let shouldResume = resumed.withLock { flag -> Bool in
                                guard !flag else { return false }
                                flag = true
                                return true
                            }
                            if shouldResume {
                                cont.resume(throwing: LutronLEAPError.disconnected)
                            }
                        default:
                            break
                        }
                    }
                    conn.start(queue: queue)
                }
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                let shouldCancel = resumed.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if shouldCancel {
                    conn.cancel()
                }
                throw LutronLEAPError.timeout("Could not connect to Lutron hub \(host):\(port)")
            }
            _ = try await group.next()
            group.cancelAll()
        }

        // Clear handshake state handler; receive loop handles disconnects cleanly
        conn.stateUpdateHandler = nil
        return NWLutronLineConnection(connection: conn, identity: identity, queue: queue)
    }
}

// MARK: - Local LAP 1-Button Pairing Client (Port 8083 -> Verify 8081)

public enum LutronLAPPairingClient {
    public static let lapPort: UInt16 = 8083
    public static let leapPort: UInt16 = 8081

    /// Performs local 1-button LAP pairing against a Lutron Caséta / Pro / RA2 Select / RA3 hub.
    public static func pair(
        host: String,
        factory: any LutronConnectionFactory = NWLutronConnectionFactory(),
        buttonPressTimeoutSeconds: TimeInterval = 120,
        onWaitingForButtonPress: (@Sendable () async -> Void)? = nil
    ) async throws -> LutronPairingCredentials {
        // Generate our permanent RSA-2048 private key + CSR up front
        let keyAndCSR = try LutronCSRGenerator.generateKeyAndCSR(commonName: "atrium_lutron")

        // Connect to LAP port 8083 using Caséta LAP CA first; fall back to Lutron Root CA for RA3
        let conn: any LutronLineConnection
        let usedRA3Root: Bool
        do {
            conn = try await factory.connect(
                host: host,
                port: lapPort,
                certificatePEM: LutronBootstrapAssets.lapCertPEM,
                privateKeyPEM: LutronBootstrapAssets.lapKeyPEM,
                caCertificatesPEM: [LutronBootstrapAssets.lapCAPEM],
                timeoutSeconds: 10
            )
            usedRA3Root = false
        } catch {
            conn = try await factory.connect(
                host: host,
                port: lapPort,
                certificatePEM: LutronBootstrapAssets.lapCertPEM,
                privateKeyPEM: LutronBootstrapAssets.lapKeyPEM,
                caCertificatesPEM: [LutronBootstrapAssets.lutronRootCAPEM],
                timeoutSeconds: 10
            )
            usedRA3Root = true
        }

        defer { Task { await conn.close() } }

        // Notify user to press the small black button on the back of the hub
        await onWaitingForButtonPress?()

        // Wait for PhysicalAccess permission event from the hub
        let deadline = Date().addingTimeInterval(buttonPressTimeoutSeconds)
        var gotPhysicalAccess = false
        while Date() < deadline {
            let remaining = max(1.0, deadline.timeIntervalSinceNow)
            let msg = try await conn.readJSON(timeoutSeconds: remaining)
            let contentType = msg["Header"]?.objectValue?["ContentType"]?.stringValue ?? ""
            let permissions = msg["Body"]?.objectValue?["Status"]?.objectValue?["Permissions"]?.arrayValue?
                .compactMap(\.stringValue) ?? []
            if contentType.hasPrefix("status;") && permissions.contains("PhysicalAccess") {
                gotPhysicalAccess = true
                break
            }
        }
        guard gotPhysicalAccess else {
            throw LutronLEAPError.timeout("Timed out waiting for physical button press on Lutron hub.")
        }

        // Request signed client certificate via CSR
        try await conn.sendJSON([
            "Header": .object([
                "RequestType": .string("Execute"),
                "Url": .string("/pair"),
                "ClientTag": .string("get-cert"),
            ]),
            "Body": .object([
                "CommandType": .string("CSR"),
                "Parameters": .object([
                    "CSR": .string(keyAndCSR.csrPEM),
                    "DisplayName": .string("atrium_lutron"),
                    "DeviceUID": .string("000000000000"),
                    "Role": .string("Admin"),
                ]),
            ]),
        ])

        var certPEM: String?
        var rootCAPEM: String?
        for _ in 0..<20 {
            let msg = try await conn.readJSON(timeoutSeconds: 15)
            if msg["Header"]?.objectValue?["ClientTag"]?.stringValue == "get-cert" {
                let signingResult = msg["Body"]?.objectValue?["SigningResult"]?.objectValue
                certPEM = signingResult?["Certificate"]?.stringValue
                rootCAPEM = signingResult?["RootCertificate"]?.stringValue
                break
            }
        }

        guard let signedCert = certPEM, !signedCert.isEmpty else {
            throw LutronLEAPError.pairingFailed("Lutron hub did not return a signed client certificate.")
        }
        let finalCA = usedRA3Root ? LutronBootstrapAssets.lutronRootCAPEM : (rootCAPEM ?? LutronBootstrapAssets.lapCAPEM)
        await conn.close()

        // Verify signed client cert against LEAP port 8081 via /server/1/status/ping
        let verifyConn = try await factory.connect(
            host: host,
            port: leapPort,
            certificatePEM: signedCert,
            privateKeyPEM: keyAndCSR.privateKeyPEM,
            caCertificatesPEM: [finalCA],
            timeoutSeconds: 10
        )
        defer { Task { await verifyConn.close() } }

        try await verifyConn.sendJSON([
            "CommuniqueType": .string("ReadRequest"),
            "Header": .object([
                "Url": .string("/server/1/status/ping"),
            ]),
        ])

        var leapVersion: String?
        for _ in 0..<10 {
            let resp = try await verifyConn.readJSON(timeoutSeconds: 10)
            if resp["CommuniqueType"]?.stringValue == "ReadResponse" {
                if let d = resp["Body"]?.objectValue?["PingResponse"]?.objectValue?["LEAPVersion"]?.doubleValue {
                    leapVersion = String(d)
                } else if let s = resp["Body"]?.objectValue?["PingResponse"]?.objectValue?["LEAPVersion"]?.stringValue {
                    leapVersion = s
                }
                break
            }
        }

        return LutronPairingCredentials(
            privateKeyPEM: keyAndCSR.privateKeyPEM,
            certificatePEM: signedCert,
            caCertificatePEM: finalCA,
            leapVersion: leapVersion
        )
    }
}

// MARK: - Persistent LEAP Client Actor (Port 8081)

/// Maintains a persistent mTLS LEAP session to a Lutron Caséta / Pro / RA2 Select hub,
/// discovers all Pico remotes and buttons, subscribes to live `/button/{id}/status/event` pushes,
/// keeps the connection alive with periodic pings, and reconnects automatically.
public actor LutronLEAPClient {
    private let host: String
    private let port: UInt16
    private let credentials: LutronPairingCredentials
    private let factory: any LutronConnectionFactory
    private let pingIntervalSeconds: Int
    private let debugLogging: Bool
    private let onLog: (@Sendable (PluginLogLevel, String) -> Void)?

    private var connection: (any LutronLineConnection)?
    private var inFlight: [String: CheckedContinuation<[String: JSONValue], any Error>] = [:]
    private var readLoopTask: Task<Void, Never>?
    private var supervisorTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var isStopped = false

    private var discoveredPicos: [LutronPicoDevice] = []
    private var onPicosDiscovered: (@Sendable ([LutronPicoDevice]) -> Void)?
    private var onButtonEvent: (@Sendable (String, String) -> Void)?
    private var onStatusChange: (@Sendable (Bool, String) -> Void)?

    public init(
        host: String,
        port: UInt16 = LutronLAPPairingClient.leapPort,
        credentials: LutronPairingCredentials,
        factory: any LutronConnectionFactory = NWLutronConnectionFactory(),
        pingIntervalSeconds: Int = 55,
        debugLogging: Bool = false,
        onLog: (@Sendable (PluginLogLevel, String) -> Void)? = nil
    ) {
        self.host = host
        self.port = port
        self.credentials = credentials
        self.factory = factory
        self.pingIntervalSeconds = max(15, pingIntervalSeconds)
        self.debugLogging = debugLogging
        self.onLog = onLog
    }

    public func currentPicos() -> [LutronPicoDevice] {
        discoveredPicos
    }

    public func start(
        onPicosDiscovered: @escaping @Sendable ([LutronPicoDevice]) -> Void,
        onButtonEvent: @escaping @Sendable (String, String) -> Void,
        onStatusChange: @escaping @Sendable (Bool, String) -> Void
    ) {
        stop()
        isStopped = false
        self.onPicosDiscovered = onPicosDiscovered
        self.onButtonEvent = onButtonEvent
        self.onStatusChange = onStatusChange

        supervisorTask = Task { [weak self] in
            guard let self else { return }
            await self.runSupervisorLoop()
        }
    }

    public func stop() {
        isStopped = true
        supervisorTask?.cancel()
        supervisorTask = nil
        pingTask?.cancel()
        pingTask = nil
        readLoopTask?.cancel()
        readLoopTask = nil
        let conn = connection
        connection = nil
        failInFlightRequests(LutronLEAPError.disconnected)
        if let conn {
            Task { await conn.close() }
        }
    }

    /// Re-queries `/area`, `/device`, and `/button` on the live LEAP session and refreshes subscriptions.
    @discardableResult
    public func refreshPicos() async throws -> [LutronPicoDevice] {
        let areasResp = try await sendRequest(communiqueType: "ReadRequest", url: "/area")
        let areas = LutronLEAPParser.parseAreas(from: areasResp["Body"]?.objectValue)

        let devicesResp = try await sendRequest(communiqueType: "ReadRequest", url: "/device")
        let buttonsResp = try await sendRequest(communiqueType: "ReadRequest", url: "/button")

        let picos = LutronLEAPParser.parseCasetaPicos(
            devicesBody: devicesResp["Body"]?.objectValue,
            buttonsBody: buttonsResp["Body"]?.objectValue,
            areas: areas
        )
        self.discoveredPicos = picos

        // Subscribe to every discovered Pico button's Press/Release events
        for pico in picos {
            for button in pico.buttons {
                _ = try await sendRequest(
                    communiqueType: "SubscribeRequest",
                    url: "/button/\(button.buttonID)/status/event"
                )
            }
        }

        onPicosDiscovered?(picos)
        return picos
    }

    // MARK: - Supervisor, Read Loop & Ping Keepalive

    private func runSupervisorLoop() async {
        var backoffSeconds: UInt64 = 2

        while !isStopped && !Task.isCancelled {
            do {
                onStatusChange?(false, "Connecting to Lutron hub at \(host)...")
                let conn = try await factory.connect(
                    host: host,
                    port: port,
                    certificatePEM: credentials.certificatePEM,
                    privateKeyPEM: credentials.privateKeyPEM,
                    caCertificatesPEM: [credentials.caCertificatePEM],
                    timeoutSeconds: 10
                )
                self.connection = conn

                // Start reader task so requests & subscriptions receive replies immediately
                let readerTask: Task<Void, Never> = Task { [weak self] in
                    guard let self else { return }
                    await self.runReadLoop(conn: conn)
                }
                self.readLoopTask = readerTask

                // Verify session & discover Picos + subscribe to all buttons
                _ = try await sendRequest(communiqueType: "ReadRequest", url: "/server/1/status/ping")
                let picos = try await refreshPicos()
                let totalButtons = picos.reduce(0) { $0 + $1.buttons.count }
                log(.info, "Connected to Lutron LEAP hub at \(host) • \(picos.count) Pico remote(s), \(totalButtons) button(s)")
                onStatusChange?(true, "Connected to \(host) • \(picos.count) Pico remote(s)")
                backoffSeconds = 2

                // Start periodic keepalive ping
                pingTask?.cancel()
                let interval = pingIntervalSeconds
                pingTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(interval))
                        guard !Task.isCancelled, let self else { break }
                        do {
                            _ = try await self.sendRequest(communiqueType: "ReadRequest", url: "/server/1/status/ping")
                        } catch {
                            await self.log(.warning, "Lutron LEAP keepalive ping failed: \(error.localizedDescription)")
                            await self.dropCurrentConnection()
                            break
                        }
                    }
                }

                // Wait until reader exits (disconnect / error)
                await readerTask.value
                pingTask?.cancel()
                pingTask = nil
                await dropCurrentConnection()

                if !isStopped && !Task.isCancelled {
                    onStatusChange?(false, "Lutron hub disconnected; reconnecting in \(backoffSeconds)s...")
                    try? await Task.sleep(for: .seconds(backoffSeconds))
                    backoffSeconds = min(backoffSeconds * 2, 30)
                }
            } catch is CancellationError {
                break
            } catch {
                await dropCurrentConnection()
                if isStopped || Task.isCancelled { break }
                log(.warning, "Lutron LEAP connection error: \(error.localizedDescription); retrying in \(backoffSeconds)s")
                onStatusChange?(false, "Reconnect failed (\(error.localizedDescription)); retrying in \(backoffSeconds)s...")
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(backoffSeconds * 2, 30)
            }
        }
    }

    private func runReadLoop(conn: any LutronLineConnection) async {
        while !isStopped && !Task.isCancelled {
            do {
                let message = try await conn.readJSON(timeoutSeconds: Double(pingIntervalSeconds + 30))
                handleInboundMessage(message)
            } catch is CancellationError {
                break
            } catch {
                if !isStopped {
                    log(.debug, "Lutron LEAP read loop ended: \(error.localizedDescription)")
                }
                break
            }
        }
        failInFlightRequests(LutronLEAPError.disconnected)
    }

    private func handleInboundMessage(_ message: [String: JSONValue]) {
        if debugLogging, let data = try? JSONEncoder().encode(message), let text = String(data: data, encoding: .utf8) {
            log(.debug, "LEAP <- \(text)")
        }

        let header = message["Header"]?.objectValue
        let tag = header?["ClientTag"]?.stringValue

        if let tag, let waiter = inFlight.removeValue(forKey: tag) {
            waiter.resume(returning: message)
            return
        }

        // Handle pushed ButtonStatus events (tagged subscription or unsolicited)
        if let buttonStatus = message["Body"]?.objectValue?["ButtonStatus"]?.objectValue,
           let buttonHref = buttonStatus["Button"]?.objectValue?["href"]?.stringValue,
           let buttonID = LutronLEAPParser.idFromHref(buttonHref),
           let eventType = buttonStatus["ButtonEvent"]?.objectValue?["EventType"]?.stringValue
        {
            onButtonEvent?(buttonID, eventType)
        }
    }

    private func sendRequest(
        communiqueType: String,
        url: String,
        body: [String: JSONValue]? = nil,
        timeoutSeconds: TimeInterval = 10
    ) async throws -> [String: JSONValue] {
        guard let conn = connection else {
            throw LutronLEAPError.disconnected
        }

        let tag = UUID().uuidString
        var payload: [String: JSONValue] = [
            "CommuniqueType": .string(communiqueType),
            "Header": .object([
                "ClientTag": .string(tag),
                "Url": .string(url),
            ]),
        ]
        if let body {
            payload["Body"] = .object(body)
        }

        if debugLogging, let data = try? JSONEncoder().encode(payload), let text = String(data: data, encoding: .utf8) {
            log(.debug, "LEAP -> \(text)")
        }

        let requestPayload = payload
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
            guard !Task.isCancelled, let self else { return }
            await self.timeoutWaiter(tag: tag, url: url)
        }
        defer { timeoutTask.cancel() }

        return try await withCheckedThrowingContinuation { cont in
            self.inFlight[tag] = cont
            Task { [weak self] in
                do {
                    try await conn.sendJSON(requestPayload)
                } catch {
                    await self?.failWaiter(tag: tag, error: error)
                }
            }
        }
    }

    private func failWaiter(tag: String, error: any Error) {
        if let waiter = inFlight.removeValue(forKey: tag) {
            waiter.resume(throwing: error)
        }
    }

    private func timeoutWaiter(tag: String, url: String) {
        if let waiter = inFlight.removeValue(forKey: tag) {
            waiter.resume(throwing: LutronLEAPError.timeout("LEAP request timed out for \(url)"))
        }
    }

    private func dropCurrentConnection() async {
        let conn = connection
        connection = nil
        failInFlightRequests(LutronLEAPError.disconnected)
        if let conn {
            await conn.close()
        }
    }

    private func failInFlightRequests(_ error: any Error) {
        let waiters = Array(inFlight.values)
        inFlight.removeAll()
        for w in waiters {
            w.resume(throwing: error)
        }
    }

    private func log(_ level: PluginLogLevel, _ message: String) {
        onLog?(level, message)
    }
}
