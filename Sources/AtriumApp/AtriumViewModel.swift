import AppKit
import AtriumCore
import AtriumProtectPlugin
import AtriumSDK
import AtriumWeb
import Foundation
import Observation
import ServiceManagement
import UniformTypeIdentifiers

/// Lightweight decoded snapshot polled from a running background `atrium-cli --daemon`
/// so `Atrium.app` can act as a zero-conflict Menu Bar companion.
struct DaemonMenuBarSnapshot: Decodable, Sendable, Equatable {
    struct Metrics: Decodable, Sendable, Equatable {
        let cpuPercent: Double
        let residentMemoryMB: Double
        let uptimeSeconds: Double
        let childProcessCount: Int
    }

    struct WebConfig: Decodable, Sendable, Equatable {
        let enabled: Bool
        let port: UInt16
        let bindAllInterfaces: Bool
    }

    struct PluginProcessMetrics: Decodable, Sendable, Equatable {
        let residentMemoryMB: Double
    }

    struct Plugin: Decodable, Sendable, Equatable, Identifiable {
        let id: String
        let name: String
        let iconSymbol: String
        let healthState: String
        let healthLabel: String
        let statusDetail: String?
        let exposedAccessoryCount: Int
        let processMetrics: PluginProcessMetrics?
    }

    struct AccessoryStub: Decodable, Sendable, Equatable {
        let id: String
    }

    let hubName: String
    let isRunning: Bool
    let webDashboard: WebConfig
    let metrics: Metrics
    let plugins: [Plugin]
    let accessories: [AccessoryStub]

    var activePluginCount: Int {
        plugins.filter { $0.healthState == "running" || $0.healthState == "starting" }.count
    }
}

@MainActor
@Observable
final class AtriumViewModel {
    let engine: AtriumEngine
    private(set) var webServer: AtriumWebServer!

    var snapshot: AtriumEngineSnapshot = .empty
    var daemonState: AtriumDaemonState?
    var daemonSnapshot: DaemonMenuBarSnapshot?
    var isWebServerRunning: Bool = false
    var webServerPort: UInt16?
    var launchAtLogin: Bool = false
    var isBusy: Bool = false
    var bannerMessage: String?
    var bannerIsError: Bool = false

    var isDaemonMode: Bool { daemonState != nil }

    var daemonLocalDashboardURL: URL? {
        guard let daemonState, daemonState.webDashboardEnabled else { return nil }
        return URL(string: "http://127.0.0.1:\(daemonState.webPort)")
    }

    var menuBarActivePluginCount: Int {
        if isDaemonMode {
            return daemonSnapshot?.activePluginCount ?? 0
        }
        return snapshot.activePluginCount
    }

    private var started = false
    private var pollTask: Task<Void, Never>?

    var webDashboardURLs: [String] {
        if let daemonState {
            let port = daemonSnapshot?.webDashboard.port ?? daemonState.webPort
            let bindAll = daemonSnapshot?.webDashboard.bindAllInterfaces ?? daemonState.bindAllInterfaces
            return AtriumNetworkAddresses.dashboardURLs(port: port, bindAllInterfaces: bindAll)
        }
        let port = webServerPort ?? snapshot.webDashboardPort
        return AtriumNetworkAddresses.dashboardURLs(
            port: port,
            bindAllInterfaces: snapshot.webDashboardBindAllInterfaces
        )
    }

    var primaryWebDashboardURL: URL? {
        if let daemonState {
            let port = daemonSnapshot?.webDashboard.port ?? daemonState.webPort
            let bindAll = daemonSnapshot?.webDashboard.bindAllInterfaces ?? daemonState.bindAllInterfaces
            return AtriumNetworkAddresses.primaryURL(port: port, bindAllInterfaces: bindAll)
        }
        let port = webServerPort ?? snapshot.webDashboardPort
        return AtriumNetworkAddresses.primaryURL(
            port: port,
            bindAllInterfaces: snapshot.webDashboardBindAllInterfaces
        )
    }

