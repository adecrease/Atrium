import Darwin
import Foundation
import Network
import os

public enum ConcordTransportError: Error, Sendable, LocalizedError {
    case notConnected
    case invalidEndpoint(String)
    case serialOpenFailed(path: String, errno: Int32)
    case serialConfigFailed(errno: Int32)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Concord 4 transport is not connected."
        case .invalidEndpoint(let msg):
            return "Invalid Concord 4 endpoint: \(msg)"
        case .serialOpenFailed(let path, let err):
            return "Failed to open serial port \(path): \(String(cString: strerror(err))) (errno \(err))"
        case .serialConfigFailed(let err):
            return "Failed to configure serial port (9600 8O1): \(String(cString: strerror(err))) (errno \(err))"
        case .writeFailed(let msg):
            return "Concord 4 write failed: \(msg)"
        }
    }
}

/// Transport events delivered asynchronously from Serial RS-232 or TCP (`ser2net`).
public enum ConcordTransportEvent: Sendable {
    case connected
    case disconnected(String?)
    case data(Data)
    case error(String)
}

/// Abstract byte-stream transport for the Concord 4 SuperBus 2000 RS-232 Automation Module.
public protocol ConcordTransport: Sendable {
    var descriptionLabel: String { get }
    var isConnected: Bool { get }
    func setEventHandler(_ handler: @escaping @Sendable (ConcordTransportEvent) -> Void)
    func connect() async throws
    func disconnect() async
    func write(_ data: Data) async throws
}

// MARK: - Native macOS POSIX Termios RS-232 Serial Transport (9600 8O1)

/// Pure-Swift macOS POSIX `termios` serial transport configured for SuperBus 2000 RS-232
/// (9600 baud, 8 data bits, Odd parity, 1 stop bit — zero third-party serial dependencies).
public final class ConcordSerialTransport: ConcordTransport, @unchecked Sendable {
    public let path: String
    public let baudRate: Int
    public let reconnectIntervalSeconds: Double

    public var descriptionLabel: String { "\(path) (\(baudRate) 8O1)" }

    private let queue = DispatchQueue(label: "dev.atrium.concord4.serial")

