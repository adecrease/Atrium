import AtriumSDK
import Darwin
import Foundation
import os

/// POSIX `AF_UNIX` client socket speaking newline-delimited JSON-RPC 2.0 (NDJSON)
/// back to the Atrium host process.
public final class UnixDomainSocketClient: @unchecked Sendable {
    public let socketPath: String

    private let queue = DispatchQueue(label: "dev.atrium.ipc.client")
    private let onLine: @Sendable (Data) -> Void
    private let onDisconnect: @Sendable () -> Void

    private struct State: @unchecked Sendable {
        var fd: Int32 = -1
        var readSource: DispatchSourceRead?
        var receiveBuffer = Data()
        var isStopped = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(
        socketPath: String,
        onLine: @escaping @Sendable (Data) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.socketPath = socketPath
        self.onLine = onLine
        self.onDisconnect = onDisconnect
    }

    deinit {
        stop()
    }

    public func connect() throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxPathLen else {
            throw UnixSocketError.pathTooLong(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketError.syscallFailed("socket", errno)
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = byte
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            let err = errno
            Darwin.close(fd)
            throw UnixSocketError.syscallFailed("connect", err)
        }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            self?.handleRead(fd: fd)
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }

        lock.withLock {
            $0.fd = fd
            $0.readSource = src
            $0.isStopped = false
        }
        src.resume()
    }

    public func sendLine(_ jsonData: Data) throws {
        var payload = jsonData
        payload.append(0x0A)
        let fd = lock.withLock { $0.fd }
        guard fd >= 0 else { throw UnixSocketError.notConnected }

        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var total = 0
            while total < payload.count {
                let n = Darwin.send(fd, base.advanced(by: total), payload.count - total, 0)
                if n > 0 {
                    total += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    usleep(1000)
                } else {
                    throw UnixSocketError.syscallFailed("send", errno)
                }
            }
        }
    }

    public func stop() {
        let src = lock.withLock { state -> DispatchSourceRead? in
            if state.isStopped { return nil }
            state.isStopped = true
            state.fd = -1
            let s = state.readSource
            state.readSource = nil
            state.receiveBuffer.removeAll(keepingCapacity: false)
            return s
        }
        src?.cancel()
    }

    private func handleRead(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var lines: [Data] = []
        var disconnected = false

        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                let extracted = lock.withLock { state -> [Data] in
                    state.receiveBuffer.append(chunk)
                    var out: [Data] = []
                    while let nl = state.receiveBuffer.firstIndex(of: 0x0A) {
                        var line = Data(state.receiveBuffer[..<nl])
                        state.receiveBuffer.removeSubrange(...nl)
                        if line.last == 0x0D { line.removeLast() }
                        if !line.isEmpty { out.append(line) }
                    }
                    return out
                }
                lines.append(contentsOf: extracted)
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

        for line in lines {
            onLine(line)
        }
        if disconnected {
            stop()
            onDisconnect()
        }
    }
}

