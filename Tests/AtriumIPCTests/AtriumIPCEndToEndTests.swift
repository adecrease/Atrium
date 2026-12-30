import AtriumCore
import AtriumHAP
import AtriumSDK
import Foundation
import os
import Testing
@testable import AtriumIPC

@Suite("AtriumIPC Out-of-Process JSON-RPC 2.0 Plugin Host")
struct AtriumIPCEndToEndTests {
    @Test("Spawns real Python out-of-process plugin over Unix socket, registers HAP Switch, handles writes & actions")
    func pythonExternalPluginRoundTrip() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-ipc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let paths = AtriumPaths(baseDirectory: tmpDir)
        try paths.ensureBaseDirectories()

        let pluginDir = paths.externalPluginsDirectoryURL.appendingPathComponent("py-echo-switch", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)

        // Write manifest.json
        let manifestJSON = """
        {
          "id": "dev.atrium.ext.py-switch",
          "name": "Python Test Switch",
          "version": "1.0.0",
          "summary": "Out-of-process JSON-RPC test plugin",
          "executable": "/usr/bin/python3",
          "args": ["${PLUGIN_DIR}/plugin.py"],
          "actions": [
            { "id": "echo", "title": "Echo", "isDestructive": false }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: pluginDir.appendingPathComponent("manifest.json"))

        // Write minimal 60-line Python JSON-RPC 2.0 plugin
        let pythonScript = """
        import json, os, socket, sys

