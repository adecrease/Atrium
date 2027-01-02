import AtriumHAP
import AtriumIPC
import AtriumSDK
import Foundation
import IOKit.pwr_mgt
import Network

/// Runtime telemetry snapshot of a single registered plugin shown in the Atrium Dashboard.
public struct PluginRuntimeSnapshot: Sendable, Equatable, Identifiable {
    public var id: String { manifest.id }
    public let manifest: PluginManifest
    public let isEnabled: Bool
    public let bridgeMode: PluginBridgeMode
    public let childBridgeName: String?
    public let childBridgePort: UInt16?
    public let health: PluginHealthState
    public let statusDetail: String?
    public let settings: [String: JSONValue]
    public let setSecretKeys: Set<String>
    public let devices: [PluginDeviceSummary]
    public let exposedAccessoryCount: Int
    public let processMetrics: PluginProcessMetrics?
}

/// Complete immutable telemetry snapshot published by `AtriumEngine` to `AtriumApp` and `AtriumCLI`.
public struct AtriumEngineSnapshot: Sendable, Equatable {
    public let hubName: String
    public let mainBridgePort: UInt16?
    public let temperatureUnit: TemperatureDisplayUnit
    public let preventSystemSleep: Bool
    public let webDashboardEnabled: Bool
    public let webDashboardPort: UInt16
    public let webDashboardBindAllInterfaces: Bool
    public let isRunning: Bool
    public let plugins: [PluginRuntimeSnapshot]
    public let bridges: [BridgeRuntimeSnapshot]
    public let accessories: [ExposedAccessorySnapshot]
    public let recentLogs: [AtriumLogEntry]
    public let metrics: ProcessMetricsSnapshot

    public var pairedBridgeCount: Int {
        bridges.filter(\.isPaired).count
    }

    public var activePluginCount: Int {
        plugins.filter { $0.isEnabled && $0.health.isHealthy }.count
    }

    public static let empty = AtriumEngineSnapshot(
        hubName: "Atrium Hub",
        mainBridgePort: nil,
        temperatureUnit: .fahrenheit,
        preventSystemSleep: true,
        webDashboardEnabled: true,
        webDashboardPort: 8581,
        webDashboardBindAllInterfaces: true,
        isRunning: false,
        plugins: [],
        bridges: [],
        accessories: [],
        recentLogs: [],
        metrics: ProcessMetricsSnapshot()
    )
}

/// Scoped `PluginContext` injected into each plugin by `AtriumEngine`.
private final class ScopedPluginContext: PluginContext, @unchecked Sendable {
    let pluginID: String
    private weak var engine: AtriumEngine?
    private let bridgeManager: HAPBridgeManager
    private let secretStore: any SecretStore
    private let logHub: LogHub
    private let paths: AtriumPaths

    init(
        pluginID: String,
        engine: AtriumEngine,
        bridgeManager: HAPBridgeManager,
        secretStore: any SecretStore,
        logHub: LogHub,
        paths: AtriumPaths
    ) {
        self.pluginID = pluginID
        self.engine = engine
        self.bridgeManager = bridgeManager
        self.secretStore = secretStore
        self.logHub = logHub
        self.paths = paths
    }

    func registerAccessory(
        _ descriptor: AccessoryDescriptor,
        onWrite: AccessoryWriteHandler?,
        onRead: AccessoryReadHandler?
    ) async throws {
        let effectiveDescriptor: AccessoryDescriptor
        if let resolved = await engine?.resolveAccessoryDescriptor(descriptor, forPluginID: pluginID) {
            effectiveDescriptor = resolved
        } else {
            effectiveDescriptor = descriptor
        }
        try await bridgeManager.registerAccessory(
            pluginID: pluginID,
            descriptor: effectiveDescriptor,
            onWrite: onWrite,
            onRead: onRead
        )
    }

    func registerCameraAccessory(_ descriptor: CameraAccessoryDescriptor) async throws -> any CameraAccessoryHandle {
        try await bridgeManager.registerCameraAccessory(pluginID: pluginID, descriptor: descriptor)
    }

    func unregisterAccessory(id: String) async {
        await bridgeManager.unregisterAccessory(pluginID: pluginID, accessoryID: id)
    }