    var appBundlePath: String {
        Bundle.main.bundleURL.path
    }

    var isInstalledInApplications: Bool {
        appBundlePath.hasPrefix("/Applications/")
    }

    init() {
        self.engine = AtriumEngine()
        self.webServer = AtriumWebServer(
            engine: engine,
            onWebConfigChanged: { [weak self] enabled, port, bindAll in
                await MainActor.run {
                    self?.applyWebServerLifecycle(enabled: enabled, port: port, bindAll: bindAll)
                }
            }
        )
        refreshLaunchAtLoginStatus()
    }

    func start() {
        guard !started else { return }
        started = true

        if let runningDaemon = AtriumDaemonState.runningDaemon(paths: engine.paths) {
            daemonState = runningDaemon
            isWebServerRunning = runningDaemon.webDashboardEnabled
            webServerPort = runningDaemon.webPort
            Task {
                await refreshDaemonStatus()
                startDaemonPolling()
            }
            return
        }

        Task {
            await engine.registerPlugin(AtriumProtectPlugin())
            _ = await engine.discoverExternalPlugins()
            await engine.start()
            await refreshSnapshot()
            applyWebServerLifecycle(
                enabled: snapshot.webDashboardEnabled,
                port: snapshot.webDashboardPort,
                bindAll: snapshot.webDashboardBindAllInterfaces
            )
            startPolling()
        }
    }

    func refreshDaemonStatus() async {
        guard let live = AtriumDaemonState.runningDaemon(paths: engine.paths) else {
            return
        }
        daemonState = live
        isWebServerRunning = live.webDashboardEnabled
        webServerPort = live.webPort

        guard live.webDashboardEnabled,
              let url = URL(string: "http://127.0.0.1:\(live.webPort)/api/snapshot")
        else { return }

        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse,
           http.statusCode == 200,
           let decoded = try? JSONDecoder().decode(DaemonMenuBarSnapshot.self, from: data)
        {
            daemonSnapshot = decoded
            isWebServerRunning = decoded.webDashboard.enabled
            webServerPort = decoded.webDashboard.port
        }
    }

    func restartHub() {
        if isDaemonMode {
            guard let port = webServerPort ?? daemonState?.webPort,
                  let url = URL(string: "http://127.0.0.1:\(port)/api/hub/restart")
            else { return }
            Task {
                isBusy = true
                defer { isBusy = false }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data("{}".utf8)
                req.timeoutInterval = 15.0
                _ = try? await URLSession.shared.data(for: req)
                try? await Task.sleep(for: .milliseconds(600))
                await refreshDaemonStatus()
            }
            return
        }

        Task {
            isBusy = true
            defer { isBusy = false }
            await engine.restartHub()
            await refreshSnapshot()
            showBanner("Restarted Atrium Hub.", isError: false)
        }
    }

    func shutdownAndQuit() {
        AtriumAppDelegate.shared?.allowTermination = true
        pollTask?.cancel()
        if isDaemonMode {
            // In system-service mode, quitting the menu bar companion leaves the LaunchDaemon running.
            NSApplication.shared.terminate(nil)
            return
        }
        webServer.stop()
        isWebServerRunning = false
        Task {
            await engine.stop()
            NSApplication.shared.terminate(nil)
        }
    }

    func refreshSnapshot() async {
        snapshot = await engine.snapshot(logLimit: 400)
    }

    func setPluginEnabled(_ pluginID: String, isEnabled: Bool) {
        Task {
            await engine.setPluginEnabled(pluginID, isEnabled: isEnabled)
            await refreshSnapshot()
        }
    }

    func setPluginBridgeMode(_ pluginID: String, mode: PluginBridgeMode) {
        Task {
            isBusy = true
            defer { isBusy = false }
            await engine.setPluginBridgeMode(pluginID, mode: mode)
            await refreshSnapshot()
            let pluginName = snapshot.plugins.first(where: { $0.id == pluginID })?.manifest.name ?? pluginID
            switch mode {
            case .childBridge:
                showBanner("\(pluginName) is now using a dedicated Child Bridge. Pair it via Pair QR.", isError: false)
            case .mainBridge:
                showBanner("\(pluginName) switched back to the Main Atrium Hub bridge.", isError: false)
            }
        }
    }

