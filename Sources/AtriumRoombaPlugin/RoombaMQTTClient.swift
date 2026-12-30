import Darwin
import Foundation
import Network

// MARK: - Roomba UDP 5678 Local Discovery (`irobotmcs`)

public enum RoombaLANDiscovery {
    public static func discover(timeoutSeconds: Double = 2.5) async -> [RoombaDiscoveredDevice] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: discoverSync(timeoutSeconds: timeoutSeconds))
            }
        }
    }

    private static func discoverSync(timeoutSeconds: Double) -> [RoombaDiscoveredDevice] {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var broadcast: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(5678).bigEndian
        dst.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

        let probe = Array("irobotmcs".utf8)
        _ = withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.sendto(fd, probe, probe.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var foundByBLID: [String: RoombaDiscoveredDevice] = [:]
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                let data = Data(buf[0..<n])
                if let dev = RoombaDiscoveredDevice.parseDiscoveryJSON(data) {
                    foundByBLID[dev.blid] = dev
                }
            }
        }
        return foundByBLID.values.sorted { $0.robotName < $1.robotName }
    }
}

// MARK: - Roomba MQTT v3.1.1 Wire Codec (TCP/TLS Port 8883)

public enum RoombaMQTTPacket: Sendable, Equatable {
    case connack(returnCode: UInt8)
    case publish(topic: String, payload: Data, packetID: UInt16?)
    case puback(packetID: UInt16)
    case suback(packetID: UInt16)
    case pingresp
    case other(type: UInt8)
}

public enum RoombaMQTTCodec {
    /// Encodes an MQTT v3.1.1 `CONNECT` packet (`MQTT` level 4, username=blid, password=robotpwd, clientId=blid).
    public static func encodeConnect(
        clientID: String,
        username: String,
        password: String,
        keepAliveSeconds: UInt16 = 30
    ) -> Data {
        var varHeader = Data()
        appendUTF8("MQTT", to: &varHeader)
        varHeader.append(0x04) // MQTT 3.1.1
        varHeader.append(0xC2) // Username + Password + CleanSession
        varHeader.append(UInt8((keepAliveSeconds >> 8) & 0xFF))
        varHeader.append(UInt8(keepAliveSeconds & 0xFF))

        var payload = Data()
        appendUTF8(clientID, to: &payload)
        appendUTF8(username, to: &payload)
        appendUTF8(password, to: &payload)

        return wrapPacket(fixedHeaderByte: 0x10, body: varHeader + payload)
    }

    public static func encodeSubscribe(packetID: UInt16, topicFilter: String) -> Data {
        var body = Data()
        body.append(UInt8((packetID >> 8) & 0xFF))
        body.append(UInt8(packetID & 0xFF))
        appendUTF8(topicFilter, to: &body)
        body.append(0x00) // QoS 0
        return wrapPacket(fixedHeaderByte: 0x82, body: body)
    }

    public static func encodePublish(topic: String, payload: Data) -> Data {
        var body = Data()
        appendUTF8(topic, to: &body)
        body.append(payload)
        return wrapPacket(fixedHeaderByte: 0x30, body: body)
    }

    public static func encodePuback(packetID: UInt16) -> Data {
        Data([0x40, 0x02, UInt8((packetID >> 8) & 0xFF), UInt8(packetID & 0xFF)])
    }

    public static func encodePingReq() -> Data {
        Data([0xC0, 0x00])
    }

    public static func encodeDisconnect() -> Data {
        Data([0xE0, 0x00])
    }

    /// Attempts to decode one complete MQTT packet from `buffer`, consuming its bytes on success.
    public static func decodeNext(from buffer: inout Data) -> RoombaMQTTPacket? {
        guard buffer.count >= 2 else { return nil }
        let bytes = Array(buffer)
        let headerByte = bytes[0]
        let packetType = (headerByte >> 4) & 0x0F

        var multiplier = 1
        var remainingLen = 0
        var idx = 1
        while true {
            guard idx < bytes.count else { return nil }
            let encoded = bytes[idx]
            idx += 1
            remainingLen += Int(encoded & 0x7F) * multiplier
            if (encoded & 0x80) == 0 { break }
            multiplier *= 128
            if multiplier > 128 * 128 * 128 { return nil }
        }

        let totalLen = idx + remainingLen
        guard bytes.count >= totalLen else { return nil }
        let body = Array(bytes[idx..<totalLen])
        buffer.removeFirst(totalLen)
        if buffer.isEmpty {
            if buffer.startIndex > 0 {
                buffer = Data()
            }
        } else if buffer.startIndex >= 65_536 {
            buffer = Data(buffer)
        }

        switch packetType {
        case 2: // CONNACK
            let rc = body.count >= 2 ? body[1] : 0xFF
            return .connack(returnCode: rc)

        case 3: // PUBLISH
            guard body.count >= 2 else { return .other(type: packetType) }
            let topicLen = Int(UInt16(body[0]) << 8 | UInt16(body[1]))
            guard 2 + topicLen <= body.count else { return .other(type: packetType) }
            let topic = String(bytes: body[2..<(2 + topicLen)], encoding: .utf8) ?? ""
            var off = 2 + topicLen
            let qos = (headerByte >> 1) & 0x03
            var pid: UInt16?
            if qos > 0 {
                guard off + 2 <= body.count else { return .other(type: packetType) }
                pid = (UInt16(body[off]) << 8) | UInt16(body[off + 1])
                off += 2
            }
            let payload = Data(body[off..<body.count])
            return .publish(topic: topic, payload: payload, packetID: pid)

        case 4: // PUBACK
            let pid = body.count >= 2 ? ((UInt16(body[0]) << 8) | UInt16(body[1])) : 0
            return .puback(packetID: pid)

        case 9: // SUBACK
            let pid = body.count >= 2 ? ((UInt16(body[0]) << 8) | UInt16(body[1])) : 0
            return .suback(packetID: pid)

        case 13: // PINGRESP
            return .pingresp

        default:
            return .other(type: packetType)
        }
    }

