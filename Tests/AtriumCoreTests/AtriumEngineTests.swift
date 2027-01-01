import AtriumHAP
import AtriumMedia
import AtriumSDK
import Foundation
import Testing
@testable import AtriumCore

private actor MockSmartHomePlugin: AtriumPlugin {
    nonisolated let manifest = PluginManifest(
        id: "dev.atrium.mock",
        name: "Mock Plugin",
        version: "1.0.0",
        summary: "In-memory test plugin",
        configSchema: PluginConfigSchema(fields: [
            ConfigField(key: "apiKey", label: "API Key", kind: .secret, isRequired: true),
            ConfigField(key: "prefix", label: "Prefix", kind: .string, defaultValue: "Mock"),
        ]),
        actions: [
            PluginActionDescriptor(id: "ping", title: "Ping"),
        ]
    )

    private var context: (any PluginContext)?
    private var switchState = false
    private(set) var writeCount = 0
    private var cameraHandle: (any CameraAccessoryHandle)?

    func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        let prefix = config["prefix"]?.stringValue ?? "Mock"

        let switchDescriptor = AccessoryDescriptor(
            id: "lamp-1",
            name: "\(prefix) Lamp",
            manufacturer: "Atrium Test",
            model: "MockSwitch",
            serialNumber: "MOCK-SW-1",
            category: .switch,
            exposure: .mainBridge,
            services: [
                ServiceDescriptor(
                    id: "power",
                    kind: .switch,
                    displayName: "Power",
                    isPrimary: true,
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .on,
                            format: .bool,
                            permissions: [.read, .write, .events],
                            initialValue: .bool(false)
                        ),
                    ]
                ),
            ]
        )

        try await context.registerAccessory(
            switchDescriptor,
            onWrite: { [weak self] _, _, kind, val in
                guard let self else { return nil }
                if kind == .on, case .bool(let b) = val {
                    await self.recordWrite(b)
                }
                return nil
            },
            onRead: { [weak self] _, _, kind in
                guard let self, kind == .on else { return nil }
                return .bool(await self.currentSwitchState())
            }
        )

        let ring = GOPRingBuffer(maxDurationSeconds: 4.0)
        let camDesc = CameraAccessoryDescriptor(
            id: "cam-1",
            name: "\(prefix) Cam",
            manufacturer: "Atrium Test",
            model: "MockCam",
            serialNumber: "MOCK-CAM-1",
            isDoorbell: true,
            hasSpeaker: false,
            enableHKSV: true,
            ringBuffer: ring,
            fetchSnapshot: { Data([0xFF, 0xD8, 0xFF, 0xD9]) }
        )
        self.cameraHandle = try await context.registerCameraAccessory(camDesc)
        await context.publishStatus(.running, detail: "2 mock accessories online")
    }

    func stop() async {
        cameraHandle = nil
    }

    func reconfigure(config: [String: JSONValue]) async throws {
        guard let context else { return }
        await stop()
        try await start(context: context, config: config)
    }

    func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        if actionID == "ping" {
            let hasSecret = (try? await context?.loadSecret(key: "apiKey")) != nil
            return .success("pong", data: ["hasSecret": .bool(hasSecret)])
        }
        return .failure("unknown action")
    }

    func pushMotion(_ active: Bool) async {
        await cameraHandle?.setMotionDetected(active)
    }

    private func recordWrite(_ b: Bool) {
        switchState = b
        writeCount += 1
    }

    private func currentSwitchState() -> Bool {
        switchState
    }
}

@Suite("AtriumSDK & AtriumCore Hub Runtime")
struct AtriumEngineTests {
    @Test("AccessoryIDRegistry persists stable AIDs and IIDs across reloads")
    func accessoryIDRegistryPersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-id-reg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let mapURL = tmpDir.appendingPathComponent("accessory-map.json")