    func restartPlugin(_ pluginID: String) {
        Task {
            isBusy = true
            defer { isBusy = false }
            await engine.restartPlugin(pluginID)
            await refreshSnapshot()
            showBanner("Restarted plugin.", isError: false)
        }
    }

    func savePluginConfig(
        pluginID: String,
        settings: [String: JSONValue],
        secrets: [String: String]
    ) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                try await engine.updatePluginConfiguration(
                    pluginID: pluginID,
                    settings: settings,
                    secrets: secrets
                )
                await refreshSnapshot()
                showBanner("Saved configuration.", isError: false)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func performAction(
        pluginID: String,
        actionID: String,
        payload: [String: JSONValue] = [:]
    ) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                let result = try await engine.performPluginAction(
                    pluginID: pluginID,
                    actionID: actionID,
                    payload: payload
                )
                await refreshSnapshot()
                showBanner(result.message, isError: !result.ok)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func resetPairing(bridgeID: String) {
        Task {
            do {
                try await engine.resetPairing(forBridgeID: bridgeID)
                await refreshSnapshot()
                showBanner("HomeKit pairing reset. Ready to pair again.", isError: false)
            } catch {
                showBanner("Reset failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func writeCharacteristic(
        pluginID: String,
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) {
        Task {
            await engine.writeCharacteristicFromUI(
                pluginID: pluginID,
                accessoryID: accessoryID,
                serviceID: serviceID,
                characteristic: characteristic,
                value: value
            )
            await refreshSnapshot()
        }
    }

    func fetchCameraSnapshot(bridgeID: String, maxPixelSize: Int = 640) async -> NSImage? {
        guard let data = await engine.fetchCameraSnapshot(bridgeID: bridgeID, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return NSImage(data: data)
    }

    func rescanExternalPlugins() {
        Task {
            let count = await engine.discoverExternalPlugins()
            await refreshSnapshot()
            if count > 0 {
                showBanner("Discovered \(count) new external plugin(s).", isError: false)
            } else {
                showBanner("No new external plugins found in plugins folder.", isError: false)
            }
        }
    }

    func updateHubName(_ name: String) {
        updateMainBridgeConfig(name: name, port: snapshot.mainBridgePort)
    }

    func updateMainBridgeConfig(name: String, port: UInt16?) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                try await engine.updateMainBridgeConfig(name: name, port: port)
                await refreshSnapshot()
                showBanner("Updated Main Bridge settings.", isError: false)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func updateChildBridgeConfig(pluginID: String, name: String?, port: UInt16?) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                try await engine.updateChildBridgeConfig(pluginID: pluginID, name: name, port: port)
                await refreshSnapshot()
                showBanner("Updated Child Bridge settings.", isError: false)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func setTemperatureUnit(_ unit: TemperatureDisplayUnit) {
        Task {
            do {
                try await engine.setTemperatureUnit(unit)
                await refreshSnapshot()
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func setPreventSystemSleep(_ enabled: Bool) {
        Task {
            do {
                try await engine.setPreventSystemSleep(enabled)
                await refreshSnapshot()
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func updateWebDashboardConfig(enabled: Bool, port: UInt16, bindAllInterfaces: Bool) {
        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                try await engine.updateWebDashboardConfig(
                    enabled: enabled,
                    port: port,
                    bindAllInterfaces: bindAllInterfaces
                )
                await refreshSnapshot()
                await reconfigureWebServer(enabled: enabled, port: port, bindAll: bindAllInterfaces)
                if enabled {
                    let urlText = primaryWebDashboardURL?.absoluteString ?? "http://127.0.0.1:\(port)"
                    showBanner("Web Dashboard running at \(urlText)", isError: false)
                } else {
                    showBanner("Web Dashboard disabled.", isError: false)
                }
            } catch {
                showBanner("Web Dashboard error: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func openWebDashboard() {
        guard let url = primaryWebDashboardURL else { return }
        NSWorkspace.shared.open(url)
    }

    private func applyWebServerLifecycle(enabled: Bool, port: UInt16, bindAll: Bool) {
        Task {
            await reconfigureWebServer(enabled: enabled, port: port, bindAll: bindAll)
        }
    }

    private func reconfigureWebServer(enabled: Bool, port: UInt16, bindAll: Bool) async {
        guard enabled else {
            webServer.stop()
            isWebServerRunning = false
            webServerPort = nil
            return
        }
        do {
            let bound = try await webServer.start(
                configuration: AtriumWebServer.Configuration(port: port, bindAllInterfaces: bindAll)
            )
            isWebServerRunning = true
            webServerPort = bound
        } catch {
            isWebServerRunning = false
            webServerPort = nil
            await engine.logHub.log(
                source: "web",
                level: .error,
                message: "Failed to start Web Dashboard on port \(port): \(error.localizedDescription)"
            )
            showBanner("Web Dashboard failed to bind port \(port): \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Backup & Restore

    func exportBackup(includeSecrets: Bool) {
        let panel = NSSavePanel()
        panel.title = "Export Atrium Hub Backup"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Atrium-Backup-\(Self.dateStamp()).zip"

        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                let summary = try await engine.exportBackup(to: destinationURL, includeSecrets: includeSecrets)
                let secretsNote = summary.manifest.includesSecrets ? "including secrets" : "without secrets"
                showBanner("Exported backup to \(destinationURL.lastPathComponent) (\(secretsNote)).", isError: false)
            } catch {
                showBanner("Backup failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func restoreBackup() {
        let panel = NSOpenPanel()
        panel.title = "Restore Atrium Hub Backup"
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let archiveURL = panel.url else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restore Atrium Backup?"
        alert.informativeText = "Restoring \"\(archiveURL.lastPathComponent)\" will replace your current hub configuration, accessory IDs, and HomeKit pairings, then restart Atrium Hub."
        alert.addButton(withTitle: "Restore & Restart")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            isBusy = true
            defer { isBusy = false }
            do {
                let summary = try await engine.restoreBackup(from: archiveURL)
                await refreshSnapshot()
                showBanner("Restored backup for '\(summary.manifest.hubName)' and restarted Atrium Hub.", isError: false)
            } catch {
                showBanner("Restore failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Logs & Folders

    func clearLogs() {
        Task {
            await engine.logHub.clear()
            await refreshSnapshot()
        }
    }

    func exportLogs() {
        let panel = NSSavePanel()
        panel.title = "Export Atrium Logs"
        panel.allowedContentTypes = [.log, .plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Atrium-Logs-\(Self.dateStamp()).log"

        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        Task {
            let text = await engine.logHub.exportLogsText(includeDiskHistory: true)
            do {
                try text.write(to: destinationURL, atomically: true, encoding: .utf8)
                showBanner("Exported logs to \(destinationURL.lastPathComponent).", isError: false)
            } catch {
                showBanner("Log export failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func revealExternalPluginsFolder() {
        let dir = engine.paths.externalPluginsDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(dir)
    }

    func revealDataFolder() {
        let dir = engine.paths.baseDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(dir)
    }

    func revealLogsFolder() {
        let dir = engine.paths.logsDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(dir)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            showBanner("Launch at Login requires running Atrium from /Applications/Atrium.app.", isError: true)
            refreshLaunchAtLoginStatus()
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func showBanner(_ message: String, isError: Bool) {
        bannerMessage = message
        bannerIsError = isError
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, let self else { break }
                await self.refreshSnapshot()
            }
        }
    }

    private func startDaemonPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.0))
                guard !Task.isCancelled, let self else { break }
                await self.refreshDaemonStatus()
            }
        }
    }

    private static func dateStamp() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd-HHmm"
        return fmt.string(from: Date())
    }
}