    func updateCharacteristic(
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue,
        forceNotify: Bool
    ) async {
        await bridgeManager.updateCharacteristic(
            pluginID: pluginID,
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
        try await bridgeManager.registerMatterRVC(
            pluginID: pluginID,
            descriptor: descriptor,
            onCommand: onCommand
        )
    }

    func updateMatterRVCState(id: String, state: MatterRVCStateSnapshot) async {
        await bridgeManager.updateMatterRVCState(pluginID: pluginID, accessoryID: id, state: state)
    }

    func unregisterMatterRVC(id: String) async {
        await bridgeManager.unregisterMatterRVC(pluginID: pluginID, accessoryID: id)
    }

    func loadSecret(key: String) async throws -> String? {
        try await secretStore.loadString(account: "plugin.\(pluginID).\(key)")
    }

    func saveSecret(_ value: String, key: String) async throws {
        try await secretStore.saveString(value, account: "plugin.\(pluginID).\(key)")
        await engine?.noteSecretKeyChanged(pluginID: pluginID, key: key, isPresent: !value.isEmpty)
    }

    func deleteSecret(key: String) async throws {
        try await secretStore.delete(account: "plugin.\(pluginID).\(key)")
        await engine?.noteSecretKeyChanged(pluginID: pluginID, key: key, isPresent: false)
    }

    func storageDirectoryURL() async throws -> URL {
        let dir = paths.pluginDataDirectory(forPluginID: pluginID)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    func persistConfig(_ config: [String: JSONValue]) async throws {
        try await engine?.persistPluginSettings(pluginID: pluginID, settings: config)
    }

    func publishStatus(_ state: PluginHealthState, detail: String?) async {
        await engine?.updatePluginStatus(pluginID: pluginID, health: state, detail: detail)
    }

    func publishDevices(_ devices: [PluginDeviceSummary]) async {
        await engine?.updatePluginDevices(pluginID: pluginID, devices: devices)
    }

    func log(_ level: PluginLogLevel, _ message: String) async {
        await logHub.log(source: pluginID, level: level, message: message)
    }
}

/// Central hub actor orchestrating Atrium's HomeKit bridges, in-process & external plugins,
/// config & secret persistence, network recovery, App Nap assertion, and live telemetry.
public actor AtriumEngine {
    private struct ManagedPlugin {
        let plugin: any AtriumPlugin
        var health: PluginHealthState = .stopped
        var statusDetail: String?
        var devices: [PluginDeviceSummary] = []
        var setSecretKeys: Set<String> = []
    }

    public nonisolated let paths: AtriumPaths
    public nonisolated let logHub: LogHub
    public nonisolated let bridgeManager: HAPBridgeManager

    private let configStore: ConfigStore
    private let secretStore: any SecretStore
    private let metricsSampler = ProcessMetricsSampler()

    private var config: AtriumConfig = .default
    private var plugins: [String: ManagedPlugin] = [:]
    private var pluginOrder: [String] = []
    private var isRunning = false
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var appNapActivity: NSObjectProtocol?
    private var systemSleepAssertionID: IOPMAssertionID = 0

    public init(
        paths: AtriumPaths = AtriumPaths(),
        configStore: ConfigStore? = nil,
        secretStore: (any SecretStore)? = nil,
        logHub: LogHub? = nil,
        advertiseBonjour: Bool = true,
        useInMemoryPairingStores: Bool = false
    ) {
        self.paths = paths
        let resolvedLogHub = logHub ?? LogHub(
            fileURL: useInMemoryPairingStores ? nil : paths.currentLogFileURL
        )
        self.logHub = resolvedLogHub
        self.configStore = configStore ?? ConfigStore(fileURL: paths.configFileURL)
        self.secretStore = secretStore ?? KeychainSecretStore.makeDefault(paths: paths)
        self.bridgeManager = HAPBridgeManager(
            paths: paths,
            logHub: resolvedLogHub,
            advertiseBonjour: advertiseBonjour,
            useInMemoryPairingStores: useInMemoryPairingStores
        )
    }

    /// Registers an in-process or external plugin instance with the hub.
    /// If the engine is already running and the plugin is enabled, starts it immediately.
    public func registerPlugin(_ plugin: any AtriumPlugin) async {
        let id = plugin.manifest.id
        if plugins[id] == nil {
            pluginOrder.append(id)
        }
        var managed = ManagedPlugin(plugin: plugin)
        managed.setSecretKeys = await scanPresentSecretKeys(for: plugin.manifest)
        plugins[id] = managed

        await logHub.log(
            source: "core",
            level: .info,
            message: "Registered plugin '\(plugin.manifest.name)' (\(id) v\(plugin.manifest.version), \(plugin.manifest.runtimeKind.rawValue))"
        )

        if isRunning {
            let cfg = config.plugins[id] ?? PluginInstanceConfig(isEnabled: true)
            if cfg.isEnabled {
                await startPlugin(id: id)
            } else {
                plugins[id]?.health = .disabled
            }
        }
    }

    /// Scans `paths.externalPluginsDirectoryURL` for external `manifest.json` plugins and registers any new ones.
    @discardableResult
    public func discoverExternalPlugins() async -> Int {
        let discovered = ExternalPluginDiscovery.discover(in: paths.externalPluginsDirectoryURL)
        var added = 0
        for item in discovered where plugins[item.fileManifest.id] == nil {
            let adapter = ExternalPluginAdapter(
                discovered: item,
                runDirectoryURL: paths.runDirectoryURL
            )
            await registerPlugin(adapter)
            added += 1
        }
        return added
    }

    /// Starts the Atrium hub, Main HAP Bridge, network path monitor, and all enabled plugins.
    public func start() async {
        guard !isRunning else { return }
        isRunning = true

        try? paths.ensureBaseDirectories()
        startNetworkMonitor()

        do {
            config = try await configStore.load()
        } catch {
            await logHub.log(source: "core", level: .error, message: "Failed to load config: \(error.localizedDescription)")
            config = .default
        }

        beginAppNapAssertion()

        do {
            try await bridgeManager.startMainBridge(hubName: config.hubName, port: config.mainBridgePort)
        } catch {
            await logHub.log(source: "core", level: .error, message: "Failed to start Main HAP Bridge: \(error.localizedDescription)")
        }

        for id in pluginOrder {
            if let manifest = plugins[id]?.plugin.manifest {
                plugins[id]?.setSecretKeys = await scanPresentSecretKeys(for: manifest)
            }
            let inst = config.plugins[id] ?? PluginInstanceConfig(isEnabled: true)
            if inst.isEnabled {
                await startPlugin(id: id)
            } else {
                plugins[id]?.health = .disabled
            }
        }

        await logHub.log(source: "core", level: .info, message: "Atrium Hub '\(config.hubName)' started with \(pluginOrder.count) plugin(s)")
    }

    /// Gracefully stops all plugins, bridges, standalone accessories, and network monitors.
    public func stop() async {
        guard isRunning else { return }
        isRunning = false

        pathMonitor?.cancel()
        pathMonitor = nil

        // Stop HAP/Matter listeners & Bonjour FIRST so plugin shutdown unregistrations never
        // bump c# or expose a half-torn-down /accessories database to Home Hubs during restart.
        await bridgeManager.stopAll()

        for id in pluginOrder {
            await stopPlugin(id: id)
        }

        endAppNapAssertion()
        await logHub.log(source: "core", level: .info, message: "Atrium Hub stopped")
    }

    /// Gracefully stops and restarts the entire Atrium Hub (bridges + all enabled plugins).
    public func restartHub() async {
        await logHub.log(source: "core", level: .info, message: "Restarting Atrium Hub…")
        await stop()
        await start()
    }

    // MARK: - Plugin Lifecycle & Config Management

    public func setPluginEnabled(_ pluginID: String, isEnabled: Bool) async {
        var inst = config.plugins[pluginID] ?? PluginInstanceConfig(isEnabled: isEnabled)
        inst.isEnabled = isEnabled
        config.plugins[pluginID] = inst
        try? await configStore.save(config)

        if isEnabled {
            await startPlugin(id: pluginID)
        } else {
            await stopPlugin(id: pluginID)
            plugins[pluginID]?.health = .disabled
            plugins[pluginID]?.statusDetail = nil
        }
    }

    public func restartPlugin(_ pluginID: String) async {
        await stopPlugin(id: pluginID)
        let enabled = config.plugins[pluginID]?.isEnabled ?? true
        if enabled {
            await startPlugin(id: pluginID)
        }
    }

    /// Switches how a plugin exposes its bridged accessories (`mainBridge` vs dedicated `childBridge`),
    /// persists `config.json`, and restarts the plugin if currently running so accessories migrate cleanly.
    public func setPluginBridgeMode(_ pluginID: String, mode: PluginBridgeMode) async {
        var inst = config.plugins[pluginID] ?? PluginInstanceConfig(isEnabled: true)
        guard inst.bridgeMode != mode else { return }
        inst.bridgeMode = mode
        config.plugins[pluginID] = inst
        try? await configStore.save(config)

        await logHub.log(
            source: "core",
            level: .info,
            message: "Changed bridge mode for '\(pluginID)' to \(mode.rawValue)"
        )

        if isRunning && inst.isEnabled {
            await stopPlugin(id: pluginID)
            await startPlugin(id: pluginID)
        }
    }

    /// Updates a plugin's settings & optional secret fields, persists them, and notifies the plugin.
    public func updatePluginConfiguration(
        pluginID: String,
        settings: [String: JSONValue],
        secrets: [String: String] = [:]
    ) async throws {
        guard let managed = plugins[pluginID] else { return }

        for (key, value) in secrets {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                try await secretStore.saveString(trimmed, account: "plugin.\(pluginID).\(key)")
                plugins[pluginID]?.setSecretKeys.insert(key)
            }
        }

        var inst = config.plugins[pluginID] ?? PluginInstanceConfig(isEnabled: true)
        inst.settings = settings
        config.plugins[pluginID] = inst
        try await configStore.save(config)

        if inst.isEnabled && isRunning {
            do {
                try await managed.plugin.reconfigure(config: settings)
            } catch {
                plugins[pluginID]?.health = .error(error.localizedDescription)
                await logHub.log(source: pluginID, level: .error, message: "Reconfigure failed: \(error.localizedDescription)")
                throw error
            }
        }
    }

    /// Invokes a declarative plugin action (e.g., "Test Connection", "Enable RTSPS", toggle device).
    public func performPluginAction(
        pluginID: String,
        actionID: String,
        payload: [String: JSONValue] = [:]
    ) async throws -> PluginActionResult {
        guard let managed = plugins[pluginID] else {
            return .failure("Plugin '\(pluginID)' is not registered.")
        }
        return try await managed.plugin.performAction(actionID, payload: payload)
    }

    /// Updates hub display name and persists `config.json`.
    public func setHubName(_ name: String) async throws {
        try await updateMainBridgeConfig(name: name, port: config.mainBridgePort)
    }

    /// Updates the preferred temperature display unit for the UI and persists `config.json`.
    public func setTemperatureUnit(_ unit: TemperatureDisplayUnit) async throws {
        guard config.temperatureUnit != unit else { return }
        config.temperatureUnit = unit
        try await configStore.save(config)
    }

    /// Enables or disables preventing macOS idle system sleep while Atrium is running, persists `config.json`,
    /// and updates the active power assertion immediately without restarting the hub.
    public func setPreventSystemSleep(_ enabled: Bool) async throws {
        guard config.preventSystemSleep != enabled else { return }
        config.preventSystemSleep = enabled
        try await configStore.save(config)
        if isRunning {
            refreshPowerAssertion()
        }
        await logHub.log(
            source: "core",
            level: .info,
            message: enabled
                ? "Prevent Mac from sleeping enabled (holding idle system sleep assertion)"
                : "Prevent Mac from sleeping disabled (allowing macOS idle sleep)"
        )
    }

    /// Updates Web Dashboard settings (enabled, TCP port, LAN/VPN vs loopback binding) and persists `config.json`.
    public func updateWebDashboardConfig(
        enabled: Bool,
        port: UInt16,
        bindAllInterfaces: Bool
    ) async throws {
        let clampedPort = max(UInt16(1024), port)
        config.webDashboardEnabled = enabled
        config.webDashboardPort = clampedPort
        config.webDashboardBindAllInterfaces = bindAllInterfaces
        try await configStore.save(config)
        await logHub.log(
            source: "web",
            level: .info,
            message: enabled
                ? "Web Dashboard configured on \(bindAllInterfaces ? "0.0.0.0" : "127.0.0.1"):\(clampedPort)"
                : "Web Dashboard disabled"
        )
    }

    /// Updates Main Bridge display name and/or optional fixed TCP port (`nil` = automatic ephemeral port).
    public func updateMainBridgeConfig(name: String, port: UInt16?) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let changed = (config.hubName != trimmed) || (config.mainBridgePort != port)
        config.hubName = trimmed
        config.mainBridgePort = port
        try await configStore.save(config)

        if changed && isRunning {
            await restartHub()
        }
    }