    private struct State: @unchecked Sendable {
        var fd: Int32 = -1
        var readSource: DispatchSourceRead?
        var isConnected = false
        var isClosing = false
        var reconnectTask: Task<Void, Never>?
        var handler: (@Sendable (ConcordTransportEvent) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public var isConnected: Bool {
        lock.withLock { $0.isConnected }
    }

    public init(path: String, baudRate: Int = ConcordSerialDefaults.baudRate, reconnectIntervalSeconds: Double = 5.0) {
        self.path = path
        self.baudRate = baudRate
        self.reconnectIntervalSeconds = reconnectIntervalSeconds
    }

    deinit {
        closeFDAndSources()
    }

    public func setEventHandler(_ handler: @escaping @Sendable (ConcordTransportEvent) -> Void) {
        lock.withLock { $0.handler = handler }
    }

    public func connect() async throws {
        let oldTask = lock.withLock { state -> Task<Void, Never>? in
            state.isClosing = false
            let t = state.reconnectTask
            state.reconnectTask = nil
            return t
        }
        oldTask?.cancel()

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                do {
                    try self.openSerialOnQueue()
                    cont.resume(returning: ())
                } catch {
                    self.emit(.error(error.localizedDescription))
                    self.scheduleReconnectOnQueue()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func disconnect() async {
        let oldTask = lock.withLock { state -> Task<Void, Never>? in
            state.isClosing = true
            let t = state.reconnectTask
            state.reconnectTask = nil
            return t
        }
        oldTask?.cancel()
        closeFDAndSources()
    }

    public func write(_ data: Data) async throws {
        let fd = lock.withLock { $0.isConnected ? $0.fd : -1 }
        guard fd >= 0 else { throw ConcordTransportError.notConnected }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                let result: Result<Void, Error> = data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return .success(()) }
                    var total = 0
                    while total < data.count {
                        let n = Darwin.write(fd, base.advanced(by: total), data.count - total)
                        if n > 0 {
                            total += n
                        } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                            usleep(2_000)
                        } else {
                            return .failure(ConcordTransportError.writeFailed(String(cString: strerror(errno))))
                        }
                    }
                    _ = Darwin.tcdrain(fd)
                    return .success(())
                }
                cont.resume(with: result)
            }
        }
    }

    private func openSerialOnQueue() throws {
        closeFDAndSources()

        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            throw ConcordTransportError.serialOpenFailed(path: path, errno: errno)
        }

        var options = termios()
        guard Darwin.tcgetattr(fd, &options) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ConcordTransportError.serialConfigFailed(errno: err)
        }

        // Raw 8O1 configuration for GE/Interlogix SuperBus 2000 RS-232
        Darwin.cfmakeraw(&options)
        let speed = Self.posixSpeed(for: baudRate)
        Darwin.cfsetispeed(&options, speed)
        Darwin.cfsetospeed(&options, speed)

        options.c_cflag &= ~tcflag_t(CSIZE | CSTOPB | CRTSCTS)
        options.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD | PARENB | PARODD)
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        options.c_iflag |= tcflag_t(INPCK)

        guard Darwin.tcsetattr(fd, TCSANOW, &options) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ConcordTransportError.serialConfigFailed(errno: err)
        }
        _ = Darwin.tcflush(fd, TCIOFLUSH)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            self?.readAvailableOnQueue(fd: fd)
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }

        lock.withLock {
            $0.fd = fd
            $0.readSource = src
            $0.isConnected = true
        }
        src.resume()
        emit(.connected)
    }

    private func readAvailableOnQueue(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                emit(.data(Data(buf[0..<n])))
            } else if n == 0 {
                handleUnexpectedDisconnectOnQueue(reason: "Serial port closed")
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else if errno == EINTR {
                    continue
                } else {
                    handleUnexpectedDisconnectOnQueue(reason: String(cString: strerror(errno)))
                    return
                }
            }
        }
    }

    private func handleUnexpectedDisconnectOnQueue(reason: String) {
        let wasConnected = lock.withLock { state -> Bool in
            let was = state.isConnected
            state.isConnected = false
            return was
        }
        closeFDAndSources()
        if wasConnected {
            emit(.disconnected(reason))
        }
        scheduleReconnectOnQueue()
    }

    private func scheduleReconnectOnQueue() {
        let shouldSchedule = lock.withLock { !$0.isClosing && $0.reconnectTask == nil }
        guard shouldSchedule else { return }

        let delay = reconnectIntervalSeconds
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.lock.withLock { $0.reconnectTask = nil }
            let closing = self.lock.withLock { $0.isClosing }
            guard !closing else { return }
            self.queue.async {
                do {
                    try self.openSerialOnQueue()
                } catch {
                    self.emit(.error(error.localizedDescription))
                    self.scheduleReconnectOnQueue()
                }
            }
        }
        lock.withLock { $0.reconnectTask = task }
    }

    private func closeFDAndSources() {
        let src = lock.withLock { state -> DispatchSourceRead? in
            state.isConnected = false
            state.fd = -1
            let s = state.readSource
            state.readSource = nil
            return s
        }
        src?.cancel()
    }

    private func emit(_ event: ConcordTransportEvent) {
        let handler = lock.withLock { $0.handler }
        handler?(event)
    }

    private static func posixSpeed(for baud: Int) -> speed_t {
        switch baud {
        case 4800: return speed_t(B4800)
        case 9600: return speed_t(B9600)
        case 19_200: return speed_t(B19200)
        case 38_400: return speed_t(B38400)
        case 57_600: return speed_t(B57600)
        case 115_200: return speed_t(B115200)
        default: return speed_t(B9600)
        }
    }
}

// MARK: - Native Apple Network.framework TCP Socket Transport (ser2net / Ethernet-to-RS232)

/// Pure-Swift TCP socket transport using `Network.framework` (`NWConnection`) for `ser2net`
/// or Ethernet-to-RS232 bridges, with TCP keepalive and automatic reconnection.
public final class ConcordTCPTransport: ConcordTransport, @unchecked Sendable {
    public let host: String
    public let port: UInt16
    public let reconnectIntervalSeconds: Double

    public var descriptionLabel: String { "tcp://\(host):\(port)" }

    private let queue = DispatchQueue(label: "dev.atrium.concord4.tcp")