/// Reusable out-of-process runner enabling ANY Swift `AtriumPlugin` to execute as an isolated
/// external JSON-RPC 2.0 child process with a single line:
/// `await AtriumExternalPluginRunner.run(MyPlugin())`.
public actor AtriumExternalPluginRunner {
    private let plugin: any AtriumPlugin
    private let socketPath: String
    private let sessionToken: String
    private let dataDirectoryURL: URL

    private var socketClient: UnixDomainSocketClient?
    private var nextCallID = 1
    private var pendingCalls: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var writeHandlers: [String: AccessoryWriteHandler] = [:]
    private var matterRVCHandlers: [String: MatterRVCCommandHandler] = [:]
    private var secrets: [String: String] = [:]
    private var shutdownContinuation: CheckedContinuation<Void, Never>?
    private var isShutdown = false

    public init(
        plugin: any AtriumPlugin,
        socketPath: String,
        sessionToken: String,
        dataDirectoryURL: URL
    ) {
        self.plugin = plugin
        self.socketPath = socketPath
        self.sessionToken = sessionToken
        self.dataDirectoryURL = dataDirectoryURL
    }

    /// Standard entry point for out-of-process Swift Atrium plugin executables.
    /// Reads `ATRIUM_SOCKET_PATH`, `ATRIUM_SESSION_TOKEN`, and `ATRIUM_DATA_DIR` from the environment,
    /// or prints `manifest.json` when invoked with `--print-manifest`.
    public static func run(_ plugin: any AtriumPlugin) async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--print-manifest") {
            let m = plugin.manifest
            let fileManifest = ExternalPluginFileManifest(
                id: m.id,
                name: m.name,
                version: m.version,
                summary: m.summary,
                author: m.author,
                iconSymbol: m.iconSymbol,
                executable: URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent,
                args: [],
                configSchema: m.configSchema,
                actions: m.actions
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(fileManifest), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return
        }

        let env = ProcessInfo.processInfo.environment
        guard let socketPath = env["ATRIUM_SOCKET_PATH"], !socketPath.isEmpty,
              let token = env["ATRIUM_SESSION_TOKEN"], !token.isEmpty
        else {
            fputs("Error: ATRIUM_SOCKET_PATH and ATRIUM_SESSION_TOKEN must be set by the Atrium host.\n", stderr)
            Foundation.exit(2)
        }

        let dataDirPath = env["ATRIUM_DATA_DIR"] ?? NSTemporaryDirectory()
        let runner = AtriumExternalPluginRunner(
            plugin: plugin,
            socketPath: socketPath,
            sessionToken: token,
            dataDirectoryURL: URL(fileURLWithPath: dataDirPath, isDirectory: true)
        )

        do {
            try await runner.startAndWaitUntilShutdown()
        } catch {
            fputs("External plugin '\(plugin.manifest.id)' failed: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }

    public func startAndWaitUntilShutdown() async throws {
        let client = UnixDomainSocketClient(
            socketPath: socketPath,
            onLine: { [weak self] data in
                Task { await self?.handleInboundLine(data) }
            },
            onDisconnect: { [weak self] in
                Task { await self?.handleDisconnect() }
            }
        )
        try client.connect()
        self.socketClient = client

        // Authenticate with Atrium host
        _ = try await sendRequest(
            method: "plugin.hello",
            params: .object(["token": .string(sessionToken)])
        )

        // Wait until `plugin.shutdown` or socket disconnect
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if isShutdown {
                cont.resume()
            } else {
                shutdownContinuation = cont
            }
        }

        await plugin.stop()
        client.stop()
    }

    // MARK: - Inbound Host -> Plugin RPC

    private func handleInboundLine(_ lineData: Data) async {
        guard let message = try? JSONRPCMessage.decode(from: lineData) else { return }

        switch message {
        case .response(let resp):
            if case .int(let id) = resp.id, let cont = pendingCalls.removeValue(forKey: id) {
                if let err = resp.error {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: resp.result ?? .null)
                }
            }

        case .request(let req):
            await handleHostRequest(req)
        }
    }

    private func handleHostRequest(_ req: JSONRPCRequest) async {
        do {
            let result = try await dispatchHostMethod(req.method, params: req.params)
            if let id = req.id {
                sendResponse(JSONRPCResponse(id: id, result: result))
            }
        } catch let rpcErr as JSONRPCError {
            if let id = req.id {
                sendResponse(JSONRPCResponse(id: id, error: rpcErr))
            }
        } catch {
            if let id = req.id {
                sendResponse(JSONRPCResponse(id: id, error: .internalError(error.localizedDescription)))
            }
        }
    }

    private func dispatchHostMethod(_ method: String, params: JSONValue?) async throws -> JSONValue {
        switch method {
        case "plugin.initialize":
            let config = params?["config"]?.objectValue ?? [:]
            updateSecrets(from: params?["secrets"]?.objectValue)
            let proxyContext = IPCPluginContext(pluginID: plugin.manifest.id, runner: self)
            try await plugin.start(context: proxyContext, config: config)
            return .object(["ok": .bool(true)])

        case "plugin.reconfigure":
            let config = params?["config"]?.objectValue ?? [:]
            updateSecrets(from: params?["secrets"]?.objectValue)
            try await plugin.reconfigure(config: config)
            return .object(["ok": .bool(true)])

        case "plugin.networkRestored":
            await plugin.handleNetworkRestored()
            return .object(["ok": .bool(true)])

        case "plugin.action":
            guard let actionID = params?["actionId"]?.stringValue else {
                throw JSONRPCError.invalidParams("missing actionId")
            }
            let payload = params?["payload"]?.objectValue ?? [:]
            let res = try await plugin.performAction(actionID, payload: payload)
            var obj: [String: JSONValue] = [
                "ok": .bool(res.ok),
                "message": .string(res.message),
            ]
            if let data = res.data {
                obj["data"] = data
            }
            return .object(obj)

        case "characteristic.write":
            guard let accID = params?["accessoryId"]?.stringValue,
                  let svcID = params?["serviceId"]?.stringValue,
                  let charName = params?["characteristic"]?.stringValue,
                  let rawVal = params?["value"]
            else {
                throw JSONRPCError.invalidParams("characteristic.write requires accessoryId, serviceId, characteristic, value")
            }
            let value = decodeCharacteristicValue(rawVal)
            if let handler = writeHandlers[accID] {
                if let reply = try await handler(accID, svcID, CharacteristicKind(canonicalName: charName), value) {
                    return .object(["value": encodeCharacteristicValue(reply)])
                }
            }
            return .object(["value": .null])

        case "matter.rvc.command":
            guard let accID = params?["accessoryId"]?.stringValue,
                  let cmdVal = params?["command"]
            else {
                throw JSONRPCError.invalidParams("matter.rvc.command requires accessoryId and command")
            }
            let cmdData = try JSONEncoder().encode(cmdVal)
            let cmd = try JSONDecoder().decode(MatterRVCCommandEvent.self, from: cmdData)
            if let handler = matterRVCHandlers[accID] {
                await handler(accID, cmd)
            }
            return .object(["ok": .bool(true)])

        case "plugin.shutdown":
            finishShutdown()
            return .object(["ok": .bool(true)])

        default:
            throw JSONRPCError.methodNotFound(method)
        }
    }

    // MARK: - Outbound Plugin -> Host RPC (called by IPCPluginContext)

    fileprivate func rpcRegisterAccessory(_ descriptor: AccessoryDescriptor, onWrite: AccessoryWriteHandler?) async throws {
        if let onWrite {
            writeHandlers[descriptor.id] = onWrite
        } else {
            writeHandlers.removeValue(forKey: descriptor.id)
        }
        let data = try JSONEncoder().encode(descriptor)
        let jsonVal = try JSONDecoder().decode(JSONValue.self, from: data)
        _ = try await sendRequest(method: "accessory.register", params: jsonVal)
    }

    fileprivate func rpcUnregisterAccessory(id: String) async {
        writeHandlers.removeValue(forKey: id)
        _ = try? await sendRequest(method: "accessory.unregister", params: .object(["id": .string(id)]))
    }

    fileprivate func rpcUpdateCharacteristic(
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue,
        forceNotify: Bool
    ) async {
        _ = try? await sendRequest(
            method: "characteristic.update",
            params: .object([
                "accessoryId": .string(accessoryID),
                "serviceId": .string(serviceID),
                "characteristic": .string(characteristic.canonicalName),
                "value": encodeCharacteristicValue(value),
                "forceNotify": .bool(forceNotify),
            ])
        )
    }

    fileprivate func rpcRegisterMatterRVC(
        _ descriptor: MatterRVCDescriptor,
        onCommand: MatterRVCCommandHandler?
    ) async throws {
        if let onCommand {
            matterRVCHandlers[descriptor.id] = onCommand
        } else {
            matterRVCHandlers.removeValue(forKey: descriptor.id)
        }
        let data = try JSONEncoder().encode(descriptor)
        let jsonVal = try JSONDecoder().decode(JSONValue.self, from: data)
        _ = try await sendRequest(method: "matter.rvc.register", params: jsonVal)
    }

    fileprivate func rpcUpdateMatterRVCState(id: String, state: MatterRVCStateSnapshot) async {
        guard let data = try? JSONEncoder().encode(state),
              let stateVal = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return }
        _ = try? await sendRequest(
            method: "matter.rvc.update",
            params: .object([
                "id": .string(id),
                "state": stateVal,
            ])
        )
    }

    fileprivate func rpcUnregisterMatterRVC(id: String) async {
        matterRVCHandlers.removeValue(forKey: id)
        _ = try? await sendRequest(method: "matter.rvc.unregister", params: .object(["id": .string(id)]))
    }

    fileprivate func rpcLoadSecret(key: String) async throws -> String? {
        if let cached = secrets[key] {
            return cached
        }
        let resp = try await sendRequest(
            method: "secret.load",
            params: .object(["key": .string(key)])
        )
        if let val = resp["value"]?.stringValue, !val.isEmpty {
            secrets[key] = val
            return val
        }
        return nil
    }

    fileprivate func rpcSaveSecret(_ value: String, key: String) async throws {
        secrets[key] = value
        _ = try await sendRequest(
            method: "secret.save",
            params: .object([
                "key": .string(key),
                "value": .string(value),
            ])
        )
    }

    fileprivate func rpcDeleteSecret(key: String) async throws {
        secrets.removeValue(forKey: key)
        _ = try await sendRequest(
            method: "secret.delete",
            params: .object(["key": .string(key)])
        )
    }

    fileprivate func rpcStorageDirectoryURL() throws -> URL {
        try FileManager.default.createDirectory(
            at: dataDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dataDirectoryURL
    }

    fileprivate func rpcPersistConfig(_ config: [String: JSONValue]) async throws {
        _ = try await sendRequest(
            method: "config.persist",
            params: .object(["config": .object(config)])
        )
    }

    fileprivate func rpcPublishStatus(_ state: PluginHealthState, detail: String?) async {
        let stateStr: String
        var resolvedDetail = detail
        switch state {
        case .running: stateStr = "running"
        case .starting: stateStr = "starting"
        case .degraded(let msg):
            stateStr = "degraded"
            if resolvedDetail == nil { resolvedDetail = msg }
        case .error(let msg):
            stateStr = "error"
            if resolvedDetail == nil { resolvedDetail = msg }
        case .disabled, .stopped:
            stateStr = "stopped"
        }
        var obj: [String: JSONValue] = ["state": .string(stateStr)]
        if let resolvedDetail {
            obj["detail"] = .string(resolvedDetail)
        }
        _ = try? await sendRequest(method: "plugin.status", params: .object(obj))
    }

    fileprivate func rpcPublishDevices(_ devices: [PluginDeviceSummary]) async {
        guard let data = try? JSONEncoder().encode(devices),
              let val = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return }
        _ = try? await sendRequest(method: "plugin.devices", params: .object(["devices": val]))
    }

    fileprivate func rpcLog(_ level: PluginLogLevel, _ message: String) async {
        _ = try? await sendRequest(
            method: "plugin.log",
            params: .object([
                "level": .string(level.rawValue),
                "message": .string(message),
            ])
        )
    }

    // MARK: - Wire Helpers

    private func sendRequest(method: String, params: JSONValue, timeoutSeconds: Double = 10.0) async throws -> JSONValue {
        guard let socketClient else { throw UnixSocketError.notConnected }
        let id = nextCallID
        nextCallID += 1
        let req = JSONRPCRequest(id: .int(id), method: method, params: params)
        let data = try JSONEncoder().encode(req)
        let timeoutNs = UInt64(timeoutSeconds * 1_000_000_000)

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValue, Error>) in
            pendingCalls[id] = cont
            do {
                try socketClient.sendLine(data)
            } catch {
                if let pending = pendingCalls.removeValue(forKey: id) {
                    pending.resume(throwing: error)
                }
                return
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                await self?.timeoutCallIfPending(id: id, method: method)
            }
        }
    }

    private func timeoutCallIfPending(id: Int, method: String) {
        if let cont = pendingCalls.removeValue(forKey: id) {
            cont.resume(throwing: ExternalPluginError.invalidRPCResponse("Host RPC '\(method)' timed out"))
        }
    }

    private func sendResponse(_ response: JSONRPCResponse) {
        guard let socketClient, let data = try? JSONEncoder().encode(response) else { return }
        try? socketClient.sendLine(data)
    }

    private func updateSecrets(from dict: [String: JSONValue]?) {
        secrets.removeAll()
        guard let dict else { return }
        for (k, v) in dict {
            if let s = v.stringValue {
                secrets[k] = s
            }
        }
    }

    private func handleDisconnect() {
        let pending = pendingCalls
        pendingCalls.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: UnixSocketError.notConnected)
        }
        finishShutdown()
    }

    private func finishShutdown() {
        isShutdown = true
        if let cont = shutdownContinuation {
            shutdownContinuation = nil
            cont.resume()
        }
    }

    private func encodeCharacteristicValue(_ value: CharacteristicValue) -> JSONValue {
        switch value {
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d)
        case .string(let s): return .string(s)
        case .data(let d): return .string(d.base64EncodedString())
        case .null: return .null
        }
    }

    private func decodeCharacteristicValue(_ value: JSONValue) -> CharacteristicValue {
        switch value {
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .double(let d): return .double(d)
        case .string(let s): return .string(s)
        case .null: return .null
        default: return .null
        }
    }
}