        sock_path = os.environ["ATRIUM_SOCKET_PATH"]
        token = os.environ["ATRIUM_SESSION_TOKEN"]

        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sock_path)
        rfile = s.makefile("r", encoding="utf-8")
        wfile = s.makefile("w", encoding="utf-8")

        def send(obj):
            wfile.write(json.dumps(obj) + "\\n")
            wfile.flush()

        # 1. Authenticate with session token
        send({"jsonrpc": "2.0", "id": 1, "method": "plugin.hello", "params": {"token": token}})
        hello_resp = json.loads(rfile.readline())
        assert hello_resp.get("result", {}).get("ok") is True

        state = {"on": False}

        for line in rfile:
            if not line.strip():
                continue
            msg = json.loads(line)
            method = msg.get("method")
            msg_id = msg.get("id")
            params = msg.get("params") or {}

            if method == "plugin.initialize":
                # Register a bridged Switch accessory
                send({
                    "jsonrpc": "2.0",
                    "id": 100,
                    "method": "accessory.register",
                    "params": {
                        "id": "ext-switch-1",
                        "name": "Python Switch",
                        "manufacturer": "Python IPC",
                        "model": "PySwitch",
                        "serialNumber": "PY-001",
                        "firmwareRevision": "1.0.0",
                        "category": "switch",
                        "exposure": {"mainBridge": {}},
                        "services": [{
                            "id": "power",
                            "kind": "switch",
                            "displayName": "Power",
                            "isPrimary": True,
                            "isHidden": False,
                            "characteristics": [{
                                "kind": "on",
                                "format": "bool",
                                "permissions": ["read", "write", "events"],
                                "initialValue": False
                            }]
                        }]
                    }
                })
                _ = rfile.readline() # read accessory.register response
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"ok": True}})

            elif method == "characteristic.write":
                val = params.get("value")
                state["on"] = bool(val)
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"value": state["on"]}})

            elif method == "plugin.action":
                send({
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "result": {
                        "ok": True,
                        "message": "echo-ok",
                        "data": {"on": state["on"], "action": params.get("actionId")}
                    }
                })

            elif method == "plugin.shutdown":
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"ok": True}})
                break
        """
        try Data(pythonScript.utf8).write(to: pluginDir.appendingPathComponent("plugin.py"))

        let engine = AtriumEngine(
            paths: paths,
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let discoveredCount = await engine.discoverExternalPlugins()
        #expect(discoveredCount == 1)

        await engine.start()

        let snap1 = await engine.snapshot()
        #expect(snap1.plugins.count == 1)
        #expect(snap1.plugins[0].manifest.runtimeKind == .externalIPC)
        #expect(snap1.plugins[0].health == .running)
        #expect(snap1.accessories.count == 1)
        #expect(snap1.accessories[0].name == "Python Switch")

        // Write Switch = true from host -> travels over Unix socket to Python plugin!
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.ext.py-switch",
            accessoryID: "ext-switch-1",
            serviceID: "power",
            characteristic: .on,
            value: .bool(true)
        )

        // Verify via RPC action that the Python process received and stored `on = true`
        let actionRes = try await engine.performPluginAction(
            pluginID: "dev.atrium.ext.py-switch",
            actionID: "echo"
        )
        #expect(actionRes.ok == true)
        #expect(actionRes.message == "echo-ok")
        #expect(actionRes.data?["on"]?.boolValue == true)

        await engine.stop()
    }

    @Test("AtriumExternalPluginRunner bridges a Swift AtriumPlugin over Unix domain socket including config.persist")
    func swiftExternalPluginRunnerRoundTrip() async throws {
        actor SampleSwiftPlugin: AtriumPlugin {
            nonisolated let manifest = PluginManifest(
                id: "dev.atrium.ext.swift-sample",
                name: "Swift IPC Sample",
                version: "1.0.0",
                summary: "Tests AtriumExternalPluginRunner",
                runtimeKind: .externalIPC
            )
            private var ctx: (any PluginContext)?

            func start(context: any PluginContext, config: [String: JSONValue]) async throws {
                self.ctx = context
                try await context.persistConfig(["persistedFlag": .bool(true)])
                try await context.saveSecret("tok-123", key: "refreshToken")
                let loaded = try await context.loadSecret(key: "extraRuntimeKey")
                #expect(loaded == "runtime-cert-pem")
                try await context.deleteSecret(key: "oneTimeCode")
                await context.publishStatus(.running, detail: "Swift IPC ready")
            }

            func stop() async {}
            func reconfigure(config: [String: JSONValue]) async throws {}
            func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
                .success("swift-\(actionID)")
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-swift-ipc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let socketPath = UnixDomainSocketServer.makeSocketPath(preferredDirectory: tmpDir, pluginID: "swift-sample")
        let token = "test-session-token-123"

        // Minimal mock host server exercising hello -> initialize -> config.persist -> status -> action -> shutdown
        let receivedPersisted = OSAllocatedUnfairLock(initialState: false)
        let receivedSecretSaved = OSAllocatedUnfairLock(initialState: false)
        let receivedSecretDeleted = OSAllocatedUnfairLock(initialState: false)
        let receivedActionOK = OSAllocatedUnfairLock(initialState: false)
        let serverBox = OSAllocatedUnfairLock<UnixDomainSocketServer?>(initialState: nil)

        let sendToPlugin: @Sendable (Data) -> Void = { data in
            let srv = serverBox.withLock { $0 }
            try? srv?.sendLine(data)
        }

        let server = UnixDomainSocketServer(
            socketPath: socketPath,
            onLine: { line in
                guard let msg = try? JSONRPCMessage.decode(from: line) else { return }
                switch msg {
                case .request(let req):
                    let reply: JSONRPCResponse
                    if req.method == "plugin.hello" {
                        #expect(req.params?["token"]?.stringValue == token)
                        reply = JSONRPCResponse(id: req.id, result: .object(["ok": .bool(true)]))
                        if let data = try? JSONEncoder().encode(reply) {
                            sendToPlugin(data)
                        }
                        let initReq = JSONRPCRequest(id: .int(10), method: "plugin.initialize", params: .object(["config": .object([:])]))
                        if let data = try? JSONEncoder().encode(initReq) {
                            sendToPlugin(data)
                        }
                        return
                    } else if req.method == "config.persist" {
                        if req.params?["config"]?["persistedFlag"]?.boolValue == true {
                            receivedPersisted.withLock { $0 = true }
                        }
                        reply = JSONRPCResponse(id: req.id, result: .object(["ok": .bool(true)]))
                    } else if req.method == "secret.save" {
                        if req.params?["key"]?.stringValue == "refreshToken",
                           req.params?["value"]?.stringValue == "tok-123"
                        {
                            receivedSecretSaved.withLock { $0 = true }
                        }
                        reply = JSONRPCResponse(id: req.id, result: .object(["ok": .bool(true)]))
                    } else if req.method == "secret.load" {
                        let key = req.params?["key"]?.stringValue
                        let val: JSONValue = (key == "extraRuntimeKey") ? .string("runtime-cert-pem") : .null
                        reply = JSONRPCResponse(id: req.id, result: .object(["value": val]))
                    } else if req.method == "secret.delete" {
                        if req.params?["key"]?.stringValue == "oneTimeCode" {
                            receivedSecretDeleted.withLock { $0 = true }
                        }
                        reply = JSONRPCResponse(id: req.id, result: .object(["ok": .bool(true)]))
                    } else {
                        reply = JSONRPCResponse(id: req.id, result: .object(["ok": .bool(true)]))
                    }
                    if let data = try? JSONEncoder().encode(reply) {
                        sendToPlugin(data)
                    }

                case .response(let resp):
                    if resp.id == .int(10) {
                        let actReq = JSONRPCRequest(id: .int(11), method: "plugin.action", params: .object(["actionId": .string("ping"), "payload": .object([:])]))
                        if let data = try? JSONEncoder().encode(actReq) {
                            sendToPlugin(data)
                        }
                    } else if resp.id == .int(11) {
                        if resp.result?["message"]?.stringValue == "swift-ping" {
                            receivedActionOK.withLock { $0 = true }
                        }
                        let shutReq = JSONRPCRequest(id: .int(12), method: "plugin.shutdown", params: .object([:]))
                        if let data = try? JSONEncoder().encode(shutReq) {
                            sendToPlugin(data)
                        }
                    }
                }
            },
            onDisconnect: {}
        )
        serverBox.withLock { $0 = server }
        try server.start()
        defer { server.stop() }

        let runner = AtriumExternalPluginRunner(
            plugin: SampleSwiftPlugin(),
            socketPath: socketPath,
            sessionToken: token,
            dataDirectoryURL: tmpDir
        )
        try await runner.startAndWaitUntilShutdown()

        #expect(receivedPersisted.withLock { $0 } == true)
        #expect(receivedSecretSaved.withLock { $0 } == true)
        #expect(receivedSecretDeleted.withLock { $0 } == true)
        #expect(receivedActionOK.withLock { $0 } == true)
    }
}
