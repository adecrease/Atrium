import Foundation
import Network
import OSLog
import os

/// Configuration for a single standalone (or bridge) `HAPServer` instance.
public struct HAPServerConfiguration: Sendable, Equatable {
    public let displayName: String
    public let model: String
    public let category: HAPAccessoryCategory
    /// Optional fixed TCP port; `nil` lets macOS pick an ephemeral port advertised via Bonjour.
    public let port: UInt16?
    /// Enable Bonjour `_hap._tcp.` mDNS advertisement (disable in loopback unit tests).
    public let advertiseBonjour: Bool
    /// When true (and `advertiseBonjour` is true), binds the TCP listener immediately but waits
    /// until `startBonjourAdvertisement()` is called before advertising `_hap._tcp.` on mDNS.
    /// Prevents HomeKit controllers from fetching an empty bridge during plugin startup.
    public let deferBonjourAdvertisement: Bool

    public init(
        displayName: String,
        model: String,
        category: HAPAccessoryCategory,
        port: UInt16? = nil,
        advertiseBonjour: Bool = true,
        deferBonjourAdvertisement: Bool = false
    ) {
        self.displayName = displayName
        self.model = model
        self.category = category
        self.port = port
        self.advertiseBonjour = advertiseBonjour
        self.deferBonjourAdvertisement = deferBonjourAdvertisement
    }
}

/// Pure-Swift HAP-IP TCP server with Bonjour `_hap._tcp.` discovery, Pair-Setup/Pair-Verify,
/// ChaCha20-Poly1305 session encryption, `/accessories`, `/characteristics`, `/pairings`, and
/// unsolicited `EVENT/1.0 200 OK` notifications.
///
/// Designed to run one lightweight instance per camera (Standalone Accessory Mode) to avoid
/// Apple Home single-bridge bottlenecks across larger fleets.
public final class HAPServer: @unchecked Sendable {
    public typealias ResourceHandler = @Sendable (Data, HAPVerifiedSession) async -> HAPHTTPResponse

    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hap")

    public let configuration: HAPServerConfiguration
    public let database: HAPAccessoryDatabase
    public let pairingStore: any HAPPairingStore

    private let resourceHandler: ResourceHandler?
    private let onPutError: (@Sendable (String) -> Void)?
    private let onRequestTrace: (@Sendable (String) -> Void)?
    private let queue: DispatchQueue
    private let lock = OSAllocatedUnfairLock(initialState: ServerState())

    private struct ServerState {
        var listener: NWListener?
        var boundPort: UInt16?
        var connections: [UUID: HAPClientConnection] = [:]
        var isStopped = false
        var isBonjourPublished = false
    }