/// `PluginContext` proxy inside an out-of-process Swift plugin binary forwarding calls over JSON-RPC 2.0.
private final class IPCPluginContext: PluginContext, @unchecked Sendable {
    let pluginID: String
    private let runner: AtriumExternalPluginRunner

    init(pluginID: String, runner: AtriumExternalPluginRunner) {
        self.pluginID = pluginID
        self.runner = runner
    }

    func registerAccessory(
        _ descriptor: AccessoryDescriptor,
        onWrite: AccessoryWriteHandler?,
        onRead: AccessoryReadHandler?
    ) async throws {
        try await runner.rpcRegisterAccessory(descriptor, onWrite: onWrite)
    }

    func registerCameraAccessory(_ descriptor: CameraAccessoryDescriptor) async throws -> any CameraAccessoryHandle {
        throw ExternalPluginError.invalidRPCResponse("Camera media accessories require an in-process AtriumSDK plugin.")
    }

    func unregisterAccessory(id: String) async {
        await runner.rpcUnregisterAccessory(id: id)
    }

    func updateCharacteristic(
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue,
        forceNotify: Bool
    ) async {
        await runner.rpcUpdateCharacteristic(
            accessoryID: accessoryID,
            serviceID: serviceID,
            characteristic: characteristic,
            value: value,
            forceNotify: forceNotify
        )
    }