    /// Updates a plugin's Child Bridge display name and/or optional fixed TCP port (`nil` = automatic ephemeral port).
    public func updateChildBridgeConfig(
        pluginID: String,
        name: String?,
        port: UInt16?
    ) async throws {
        var inst = config.plugins[pluginID] ?? PluginInstanceConfig(isEnabled: true)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        let changed = (inst.childBridgeName != normalizedName) || (inst.childBridgePort != port)
        inst.childBridgeName = normalizedName
        inst.childBridgePort = port
        config.plugins[pluginID] = inst
        try await configStore.save(config)

        if changed && isRunning && inst.isEnabled && inst.bridgeMode == .childBridge {
            await stopPlugin(id: pluginID)
            await startPlugin(id: pluginID)
        }
    }

    /// Fetches a live JPEG preview thumbnail from a standalone camera accessory.
    public func fetchCameraSnapshot(bridgeID: String, maxPixelSize: Int = 640) async -> Data? {
        await bridgeManager.fetchCameraSnapshot(bridgeID: bridgeID, maxPixelSize: maxPixelSize)
    }

    /// Exports a `.zip` backup archive of Atrium's config, accessory ID map, pairings, plugin data, and optionally secrets.
    public func exportBackup(to destinationURL: URL, includeSecrets: Bool = true) async throws -> AtriumBackupSummary {
        try await configStore.save(config)
        let summary = try AtriumBackupManager.exportBackup(
            from: paths,
            hubName: config.hubName,
            to: destinationURL,
            includeSecrets: includeSecrets
        )
        await logHub.log(
            source: "core",
            level: .info,
            message: "Exported backup archive to \(destinationURL.lastPathComponent) (secrets=\(summary.manifest.includesSecrets))"
        )
        return summary
    }