    private static func appendUTF8(_ s: String, to data: inout Data) {
        let utf8 = Array(s.utf8)
        let len = UInt16(min(utf8.count, Int(UInt16.max)))
        data.append(UInt8((len >> 8) & 0xFF))
        data.append(UInt8(len & 0xFF))
        data.append(contentsOf: utf8.prefix(Int(len)))
    }

    private static func wrapPacket(fixedHeaderByte: UInt8, body: Data) -> Data {
        var out = Data()
        out.append(fixedHeaderByte)
        var x = body.count
        repeat {
            var encoded = UInt8(x % 128)
            x /= 128
            if x > 0 { encoded |= 0x80 }
            out.append(encoded)
        } while x > 0
        out.append(body)
        return out
    }
}

// MARK: - Injectable TLS Stream Abstraction for Unit Testing

public protocol RoombaTLSStream: Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close() async
}

public protocol RoombaTLSStreamFactory: Sendable {
    func connect(host: String, port: UInt16) async throws -> any RoombaTLSStream
}

/// Native macOS `Network.framework` TLS 1.2 stream for local LAN Roomba port 8883.
public struct NWRoombaTLSStreamFactory: RoombaTLSStreamFactory {
    public init() {}

    public func connect(host: String, port: UInt16) async throws -> any RoombaTLSStream {
        let tlsOpts = NWProtocolTLS.Options()
        let secOpts = tlsOpts.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
        // Roomba runs a self-signed local LAN TLS broker on port 8883
        sec_protocol_options_set_verify_block(secOpts, { _, _, completion in
            completion(true)
        }, DispatchQueue(label: "dev.atrium.roomba.tls.verify"))

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.connectionTimeout = 8
        tcpOpts.enableKeepalive = true
        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "RoombaTLS", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        let stream = NWRoombaTLSStream(connection: connection)
        try await stream.waitUntilReady()
        return stream
    }
}

private final class NWRoombaTLSStream: RoombaTLSStream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.atrium.roomba.nw")

    init(connection: NWConnection) {
        self.connection = connection
    }

    func waitUntilReady() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.setOnce() { cont.resume() }
                case .failed(let err):
                    if resumed.setOnce() { cont.resume(throwing: err) }
                case .cancelled:
                    if resumed.setOnce() {
                        cont.resume(throwing: NSError(domain: "RoombaTLS", code: 2, userInfo: [NSLocalizedDescriptionKey: "Connection cancelled"]))
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume()
                }
            })
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let content, !content.isEmpty {
                    cont.resume(returning: content)
                } else if isComplete {
                    cont.resume(throwing: NSError(domain: "RoombaTLS", code: 3, userInfo: [NSLocalizedDescriptionKey: "EOF"]))
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    func close() async {
        connection.cancel()
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func setOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return false }
        done = true
        return true
    }
}

// MARK: - Local Roomba TLS MQTT Client Actor