    public init(
        configuration: HAPServerConfiguration,
        database: HAPAccessoryDatabase,
        pairingStore: any HAPPairingStore,
        resourceHandler: ResourceHandler? = nil,
        onPutError: (@Sendable (String) -> Void)? = nil,
        onRequestTrace: (@Sendable (String) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.database = database
        self.pairingStore = pairingStore
        self.resourceHandler = resourceHandler
        self.onPutError = onPutError
        self.onRequestTrace = onRequestTrace
        self.queue = DispatchQueue(label: "dev.atrium.hap.\(UUID().uuidString.prefix(8))")
    }

    deinit {
        stop()
    }

    /// TCP port currently bound by the HAP listener.
    public var listeningPort: UInt16? {
        lock.withLock { $0.boundPort }
    }

    /// Starts listening for HomeKit controller connections and advertises `_hap._tcp.` via Bonjour.
    /// Pass `portOverride: 0` to force an ephemeral port when retrying after a cached port conflict.
    @discardableResult
    public func start(portOverride: UInt16? = nil) async throws -> UInt16 {
        if let existingPort = lock.withLock({ $0.boundPort }) {
            return existingPort
        }
        let initialState = try await pairingStore.loadState()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        let requestedPort: UInt16?
        if let portOverride {
            requestedPort = (portOverride == 0) ? nil : portOverride
        } else {
            requestedPort = configuration.port
        }

        let listener: NWListener
        if let port = requestedPort, let nwPort = NWEndpoint.Port(rawValue: port) {
            listener = try NWListener(using: params, on: nwPort)
        } else {
            listener = try NWListener(using: params)
        }

        let shouldPublishImmediately = configuration.advertiseBonjour && !configuration.deferBonjourAdvertisement
        if shouldPublishImmediately {
            listener.service = makeBonjourService(state: initialState)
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

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let port = listener.port?.rawValue ?? 0
                    self?.lock.withLock { $0.boundPort = port }
                    Self.logger.info(
                        "HAPServer '\(self?.configuration.displayName ?? "", privacy: .public)' ready on port \(port)"
                    )
                    resumeOnce(.success(port))
                case .failed(let error):
                    Self.logger.error("HAPServer listener failed: \(error.localizedDescription, privacy: .public)")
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

            lock.withLock {
                $0.listener = listener
                $0.isStopped = false
                $0.isBonjourPublished = shouldPublishImmediately
            }

            listener.start(queue: queue)
        }

        return boundPort
    }

    /// Stops advertising Bonjour and closes all controller connections.
    public func stop() {
        let (listener, conns) = lock.withLock { state -> (NWListener?, [HAPClientConnection]) in
            state.isStopped = true
            state.isBonjourPublished = false
            let l = state.listener
            state.listener = nil
            state.boundPort = nil
            let c = Array(state.connections.values)
            state.connections.removeAll()
            return (l, c)
        }

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()

        for conn in conns {
            conn.close()
        }
    }

    /// Publishes `_hap._tcp.` on Bonjour if `deferBonjourAdvertisement` was enabled on startup.
    public func startBonjourAdvertisement() async {
        guard configuration.advertiseBonjour,
              let state = try? await pairingStore.loadState()
        else { return }

        let service = makeBonjourService(state: state)
        lock.withLock { st in
            guard !st.isStopped, let listener = st.listener else { return }
            st.isBonjourPublished = true
            listener.service = service
        }
    }

    /// True if `_hap._tcp.` is currently published on Bonjour.
    public var isBonjourAdvertising: Bool {
        lock.withLock { $0.isBonjourPublished }
    }

    /// Closes all active controller TCP connections while keeping the HAP listener running.
    public func disconnectAllClients() {
        let conns = lock.withLock { state -> [HAPClientConnection] in
            let c = Array(state.connections.values)
            state.connections.removeAll()
            return c
        }
        for conn in conns {
            conn.close()
        }
    }

    /// Refreshes the Bonjour TXT record (e.g. after pairing/unpairing or config number bump).
    /// When `forceReannounce` is true or the accessory just became unpaired (`sf=1`), briefly
    /// withdraws and re-publishes the Bonjour service so iOS Home controllers drop cached `sf=0` records.
    public func refreshBonjourAdvertisement(forceReannounce: Bool = false) async {
        guard configuration.advertiseBonjour,
              lock.withLock({ $0.isBonjourPublished }),
              let state = try? await pairingStore.loadState()
        else { return }

        let service = makeBonjourService(state: state)
        if forceReannounce || !state.isPaired {
            lock.withLock { $0.listener?.service = nil }
            try? await Task.sleep(for: .milliseconds(200))
            guard lock.withLock({ !$0.isStopped && $0.isBonjourPublished }) else { return }
        }
        lock.withLock { $0.listener?.service = service }
    }

    /// Increments the persisted HAP configuration number (`c#`) and refreshes the Bonjour TXT record
    /// so paired HomeKit controllers re-fetch `GET /accessories` after a bridge topology change.
    @discardableResult
    public func bumpConfigurationNumberAndRefreshBonjour() async throws -> Int {
        let updated = try await pairingStore.incrementConfigurationNumber()
        if configuration.advertiseBonjour && lock.withLock({ $0.isBonjourPublished }) {
            let service = makeBonjourService(state: updated)
            lock.withLock { $0.listener?.service = service }
        }
        return updated.configurationNumber
    }

    /// Updates a characteristic value in the database and pushes encrypted `EVENT/1.0 200 OK`
    /// notifications to every verified controller subscribed to that characteristic.
    public func updateCharacteristic(
        _ id: HAPCharacteristicID,
        value: HAPValue,
        forceNotify: Bool = false
    ) async {
        guard let eventJSON = try? await database.updateValue(value, for: id, forceNotify: forceNotify) else {
            return
        }
        let eventBytes = HAPHTTPResponse.eventJSON(eventJSON).serialize()
        let activeConnections = lock.withLock { Array($0.connections.values) }
        for conn in activeConnections {
            await conn.sendEventIfSubscribed(characteristicID: id, serializedEvent: eventBytes)
        }
    }

    /// Returns the HomeKit Setup URI (`X-HM://...`) and current setup code for QR pairing.
    public func pairingInfo() async throws -> (setupURI: String, setupCode: HAPSetupCode, deviceID: String, isPaired: Bool) {
        let state = try await pairingStore.loadState()
        let uri = HAPCrypto.setupURI(
            category: configuration.category,
            setupCode: state.setupCode,
            setupID: state.setupID
        )
        return (uri, state.setupCode, state.deviceID, state.isPaired)
    }

    // MARK: - Bonjour TXT Record (HAP Spec R2 §6.4)

    public func makeBonjourTXTRecord(state: HAPAccessoryState) -> NWTXTRecord {
        var txt = NWTXTRecord()
        txt["c#"] = String(state.configurationNumber)
        txt["ff"] = "0"
        txt["id"] = state.deviceID
        txt["md"] = configuration.model
        txt["pv"] = "1.1"
        txt["s#"] = "1"
        txt["sf"] = state.isPaired ? "0" : "1"
        txt["ci"] = String(configuration.category.rawValue)
        txt["sh"] = HAPCrypto.setupHash(setupID: state.setupID, deviceID: state.deviceID)
        return txt
    }

    private func makeBonjourService(state: HAPAccessoryState) -> NWListener.Service {
        NWListener.Service(
            name: configuration.displayName,
            type: "_hap._tcp.",
            txtRecord: makeBonjourTXTRecord(state: state)
        )
    }

    // MARK: - Connection Management

    private func acceptConnection(_ nwConnection: NWConnection) {
        let id = UUID()
        let client = HAPClientConnection(
            id: id,
            connection: nwConnection,
            queue: queue,
            database: database,
            pairingStore: pairingStore,
            resourceHandler: resourceHandler,
            onPairingStateChanged: { [weak self] _ in
                Task { await self?.refreshBonjourAdvertisement() }
            },
            onControllerRemoved: { [weak self] removedID in
                self?.disconnectController(identifier: removedID)
            },
            onPutCharacteristicsChanged: { [weak self] senderID, events in
                guard let self else { return }
                let others = self.lock.withLock { state in
                    state.connections.values.filter { $0.id != senderID }
                }
                guard !others.isEmpty else { return }
                Task {
                    for (cid, payload) in events {
                        let eventBytes = HAPHTTPResponse.eventJSON(payload).serialize()
                        for conn in others {
                            await conn.sendEventIfSubscribed(characteristicID: cid, serializedEvent: eventBytes)
                        }
                    }
                }
            },
            onPutError: { [weak self] detail in
                guard let self else { return }
                Self.logger.warning("HAP PUT error on '\(self.configuration.displayName, privacy: .public)': \(detail, privacy: .public)")
                self.onPutError?(detail)
            },
            onRequestTrace: onRequestTrace,
            onClosed: { [weak self] closedID in
                _ = self?.lock.withLock { $0.connections.removeValue(forKey: closedID) }
            }
        )

        lock.withLock { $0.connections[id] = client }
        client.start()
    }

    private func disconnectController(identifier: String) {
        let all = lock.withLock { Array($0.connections.values) }
        Task {
            for conn in all {
                if await conn.verifiedControllerID() == identifier {
                    conn.close()
                }
            }
        }
    }
}

// MARK: - Per-Controller TCP Connection Handler

private final class HAPClientConnection: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hap")

