import Darwin
import Foundation
import os

public enum UnixSocketError: Error, Sendable, LocalizedError {
    case pathTooLong(String)
    case syscallFailed(String, Int32)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let p):
            return "Unix domain socket path exceeds macOS 104-byte sun_path limit: \(p)"
        case .syscallFailed(let name, let code):
            return "Unix socket \(name) failed: \(String(cString: strerror(code))) (errno \(code))"
        case .notConnected:
            return "External plugin socket is not connected."
        }
    }
}

/// Lightweight, single-client POSIX Unix domain socket (`AF_UNIX`, `SOCK_STREAM`) server
/// for newline-delimited JSON-RPC 2.0 (NDJSON) communication with an out-of-process Atrium plugin.
public final class UnixDomainSocketServer: @unchecked Sendable {
    public let socketPath: String

    private let queue: DispatchQueue
    private let onLine: @Sendable (Data) -> Void
    private let onDisconnect: @Sendable () -> Void

    private struct State {
        var listenFD: Int32 = -1
        var clientFD: Int32 = -1
        var acceptSource: DispatchSourceRead?
        var readSource: DispatchSourceRead?
        var receiveBuffer = Data()
        var isStopped = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    /// Picks a valid owner-only socket path respecting macOS's 104-byte `sockaddr_un.sun_path` ceiling.
    public static func makeSocketPath(preferredDirectory: URL, pluginID: String) -> String {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let safePrefix = String(
            pluginID
                .replacingOccurrences(of: ".", with: "-")
                .replacingOccurrences(of: "/", with: "-")
                .prefix(24)
        )
        let preferred = preferredDirectory
            .appendingPathComponent("\(safePrefix)-\(shortID).sock")
            .path

        if preferred.utf8.count < 100 {
            return preferred
        }
        return "/tmp/atrium-\(shortID).sock"
    }

    public init(
        socketPath: String,
        onLine: @escaping @Sendable (Data) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.socketPath = socketPath
        self.queue = DispatchQueue(label: "dev.atrium.ipc.\(UUID().uuidString.prefix(8))")
        self.onLine = onLine
        self.onDisconnect = onDisconnect
    }

    deinit {
        stop()
    }

    public func start() throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxPathLen else {
            throw UnixSocketError.pathTooLong(socketPath)
        }

        // Ensure parent directory exists and unlink any stale socket file.
        let parentDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketError.syscallFailed("socket", errno)
        }

        // Set non-blocking
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = byte
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw UnixSocketError.syscallFailed("bind", err)
        }

        // Owner-only permissions on the Unix domain socket.
        _ = Darwin.chmod(socketPath, mode_t(0o600))

        guard Darwin.listen(fd, 4) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw UnixSocketError.syscallFailed("listen", err)
        }

        let acceptSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        acceptSrc.setEventHandler { [weak self] in
            self?.handleAccept()
        }
        acceptSrc.setCancelHandler {
            Darwin.close(fd)
        }

        lock.withLock {
            $0.listenFD = fd
            $0.acceptSource = acceptSrc
            $0.isStopped = false
        }
        acceptSrc.resume()
    }

    public func sendLine(_ jsonData: Data) throws {
        var payload = jsonData
        payload.append(0x0A) // '\n'

        let fd = lock.withLock { $0.clientFD }
        guard fd >= 0 else {
            throw UnixSocketError.notConnected
        }

        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < payload.count {
                let n = Darwin.send(fd, base.advanced(by: totalSent), payload.count - totalSent, 0)
                if n > 0 {
                    totalSent += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    usleep(1000)
                } else {
                    throw UnixSocketError.syscallFailed("send", errno)
                }
            }
        }
    }

    public func stop() {
        let (acceptSrc, readSrc) = lock.withLock { state -> (DispatchSourceRead?, DispatchSourceRead?) in
            if state.isStopped { return (nil, nil) }
            state.isStopped = true
            let a = state.acceptSource
            let r = state.readSource
            state.acceptSource = nil
            state.readSource = nil
            state.listenFD = -1
            state.clientFD = -1
            state.receiveBuffer.removeAll(keepingCapacity: false)
            return (a, r)
        }

        readSrc?.cancel()
        acceptSrc?.cancel()
        _ = Darwin.unlink(socketPath)
    }

    private func handleAccept() {
        let listenFD = lock.withLock { $0.listenFD }
        guard listenFD >= 0 else { return }

        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }

        // Prevent SIGPIPE when writing to a disconnected plugin process
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = Darwin.fcntl(clientFD, F_GETFL, 0)
        _ = Darwin.fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

        let readSrc = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
        readSrc.setEventHandler { [weak self] in
            self?.handleClientRead(fd: clientFD)
        }
        readSrc.setCancelHandler {
            Darwin.close(clientFD)
        }

        let previousReadSrc = lock.withLock { state -> DispatchSourceRead? in
            let prev = state.readSource
            state.clientFD = clientFD
            state.readSource = readSrc
            state.receiveBuffer.removeAll(keepingCapacity: true)
            return prev
        }
        previousReadSrc?.cancel()
        readSrc.resume()
    }

    private func handleClientRead(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var linesToDeliver: [Data] = []
        var disconnected = false

        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                let extracted = lock.withLock { state -> [Data] in
                    state.receiveBuffer.append(chunk)
                    var lines: [Data] = []
                    while let nlIdx = state.receiveBuffer.firstIndex(of: 0x0A) {
                        var line = Data(state.receiveBuffer[..<nlIdx])
                        state.receiveBuffer.removeSubrange(...nlIdx)
                        if line.last == 0x0D { line.removeLast() }
                        if !line.isEmpty {
                            lines.append(line)
                        }
                    }
                    return lines
                }
                linesToDeliver.append(contentsOf: extracted)
            } else if n == 0 {
                disconnected = true
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    disconnected = true
                    break
                }
            }
        }

        for line in linesToDeliver {
            onLine(line)
        }

        if disconnected {
            let readSrcToCancel = lock.withLock { state -> DispatchSourceRead? in
                guard state.clientFD == fd else { return nil }
                state.clientFD = -1
                let src = state.readSource
                state.readSource = nil
                return src
            }
            readSrcToCancel?.cancel()
            onDisconnect()
        }
    }
}