public actor RoombaLocalMQTTClient {
    public typealias StateHandler = @Sendable (RoombaLiveState) async -> Void
    public typealias LogHandler = @Sendable (String) async -> Void

    private let host: String
    private let blid: String
    private let password: String
    private let streamFactory: any RoombaTLSStreamFactory
    private let onStateUpdate: StateHandler
    private let onLog: LogHandler?

    private var stream: (any RoombaTLSStream)?
    private var state = RoombaLiveState()
    private var isStopped = false
    private var loopTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var nextPacketID: UInt16 = 1

    public init(
        host: String,
        blid: String,
        password: String,
        streamFactory: any RoombaTLSStreamFactory = NWRoombaTLSStreamFactory(),
        onStateUpdate: @escaping StateHandler,
        onLog: LogHandler? = nil
    ) {
        self.host = host
        self.blid = blid
        self.password = password
        self.streamFactory = streamFactory
        self.onStateUpdate = onStateUpdate
        self.onLog = onLog
    }

    public func start() {
        isStopped = false
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    public func stop() async {
        isStopped = true
        pingTask?.cancel()
        pingTask = nil
        loopTask?.cancel()
        loopTask = nil
        if let s = stream {
            try? await s.send(RoombaMQTTCodec.encodeDisconnect())
            await s.close()
            stream = nil
        }
        state.isConnected = false
    }

    public func currentState() -> RoombaLiveState {
        state
    }

    // MARK: - Roomba Commands (`cmd` Topic)

    public func sendSimpleCommand(_ command: String) async throws {
        let payload: [String: Any] = [
            "command": command,
            "time": Int(Date().timeIntervalSince1970),
            "initiator": "localApp",
        ]
        try await publishCommand(payload)
    }

    public func sendCleanRegions(
        pmapID: String,
        userPmapvID: String?,
        regionIDs: [String],
        twoPass: Bool
    ) async throws {
        let regions: [[String: Any]] = regionIDs.map { rid in
            [
                "region_id": rid,
                "type": "rid",
                "params": [
                    "noAutoPasses": true,
                    "twoPass": twoPass,
                ],
            ]
        }
        var payload: [String: Any] = [
            "command": "start",
            "time": Int(Date().timeIntervalSince1970),
            "initiator": "localApp",
            "ordered": 1,
            "pmap_id": pmapID,
            "regions": regions,
        ]
        if let userPmapvID, !userPmapvID.isEmpty {
            payload["user_pmapv_id"] = userPmapvID
        }
        try await publishCommand(payload)
    }

    private func publishCommand(_ dict: [String: Any]) async throws {
        guard let stream, state.isConnected else {
            throw NSError(domain: "RoombaMQTT", code: 10, userInfo: [NSLocalizedDescriptionKey: "Roomba is not currently connected on LAN"])
        }
        let jsonData = try JSONSerialization.data(withJSONObject: dict)
        let pkt = RoombaMQTTCodec.encodePublish(topic: "cmd", payload: jsonData)
        try await stream.send(pkt)
    }

    // MARK: - Connection & Receive Loop

    private func runReconnectLoop() async {
        var backoffSeconds: Double = 3.0

        while !isStopped && !Task.isCancelled {
            do {
                let s = try await streamFactory.connect(host: host, port: 8883)
                self.stream = s

                let connectPkt = RoombaMQTTCodec.encodeConnect(
                    clientID: blid,
                    username: blid,
                    password: password,
                    keepAliveSeconds: 30
                )
                try await s.send(connectPkt)

                var rxBuffer = Data()
                var connected = false

                while !isStopped && !Task.isCancelled {
                    let chunk = try await s.receive()
                    if chunk.isEmpty { continue }
                    rxBuffer.append(chunk)

                    while let pkt = RoombaMQTTCodec.decodeNext(from: &rxBuffer) {
                        switch pkt {
                        case .connack(let rc):
                            guard rc == 0 else {
                                throw NSError(domain: "RoombaMQTT", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Roomba rejected MQTT credentials (CONNACK rc=\(rc))"])
                            }
                            connected = true
                            backoffSeconds = 3.0
                            state.isConnected = true
                            await onLog?("Connected to Roomba at \(host):8883")
                            await onStateUpdate(state)

                            // Subscribe to all state updates & start keepalive ping
                            nextPacketID &+= 1
                            try? await s.send(RoombaMQTTCodec.encodeSubscribe(packetID: nextPacketID, topicFilter: "#"))
                            startKeepAlive()

                        case .publish(_, let payload, let pid):
                            if let pid {
                                try? await s.send(RoombaMQTTCodec.encodePuback(packetID: pid))
                            }
                            if state.applyMQTTJSON(payload) || !connected {
                                state.isConnected = true
                                await onStateUpdate(state)
                            }

                        case .pingresp, .puback, .suback, .other:
                            break
                        }
                    }
                }
            } catch {
                if !isStopped {
                    await onLog?("Roomba MQTT disconnected (\(error.localizedDescription)); retrying in \(Int(backoffSeconds))s")
                }
            }

            pingTask?.cancel()
            pingTask = nil
            if let s = stream {
                await s.close()
                stream = nil
            }
            if state.isConnected {
                state.isConnected = false
                await onStateUpdate(state)
            }

            guard !isStopped && !Task.isCancelled else { break }
            try? await Task.sleep(for: .seconds(backoffSeconds))
            backoffSeconds = min(30.0, backoffSeconds * 1.8)
        }
    }

    private func startKeepAlive() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(22))
                guard !Task.isCancelled, let self else { break }
                await self.sendPing()
            }
        }
    }

    private func sendPing() async {
        guard let stream, state.isConnected else { return }
        try? await stream.send(RoombaMQTTCodec.encodePingReq())
    }
}