    let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let database: HAPAccessoryDatabase
    private let pairing: HAPPairingProtocol
    private let resourceHandler: HAPServer.ResourceHandler?
    private let onControllerRemoved: @Sendable (String) -> Void
    private let onPutCharacteristicsChanged: @Sendable (UUID, [(id: HAPCharacteristicID, payload: Data)]) -> Void
    private let onPutError: @Sendable (String) -> Void
    private let onRequestTrace: (@Sendable (String) -> Void)?
    private let onClosed: @Sendable (UUID) -> Void

    private let stateActor = ConnectionStateActor()

    private actor ConnectionStateActor {
        var httpParser = HAPHTTPRequestParser()
        var session: HAPVerifiedSession?
        var cipher: HAPSessionCipher?
        var subscriptions: Set<HAPCharacteristicID> = []
        var preparedWrite: (pid: UInt64, expiresAt: ContinuousClock.Instant)?
        var isClosed = false

        func decryptAndParse(_ raw: Data) throws -> [HAPHTTPRequest] {
            let plaintext: Data
            if var activeCipher = cipher {
                plaintext = try activeCipher.decrypt(raw)
                cipher = activeCipher
            } else {
                plaintext = raw
            }
            return try httpParser.append(plaintext)
        }

        func encryptAndSend(
            _ plaintext: Data,
            upgradeTo newSession: HAPVerifiedSession? = nil,
            send: (Data) -> Void
        ) throws {
            guard !isClosed else { return }
            let wire: Data
            if var activeCipher = cipher {
                wire = try activeCipher.encrypt(plaintext)
                cipher = activeCipher
            } else {
                wire = plaintext
            }
            // Enqueue onto NWConnection synchronously inside the actor before releasing isolation
            // so ChaCha20-Poly1305 frames are strictly ordered by encryptCounter on the TCP stream.
            send(wire)
            if let newSession {
                session = newSession
                cipher = HAPSessionCipher(accessorySession: newSession)
            }
        }

        func encryptEventIfSubscribedAndSend(
            characteristicID: HAPCharacteristicID,
            plaintext: Data,
            send: (Data) -> Void
        ) {
            guard !isClosed, session != nil, subscriptions.contains(characteristicID) else { return }
            guard var activeCipher = cipher,
                  let wire = try? activeCipher.encrypt(plaintext)
            else { return }
            cipher = activeCipher
            send(wire)
        }

        func updateSubscriptions(add: [HAPCharacteristicID], remove: [HAPCharacteristicID]) {
            for id in add { subscriptions.insert(id) }
            for id in remove { subscriptions.remove(id) }
        }

        func isSubscribed(to id: HAPCharacteristicID) -> Bool {
            !isClosed && session != nil && subscriptions.contains(id)
        }

        func storePreparedWrite(pid: UInt64, ttlMilliseconds: UInt64) {
            let clampedTTL = min(ttlMilliseconds, 600_000)
            preparedWrite = (pid: pid, expiresAt: ContinuousClock.now + .milliseconds(Int64(clampedTTL)))
        }

        /// Validates and consumes a prepared timed write matching `pid` (HAP Spec R2 §6.7.2.4).
        /// Returns `0` on success, `-70408` if the TTL expired, or `-70410` if no matching PID exists.
        func consumePreparedWrite(pid: UInt64) -> Int {
            guard let pending = preparedWrite else { return -70410 }
            preparedWrite = nil
            guard pending.pid == pid else { return -70410 }
            guard ContinuousClock.now <= pending.expiresAt else { return -70408 }
            return 0
        }

        func encryptForRemoval(_ plaintext: Data) throws -> Data {
            if var activeCipher = cipher {
                let encrypted = try activeCipher.encrypt(plaintext)
                cipher = activeCipher
                return encrypted
            }
            return plaintext
        }

        func markClosed() -> Bool {
            if isClosed { return false }
            isClosed = true
            preparedWrite = nil
            subscriptions.removeAll()
            return true
        }
    }

