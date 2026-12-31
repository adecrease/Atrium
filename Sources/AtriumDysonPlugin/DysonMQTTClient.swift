import AtriumSDK
import Foundation
import Network
import os

// MARK: - MQTT 3.1 Wire Codec (Pure Swift, Zero Dependencies)

public enum DysonMQTTError: Error, LocalizedError, Sendable {
    case connectionFailed(String)
    case timeout(String)
    case badCredentials(UInt8)
    case connectionRefused(UInt8)
    case malformedPacket(String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "Dyson MQTT connection failed: \(m)"
        case .timeout(let m): return "Dyson MQTT timed out: \(m)"
        case .badCredentials(let rc): return "Dyson MQTT rejected serial/password (CONNACK rc=\(rc))."
        case .connectionRefused(let rc): return "Dyson MQTT refused connection (CONNACK rc=\(rc))."
        case .malformedPacket(let m): return "Malformed MQTT packet: \(m)"
        case .disconnected: return "Disconnected from Dyson fan."
        }
    }
}

public enum MQTTPacket: Sendable, Equatable {
    case connack(returnCode: UInt8)
    case publish(topic: String, payload: Data, qos: UInt8, packetID: UInt16?)
    case puback(packetID: UInt16)
    case suback(packetID: UInt16)
    case pingresp
    case other(type: UInt8)
}

public enum MQTTCodec {
    /// Encodes an MQTT v3.1 (`MQIsdp`, level 3) `CONNECT` packet matching Dyson's embedded broker.
    public static func encodeConnect(
        clientID: String,
        username: String,
        password: String,
        keepAliveSeconds: UInt16 = 60
    ) -> Data {
        var variableHeader = Data()
        appendUTF8("MQIsdp", to: &variableHeader)
        variableHeader.append(0x03) // MQTT 3.1 protocol level
        variableHeader.append(0xC2) // Username (0x80) | Password (0x40) | CleanSession (0x02)
        variableHeader.append(UInt8((keepAliveSeconds >> 8) & 0xFF))
        variableHeader.append(UInt8(keepAliveSeconds & 0xFF))

        var payload = Data()
        appendUTF8(clientID, to: &payload)
        appendUTF8(username, to: &payload)
        appendUTF8(password, to: &payload)

        return wrapPacket(firstByte: 0x10, body: variableHeader + payload)
    }

    public static func encodeSubscribe(packetID: UInt16, topic: String, qos: UInt8 = 0) -> Data {
        var body = Data()
        body.append(UInt8((packetID >> 8) & 0xFF))
        body.append(UInt8(packetID & 0xFF))
        appendUTF8(topic, to: &body)
        body.append(qos & 0x03)
        return wrapPacket(firstByte: 0x82, body: body)
    }

