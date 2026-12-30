import Foundation
import Network
import OSLog
import os

/// Packet type label inside HDS `dataSend.data` metadata (`metadata.dataType`).
public enum HDSDataSendPacketType: String, Sendable, Equatable {
    case mediaInitialization
    case mediaFragment
}

/// Callbacks from an active `HDSServer` connection to the HKSV recording pipeline.
public protocol HDSDataSendDelegate: AnyObject, Sendable {
    func hdsDidOpenDataSend(streamID: Int64, reason: String, on connection: HDSConnection) async -> Bool
    func hdsDidReceiveAck(streamID: Int64, endOfStream: Bool, on connection: HDSConnection) async
    func hdsDidCloseDataSend(streamID: Int64, reason: Int64, on connection: HDSConnection) async
}

/// Dedicated TCP server hosting HomeKit Data Stream (HDS) connections for HKSV fragment delivery.
public final class HDSServer: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hksv")

    private struct State {
        var listener: NWListener?
        var listeningPort: UInt16?
        var preparedSessions: [UUID: HDSKeyMaterial] = [:]
        var connections: [UUID: HDSConnection] = [:]
    }

    private let queue = DispatchQueue(label: "dev.atrium.hds")
    private let lock = OSAllocatedUnfairLock(initialState: State())
    public weak var delegate: (any HDSDataSendDelegate)?

    public init(delegate: (any HDSDataSendDelegate)? = nil) {
        self.delegate = delegate
    }

    deinit {
        stop()
    }

    /// Ensures the HDS TCP listener is running and prepares key material for an incoming Home Hub
    /// connection, returning `(listeningPort, accessoryKeySalt)`.
    public func prepareSession(
        hapSharedSecret: Data,
        controllerKeySalt: Data
    ) async throws -> (port: UInt16, accessoryKeySalt: Data) {
        let port = try await ensureListening()
        let accessorySalt = HAPCrypto.randomBytes(count: 32)
        let keys = try HDSKeyMaterial(
            hapSharedSecret: hapSharedSecret,
            controllerKeySalt: controllerKeySalt,
            accessoryKeySalt: accessorySalt
        )
        let sessionID = UUID()
        lock.withLock { $0.preparedSessions[sessionID] = keys }
        return (port, accessorySalt)
    }

    public func stop() {
        let (listener, conns) = lock.withLock { state -> (NWListener?, [HDSConnection]) in
            let l = state.listener
            state.listener = nil
            state.listeningPort = nil
            state.preparedSessions.removeAll()
            let c = Array(state.connections.values)
            state.connections.removeAll()
            return (l, c)
        }
        listener?.cancel()
        for conn in conns { conn.close() }
    }

    /// Trial-decrypts frame 0 against all prepared HDS sessions to identify which controller connected.
    internal func identifyAndClaimSession(firstFrame: HDSFrameCodec.RawFrame) -> (HDSKeyMaterial, Data)? {
        lock.withLock { state in
            for (id, keys) in state.preparedSessions {
                if let plaintext = try? HDSFrameCodec.decodeFrame(
                    firstFrame,
                    key: keys.controllerToAccessoryKey,
                    counter: 0
                ) {
                    state.preparedSessions.removeValue(forKey: id)
                    return (keys, plaintext)
                }
            }
            return nil
        }
    }

    internal func removeConnection(_ id: UUID) {
        _ = lock.withLock { $0.connections.removeValue(forKey: id) }
    }

    private func ensureListening() async throws -> UInt16 {
        if let existing = lock.withLock({ $0.listeningPort }) {
            return existing
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let done = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable (Result<UInt16, Error>) -> Void = { res in
                let should = done.withLock { f -> Bool in
                    if f { return false }
                    f = true
                    return true
                }
                guard should else { return }
                switch res {
                case .success(let p): cont.resume(returning: p)
                case .failure(let e): cont.resume(throwing: e)
                }
            }

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let port = listener.port?.rawValue ?? 0
                    self?.lock.withLock { $0.listeningPort = port }
                    Self.logger.info("HDS TCP server listening on port \(port)")
                    resumeOnce(.success(port))
                case .failed(let err):
                    resumeOnce(.failure(err))
                case .cancelled:
                    resumeOnce(.failure(CancellationError()))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] nwConn in
                self?.accept(nwConn)
            }

            lock.withLock { $0.listener = listener }
            listener.start(queue: queue)
        }

        return boundPort
    }

    private func accept(_ nwConn: NWConnection) {
        let id = UUID()
        let conn = HDSConnection(id: id, connection: nwConn, queue: queue, server: self)
        lock.withLock { $0.connections[id] = conn }
        conn.start()
    }
}