    private struct State: @unchecked Sendable {
        var connection: NWConnection?
        var isConnected = false
        var isClosing = false
        var reconnectTask: Task<Void, Never>?
        var handler: (@Sendable (ConcordTransportEvent) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public var isConnected: Bool {
        lock.withLock { $0.isConnected }
    }

    public init(host: String, port: UInt16 = 2000, reconnectIntervalSeconds: Double = 5.0) {
        self.host = host
        self.port = port
        self.reconnectIntervalSeconds = reconnectIntervalSeconds
    }

    deinit {
        cancelConnection()
    }

    public func setEventHandler(_ handler: @escaping @Sendable (ConcordTransportEvent) -> Void) {
        lock.withLock { $0.handler = handler }
    }

    public func connect() async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port), !host.isEmpty else {
            throw ConcordTransportError.invalidEndpoint("\(host):\(port)")
        }

        let oldTask = lock.withLock { state -> Task<Void, Never>? in
            state.isClosing = false
            let t = state.reconnectTask
            state.reconnectTask = nil
            return t
        }
        oldTask?.cancel()

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = OSAllocatedUnfairLock(initialState: false)
            let finishOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                let should = settled.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard should else { return }
                cont.resume(with: result)
            }

            startConnection(nwPort: nwPort, onInitialResult: finishOnce)
        }
    }

    public func disconnect() async {
        let oldTask = lock.withLock { state -> Task<Void, Never>? in
            state.isClosing = true
            let t = state.reconnectTask
            state.reconnectTask = nil
            return t
        }
        oldTask?.cancel()
        cancelConnection()
    }

    public func write(_ data: Data) async throws {
        let conn = lock.withLock { $0.isConnected ? $0.connection : nil }
        guard let conn else { throw ConcordTransportError.notConnected }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: ConcordTransportError.writeFailed(error.localizedDescription))
                } else {
                    cont.resume(returning: ())
                }
            })
        }
    }

    private func startConnection(
        nwPort: NWEndpoint.Port,
        onInitialResult: (@Sendable (Result<Void, Error>) -> Void)? = nil
    ) {
        cancelConnection()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        let params = NWParameters(tls: nil, tcp: tcpOptions)

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        lock.withLock { $0.connection = conn }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.withLock { $0.isConnected = true }
                self.emit(.connected)
                onInitialResult?(.success(()))
                self.scheduleReceive(on: conn)

            case .failed(let error):
                let wasConnected = self.lock.withLock { st -> Bool in
                    let w = st.isConnected
                    st.isConnected = false
                    return w
                }
                self.emit(.error(error.localizedDescription))
                if wasConnected {
                    self.emit(.disconnected(error.localizedDescription))
                }
                onInitialResult?(.failure(error))
                self.scheduleReconnect(nwPort: nwPort)

            case .cancelled:
                let wasConnected = self.lock.withLock { st -> Bool in
                    let w = st.isConnected
                    st.isConnected = false
                    return w
                }
                if wasConnected {
                    self.emit(.disconnected("TCP connection closed"))
                }

            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func scheduleReceive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.emit(.data(data))
            }
            if isComplete || error != nil {
                let reason = error?.localizedDescription ?? "TCP peer closed connection"
                let wasConnected = self.lock.withLock { st -> Bool in
                    let w = st.isConnected
                    st.isConnected = false
                    return w
                }
                conn.cancel()
                if wasConnected {
                    self.emit(.disconnected(reason))
                }
                if let nwPort = NWEndpoint.Port(rawValue: self.port) {
                    self.scheduleReconnect(nwPort: nwPort)
                }
                return
            }
            self.scheduleReceive(on: conn)
        }
    }

    private func scheduleReconnect(nwPort: NWEndpoint.Port) {
        let should = lock.withLock { !$0.isClosing && $0.reconnectTask == nil }
        guard should else { return }

        let delay = reconnectIntervalSeconds
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.lock.withLock { $0.reconnectTask = nil }
            let closing = self.lock.withLock { $0.isClosing }
            guard !closing else { return }
            self.startConnection(nwPort: nwPort)
        }
        lock.withLock { $0.reconnectTask = task }
    }

    private func cancelConnection() {
        let conn = lock.withLock { state -> NWConnection? in
            state.isConnected = false
            let c = state.connection
            state.connection = nil
            return c
        }
        conn?.stateUpdateHandler = nil
        conn?.cancel()
    }

    private func emit(_ event: ConcordTransportEvent) {
        let handler = lock.withLock { $0.handler }
        handler?(event)
    }
}
