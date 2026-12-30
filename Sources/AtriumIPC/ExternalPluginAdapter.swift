import AtriumSDK
import CryptoKit
import Foundation

public enum ExternalPluginError: Error, Sendable, LocalizedError {
    case executableNotFound(String)
    case handshakeTimeout
    case notRunning
    case invalidRPCResponse(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let p): return "External plugin executable not found: \(p)"
        case .handshakeTimeout: return "Timed out waiting for external plugin 'plugin.hello' handshake."
        case .notRunning: return "External plugin process is not running."
        case .invalidRPCResponse(let msg): return "Invalid RPC response from plugin: \(msg)"
        }
    }
}

/// Runtime process metadata reported by an `ExternalPluginAdapter` for telemetry sampling.
public struct ExternalPluginProcessTelemetry: Sendable, Equatable {
    public let pid: Int32?
    public let startedAt: Date?
    public let restartCount: Int

    public init(pid: Int32?, startedAt: Date?, restartCount: Int) {
        self.pid = pid
        self.startedAt = startedAt
        self.restartCount = restartCount
    }
}

/// Bridges an out-of-process JSON-RPC 2.0 plugin (Swift, Python, Go, Node, Rust, etc.)
/// into Atrium's native `AtriumPlugin` protocol with crash isolation and automatic restart.
public actor ExternalPluginAdapter: AtriumPlugin {
    public nonisolated let manifest: PluginManifest
    public nonisolated let discovered: DiscoveredExternalPlugin

    private let runDirectoryURL: URL
    private let handshakeTimeoutSeconds: Double
    private let maxConsecutiveCrashes: Int

    private var context: (any PluginContext)?
    private var currentConfig: [String: JSONValue] = [:]
    private var socketServer: UnixDomainSocketServer?
    private var process: Process?
    private var stderrReadHandle: FileHandle?
    private var processStartedAt: Date?
    private var totalRestarts = 0
    private var sessionToken: String = ""
    private var isAuthenticated = false
    private var isStopping = false
    private var consecutiveCrashes = 0
    private var restartTask: Task<Void, Never>?

    private var nextRPCID = 1
    private var pendingCalls: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var helloContinuation: CheckedContinuation<Void, Error>?

    public init(
        discovered: DiscoveredExternalPlugin,
        runDirectoryURL: URL,
        handshakeTimeoutSeconds: Double = 8.0,
        maxConsecutiveCrashes: Int = 5
    ) {
        self.discovered = discovered
        self.manifest = discovered.fileManifest.toPluginManifest()
        self.runDirectoryURL = runDirectoryURL
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
        self.maxConsecutiveCrashes = maxConsecutiveCrashes
    }

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.currentConfig = config
        self.isStopping = false
        self.consecutiveCrashes = 0
        try await launchAndHandshake(context: context, config: config)
    }

    public func stop() async {
        isStopping = true
        restartTask?.cancel()
        restartTask = nil

        if isAuthenticated {
            _ = try? await sendRequest(method: "plugin.shutdown", params: .object([:]), timeoutSeconds: 1.5)
        }

        terminateProcessAndSocket()
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        currentConfig = config
        guard let context else { return }
        if isAuthenticated {
            let secrets = await loadDeclaredSecrets(context: context)
            _ = try await sendRequest(
                method: "plugin.reconfigure",
                params: .object([
                    "config": .object(config),
                    "secrets": .object(secrets),
                ]),
                timeoutSeconds: 8.0
            )
        } else {
            await stop()
            try await start(context: context, config: config)
        }
    }

    public func handleNetworkRestored() async {
        guard isAuthenticated else { return }
        _ = try? await sendRequest(method: "plugin.networkRestored", params: .object([:]), timeoutSeconds: 5.0)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard isAuthenticated else {
            return .failure("External plugin '\(manifest.name)' is not running.")
        }
        let resultVal = try await sendRequest(
            method: "plugin.action",
            params: .object([
                "actionId": .string(actionID),
                "payload": .object(payload),
            ]),
            timeoutSeconds: 15.0
        )
        let ok = resultVal["ok"]?.boolValue ?? true
        let message = resultVal["message"]?.stringValue ?? "OK"
        return PluginActionResult(ok: ok, message: message, data: resultVal["data"])
    }

    /// Returns the live child PID, process start time, and supervised restart count for telemetry.
    public func processTelemetry() -> ExternalPluginProcessTelemetry {
        let runningPID: Int32?
        if let proc = process, proc.isRunning {
            runningPID = proc.processIdentifier
        } else {
            runningPID = nil
        }
        return ExternalPluginProcessTelemetry(
            pid: runningPID,
            startedAt: runningPID != nil ? processStartedAt : nil,
            restartCount: totalRestarts
        )
    }

    // MARK: - Spawn & Handshake

    private func launchAndHandshake(context: any PluginContext, config: [String: JSONValue]) async throws {
        let execURL = discovered.resolvedExecutableURL
        guard FileManager.default.isExecutableFile(atPath: execURL.path) else {
            throw ExternalPluginError.executableNotFound(execURL.path)
        }

        terminateProcessAndSocket()
        isAuthenticated = false

        var randomBytes = [UInt8](repeating: 0, count: 24)
        for i in randomBytes.indices {
            randomBytes[i] = UInt8.random(in: 0...255)
        }
        sessionToken = randomBytes.map { String(format: "%02x", $0) }.joined()

        let socketPath = UnixDomainSocketServer.makeSocketPath(
            preferredDirectory: runDirectoryURL,
            pluginID: manifest.id
        )

        let server = UnixDomainSocketServer(
            socketPath: socketPath,
            onLine: { [weak self] data in
                Task { await self?.handleInboundLine(data) }
            },
            onDisconnect: { [weak self] in
                Task { await self?.handleSocketDisconnect() }
            }
        )
        try server.start()
        self.socketServer = server

        let dataDir = try await context.storageDirectoryURL()
        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = discovered.resolvedArgs
        proc.currentDirectoryURL = discovered.directoryURL

        var env = ProcessInfo.processInfo.environment
        env["ATRIUM_SOCKET_PATH"] = socketPath
        env["ATRIUM_SESSION_TOKEN"] = sessionToken
        env["ATRIUM_PLUGIN_ID"] = manifest.id
        env["ATRIUM_DATA_DIR"] = dataDir.path
        proc.environment = env

        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = FileHandle.nullDevice

        let readHandle = stderrPipe.fileHandleForReading
        self.stderrReadHandle = readHandle

        readHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // EOF: detach immediately or Foundation's FileHandle dispatch source spins at 100% CPU.
                handle.readabilityHandler = nil
                try? handle.close()
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            let lines = text.split(whereSeparator: \.isNewline).map(String.init)
            Task {
                for line in lines where !line.isEmpty {
                    await self?.logStderr(line)
                }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            Task {
                await self?.handleProcessTerminated(status: terminated.terminationStatus)
            }
        }

        try proc.run()
        try? stderrPipe.fileHandleForWriting.close()
        self.process = proc
        self.processStartedAt = Date()

        await context.log(.info, "Spawned external plugin process pid=\(proc.processIdentifier) (\(execURL.lastPathComponent))")

        // Wait for `plugin.hello` handshake with timeout
        try await waitForHello()

        // Deliver `plugin.initialize` with config + declared secrets
        let secrets = await loadDeclaredSecrets(context: context)
        _ = try await sendRequest(
            method: "plugin.initialize",
            params: .object([
                "config": .object(config),
                "secrets": .object(secrets),
                "dataDir": .string(dataDir.path),
            ]),
            timeoutSeconds: 10.0
        )

        consecutiveCrashes = 0
        await context.publishStatus(.running, detail: "Connected (pid \(proc.processIdentifier))")
    }

    private func waitForHello() async throws {
        if isAuthenticated { return }
        let timeoutNs = UInt64(handshakeTimeoutSeconds * 1_000_000_000)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            helloContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                await self?.timeoutHelloIfPending()
            }
        }
    }

    private func timeoutHelloIfPending() {
        if let cont = helloContinuation {
            helloContinuation = nil
            cont.resume(throwing: ExternalPluginError.handshakeTimeout)
        }
    }

    // MARK: - Inbound JSON-RPC Dispatch

    private func handleInboundLine(_ lineData: Data) async {
        let message: JSONRPCMessage
        do {
            message = try JSONRPCMessage.decode(from: lineData)
        } catch {
            await context?.log(.warning, "Malformed JSON-RPC frame from external plugin: \(error.localizedDescription)")
            return
        }

        switch message {
        case .response(let resp):
            if case .int(let callID) = resp.id, let cont = pendingCalls.removeValue(forKey: callID) {
                if let err = resp.error {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: resp.result ?? .null)
                }
            }

        case .request(let req):
            await handlePluginRequest(req)
        }
    }

    private func handlePluginRequest(_ req: JSONRPCRequest) async {
        // First message MUST be `plugin.hello` authenticating the session token.
        if req.method == "plugin.hello" {
            let token = req.params?["token"]?.stringValue ?? ""
            guard constantTimeEqual(token, sessionToken) else {
                sendResponse(JSONRPCResponse(id: req.id, error: .unauthorized))
                await context?.log(.error, "Rejected external plugin connection with invalid session token")
                return
            }
            isAuthenticated = true
            sendResponse(JSONRPCResponse(id: req.id, result: .object(["ok": .bool(true), "protocolVersion": .int(1)])))
            if let cont = helloContinuation {
                helloContinuation = nil
                cont.resume(returning: ())
            }
            return
        }

        guard isAuthenticated else {
            if let id = req.id {
                sendResponse(JSONRPCResponse(id: id, error: .unauthorized))
            }
            return
        }

        guard let context else { return }

        do {
            let result = try await dispatchAuthenticatedMethod(req.method, params: req.params, context: context)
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

    private func dispatchAuthenticatedMethod(
        _ method: String,
        params: JSONValue?,
        context: any PluginContext
    ) async throws -> JSONValue {
        switch method {
        case "accessory.register":
            guard let params else { throw JSONRPCError.invalidParams("missing accessory descriptor") }
            let data = try JSONEncoder().encode(params)
            let descriptor = try JSONDecoder().decode(AccessoryDescriptor.self, from: data)
            try await context.registerAccessory(
                descriptor,
                onWrite: { [weak self] accID, svcID, kind, val in
                    guard let self else { return nil }
                    return try await self.forwardCharacteristicWrite(
                        accessoryID: accID,
                        serviceID: svcID,
                        characteristic: kind,
                        value: val
                    )
                },
                onRead: nil
            )
            return .object(["ok": .bool(true)])

        case "accessory.unregister":
            guard let accID = params?["id"]?.stringValue else {
                throw JSONRPCError.invalidParams("missing 'id'")
            }
            await context.unregisterAccessory(id: accID)
            return .object(["ok": .bool(true)])

        case "characteristic.update":
            guard let accID = params?["accessoryId"]?.stringValue,
                  let svcID = params?["serviceId"]?.stringValue,
                  let charName = params?["characteristic"]?.stringValue,
                  let rawValue = params?["value"]
            else {
                throw JSONRPCError.invalidParams("characteristic.update requires accessoryId, serviceId, characteristic, value")
            }
            let forceNotify = params?["forceNotify"]?.boolValue ?? false
            let chVal = decodeCharacteristicValue(rawValue)
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: svcID,
                characteristic: CharacteristicKind(canonicalName: charName),
                value: chVal,
                forceNotify: forceNotify
            )
            return .object(["ok": .bool(true)])

        case "plugin.status":
            let stateStr = params?["state"]?.stringValue ?? "running"
            let detail = params?["detail"]?.stringValue
            let health: PluginHealthState
            switch stateStr {
            case "running": health = .running
            case "degraded": health = .degraded(detail ?? "Degraded")
            case "error": health = .error(detail ?? "Error")
            case "starting": health = .starting
            default: health = .running
            }
            await context.publishStatus(health, detail: detail)
            return .object(["ok": .bool(true)])

        case "plugin.devices":
            if let devicesVal = params?["devices"] {
                let data = try JSONEncoder().encode(devicesVal)
                let list = try JSONDecoder().decode([PluginDeviceSummary].self, from: data)
                await context.publishDevices(list)
            }
            return .object(["ok": .bool(true)])

        case "config.persist":
            guard let settingsObj = params?["config"]?.objectValue else {
                throw JSONRPCError.invalidParams("config.persist requires 'config' object")
            }
            currentConfig = settingsObj
            try await context.persistConfig(settingsObj)
            return .object(["ok": .bool(true)])

        case "secret.load":
            guard let key = params?["key"]?.stringValue, !key.isEmpty else {
                throw JSONRPCError.invalidParams("secret.load requires 'key'")
            }
            let value = try await context.loadSecret(key: key)
            return .object(["value": value.map(JSONValue.string) ?? .null])

        case "secret.save":
            guard let key = params?["key"]?.stringValue, !key.isEmpty,
                  let value = params?["value"]?.stringValue
            else {
                throw JSONRPCError.invalidParams("secret.save requires 'key' and 'value'")
            }
            try await context.saveSecret(value, key: key)
            return .object(["ok": .bool(true)])

        case "secret.delete":
            guard let key = params?["key"]?.stringValue, !key.isEmpty else {
                throw JSONRPCError.invalidParams("secret.delete requires 'key'")
            }
            try await context.deleteSecret(key: key)
            return .object(["ok": .bool(true)])

        case "plugin.log":
            let levelStr = params?["level"]?.stringValue ?? "info"
            let msg = params?["message"]?.stringValue ?? ""
            let level = PluginLogLevel(rawValue: levelStr) ?? .info
            await context.log(level, msg)
            return .object(["ok": .bool(true)])

        case "matter.rvc.register":
            guard let params else { throw JSONRPCError.invalidParams("missing Matter RVC descriptor") }
            let data = try JSONEncoder().encode(params)
            let descriptor = try JSONDecoder().decode(MatterRVCDescriptor.self, from: data)
            try await context.registerMatterRVC(descriptor) { [weak self] accID, cmd in
                guard let self else { return }
                await self.forwardMatterRVCCommand(accessoryID: accID, command: cmd)
            }
            return .object(["ok": .bool(true)])

        case "matter.rvc.update":
            guard let accID = params?["id"]?.stringValue,
                  let stateVal = params?["state"]
            else {
                throw JSONRPCError.invalidParams("matter.rvc.update requires id and state")
            }
            let data = try JSONEncoder().encode(stateVal)
            let state = try JSONDecoder().decode(MatterRVCStateSnapshot.self, from: data)
            await context.updateMatterRVCState(id: accID, state: state)
            return .object(["ok": .bool(true)])

        case "matter.rvc.unregister":
            guard let accID = params?["id"]?.stringValue else {
                throw JSONRPCError.invalidParams("matter.rvc.unregister requires id")
            }
            await context.unregisterMatterRVC(id: accID)
            return .object(["ok": .bool(true)])

        default:
            throw JSONRPCError.methodNotFound(method)
        }
    }

    // MARK: - Outbound Host -> Plugin RPC

    private func forwardMatterRVCCommand(
        accessoryID: String,
        command: MatterRVCCommandEvent
    ) async {
        guard let cmdData = try? JSONEncoder().encode(command),
              let cmdVal = try? JSONDecoder().decode(JSONValue.self, from: cmdData)
        else { return }
        _ = try? await sendRequest(
            method: "matter.rvc.command",
            params: .object([
                "accessoryId": .string(accessoryID),
                "command": cmdVal,
            ]),
            timeoutSeconds: 10.0
        )
    }

    private func forwardCharacteristicWrite(
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async throws -> CharacteristicValue? {
        let resp = try await sendRequest(
            method: "characteristic.write",
            params: .object([
                "accessoryId": .string(accessoryID),
                "serviceId": .string(serviceID),
                "characteristic": .string(characteristic.canonicalName),
                "value": encodeCharacteristicValue(value),
            ]),
            timeoutSeconds: 8.0
        )
        if let updated = resp["value"], updated != .null {
            return decodeCharacteristicValue(updated)
        }
        return nil
    }

    private func sendRequest(method: String, params: JSONValue, timeoutSeconds: Double) async throws -> JSONValue {
        guard let socketServer else { throw ExternalPluginError.notRunning }
        let id = nextRPCID
        nextRPCID += 1

        let req = JSONRPCRequest(id: .int(id), method: method, params: params)
        let data = try JSONEncoder().encode(req)

        let timeoutNs = UInt64(timeoutSeconds * 1_000_000_000)

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValue, Error>) in
            pendingCalls[id] = cont
            do {
                try socketServer.sendLine(data)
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
            cont.resume(throwing: ExternalPluginError.invalidRPCResponse("RPC '\(method)' timed out"))
        }
    }

    private func sendResponse(_ response: JSONRPCResponse) {
        guard let socketServer, let data = try? JSONEncoder().encode(response) else { return }
        try? socketServer.sendLine(data)
    }

    // MARK: - Crash Supervision & Cleanup

    private func handleSocketDisconnect() async {
        isAuthenticated = false
        failAllPendingCalls(ExternalPluginError.notRunning)
    }

    private func handleProcessTerminated(status: Int32) async {
        isAuthenticated = false
        failAllPendingCalls(ExternalPluginError.notRunning)

        guard !isStopping, let context else { return }

        consecutiveCrashes += 1
        totalRestarts += 1
        await context.log(.error, "External plugin exited unexpectedly with status \(status) (attempt \(consecutiveCrashes)/\(maxConsecutiveCrashes))")

        if consecutiveCrashes >= maxConsecutiveCrashes {
            await context.publishStatus(.error("Crashed \(consecutiveCrashes) times (exit \(status)). Restart manually."), detail: nil)
            return
        }

        let delay = min(pow(2.0, Double(consecutiveCrashes - 1)), 30.0)
        await context.publishStatus(.degraded("Exited (\(status)); restarting in \(Int(delay))s"), detail: nil)

        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.attemptSupervisedRestart()
        }
    }

    private func attemptSupervisedRestart() async {
        guard !isStopping, let context else { return }
        do {
            try await launchAndHandshake(context: context, config: currentConfig)
        } catch {
            await context.log(.error, "Supervised restart failed: \(error.localizedDescription)")
            await context.publishStatus(.error("Restart failed: \(error.localizedDescription)"), detail: nil)
        }
    }

    private func terminateProcessAndSocket() {
        isAuthenticated = false
        failAllPendingCalls(ExternalPluginError.notRunning)
        if let cont = helloContinuation {
            helloContinuation = nil
            cont.resume(throwing: ExternalPluginError.notRunning)
        }

        if let handle = stderrReadHandle {
            handle.readabilityHandler = nil
            try? handle.close()
            stderrReadHandle = nil
        }

        if let proc = process {
            proc.terminationHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
            process = nil
        }
        processStartedAt = nil

        socketServer?.stop()
        socketServer = nil
    }

    private func failAllPendingCalls(_ error: Error) {
        let calls = pendingCalls
        pendingCalls.removeAll()
        for (_, cont) in calls {
            cont.resume(throwing: error)
        }
    }

    private func loadDeclaredSecrets(context: any PluginContext) async -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for field in manifest.configSchema.fields where field.kind == .secret {
            if let val = try? await context.loadSecret(key: field.key), !val.isEmpty {
                result[field.key] = .string(val)
            }
        }
        return result
    }

    private func logStderr(_ line: String) async {
        await context?.log(.warning, "[stderr] \(line)")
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

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(ab, bb) {
            diff |= (x ^ y)
        }
        return diff == 0
    }
}