    public static func encodePublish(topic: String, payload: Data, qos: UInt8 = 0, packetID: UInt16? = nil) -> Data {
        var body = Data()
        appendUTF8(topic, to: &body)
        let effectiveQoS = qos & 0x03
        if effectiveQoS > 0 {
            let pid = packetID ?? 1
            body.append(UInt8((pid >> 8) & 0xFF))
            body.append(UInt8(pid & 0xFF))
        }
        body.append(payload)
        let firstByte: UInt8 = 0x30 | (effectiveQoS << 1)
        return wrapPacket(firstByte: firstByte, body: body)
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

    /// Attempts to decode one complete MQTT packet from the front of `buffer`, removing consumed bytes.
    public static func decodeNextPacket(from buffer: inout Data) throws -> MQTTPacket? {
        guard buffer.count >= 2 else { return nil }

        let firstByte = buffer[buffer.startIndex]
        let packetType = (firstByte >> 4) & 0x0F

        // Decode variable-length Remaining Length (1..4 bytes)
        var multiplier = 1
        var remainingLength = 0
        var idx = buffer.index(after: buffer.startIndex)
        var bytesUsedForLength = 0

        while true {
            guard idx < buffer.endIndex else { return nil }
            let encodedByte = buffer[idx]
            remainingLength += Int(encodedByte & 0x7F) * multiplier
            bytesUsedForLength += 1
            idx = buffer.index(after: idx)
            if (encodedByte & 0x80) == 0 {
                break
            }
            multiplier *= 128
            if bytesUsedForLength >= 4 {
                throw DysonMQTTError.malformedPacket("Remaining length exceeds 4 bytes")
            }
        }

        let totalLength = 1 + bytesUsedForLength + remainingLength
        guard buffer.count >= totalLength else { return nil }

        let bodyStart = buffer.index(buffer.startIndex, offsetBy: 1 + bytesUsedForLength)
        let bodyEnd = buffer.index(buffer.startIndex, offsetBy: totalLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer.removeSubrange(buffer.startIndex..<bodyEnd)

        switch packetType {
        case 2: // CONNACK
            guard body.count >= 2 else { throw DysonMQTTError.malformedPacket("Short CONNACK") }
            return .connack(returnCode: body[1])

        case 3: // PUBLISH
            let qos = (firstByte >> 1) & 0x03
            guard body.count >= 2 else { throw DysonMQTTError.malformedPacket("Short PUBLISH") }
            let topicLen = (Int(body[0]) << 8) | Int(body[1])
            let headerMin = 2 + topicLen + (qos > 0 ? 2 : 0)
            guard body.count >= headerMin else { throw DysonMQTTError.malformedPacket("Truncated PUBLISH topic") }
            let topic = String(decoding: body[2..<(2 + topicLen)], as: UTF8.self)
            var payloadOffset = 2 + topicLen
            var pid: UInt16? = nil
            if qos > 0 {
                pid = (UInt16(body[payloadOffset]) << 8) | UInt16(body[payloadOffset + 1])
                payloadOffset += 2
            }
            let payload = Data(body[payloadOffset..<body.count])
            return .publish(topic: topic, payload: payload, qos: qos, packetID: pid)

        case 4: // PUBACK
            guard body.count >= 2 else { throw DysonMQTTError.malformedPacket("Short PUBACK") }
            let pid = (UInt16(body[0]) << 8) | UInt16(body[1])
            return .puback(packetID: pid)

        case 9: // SUBACK
            guard body.count >= 2 else { throw DysonMQTTError.malformedPacket("Short SUBACK") }
            let pid = (UInt16(body[0]) << 8) | UInt16(body[1])
            return .suback(packetID: pid)

        case 13: // PINGRESP
            return .pingresp

        default:
            return .other(type: packetType)
        }
    }

    private static func wrapPacket(firstByte: UInt8, body: Data) -> Data {
        var out = Data([firstByte])
        var len = body.count
        repeat {
            var byte = UInt8(len % 128)
            len /= 128
            if len > 0 {
                byte |= 0x80
            }
            out.append(byte)
        } while len > 0
        out.append(body)
        return out
    }

    private static func appendUTF8(_ string: String, to data: inout Data) {
        let utf8 = Data(string.utf8)
        let len = UInt16(min(utf8.count, Int(UInt16.max)))
        data.append(UInt8((len >> 8) & 0xFF))
        data.append(UInt8(len & 0xFF))
        data.append(utf8.prefix(Int(len)))
    }
}

// MARK: - Injectable Raw Byte Transport & Network.framework TCP Implementation

public protocol DysonByteStream: Sendable {
    func send(_ data: Data) async throws
    func receiveChunk(timeoutSeconds: TimeInterval) async throws -> Data
    func close() async
}

public protocol DysonStreamFactory: Sendable {
    func connect(host: String, port: UInt16, timeoutSeconds: TimeInterval) async throws -> any DysonByteStream
}

public final class NWDysonByteStream: DysonByteStream, @unchecked Sendable {
    private let connection: NWConnection

    private struct State {
        var chunks: [Data] = []
        var waiters: [(id: UUID, cont: CheckedContinuation<Data, any Error>)] = []
        var terminalError: (any Error)?
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(connection: NWConnection) {
        self.connection = connection
        startReceive()
    }

    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: DysonMQTTError.connectionFailed(err.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    public func receiveChunk(timeoutSeconds: TimeInterval) async throws -> Data {
        let waiterID = UUID()
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { cont in
                    let immediate: Result<Data, any Error>? = self.state.withLock { st in
                        if !st.chunks.isEmpty {
                            return .success(st.chunks.removeFirst())
                        }
                        if let err = st.terminalError {
                            return .failure(err)
                        }
                        if st.closed {
                            return .failure(DysonMQTTError.disconnected)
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
                let expired = self.state.withLock { st -> CheckedContinuation<Data, any Error>? in
                    if let idx = st.waiters.firstIndex(where: { $0.id == waiterID }) {
                        return st.waiters.remove(at: idx).cont
                    }
                    return nil
                }
                expired?.resume(throwing: DysonMQTTError.timeout("No MQTT data within \(Int(timeoutSeconds))s"))
                throw DysonMQTTError.timeout("No MQTT data within \(Int(timeoutSeconds))s")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    public func close() async {
        let waiters = state.withLock { st -> [CheckedContinuation<Data, any Error>] in
            st.closed = true
            st.terminalError = st.terminalError ?? DysonMQTTError.disconnected
            let w = st.waiters.map(\.cont)
            st.waiters.removeAll()
            return w
        }
        for w in waiters {
            w.resume(throwing: DysonMQTTError.disconnected)
        }
        connection.cancel()
    }

    private func startReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let target = self.state.withLock { st -> CheckedContinuation<Data, any Error>? in
                    if !st.waiters.isEmpty {
                        return st.waiters.removeFirst().cont
                    }
                    st.chunks.append(data)
                    return nil
                }
                target?.resume(returning: data)
            }
            if let error {
                self.failAll(DysonMQTTError.connectionFailed(error.localizedDescription))
                return
            }
            if isComplete {
                self.failAll(DysonMQTTError.disconnected)
                return
            }
            self.startReceive()
        }
    }

    private func failAll(_ error: any Error) {
        let waiters = state.withLock { st -> [CheckedContinuation<Data, any Error>] in
            st.terminalError = st.terminalError ?? error
            let w = st.waiters.map(\.cont)
            st.waiters.removeAll()
            return w
        }
        for w in waiters {
            w.resume(throwing: error)
        }
    }
}

public struct NWDysonStreamFactory: DysonStreamFactory {
    public init() {}

    public func connect(host: String, port: UInt16, timeoutSeconds: TimeInterval = 10) async throws -> any DysonByteStream {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw DysonMQTTError.connectionFailed("Invalid port \(port)")
        }
        let queue = DispatchQueue(label: "dev.atrium.dyson.mqtt.\(UUID().uuidString)")
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = max(5, Int(timeoutSeconds))
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 25
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))

        try await withThrowingTaskGroup(of: Void.self) { group in
            let done = OSAllocatedUnfairLock(initialState: false)
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    conn.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            if done.withLock({ f in guard !f else { return false }; f = true; return true }) {
                                cont.resume()
                            }
                        case .failed(let err):
                            if done.withLock({ f in guard !f else { return false }; f = true; return true }) {
                                cont.resume(throwing: DysonMQTTError.connectionFailed(err.localizedDescription))
                            }
                        case .cancelled:
                            if done.withLock({ f in guard !f else { return false }; f = true; return true }) {
                                cont.resume(throwing: DysonMQTTError.disconnected)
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
                if done.withLock({ f in guard !f else { return false }; f = true; return true }) {
                    conn.cancel()
                }
                throw DysonMQTTError.timeout("Could not connect to Dyson fan at \(host):\(port)")
            }
            _ = try await group.next()
            group.cancelAll()
        }

        conn.stateUpdateHandler = nil
        return NWDysonByteStream(connection: conn)
    }
}

// MARK: - Per-Fan Dyson Local MQTT Client Actor

public actor DysonFanMQTTClient {
    public static let defaultPort: UInt16 = 1883

    public let device: DysonStoredDevice
    private let password: String
    private let host: String
    private let factory: any DysonStreamFactory
    private let sensorPollSeconds: Int
    private let debugLogging: Bool
    private let onLog: (@Sendable (PluginLogLevel, String) -> Void)?

    private var stream: (any DysonByteStream)?
    private var nextPacketID: UInt16 = 1
    private var state = DysonDeviceState()
    private var supervisorTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var isStopped = false

    private var onStateUpdated: (@Sendable (DysonDeviceState) -> Void)?

    public var statusTopic: String {
        "\(device.productType)/\(device.serial)/status/current"
    }

    public var commandTopic: String {
        "\(device.productType)/\(device.serial)/command"
    }

    public init(
        device: DysonStoredDevice,
        host: String,
        password: String,
        factory: any DysonStreamFactory = NWDysonStreamFactory(),
        sensorPollSeconds: Int = 30,
        debugLogging: Bool = false,
        onLog: (@Sendable (PluginLogLevel, String) -> Void)? = nil
    ) {
        self.device = device
        self.host = host
        self.password = DysonCredentialCrypto.normalizeLocalPassword(password)
        self.factory = factory
        self.sensorPollSeconds = max(10, sensorPollSeconds)
        self.debugLogging = debugLogging
        self.onLog = onLog
    }

    public func currentState() -> DysonDeviceState {
        state
    }

    public func start(onStateUpdated: @escaping @Sendable (DysonDeviceState) -> Void) {
        stop()
        isStopped = false
        self.onStateUpdated = onStateUpdated
        supervisorTask = Task { [weak self] in
            guard let self else { return }
            await self.runSupervisorLoop()
        }
    }

    public func stop() {
        isStopped = true
        supervisorTask?.cancel()
        supervisorTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        let s = stream
        stream = nil
        state.isConnected = false
        if let s {
            Task {
                try? await s.send(MQTTCodec.encodeDisconnect())
                await s.close()
            }
        }
    }

    // MARK: - Fan & Heater Control Commands (`STATE-SET`)

    public func setPower(_ on: Bool) async throws {
        if device.family.isLinkProtocol {
            var fields: [String: JSONValue] = ["fmod": .string(on ? (state.isAutoMode ? "AUTO" : "FAN") : "OFF")]
            if device.family.supportsHeating && (!on || !state.isOn) {
                fields["hmod"] = .string("OFF")
            }
            try await sendStateSet(fields)
        } else {
            var fields: [String: JSONValue] = ["fpwr": .string(on ? "ON" : "OFF")]
            if device.family.supportsHeating && (!on || !state.isOn) {
                fields["hmod"] = .string("OFF")
            }
            try await sendStateSet(fields)
        }
    }

    public func setAutoMode(_ auto: Bool) async throws {
        if device.family.isLinkProtocol {
            try await sendStateSet(["fmod": .string(auto ? "AUTO" : "FAN")])
        } else {
            var fields: [String: JSONValue] = ["auto": .string(auto ? "ON" : "OFF")]
            if auto && !state.isOn {
                fields["fpwr"] = .string("ON")
            }
            try await sendStateSet(fields)
        }
    }

    public func setFanSpeed(_ speed: Int) async throws {
        let clamped = min(max(speed, 1), 10)
        let formatted = String(format: "%04d", clamped)
        if device.family.isLinkProtocol {
            var fields: [String: JSONValue] = ["fmod": .string("FAN"), "fnsp": .string(formatted)]
            if device.family.supportsHeating && !state.isOn {
                fields["hmod"] = .string("OFF")
            }
            try await sendStateSet(fields)
        } else {
            var fields: [String: JSONValue] = ["fpwr": .string("ON"), "auto": .string("OFF"), "fnsp": .string(formatted)]
            if device.family.supportsHeating && !state.isOn {
                fields["hmod"] = .string("OFF")
            }
            try await sendStateSet(fields)
        }
    }

    public func setOscillation(_ enabled: Bool) async throws {
        if device.family.isLinkProtocol {
            try await sendStateSet(["oson": .string(enabled ? "ON" : "OFF")])
        } else {
            let val: String
            if state.oscillationUsesOION {
                val = enabled ? "OION" : "OIOF"
            } else {
                val = enabled ? "ON" : "OFF"
            }
            if enabled {
                let low = min(max(state.oscillationAngleLow, 5), 355)
                let high = min(max(state.oscillationAngleHigh, 5), 355)
                let adjustedHigh = (high - low >= 30 || high == low) ? high : min(low + 45, 355)
                try await sendStateSet([
                    "oson": .string(val),
                    "fpwr": .string("ON"),
                    "ancp": .string("CUST"),
                    "osal": .string(String(format: "%04d", low)),
                    "osau": .string(String(format: "%04d", adjustedHigh)),
                ])
            } else {
                try await sendStateSet(["oson": .string(val)])
            }
        }
    }

    public func setNightMode(_ enabled: Bool) async throws {
        try await sendStateSet(["nmod": .string(enabled ? "ON" : "OFF")])
    }

    public func setFrontAirflow(_ enabled: Bool) async throws {
        if device.family.supportsJetFocus {
            try await sendStateSet(["ffoc": .string(enabled ? "ON" : "OFF")])
        } else {
            try await sendStateSet(["fdir": .string(enabled ? "ON" : "OFF")])
        }
    }

    public func setHeatMode(_ enabled: Bool) async throws {
        guard device.family.supportsHeating else { return }
        var fields: [String: JSONValue] = ["hmod": .string(enabled ? "HEAT" : "OFF")]
        if enabled && !state.isOn {
            if device.family.isLinkProtocol {
                fields["fmod"] = .string("FAN")
            } else {
                fields["fpwr"] = .string("ON")
            }
        }
        try await sendStateSet(fields)
    }

    public func setHeatTarget(celsius: Double) async throws {
        guard device.family.supportsHeating else { return }
        let clampedC = min(max(celsius, 1.0), 37.0)
        let deciKelvin = Int(((clampedC + 273.15) * 10.0).rounded())
        let clampedDK = min(max(deciKelvin, 2740), 3100)
        var fields: [String: JSONValue] = [
            "hmod": .string("HEAT"),
            "hmax": .string(String(format: "%04d", clampedDK)),
        ]
        if !state.isOn {
            if device.family.isLinkProtocol {
                fields["fmod"] = .string("FAN")
            } else {
                fields["fpwr"] = .string("ON")
            }
        }
        try await sendStateSet(fields)
    }

    /// Atomic HAP `Thermostat` mode transition: `0`=Off, `1`=Heat, `2`=Cool (Fan), `3`=Auto.
    public func setThermostatMode(_ hapMode: Int) async throws {
        switch hapMode {
        case 0: // Off
            try await setPower(false)
        case 1: // Heat
            if device.family.isLinkProtocol {
                try await sendStateSet(["fmod": .string("FAN"), "hmod": .string("HEAT")])
            } else {
                try await sendStateSet([
                    "fpwr": .string("ON"),
                    "auto": .string("OFF"),
                    "hmod": .string("HEAT"),
                ])
            }
        case 2: // Cool (Fan)
            if device.family.isLinkProtocol {
                try await sendStateSet(["fmod": .string("FAN"), "hmod": .string("OFF")])
            } else {
                try await sendStateSet([
                    "fpwr": .string("ON"),
                    "auto": .string("OFF"),
                    "hmod": .string("OFF"),
                ])
            }
        case 3: // Auto
            if device.family.isLinkProtocol {
                try await sendStateSet(["fmod": .string("AUTO")])
            } else {
                try await sendStateSet([
                    "fpwr": .string("ON"),
                    "auto": .string("ON"),
                ])
            }
        default:
            break
        }
    }

    public func requestRefresh() async throws {
        try await sendCommand(msg: "REQUEST-CURRENT-STATE")
        try await sendCommand(msg: "REQUEST-PRODUCT-ENVIRONMENT-CURRENT-SENSOR-DATA")
    }

    // MARK: - Supervisor & Packet Processing

    private func runSupervisorLoop() async {
        var backoffSeconds: UInt64 = 3

        while !isStopped && !Task.isCancelled {
            do {
                let conn = try await factory.connect(host: host, port: Self.defaultPort, timeoutSeconds: 10)
                self.stream = conn

                let clientID = "atrium-\(device.serial.suffix(6))-\(UInt16.random(in: 100...9999))"
                try await conn.send(
                    MQTTCodec.encodeConnect(
                        clientID: clientID,
                        username: device.serial,
                        password: password,
                        keepAliveSeconds: 60
                    )
                )

                var rxBuffer = Data()
                let connack = try await readNextPacket(from: conn, buffer: &rxBuffer, timeoutSeconds: 10)
                guard case .connack(let rc) = connack else {
                    throw DysonMQTTError.malformedPacket("Expected CONNACK from Dyson broker")
                }
                if rc == 4 || rc == 5 || rc == 1 {
                    throw DysonMQTTError.badCredentials(rc)
                }
                if rc != 0 {
                    throw DysonMQTTError.connectionRefused(rc)
                }

                // Subscribe to status topic
                let subID = allocatePacketID()
                try await conn.send(MQTTCodec.encodeSubscribe(packetID: subID, topic: statusTopic, qos: 0))

                state.isConnected = true
                onStateUpdated?(state)
                backoffSeconds = 3
                log(.info, "Connected to Dyson '\(device.name)' (\(device.productType)/\(device.serial)) at \(host)")

                // Request immediate state + environmental telemetry
                try await requestRefresh()

                // Periodic keepalive PINGREQ + environmental sensor refresh
                keepAliveTask?.cancel()
                let pollSecs = sensorPollSeconds
                keepAliveTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(pollSecs))
                        guard !Task.isCancelled, let self else { break }
                        do {
                            try await self.sendPingAndSensorRefresh()
                        } catch {
                            await self.dropConnection()
                            break
                        }
                    }
                }

                // Read loop
                while !isStopped && !Task.isCancelled {
                    let pkt = try await readNextPacket(from: conn, buffer: &rxBuffer, timeoutSeconds: Double(pollSecs + 45))
                    await handlePacket(pkt, stream: conn)
                }
            } catch is CancellationError {
                break
            } catch {
                await dropConnection()
                if isStopped || Task.isCancelled { break }
                log(.warning, "Dyson '\(device.name)' (\(host)) MQTT error: \(error.localizedDescription); retrying in \(backoffSeconds)s")
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(backoffSeconds * 2, 60)
            }
        }
    }

    private func sendPingAndSensorRefresh() async throws {
        guard let stream else { throw DysonMQTTError.disconnected }
        try await stream.send(MQTTCodec.encodePingReq())
        try await sendCommand(msg: "REQUEST-PRODUCT-ENVIRONMENT-CURRENT-SENSOR-DATA")
    }

    private func readNextPacket(
        from conn: any DysonByteStream,
        buffer: inout Data,
        timeoutSeconds: TimeInterval
    ) async throws -> MQTTPacket {
        while true {
            if let packet = try MQTTCodec.decodeNextPacket(from: &buffer) {
                return packet
            }
            let chunk = try await conn.receiveChunk(timeoutSeconds: timeoutSeconds)
            if chunk.isEmpty {
                throw DysonMQTTError.disconnected
            }
            buffer.append(chunk)
        }
    }

    private func handlePacket(_ packet: MQTTPacket, stream: any DysonByteStream) async {
        switch packet {
        case .publish(let topic, let payload, let qos, let pid):
            if qos == 1, let pid {
                try? await stream.send(MQTTCodec.encodePuback(packetID: pid))
            }
            if debugLogging, let text = String(data: payload, encoding: .utf8) {
                log(.debug, "MQTT <- [\(topic)] \(text)")
            }
            if let json = try? JSONDecoder().decode([String: JSONValue].self, from: payload) {
                state.applyMQTTMessage(json, family: device.family)
                onStateUpdated?(state)
            }

        case .suback, .puback, .pingresp, .connack, .other:
            break
        }
    }

    private func sendStateSet(_ dataFields: [String: JSONValue]) async throws {
        guard let stream else { throw DysonMQTTError.disconnected }
        let payloadObj: [String: JSONValue] = [
            "msg": .string("STATE-SET"),
            "time": .string(Self.isoTimestamp()),
            "mode-reason": .string("LAPP"),
            "data": .object(dataFields),
        ]
        let jsonData = try JSONEncoder().encode(payloadObj)
        if debugLogging, let text = String(data: jsonData, encoding: .utf8) {
            log(.debug, "MQTT -> [\(commandTopic)] \(text)")
        }
        let pid = allocatePacketID()
        try await stream.send(MQTTCodec.encodePublish(topic: commandTopic, payload: jsonData, qos: 1, packetID: pid))
    }

    private func sendCommand(msg: String) async throws {
        guard let stream else { throw DysonMQTTError.disconnected }
        let payloadObj: [String: JSONValue] = [
            "msg": .string(msg),
            "time": .string(Self.isoTimestamp()),
        ]
        let jsonData = try JSONEncoder().encode(payloadObj)
        try await stream.send(MQTTCodec.encodePublish(topic: commandTopic, payload: jsonData, qos: 0))
    }

    private func dropConnection() async {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        let s = stream
        stream = nil
        if state.isConnected {
            state.isConnected = false
            onStateUpdated?(state)
        }
        if let s {
            await s.close()
        }
    }

    private func allocatePacketID() -> UInt16 {
        let id = nextPacketID
        nextPacketID = nextPacketID == UInt16.max ? 1 : (nextPacketID &+ 1)
        return id
    }

    private static func isoTimestamp() -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: Date())
    }

    private func log(_ level: PluginLogLevel, _ message: String) {
        onLog?(level, message)
    }
}
