import AtriumCore
import Foundation
import Network
import OSLog
import os

/// Pure-Swift HTTP/1.1 + Server-Sent Events (SSE) server hosting Atrium's remote Web Dashboard.
///
/// Binds cleanly on `0.0.0.0:<port>` (LAN/VPN accessible) or `127.0.0.1:<port>` (loopback only)
/// via `Network.framework` with zero external dependencies.
public final class AtriumWebServer: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "web")

    public struct Configuration: Sendable, Equatable {
        /// TCP port to listen on (`0` lets macOS pick an ephemeral port for tests).
        public let port: UInt16
        /// When true, accepts connections on all interfaces (LAN / Tailscale / VPN);
        /// when false, restricts listening to `127.0.0.1`.
        public let bindAllInterfaces: Bool

        public init(port: UInt16 = 8581, bindAllInterfaces: Bool = true) {
            self.port = port
            self.bindAllInterfaces = bindAllInterfaces
        }
    }

    private let engine: AtriumEngine
    private let onWebConfigChanged: AtriumWebRouter.WebConfigChangedHandler?
    private let queue = DispatchQueue(label: "dev.atrium.web.server", qos: .userInitiated)

    private struct State {
        var listener: NWListener?
        var configuration = Configuration()
        var boundPort: UInt16?
        var connections: [UUID: WebClientConnection] = [:]
        var sseConnections: [UUID: WebClientConnection] = [:]
        var sseBroadcastTask: Task<Void, Never>?
        var isRunning = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(
        engine: AtriumEngine,
        onWebConfigChanged: AtriumWebRouter.WebConfigChangedHandler? = nil
    ) {
        self.engine = engine
        self.onWebConfigChanged = onWebConfigChanged
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    public var listeningPort: UInt16? {
        state.withLock { $0.boundPort }
    }

    public var currentConfiguration: Configuration {
        state.withLock { $0.configuration }
    }

    /// Starts (or restarts) the Web Dashboard HTTP/SSE server on the requested port & interface scope.
    @discardableResult
    public func start(configuration: Configuration) async throws -> UInt16 {
        stop()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        if !configuration.bindAllInterfaces {
            let nwPort: NWEndpoint.Port = configuration.port == 0
                ? .any
                : (NWEndpoint.Port(rawValue: configuration.port) ?? .any)
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        }

        let listener: NWListener
        if configuration.bindAllInterfaces,
           configuration.port != 0,
           let nwPort = NWEndpoint.Port(rawValue: configuration.port)
        {
            listener = try NWListener(using: params, on: nwPort)
        } else {
            listener = try NWListener(using: params)
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable (Result<UInt16, Error>) -> Void = { result in
                let should = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard should else { return }
                switch result {
                case .success(let p): continuation.resume(returning: p)
                case .failure(let e): continuation.resume(throwing: e)
                }
            }

            listener.stateUpdateHandler = { [weak self] nwState in
                switch nwState {
                case .ready:
                    let port = listener.port?.rawValue ?? configuration.port
                    self?.state.withLock { st in
                        st.boundPort = port
                        st.isRunning = true
                    }
                    resumeOnce(.success(port))
                case .failed(let error):
                    Self.logger.error("AtriumWebServer listener failed: \(error.localizedDescription, privacy: .public)")
                    self?.state.withLock { st in
                        st.isRunning = false
                        st.boundPort = nil
                    }
                    resumeOnce(.failure(error))
                case .cancelled:
                    resumeOnce(.failure(CancellationError()))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] nwConnection in
                self?.acceptConnection(nwConnection)
            }

            state.withLock { st in
                st.listener = listener
                st.configuration = configuration
                st.boundPort = nil
            }

            listener.start(queue: queue)
        }

        let urls = AtriumNetworkAddresses.dashboardURLs(
            port: boundPort,
            bindAllInterfaces: configuration.bindAllInterfaces
        )
        let primary = urls.first ?? "http://127.0.0.1:\(boundPort)"
        await engine.logHub.log(
            source: "web",
            level: .info,
            message: "Web Dashboard listening on \(primary) (\(configuration.bindAllInterfaces ? "LAN/VPN" : "localhost only"))"
        )
        return boundPort
    }

    /// Stops listening and closes all active HTTP and SSE connections.
    public func stop() {
        let (listener, conns, task) = state.withLock { st -> (NWListener?, [WebClientConnection], Task<Void, Never>?) in
            let l = st.listener
            let c = Array(st.connections.values)
            let t = st.sseBroadcastTask
            st.listener = nil
            st.boundPort = nil
            st.isRunning = false
            st.connections.removeAll()
            st.sseConnections.removeAll()
            st.sseBroadcastTask = nil
            return (l, c, t)
        }

        task?.cancel()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for conn in conns {
            conn.close()
        }
    }

    /// Immediately pushes a fresh snapshot event to all connected SSE dashboard browsers.
    public func broadcastSnapshotNow() async {
        let clients = state.withLock { Array($0.sseConnections.values) }
        guard !clients.isEmpty else { return }
        guard let payload = await encodeSnapshotSSEFrame() else { return }
        for client in clients {
            client.sendRaw(payload)
        }
    }

    // MARK: - Connection Lifecycle & SSE Loop

    private func acceptConnection(_ nwConnection: NWConnection) {
        let id = UUID()
        let router = AtriumWebRouter(
            engine: engine,
            activePortProvider: { [weak self] in self?.listeningPort },
            activeBindAllProvider: { [weak self] in self?.currentConfiguration.bindAllInterfaces ?? true },
            onWebConfigChanged: onWebConfigChanged,
            onMutation: { [weak self] in
                await self?.broadcastSnapshotNow()
            }
        )

        let conn = WebClientConnection(
            id: id,
            connection: nwConnection,
            queue: queue,
            router: router,
            onUpgradeToSSE: { [weak self] client in
                self?.registerSSEClient(client)
            },
            onClosed: { [weak self] closedID in
                self?.removeConnection(id: closedID)
            }
        )

        state.withLock { $0.connections[id] = conn }
        conn.start()
    }

    private func registerSSEClient(_ client: WebClientConnection) {
        let sseHeaders = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream; charset=utf-8",
            "Cache-Control: no-cache, no-transform",
            "Connection: keep-alive",
            "X-Accel-Buffering: no",
            "X-Content-Type-Options: nosniff",
            "Cross-Origin-Resource-Policy: same-origin",
            "",
            "",
        ].joined(separator: "\r\n")
        client.sendRaw(Data(sseHeaders.utf8))

        let shouldStartLoop: Bool = state.withLock { st in
            st.sseConnections[client.id] = client
            if st.sseBroadcastTask == nil {
                return true
            }
            return false
        }

        // Immediately send an initial snapshot so the browser hydrates with zero delay.
        Task { [weak self, weak client] in
            guard let self, let client, let frame = await self.encodeSnapshotSSEFrame() else { return }
            client.sendRaw(frame)
        }

        if shouldStartLoop {
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runSSEBroadcastLoop()
            }
            state.withLock { $0.sseBroadcastTask = task }
        }
    }

    private func removeConnection(id: UUID) {
        let taskToCancel: Task<Void, Never>? = state.withLock { st in
            st.connections.removeValue(forKey: id)
            st.sseConnections.removeValue(forKey: id)
            if st.sseConnections.isEmpty {
                let t = st.sseBroadcastTask
                st.sseBroadcastTask = nil
                return t
            }
            return nil
        }
        taskToCancel?.cancel()
    }

    private func runSSEBroadcastLoop() async {
        var tick = 0
        var lastLogID: UUID? = (await engine.logHub.recentEntries(limit: 1)).last?.id
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { break }

            let clients = state.withLock { Array($0.sseConnections.values) }
            if clients.isEmpty { break }

            tick += 1

            // Stream any newly arrived log entries every 500ms for real-time Live Logs tab
            let newLogs = await engine.logHub.entries(after: lastLogID, limit: 100)
            if !newLogs.isEmpty {
                lastLogID = newLogs.last?.id
                if let data = try? encoder.encode(newLogs),
                   let json = String(data: data, encoding: .utf8)
                {
                    let frame = Data("event: logs\ndata: \(json)\n\n".utf8)
                    for client in clients {
                        client.sendRaw(frame)
                    }
                }
            }

            // Push full telemetry & accessory state snapshot every 2.5s (5 ticks)
            if tick % 5 == 0 {
                if let frame = await encodeSnapshotSSEFrame() {
                    for client in clients {
                        client.sendRaw(frame)
                    }
                }
            } else if tick % 30 == 0 {
                let ping = Data(": keepalive\n\n".utf8)
                for client in clients {
                    client.sendRaw(ping)
                }
            }
        }
    }

    private func encodeSnapshotSSEFrame() async -> Data? {
        let snap = await engine.snapshot(logLimit: 250)
        let dto = WebSnapshotDTO.from(
            snap,
            activeWebPort: listeningPort,
            activeBindAll: currentConfiguration.bindAllInterfaces
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(dto),
              let json = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return Data("event: snapshot\ndata: \(json)\n\n".utf8)
    }
}