    func registerMatterRVC(
        _ descriptor: MatterRVCDescriptor,
        onCommand: MatterRVCCommandHandler?
    ) async throws {
        try await runner.rpcRegisterMatterRVC(descriptor, onCommand: onCommand)
    }

    func updateMatterRVCState(id: String, state: MatterRVCStateSnapshot) async {
        await runner.rpcUpdateMatterRVCState(id: id, state: state)
    }

    func unregisterMatterRVC(id: String) async {
        await runner.rpcUnregisterMatterRVC(id: id)
    }

    func loadSecret(key: String) async throws -> String? {
        try await runner.rpcLoadSecret(key: key)
    }

    func saveSecret(_ value: String, key: String) async throws {
        try await runner.rpcSaveSecret(value, key: key)
    }

    func deleteSecret(key: String) async throws {
        try await runner.rpcDeleteSecret(key: key)
    }

    func storageDirectoryURL() async throws -> URL {
        try await runner.rpcStorageDirectoryURL()
    }

    func persistConfig(_ config: [String: JSONValue]) async throws {
        try await runner.rpcPersistConfig(config)
    }

    func publishStatus(_ state: PluginHealthState, detail: String?) async {
        await runner.rpcPublishStatus(state, detail: detail)
    }

    func publishDevices(_ devices: [PluginDeviceSummary]) async {
        await runner.rpcPublishDevices(devices)
    }

    func log(_ level: PluginLogLevel, _ message: String) async {
        await runner.rpcLog(level, message)
    }
}