    init(
        id: UUID,
        connection: NWConnection,
        queue: DispatchQueue,
        database: HAPAccessoryDatabase,
        pairingStore: any HAPPairingStore,
        resourceHandler: HAPServer.ResourceHandler?,
        onPairingStateChanged: @escaping @Sendable (Bool) -> Void,
        onControllerRemoved: @escaping @Sendable (String) -> Void,
        onPutCharacteristicsChanged: @escaping @Sendable (UUID, [(id: HAPCharacteristicID, payload: Data)]) -> Void,
        onPutError: @escaping @Sendable (String) -> Void,
        onRequestTrace: (@Sendable (String) -> Void)?,
        onClosed: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.database = database
        self.pairing = HAPPairingProtocol(store: pairingStore, onPairingStateChanged: onPairingStateChanged)
        self.resourceHandler = resourceHandler
        self.onControllerRemoved = onControllerRemoved
        self.onPutCharacteristicsChanged = onPutCharacteristicsChanged
        self.onPutError = onPutError
        self.onRequestTrace = onRequestTrace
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
        connection.stateUpdateHandler = nil
        connection.cancel()
        Task {
            if await stateActor.markClosed() {
                onClosed(id)
            }
        }
    }

    func verifiedControllerID() async -> String? {
        await stateActor.session?.controllerID
    }