// MARK: - Per-Client TCP Connection Handler

private final class WebClientConnection: @unchecked Sendable {
    let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let router: AtriumWebRouter
    private let onUpgradeToSSE: @Sendable (WebClientConnection) -> Void
    private let onClosed: @Sendable (UUID) -> Void

    private struct ConnState {
        var parser = WebHTTPRequestParser()
        var isSSE = false
        var isClosed = false
    }

    private let connState = OSAllocatedUnfairLock(initialState: ConnState())

    init(
        id: UUID,
        connection: NWConnection,
        queue: DispatchQueue,
        router: AtriumWebRouter,
        onUpgradeToSSE: @escaping @Sendable (WebClientConnection) -> Void,
        onClosed: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.router = router
        self.onUpgradeToSSE = onUpgradeToSSE
        self.onClosed = onClosed
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.scheduleReceive()
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func close() {
        let shouldNotify = connState.withLock { st -> Bool in
            if st.isClosed { return false }
            st.isClosed = true
            return true
        }
        guard shouldNotify else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClosed(id)
    }

    func sendRaw(_ data: Data) {
        let closed = connState.withLock { $0.isClosed }
        guard !closed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.close()
            }
        })
    }

    private func sendAndClose(_ data: Data) {
        let closed = connState.withLock { $0.isClosed }
        guard !closed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    private func scheduleReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let data = content, !data.isEmpty {
                let isSSE = self.connState.withLock { $0.isSSE }
                if isSSE {
                    // SSE clients stay open until EOF or disconnect
                    if isComplete || error != nil {
                        self.close()
                    } else {
                        self.scheduleReceive()
                    }
                    return
                }

                let parseResult: Result<[WebHTTPRequest], Error> = self.connState.withLock { st in
                    do {
                        return .success(try st.parser.append(data))
                    } catch {
                        return .failure(error)
                    }
                }

                switch parseResult {
                case .failure(let err):
                    let resp: WebHTTPResponse
                    if case WebHTTPRequestParser.ParseError.payloadTooLarge = err {
                        resp = .error(statusCode: 413, reason: "Payload Too Large", message: "Upload exceeds 32 MB limit.")
                    } else {
                        resp = .error(statusCode: 400, reason: "Bad Request", message: "Malformed HTTP request.")
                    }
                    self.sendAndClose(resp.serialize())
                    return

                case .success(let requests):
                    if let first = requests.first {
                        if first.method == "GET" && first.path == "/api/events" {
                            self.connState.withLock { $0.isSSE = true }
                            self.onUpgradeToSSE(self)
                            if !isComplete && error == nil {
                                self.scheduleReceive()
                            }
                            return
                        }
                        Task {
                            let response = await self.router.handle(first)
                            self.sendAndClose(response.serialize())
                        }
                        return
                    }
                }

                if isComplete || error != nil {
                    self.close()
                } else {
                    self.scheduleReceive()
                }
                return
            }

            if isComplete || error != nil {
                self.close()
            } else {
                self.scheduleReceive()
            }
        }
    }
}