/// One active encrypted HomeKit Data Stream TCP connection to an Apple Home Hub.
public final class HDSConnection: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hksv")
    /// Maximum fMP4 payload chunk per HDS `dataSend.data` frame (~256 KB).
    public static let maxChunkBytes = 256 * 1024

    public let id: UUID
    private let connection: NWConnection
    private let queue: DispatchQueue
    private weak var server: HDSServer?
    private let actor = ConnectionActor()

    private actor ConnectionActor {
        var frameBuffer = HDSFrameBuffer()
        var keys: HDSKeyMaterial?
        var readCounter: UInt64 = 0
        var writeCounter: UInt64 = 0
        var isClosed = false

        func appendAndExtractFrames(_ data: Data) throws -> [HDSFrameCodec.RawFrame] {
            frameBuffer.append(data)
            var frames: [HDSFrameCodec.RawFrame] = []
            while let f = try frameBuffer.nextFrame() {
                frames.append(f)
            }
            return frames
        }

        func setKeys(_ newKeys: HDSKeyMaterial, initialReadCounter: UInt64) {
            self.keys = newKeys
            self.readCounter = initialReadCounter
        }

        func decryptNext(_ frame: HDSFrameCodec.RawFrame) throws -> Data {
            guard let keys else { throw HDSError.decryptionFailed }
            let plain = try HDSFrameCodec.decodeFrame(frame, key: keys.controllerToAccessoryKey, counter: readCounter)
            readCounter &+= 1
            return plain
        }

        func encryptNext(_ message: HDSMessage) throws -> Data {
            guard !isClosed, let keys else { throw HDSError.decryptionFailed }
            let encoded = try HDSFrameCodec.encodeFrame(
                plaintext: message.encode(),
                key: keys.accessoryToControllerKey,
                counter: writeCounter
            )
            writeCounter &+= 1
            return encoded
        }

        func markClosed() -> Bool {
            if isClosed { return false }
            isClosed = true
            return true
        }
    }

    init(id: UUID, connection: NWConnection, queue: DispatchQueue, server: HDSServer) {
        self.id = id
        self.connection = connection
        self.queue = queue
        self.server = server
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

    public func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
        Task {
            if await actor.markClosed() {
                server?.removeConnection(id)
            }
        }
    }

    /// Sends one HDS message encrypted with the connection's write key & counter.
    public func send(_ message: HDSMessage) async throws {
        let wire = try await actor.encryptNext(message)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: wire, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    /// Sends an fMP4 segment (`mediaInitialization` or `mediaFragment`) over HDS `dataSend.data`,
    /// automatically chunking payloads > 256 KB with exact HKSV chunk metadata.
    public func sendDataSendSegment(
        streamID: Int64,
        dataSequenceNumber: Int64,
        packetType: HDSDataSendPacketType,
        payload: Data
    ) async throws {
        let totalSize = payload.count
        var offset = payload.startIndex
        var chunkIndex: Int64 = 1

        repeat {
            let remaining = payload.distance(from: offset, to: payload.endIndex)
            let chunkLen = min(Self.maxChunkBytes, remaining)
            let next = payload.index(offset, offsetBy: chunkLen)
            let chunkData = Data(payload[offset..<next])
            let isLast = (next == payload.endIndex)

            var metadata: [String: HDSValue] = [
                "dataType": .string(packetType.rawValue),
                "dataSequenceNumber": .int(dataSequenceNumber),
                "dataChunkSequenceNumber": .int(chunkIndex),
                "isLastDataChunk": .bool(isLast),
            ]
            if chunkIndex == 1 {
                metadata["dataTotalSize"] = .int(Int64(totalSize))
            }

            let packetDict: HDSValue = .dictionary([
                "data": .data(chunkData),
                "metadata": .dictionary(metadata),
            ])

            let msg = HDSMessage(
                kind: .event,
                protocolName: "dataSend",
                topic: "data",
                body: [
                    "packets": .array([packetDict]),
                    "streamId": .int(streamID),
                ]
            )
            try await send(msg)

            offset = next
            chunkIndex += 1
        } while offset < payload.endIndex
    }

    /// Sends a `dataSend.close` event to notify the Home Hub that the recording stream ended.
    public func sendDataSendClose(streamID: Int64, reason: Int64 = 0) async {
        let msg = HDSMessage(
            kind: .event,
            protocolName: "dataSend",
            topic: "close",
            body: [
                "reason": .int(reason),
                "streamId": .int(streamID),
            ]
        )
        try? await send(msg)
    }

    // MARK: - Receive Loop

    private func scheduleReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let data = content, !data.isEmpty {
                Task {
                    await self.handleBytes(data)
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

    private func handleBytes(_ data: Data) async {
        let frames: [HDSFrameCodec.RawFrame]
        do {
            frames = try await actor.appendAndExtractFrames(data)
        } catch {
            close()
            return
        }

        for frame in frames {
            guard frame.payloadType == HDSFrameCodec.payloadType else { continue }

            let plaintext: Data
            if await actor.keys == nil {
                guard let (keys, firstPlain) = server?.identifyAndClaimSession(firstFrame: frame) else {
                    Self.logger.warning("HDS first frame failed to match any prepared session")
                    close()
                    return
                }
                await actor.setKeys(keys, initialReadCounter: 1)
                plaintext = firstPlain
            } else {
                do {
                    plaintext = try await actor.decryptNext(frame)
                } catch {
                    Self.logger.warning("HDS frame decryption failed")
                    close()
                    return
                }
            }

            guard let message = try? HDSMessage.decode(plaintext) else {
                Self.logger.warning("Failed to decode HDS message")
                continue
            }
            await dispatch(message)
        }
    }

    private func dispatch(_ message: HDSMessage) async {
        switch (message.protocolName, message.topic, message.kind) {
        case ("control", "hello", .request(let reqID)):
            Self.logger.info("HDS control.hello received; replying status=0")
            let reply = HDSMessage(
                kind: .response(id: reqID, status: 0),
                protocolName: "control",
                topic: "hello",
                body: [:]
            )
            try? await send(reply)

        case ("dataSend", "open", .request(let reqID)):
            let streamID = message.body["streamId"]?.intValue ?? 0
            let reason = message.body["reason"]?.stringValue ?? "motion"
            Self.logger.info("HDS dataSend.open streamId=\(streamID) reason=\(reason, privacy: .public)")

            let accepted = await server?.delegate?.hdsDidOpenDataSend(streamID: streamID, reason: reason, on: self) ?? false
            let reply = HDSMessage(
                kind: .response(id: reqID, status: 0),
                protocolName: "dataSend",
                topic: "open",
                body: ["status": .int(accepted ? 0 : 1)]
            )
            try? await send(reply)

        case ("dataSend", "ack", .event):
            let streamID = message.body["streamId"]?.intValue ?? 0
            let endOfStream = message.body["endOfStream"]?.boolValue ?? false
            await server?.delegate?.hdsDidReceiveAck(streamID: streamID, endOfStream: endOfStream, on: self)

        case ("dataSend", "close", .event):
            let streamID = message.body["streamId"]?.intValue ?? 0
            let reason = message.body["reason"]?.intValue ?? 0
            await server?.delegate?.hdsDidCloseDataSend(streamID: streamID, reason: reason, on: self)

        default:
            Self.logger.debug("Unhandled HDS message: \(message.protocolName, privacy: .public).\(message.topic, privacy: .public)")
        }
    }
}