    func sendEventIfSubscribed(characteristicID: HAPCharacteristicID, serializedEvent: Data) async {
        await stateActor.encryptEventIfSubscribedAndSend(
            characteristicID: characteristicID,
            plaintext: serializedEvent
        ) { wire in
            self.sendRaw(wire)
        }
    }

    private func scheduleReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let data = content, !data.isEmpty {
                Task {
                    await self.handleIncomingBytes(data)
                    if !isComplete && error == nil {
                        self.scheduleReceive()
                    } else {
                        self.close()
                    }
                }
                return
            }

            if isComplete || error != nil {
                self.close()
                return
            }

            self.scheduleReceive()
        }
    }

    private func handleIncomingBytes(_ data: Data) async {
        let requests: [HAPHTTPRequest]
        do {
            requests = try await stateActor.decryptAndParse(data)
        } catch {
            Self.logger.warning("HAP connection decode/decrypt error: \(error.localizedDescription, privacy: .public)")
            close()
            return
        }

        for req in requests {
            let (response, newSession, removedController) = await route(request: req)
            let serialized = response.serialize()

            // Important HAP spec timing: Pair-Verify M4 is sent in PLAINTEXT before enabling
            // the encrypted session cipher for subsequent frames — and encryption + NWConnection.send
            // happen atomically inside `stateActor` so nonces never reorder across concurrent EVENT/1.0 pushes.
            do {
                if let removedController {
                    let wire = try await stateActor.encryptForRemoval(serialized)
                    // Wait for the HTTP 200 /pairings response to flush before closing the socket.
                    await sendRawAndWait(wire)
                    onControllerRemoved(removedController)
                    return
                }
                try await stateActor.encryptAndSend(serialized, upgradeTo: newSession) { wire in
                    self.sendRaw(wire)
                }
            } catch {
                close()
                return
            }
        }
    }

    private func route(request: HAPHTTPRequest) async -> (HAPHTTPResponse, HAPVerifiedSession?, String?) {
        switch (request.method, request.path) {
        case ("POST", "/pair-setup"):
            let tlv = await pairing.handlePairSetup(request.body)
            return (.tlv(tlv), nil, nil)

        case ("POST", "/pair-verify"):
            let outcome = await pairing.handlePairVerify(request.body)
            return (.tlv(outcome.responseTLV), outcome.verifiedSession, nil)

        default:
            // All other HAP endpoints require an active Pair-Verify encrypted session (HAP Spec R2 §6.5).
            guard let session = await stateActor.session else {
                return (.hapJSON(Data(#"{"status":-70401}"#.utf8), statusCode: 470, reason: "Connection Authorization Required"), nil, nil)
            }

            let result: (HAPHTTPResponse, HAPVerifiedSession?, String?)
            switch (request.method, request.path) {
            case ("POST", "/pairings"):
                let outcome = await pairing.handlePairings(request.body, session: session)
                result = (.tlv(outcome.responseTLV), nil, outcome.removedControllerID)

            case ("GET", "/accessories"):
                do {
                    let json = try await database.serializeAccessoriesJSON()
                    result = (.hapJSON(json), nil, nil)
                } catch {
                    result = (.internalError, nil, nil)
                }

            case ("GET", "/characteristics"):
                let subs = await stateActor.subscriptions
                let resp = await database.handleGetCharacteristics(queryItems: request.queryItems, subscribedIDs: subs)
                if resp.statusCode == 207 {
                    let preview = String(data: resp.body.prefix(300), encoding: .utf8) ?? ""
                    onPutError("GET /characteristics?id=\(request.queryItems["id"] ?? "") -> 207 \(preview)")
                }
                result = (resp, nil, nil)

            case ("PUT", "/prepare"):
                struct PrepareBody: Decodable {
                    let ttl: UInt64
                    let pid: UInt64
                }
                if let body = try? JSONDecoder().decode(PrepareBody.self, from: request.body) {
                    await stateActor.storePreparedWrite(pid: body.pid, ttlMilliseconds: body.ttl)
                    result = (.hapJSON(Data(#"{"status":0}"#.utf8)), nil, nil)
                } else {
                    onPutError("malformed PUT /prepare body")
                    result = (.hapJSON(Data(#"{"status":-70410}"#.utf8)), nil, nil)
                }

            case ("PUT", "/characteristics"):
                struct PIDEnvelope: Decodable {
                    let pid: UInt64?
                }
                if let env = try? JSONDecoder().decode(PIDEnvelope.self, from: request.body),
                   let pid = env.pid
                {
                    let status = await stateActor.consumePreparedWrite(pid: pid)
                    if status != 0 {
                        onPutError("timed write rejected (pid=\(pid), status=\(status))")
                        result = (.hapJSON(Data(#"{"status":\#(status)}"#.utf8)), nil, nil)
                        break
                    }
                }
                let outcome = await database.handlePutCharacteristics(body: request.body, session: session)
                await stateActor.updateSubscriptions(
                    add: outcome.eventSubscriptionsToAdd,
                    remove: outcome.eventSubscriptionsToRemove
                )
                if !outcome.errorDescriptions.isEmpty {
                    onPutError(outcome.errorDescriptions.joined(separator: "; "))
                }
                if !outcome.changedEvents.isEmpty {
                    onPutCharacteristicsChanged(id, outcome.changedEvents)
                }
                result = (outcome.response, nil, nil)

            case ("POST", "/resource"):
                if let resourceHandler {
                    let resp = await resourceHandler(request.body, session)
                    result = (resp, nil, nil)
                } else {
                    result = (.notFound, nil, nil)
                }

            default:
                result = (.notFound, nil, nil)
            }
            if let onRequestTrace {
                let bodyPreview = (request.method == "PUT" && request.body.count <= 512)
                    ? " body=\(String(data: request.body, encoding: .utf8) ?? "<bin>")"
                    : ""
                onRequestTrace("\(request.method) \(request.rawTarget)\(bodyPreview) -> \(result.0.statusCode)")
            }
            return result
        }
    }

    private func sendRaw(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                Self.logger.debug("HAP send error: \(error.localizedDescription, privacy: .public)")
                self?.close()
            }
        })
    }

    private func sendRawAndWait(_ data: Data) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                if let error {
                    Self.logger.debug("HAP send error: \(error.localizedDescription, privacy: .public)")
                    self?.close()
                }
                cont.resume()
            })
        }
    }
}