    /// Restores an Atrium `.zip` backup archive, stopping and restarting the hub so restored config & pairings load cleanly.
    public func restoreBackup(from archiveURL: URL) async throws -> AtriumBackupSummary {
        let wasRunning = isRunning
        if wasRunning {
            await stop()
        }
        let summary = try AtriumBackupManager.restoreBackup(from: archiveURL, to: paths)
        config = (try? await configStore.load()) ?? .default
        await logHub.log(
            source: "core",
            level: .info,
            message: "Restored backup from \(archiveURL.lastPathComponent) (hub='\(summary.manifest.hubName)')"
        )
        if wasRunning {
            await start()
        }
        return summary
    }

    /// Resets HomeKit pairings for a specific bridge or standalone camera.
    public func resetPairing(forBridgeID bridgeID: String) async throws {
        try await bridgeManager.resetPairing(forBridgeID: bridgeID)
    }

    /// Writes a characteristic value from the local Dashboard UI.
    public func writeCharacteristicFromUI(
        pluginID: String,
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async {
        await bridgeManager.writeCharacteristicFromUI(
            pluginID: pluginID,
            accessoryID: accessoryID,
            serviceID: serviceID,
            characteristic: characteristic,
            value: value
        )
    }

    /// Produces a complete snapshot of hub, plugins, bridges, accessories, logs, and CPU/RAM metrics.
    public func snapshot(logLimit: Int = 250) async -> AtriumEngineSnapshot {
        let bridges = await bridgeManager.bridgeSnapshots()
        let accessories = await bridgeManager.accessorySnapshots()
        let logs = await logHub.recentEntries(limit: logLimit)

        var childTargets: [SampledChildProcessTarget] = []
        for id in pluginOrder {
            if let adapter = plugins[id]?.plugin as? ExternalPluginAdapter {
                let telemetry = await adapter.processTelemetry()
                if let pid = telemetry.pid {
                    childTargets.append(
                        SampledChildProcessTarget(
                            pluginID: id,
                            pid: pid,
                            startedAt: telemetry.startedAt,
                            restartCount: telemetry.restartCount
                        )
                    )
                }
            }
        }
        let sampled = await metricsSampler.sample(childProcesses: childTargets)

        var pluginSnaps: [PluginRuntimeSnapshot] = []
        for id in pluginOrder {
            guard let managed = plugins[id] else { continue }
            let inst = config.plugins[id] ?? PluginInstanceConfig(isEnabled: true)
            let accCount = accessories.filter { $0.pluginID == id }.count
            pluginSnaps.append(
                PluginRuntimeSnapshot(
                    manifest: managed.plugin.manifest,
                    isEnabled: inst.isEnabled,
                    bridgeMode: inst.bridgeMode,
                    childBridgeName: inst.childBridgeName,
                    childBridgePort: inst.childBridgePort,
                    health: managed.health,
                    statusDetail: managed.statusDetail,
                    settings: inst.settings,
                    setSecretKeys: managed.setSecretKeys,
                    devices: managed.devices,
                    exposedAccessoryCount: accCount,
                    processMetrics: sampled.perPlugin[id]
                )
            )
        }

        return AtriumEngineSnapshot(
            hubName: config.hubName,
            mainBridgePort: config.mainBridgePort,
            temperatureUnit: config.temperatureUnit,
            preventSystemSleep: config.preventSystemSleep,
            webDashboardEnabled: config.webDashboardEnabled,
            webDashboardPort: config.webDashboardPort,
            webDashboardBindAllInterfaces: config.webDashboardBindAllInterfaces,
            isRunning: isRunning,
            plugins: pluginSnaps,
            bridges: bridges,
            accessories: accessories,
            recentLogs: logs,
            metrics: sampled.total
        )
    }

    // MARK: - Internal Callbacks from ScopedPluginContext

    fileprivate func persistPluginSettings(pluginID: String, settings: [String: JSONValue]) async throws {
        var inst = config.plugins[pluginID] ?? PluginInstanceConfig(isEnabled: true)
        inst.settings = settings
        config.plugins[pluginID] = inst
        try await configStore.save(config)
    }

    fileprivate func updatePluginStatus(pluginID: String, health: PluginHealthState, detail: String?) {
        plugins[pluginID]?.health = health
        plugins[pluginID]?.statusDetail = detail
    }

    fileprivate func updatePluginDevices(pluginID: String, devices: [PluginDeviceSummary]) {
        plugins[pluginID]?.devices = devices
    }

    fileprivate func noteSecretKeyChanged(pluginID: String, key: String, isPresent: Bool) {
        if isPresent {
            plugins[pluginID]?.setSecretKeys.insert(key)
        } else {
            plugins[pluginID]?.setSecretKeys.remove(key)
        }
    }

    fileprivate func resolveAccessoryDescriptor(
        _ descriptor: AccessoryDescriptor,
        forPluginID pluginID: String
    ) -> AccessoryDescriptor {
        guard case .mainBridge = descriptor.exposure else {
            return descriptor
        }
        let inst = config.plugins[pluginID] ?? PluginInstanceConfig(isEnabled: true)
        guard inst.bridgeMode == .childBridge else {
            return descriptor
        }
        let bridgeName = childBridgeDisplayName(forPluginID: pluginID)
        return AccessoryDescriptor(
            id: descriptor.id,
            name: descriptor.name,
            manufacturer: descriptor.manufacturer,
            model: descriptor.model,
            serialNumber: descriptor.serialNumber,
            firmwareRevision: descriptor.firmwareRevision,
            category: descriptor.category,
            exposure: .childBridge(id: "default", name: bridgeName),
            services: descriptor.services
        )
    }

    private func childBridgeDisplayName(forPluginID pluginID: String) -> String {
        if let custom = config.plugins[pluginID]?.childBridgeName?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty
        {
            return String(custom.prefix(64))
        }
        let baseName = plugins[pluginID]?.plugin.manifest.name ?? pluginID
        let candidate = baseName.lowercased().hasSuffix("bridge") ? baseName : "\(baseName) Bridge"
        return String(candidate.prefix(64))
    }

    // MARK: - Helpers

    private func startPlugin(id: String) async {
        guard let managed = plugins[id] else { return }
        plugins[id]?.health = .starting
        plugins[id]?.statusDetail = nil

        let inst = config.plugins[id] ?? PluginInstanceConfig(isEnabled: true)
        if inst.bridgeMode == .childBridge {
            do {
                _ = try await bridgeManager.ensureChildBridge(
                    pluginID: id,
                    childID: "default",
                    displayName: childBridgeDisplayName(forPluginID: id),
                    port: inst.childBridgePort
                )
            } catch {
                await logHub.log(
                    source: id,
                    level: .error,
                    message: "Failed to start Child Bridge: \(error.localizedDescription)"
                )
            }
        }

        let context = ScopedPluginContext(
            pluginID: id,
            engine: self,
            bridgeManager: bridgeManager,
            secretStore: secretStore,
            logHub: logHub,
            paths: paths
        )
        let settings = inst.settings

        do {
            try await managed.plugin.start(context: context, config: settings)
            if case .starting = plugins[id]?.health {
                plugins[id]?.health = .running
            }
        } catch {
            plugins[id]?.health = .error(error.localizedDescription)
            await logHub.log(source: id, level: .error, message: "Plugin failed to start: \(error.localizedDescription)")
        }
    }

    private func stopPlugin(id: String) async {
        guard let managed = plugins[id] else { return }
        await managed.plugin.stop()
        await bridgeManager.unregisterAllAccessories(forPlugin: id)
        plugins[id]?.health = .stopped
        plugins[id]?.devices = []
    }

    private func scanPresentSecretKeys(for manifest: PluginManifest) async -> Set<String> {
        var present: Set<String> = []
        for field in manifest.configSchema.fields where field.kind == .secret {
            if let val = try? await secretStore.loadString(account: "plugin.\(manifest.id).\(field.key)"),
               !val.isEmpty
            {
                present.insert(field.key)
            }
        }
        return present
    }

    private func startNetworkMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { await self?.handlePathChange(path.status) }
        }
        monitor.start(queue: DispatchQueue(label: "dev.atrium.pathmonitor"))
        pathMonitor = monitor
    }

    private func handlePathChange(_ status: NWPath.Status) async {
        defer { lastPathStatus = status }
        if let prev = lastPathStatus, prev != .satisfied, status == .satisfied {
            await logHub.log(source: "core", level: .info, message: "Network path restored; notifying active plugins")
            for id in pluginOrder {
                guard let managed = plugins[id], config.plugins[id]?.isEnabled ?? true else { continue }
                await managed.plugin.handleNetworkRestored()
            }
        }
    }

    private func beginAppNapAssertion() {
        if appNapActivity == nil {
            let options: ProcessInfo.ActivityOptions = config.preventSystemSleep
                ? [.idleSystemSleepDisabled, .userInitiated, .latencyCritical]
                : [.userInitiatedAllowingIdleSystemSleep, .latencyCritical]
            let reason = config.preventSystemSleep
                ? "Atrium HomeKit/Matter hub (prevent idle system sleep)"
                : "Atrium HomeKit hub and plugin runtime"
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: options,
                reason: reason
            )
        }

        if config.preventSystemSleep && systemSleepAssertionID == 0 {
            var assertionID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Atrium HomeKit/Matter hub (prevent system sleep)" as CFString,
                &assertionID
            )
            if result == kIOReturnSuccess {
                systemSleepAssertionID = assertionID
            }
        }
    }

    private func refreshPowerAssertion() {
        endAppNapAssertion()
        beginAppNapAssertion()
    }

    private func endAppNapAssertion() {
        if let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
        if systemSleepAssertionID != 0 {
            IOPMAssertionRelease(systemSleepAssertionID)
            systemSleepAssertionID = 0
        }
    }
}