        let reg1 = AccessoryIDRegistry(fileURL: mapURL)
        let aidA = await reg1.allocateAID(bridgeID: "main-bridge", accessoryKey: "plug:a", isStandalone: false)
        let aidB = await reg1.allocateAID(bridgeID: "main-bridge", accessoryKey: "plug:b", isStandalone: false)
        let iidOn = await reg1.allocateIID(bridgeID: "main-bridge", accessoryKey: "plug:a", itemKey: "chr:power:on")
        #expect(aidA == 2)
        #expect(aidB == 3)
        #expect(iidOn >= 10)

        // Reload from disk in a fresh registry instance
        let reg2 = AccessoryIDRegistry(fileURL: mapURL)
        #expect(await reg2.allocateAID(bridgeID: "main-bridge", accessoryKey: "plug:a", isStandalone: false) == aidA)
        #expect(await reg2.allocateAID(bridgeID: "main-bridge", accessoryKey: "plug:b", isStandalone: false) == aidB)
        #expect(await reg2.allocateIID(bridgeID: "main-bridge", accessoryKey: "plug:a", itemKey: "chr:power:on") == iidOn)
    }

    @Test("AtriumEngine runs in-process plugin with bridged switch, standalone camera, secrets, and UI writes")
    func engineFullPluginLifecycle() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-engine-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let paths = AtriumPaths(baseDirectory: tmpDir)
        let secrets = InMemorySecretStore()
        let engine = AtriumEngine(
            paths: paths,
            secretStore: secrets,
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = MockSmartHomePlugin()
        await engine.registerPlugin(plugin)
        await engine.start()

        let snap1 = await engine.snapshot()
        #expect(snap1.isRunning == true)
        #expect(snap1.plugins.count == 1)
        #expect(snap1.plugins[0].health == .running)
        #expect(snap1.plugins[0].exposedAccessoryCount == 2)
        // Main bridge + standalone camera = 2 HAP servers
        #expect(snap1.bridges.count == 2)
        #expect(snap1.bridges.contains(where: { $0.kind == .mainBridge && $0.accessoryCount == 1 }))
        #expect(snap1.bridges.contains(where: { $0.kind == .standaloneCamera && $0.category == .videoDoorbell }))

        // Write secret & invoke plugin action
        try await engine.updatePluginConfiguration(
            pluginID: "dev.atrium.mock",
            settings: ["prefix": "Office"],
            secrets: ["apiKey": "super-secret-123"]
        )
        let pingRes = try await engine.performPluginAction(pluginID: "dev.atrium.mock", actionID: "ping")
        #expect(pingRes.ok == true)
        #expect(pingRes.data?["hasSecret"]?.boolValue == true)

        // Write bridged Switch characteristic via UI path -> triggers plugin's onWrite
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.mock",
            accessoryID: "lamp-1",
            serviceID: "power",
            characteristic: .on,
            value: .bool(true)
        )
        #expect(await plugin.writeCount == 1)

        // Push motion event on standalone camera
        await plugin.pushMotion(true)
        let snap2 = await engine.snapshot()
        let camAcc = snap2.accessories.first(where: { $0.isCamera })
        #expect(camAcc?.services.first?.characteristics.first?.value == .bool(true))

        // Disabling plugin cleans up all its bridged & standalone accessories cleanly
        await engine.setPluginEnabled("dev.atrium.mock", isEnabled: false)
        let snap3 = await engine.snapshot()
        #expect(snap3.plugins[0].health == .disabled)
        #expect(snap3.accessories.isEmpty)
        #expect(snap3.bridges.count == 1) // Only Main Bridge remains

        await engine.stop()
    }

    @Test("Per-plugin Child Bridge mode migrates bridged accessories without affecting standalone cameras")
    func perPluginChildBridgeModeMigration() async throws {
        // Backward-compatibility: legacy config JSON without bridgeMode defaults to .mainBridge
        let legacyJSON = #"{"isEnabled": true, "settings": {"prefix": "Legacy"}}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(PluginInstanceConfig.self, from: legacyJSON)
        #expect(decodedLegacy.bridgeMode == .mainBridge)
        #expect(decodedLegacy.isEnabled == true)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-child-bridge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let paths = AtriumPaths(baseDirectory: tmpDir)
        let engine = AtriumEngine(
            paths: paths,
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = MockSmartHomePlugin()
        await engine.registerPlugin(plugin)
        await engine.start()

        // Initially on Main Bridge: main bridge (1 acc) + standalone camera (1 acc)
        let initialSnap = await engine.snapshot()
        #expect(initialSnap.plugins[0].bridgeMode == .mainBridge)
        #expect(initialSnap.bridges.count == 2)
        #expect(initialSnap.bridges.first(where: { $0.kind == .mainBridge })?.accessoryCount == 1)
        #expect(initialSnap.bridges.contains(where: { $0.kind == .childBridge }) == false)

        // Switch plugin to dedicated Child Bridge
        await engine.setPluginBridgeMode("dev.atrium.mock", mode: .childBridge)
        let childSnap = await engine.snapshot()
        #expect(childSnap.plugins[0].bridgeMode == .childBridge)
        #expect(childSnap.bridges.count == 3) // Main Bridge (0) + Child Bridge (1) + Standalone Camera (1)
        #expect(childSnap.bridges.first(where: { $0.kind == .mainBridge })?.accessoryCount == 0)
        let childBridge = try #require(childSnap.bridges.first(where: { $0.kind == .childBridge }))
        #expect(childBridge.pluginID == "dev.atrium.mock")
        #expect(childBridge.name == "Mock Plugin Bridge")
        #expect(childBridge.accessoryCount == 1)
        #expect(childBridge.isRunning == true)
        #expect(childBridge.setupCode != nil)
        #expect(childSnap.bridges.contains(where: { $0.kind == .standaloneCamera }) == true)
        #expect(childSnap.accessories.first(where: { !$0.isCamera })?.bridgeID == childBridge.id)

        // Verify persisted in config.json
        let persistedConfig = try await ConfigStore(fileURL: paths.configFileURL).load()
        #expect(persistedConfig.plugins["dev.atrium.mock"]?.bridgeMode == .childBridge)

        // Switch back to Main Bridge -> tears down Child Bridge and restores accessory onto Main Bridge
        await engine.setPluginBridgeMode("dev.atrium.mock", mode: .mainBridge)
        let mainSnap = await engine.snapshot()
        #expect(mainSnap.plugins[0].bridgeMode == .mainBridge)
        #expect(mainSnap.bridges.count == 2)
        #expect(mainSnap.bridges.contains(where: { $0.kind == .childBridge }) == false)
        #expect(mainSnap.bridges.first(where: { $0.kind == .mainBridge })?.accessoryCount == 1)
        #expect(mainSnap.accessories.first(where: { !$0.isCamera })?.bridgeID == HAPBridgeManager.mainBridgeID)

        await engine.stop()
    }

    @Test("Backup export/restore round-trip preserves config, pairings, accessory map, and optional secrets")
    func backupExportAndRestoreRoundTrip() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-backup-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let sourcePaths = AtriumPaths(baseDirectory: rootDir.appendingPathComponent("source", isDirectory: true))
        try sourcePaths.ensureBaseDirectories()

        let cfg = AtriumConfig(
            hubName: "Atrium Test Hub",
            mainBridgePort: 51826,
            temperatureUnit: .fahrenheit,
            plugins: [
                "dev.atrium.mock": PluginInstanceConfig(
                    isEnabled: true,
                    bridgeMode: .childBridge,
                    childBridgeName: "Custom Mock Bridge",
                    childBridgePort: 51827,
                    settings: ["prefix": "Study"]
                ),
            ]
        )
        try await ConfigStore(fileURL: sourcePaths.configFileURL).save(cfg)
        try Data(#"{"test":"map"}"#.utf8).write(to: sourcePaths.accessoryMapFileURL)
        try Data(#"{"paired":true}"#.utf8).write(to: sourcePaths.pairingFileURL(forKey: "main-bridge"))
        try Data(#"{"token":"secret-value"}"#.utf8).write(to: sourcePaths.fallbackSecretsFileURL)

        let archiveURL = rootDir.appendingPathComponent("backup.zip")
        let exported = try AtriumBackupManager.exportBackup(
            from: sourcePaths,
            hubName: cfg.hubName,
            to: archiveURL,
            includeSecrets: true
        )
        #expect(exported.manifest.hubName == "Atrium Test Hub")
        #expect(exported.manifest.includesSecrets == true)
        #expect(FileManager.default.fileExists(atPath: archiveURL.path))

        // Restore into a fresh destination directory
        let destPaths = AtriumPaths(baseDirectory: rootDir.appendingPathComponent("dest", isDirectory: true))
        let restored = try AtriumBackupManager.restoreBackup(from: archiveURL, to: destPaths)
        #expect(restored.manifest.hubName == "Atrium Test Hub")

        let reloadedConfig = try await ConfigStore(fileURL: destPaths.configFileURL).load()
        #expect(reloadedConfig == cfg)
        #expect(FileManager.default.fileExists(atPath: destPaths.accessoryMapFileURL.path))
        #expect(FileManager.default.fileExists(atPath: destPaths.pairingFileURL(forKey: "main-bridge").path))
        #expect(FileManager.default.fileExists(atPath: destPaths.fallbackSecretsFileURL.path))

        // Verify export without secrets omits secrets.json
        let noSecretsArchive = rootDir.appendingPathComponent("backup-no-secrets.zip")
        let noSecretsSummary = try AtriumBackupManager.exportBackup(
            from: sourcePaths,
            hubName: cfg.hubName,
            to: noSecretsArchive,
            includeSecrets: false
        )
        #expect(noSecretsSummary.manifest.includesSecrets == false)
    }

    @Test("LogHub writes rolling disk logs and rotates cleanly when size threshold is exceeded")
    func logHubRollingDiskLogs() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-logs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logURL = tmpDir.appendingPathComponent("atrium.log")
        let hub = LogHub(maxEntries: 100, fileURL: logURL, maxFileBytes: 16 * 1024, maxRotatedFiles: 2)

        let payload = String(repeating: "A", count: 512)
        for i in 0..<45 {
            await hub.log(source: "core", level: .info, message: "line-\(i) \(payload)")
        }

        #expect(FileManager.default.fileExists(atPath: logURL.path))
        let rotated1 = tmpDir.appendingPathComponent("atrium.1.log")
        #expect(FileManager.default.fileExists(atPath: rotated1.path))

        let exported = await hub.exportLogsText(includeDiskHistory: true)
        #expect(exported.contains("line-44"))
    }

    @Test("Camera snapshot fetch and Child Bridge rename/port config work end-to-end")
    func cameraSnapshotAndChildBridgeConfig() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-bridge-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let paths = AtriumPaths(baseDirectory: tmpDir)
        let engine = AtriumEngine(
            paths: paths,
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = MockSmartHomePlugin()
        await engine.registerPlugin(plugin)
        await engine.start()

        let snap1 = await engine.snapshot()
        let camBridge = try #require(snap1.bridges.first(where: { $0.kind == .standaloneCamera }))
        let jpeg = await engine.fetchCameraSnapshot(bridgeID: camBridge.id)
        #expect(jpeg == Data([0xFF, 0xD8, 0xFF, 0xD9]))

        // Enable child bridge and rename it
        await engine.setPluginBridgeMode("dev.atrium.mock", mode: .childBridge)
        try await engine.updateChildBridgeConfig(pluginID: "dev.atrium.mock", name: "Renamed Bridge", port: nil)
        let snap2 = await engine.snapshot()
        let child = try #require(snap2.bridges.first(where: { $0.kind == .childBridge }))
        #expect(child.name == "Renamed Bridge")

        await engine.stop()
    }

    @Test("Prevent system sleep defaults to true, decodes legacy config, and persists live changes")
    func preventSystemSleepConfigAndToggle() async throws {
        // Legacy config JSON without preventSystemSleep should default to true
        let legacyJSON = #"{"schemaVersion": 1, "hubName": "Legacy Hub", "plugins": {}}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(AtriumConfig.self, from: legacyJSON)
        #expect(decodedLegacy.preventSystemSleep == true)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-sleep-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let paths = AtriumPaths(baseDirectory: tmpDir)
        let engine = AtriumEngine(
            paths: paths,
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        await engine.start()
        let snap1 = await engine.snapshot()
        #expect(snap1.preventSystemSleep == true)

        try await engine.setPreventSystemSleep(false)
        let snap2 = await engine.snapshot()
        #expect(snap2.preventSystemSleep == false)

        let persisted = try await ConfigStore(fileURL: paths.configFileURL).load()
        #expect(persisted.preventSystemSleep == false)

        try await engine.setPreventSystemSleep(true)
        let snap3 = await engine.snapshot()
        #expect(snap3.preventSystemSleep == true)

        await engine.stop()
    }

    @Test("AccessoryIDRegistry persists stable bridge ports and suppresses spurious c# bumps on identical restart")
    func stablePortAndSignaturePersistence() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-port-sig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let mapURL = tmpDir.appendingPathComponent("accessory-map.json")

        let reg1 = AccessoryIDRegistry(fileURL: mapURL)
        await reg1.recordPort(54321, forBridgeID: "child-dev.atrium.nest-default")
        let changedFirst = await reg1.updateAccessorySignature(
            bridgeID: "child-dev.atrium.nest-default",
            accessoryKey: "dev.atrium.nest:t1",
            signature: "aid=2|S:10:4A"
        )
        #expect(changedFirst == true)

        // Reload from disk (simulating Atrium restart)
        let reg2 = AccessoryIDRegistry(fileURL: mapURL)
        let port = await reg2.preferredPort(forBridgeID: "child-dev.atrium.nest-default")
        #expect(port == 54321)

        // Identical structure -> no c# bump needed
        let changedSame = await reg2.updateAccessorySignature(
            bridgeID: "child-dev.atrium.nest-default",
            accessoryKey: "dev.atrium.nest:t1",
            signature: "aid=2|S:10:4A"
        )
        #expect(changedSame == false)

        // Genuine structural change -> triggers c# bump
        let changedDiff = await reg2.updateAccessorySignature(
            bridgeID: "child-dev.atrium.nest-default",
            accessoryKey: "dev.atrium.nest:t1",
            signature: "aid=2|S:10:4A|S:21:40"
        )
        #expect(changedDiff == true)
    }

    @Test("SDKToHAPMapper emits HAP R2 units and PUT /characteristics produces cross-controller change events")
    func thermostatUnitMetadataAndPutChangedEvents() async throws {
        #expect(SDKToHAPMapper.unit(.currentTemperature) == .celsius)
        #expect(SDKToHAPMapper.unit(.targetTemperature) == .celsius)
        #expect(SDKToHAPMapper.unit(.coolingThresholdTemperature) == .celsius)
        #expect(SDKToHAPMapper.unit(.heatingThresholdTemperature) == .celsius)
        #expect(SDKToHAPMapper.unit(.currentRelativeHumidity) == .percentage)
        #expect(SDKToHAPMapper.unit(.rotationSpeed) == .percentage)

        let targetTemp = HAPCharacteristic(
            iid: 15,
            type: HAPUUID.targetTemperature,
            perms: [.pairedRead, .pairedWrite, .events],
            format: .float,
            value: .float(21.0),
            unit: .celsius,
            minValue: 10.0,
            maxValue: 32.2,
            minStep: 0.1
        )
        let jsonObj = targetTemp.toJSONObject()
        #expect(jsonObj["unit"] as? String == "celsius")

        let db = HAPAccessoryDatabase(accessories: [
            HAPAccessory(aid: 3, services: [
                HAPService(iid: 10, type: HAPUUID.thermostat, isPrimary: true, characteristics: [targetTemp]),
            ]),
        ])
        let body = Data(#"{"characteristics":[{"aid":3,"iid":15,"value":22.5}]}"#.utf8)
        let outcome = await db.handlePutCharacteristics(body: body)
        #expect(outcome.response.statusCode == 204)
        #expect(outcome.errorDescriptions.isEmpty)
        #expect(outcome.changedEvents.count == 1)
        #expect(outcome.changedEvents.first?.id == HAPCharacteristicID(aid: 3, iid: 15))
    }

    @Test("Standalone camera starts paused when offline and resumes/pauses HAP server cleanly via setReachable")
    func standaloneCameraOfflinePauseAndResume() async throws {
        let logHub = LogHub()
        let manager = HAPBridgeManager(
            logHub: logHub,
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )
        defer { Task { await manager.stopAll() } }

        let ringBuffer = GOPRingBuffer(maxDurationSeconds: 4.0)
        let desc = CameraAccessoryDescriptor(
            id: "cam-offline",
            name: "Front Door",
            manufacturer: "Ubiquiti / Atrium",
            model: "UVC G4 Doorbell",
            serialNumber: "CAM-OFFLINE-1",
            isDoorbell: true,
            hasSpeaker: true,
            enableHKSV: true,
            ringBuffer: ringBuffer,
            fetchSnapshot: { Data([0xFF, 0xD8, 0xFF, 0xD9]) },
            isInitiallyReachable: false
        )

        let handle = try await manager.registerCameraAccessory(pluginID: "dev.atrium.unifi-protect", descriptor: desc)
        let bridgeID = "camera-dev.atrium.unifi-protect-cam-offline"

        // Initially offline -> HAP server is NOT listening, bridge snapshot reports isRunning = false
        let initialServer = await manager.server(forBridgeID: bridgeID)
        #expect(initialServer?.listeningPort == nil)
        let initialSnap = await manager.bridgeSnapshots().first(where: { $0.id == bridgeID })
        #expect(initialSnap?.isRunning == false)

        // Camera comes back online -> HAP server binds and begins listening
        await handle.setReachable(true)
        let resumedPort = initialServer?.listeningPort
        #expect(resumedPort != nil)
        #expect((resumedPort ?? 0) > 0)
        let resumedSnap = await manager.bridgeSnapshots().first(where: { $0.id == bridgeID })
        #expect(resumedSnap?.isRunning == true)

        // Camera goes offline again -> HAP server stops listening cleanly
        await handle.setReachable(false)
        #expect(initialServer?.listeningPort == nil)
        let pausedSnap = await manager.bridgeSnapshots().first(where: { $0.id == bridgeID })
        #expect(pausedSnap?.isRunning == false)

        // Camera recovers a second time -> resumes cleanly
        await handle.setReachable(true)
        #expect(initialServer?.listeningPort != nil)
    }

    @Test("AtriumDaemonState persists, detects stale PIDs, and respects owner-guarded removal")
    func daemonStatePersistenceAndStaleDetection() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-daemon-state-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let paths = AtriumPaths(baseDirectory: tmp)
        #expect(AtriumDaemonState.load(from: paths) == nil)
        #expect(AtriumDaemonState.runningDaemon(paths: paths) == nil)

        // Write a state record for an impossible / dead PID -> load works, runningDaemon returns nil
        let stale = AtriumDaemonState(
            pid: 999_999,
            webPort: 8581,
            webDashboardEnabled: true,
            bindAllInterfaces: true
        )
        try stale.save(to: paths)
        let loaded = AtriumDaemonState.load(from: paths)
        #expect(loaded?.pid == 999_999)
        #expect(loaded?.webPort == 8581)
        #expect(AtriumDaemonState.runningDaemon(paths: paths) == nil)

        // Removal guarded by a different PID does not delete another owner's state file
        AtriumDaemonState.remove(paths: paths, onlyIfOwnedBy: 123_456)
        #expect(AtriumDaemonState.load(from: paths) != nil)

        // Removal guarded by the owning PID deletes the state file cleanly
        AtriumDaemonState.remove(paths: paths, onlyIfOwnedBy: 999_999)
        #expect(AtriumDaemonState.load(from: paths) == nil)
    }
}
