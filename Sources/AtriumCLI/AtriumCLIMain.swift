import AtriumCore
import AtriumIPC
import AtriumProtectPlugin
import AtriumSDK
import AtriumWeb
import Darwin
import Foundation
import os

@main
struct AtriumCLIMain {
    static let version = "0.1.0"

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let code = await run(args: args)
        if code != 0 {
            Foundation.exit(code)
        }
    }

    static func run(args: [String]) async -> Int32 {
        guard let cmd = args.first else {
            printUsage()
            return 0
        }

        switch cmd {
        case "-h", "--help", "help":
            printUsage()
            return 0
        case "-v", "--version", "version":
            print("atrium-cli \(version)")
            return 0
        case "paths":
            let paths = AtriumPaths()
            print("Data dir:    \(paths.baseDirectory.path)")
            print("Config file: \(paths.configFileURL.path)")
            print("Plugins dir: \(paths.externalPluginsDirectoryURL.path)")
            print("Pairings:    \(paths.pairingsDirectoryURL.path)")
            print("Daemon state:\(paths.daemonStateFileURL.path)")
            return 0
        case "plugins":
            let paths = AtriumPaths()
            print("Built-in in-process plugins:")
            let protect = AtriumProtectPlugin()
            print("  - \(protect.manifest.id) (\(protect.manifest.name) v\(protect.manifest.version))")
            let ext = ExternalPluginDiscovery.discover(in: paths.externalPluginsDirectoryURL)
            print("External JSON-RPC plugins in \(paths.externalPluginsDirectoryURL.path):")
            if ext.isEmpty {
                print("  (none)")
            } else {
                for item in ext {
                    print("  - \(item.fileManifest.id) (\(item.fileManifest.name) v\(item.fileManifest.version)) -> \(item.resolvedExecutableURL.path)")
                }
            }
            return 0
        case "daemon":
            let sub = args.dropFirst().first ?? "status"
            switch sub {
            case "status":
                return printDaemonStatus()
            default:
                fputs("Unknown daemon subcommand: \(sub)\nUse: atrium-cli daemon status\n", stderr)
                return 2
            }
        case "run":
            let subArgs = Array(args.dropFirst())
            let isDaemon = subArgs.contains("--daemon")
            let dataDir = optionValue("--data-dir", in: subArgs)
            let logsDir = optionValue("--logs-dir", in: subArgs)
            return await runHeadless(isDaemon: isDaemon, dataDir: dataDir, logsDir: logsDir)
        default:
            fputs("Unknown command: \(cmd)\n\n", stderr)
            printUsage()
            return 2
        }
    }

    private static func printDaemonStatus() -> Int32 {
        let paths = AtriumPaths()
        if let state = AtriumDaemonState.runningDaemon(paths: paths) {
            let mode = state.bindAllInterfaces ? "LAN/VPN" : "Localhost"
            print("Atrium daemon is RUNNING (pid=\(state.pid), webPort=\(state.webPort), web=\(state.webDashboardEnabled ? mode : "disabled"), started=\(state.startedAt.ISO8601Format()))")
            return 0
        } else {
            print("Atrium daemon is NOT running.")
            return 1
        }
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func runHeadless(isDaemon: Bool, dataDir: String?, logsDir: String?) async -> Int32 {
        let paths: AtriumPaths
        if let dataDir, !dataDir.isEmpty {
            let logsURL = logsDir.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            paths = AtriumPaths(
                baseDirectory: URL(fileURLWithPath: dataDir, isDirectory: true),
                logsDirectory: logsURL
            )
        } else {
            paths = AtriumPaths()
        }
        let myPID = getpid()

        if let existing = AtriumDaemonState.runningDaemon(paths: paths), existing.pid != myPID {
            fputs("Atrium daemon is already running (pid=\(existing.pid), webPort=\(existing.webPort)). Refusing duplicate launch.\n", stderr)
            return 1
        }

        let engine = AtriumEngine(paths: paths)
        let webCoordinator = DaemonWebCoordinator(engine: engine, paths: paths, pid: myPID)
        let webServer = AtriumWebServer(
            engine: engine,
            onWebConfigChanged: { enabled, port, bindAll in
                await webCoordinator.applyConfig(enabled: enabled, port: port, bindAll: bindAll)
            }
        )
        await webCoordinator.attach(webServer)

        await engine.registerPlugin(AtriumProtectPlugin())
        let extCount = await engine.discoverExternalPlugins()
        let modeLabel = isDaemon ? "system daemon" : "headless"
        print("Starting Atrium Hub (\(modeLabel), pid=\(myPID), 1 built-in plugin + \(extCount) external plugin(s))...")
        fflush(stdout)

        await engine.start()

        let snap = await engine.snapshot()
        await webCoordinator.applyConfig(
            enabled: snap.webDashboardEnabled,
            port: snap.webDashboardPort,
            bindAll: snap.webDashboardBindAllInterfaces
        )

        print("Hub '\(snap.hubName)' running with \(snap.bridges.count) HAP/Matter server(s):")
        for bridge in snap.bridges {
            print("  - \(bridge.name) [\(bridge.kind.rawValue)] port=\(bridge.port ?? 0) paired=\(bridge.isPaired)")
        }
        if !isDaemon {
            print("Press Ctrl-C to stop.")
        }
        fflush(stdout)

        let signalName = await waitForShutdownSignal()
        print("Received \(signalName); shutting down Atrium Hub cleanly...")
        fflush(stdout)

        await webCoordinator.stop()
        await engine.stop()
        AtriumDaemonState.remove(paths: paths, onlyIfOwnedBy: myPID)
        print("Atrium Hub stopped cleanly.")
        fflush(stdout)
        return 0
    }

    /// Suspends until `SIGTERM` or `SIGINT` is delivered by launchd or the terminal.
    private static func waitForShutdownSignal() async -> String {
        struct SignalHolder: @unchecked Sendable {
            var resumed = false
            var sources: [DispatchSourceSignal] = []
        }

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "dev.atrium.cli.signals")
            let holder = OSAllocatedUnfairLock(initialState: SignalHolder())

            let finish: @Sendable (String) -> Void = { name in
                let toCancel: [DispatchSourceSignal]? = holder.withLock { state in
                    guard !state.resumed else { return nil }
                    state.resumed = true
                    let active = state.sources
                    state.sources.removeAll()
                    return active
                }
                guard let toCancel else { return }
                for src in toCancel {
                    src.cancel()
                }
                continuation.resume(returning: name)
            }

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)

            let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
            term.setEventHandler { finish("SIGTERM") }

            let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            intr.setEventHandler { finish("SIGINT") }

            holder.withLock { state in
                state.sources = [term, intr]
            }
            term.resume()
            intr.resume()
        }
    }

    private static func printUsage() {
        print(
            """
            atrium-cli \(version) — Atrium HomeKit Hub & Hybrid Plugin Platform CLI

            USAGE:
              atrium-cli <command>

            COMMANDS:
              paths           Show Atrium data, config, and external plugins paths
              plugins         List built-in and discovered external JSON-RPC plugins
              run [--daemon]  Run Atrium Hub headlessly (with Web Dashboard & SIGTERM handling)
              daemon status   Check whether the Atrium background daemon is running
              version         Print version
              help            Show this help message
            """
        )
    }
}

private actor DaemonWebCoordinator {
    private let engine: AtriumEngine
    private let paths: AtriumPaths
    private let pid: Int32
    private var webServer: AtriumWebServer?

    init(engine: AtriumEngine, paths: AtriumPaths, pid: Int32) {
        self.engine = engine
        self.paths = paths
        self.pid = pid
    }

    func attach(_ server: AtriumWebServer) {
        self.webServer = server
    }

    func applyConfig(enabled: Bool, port: UInt16, bindAll: Bool) async {
        guard let webServer else { return }
        if !enabled {
            webServer.stop()
            let state = AtriumDaemonState(
                pid: pid,
                webPort: port,
                webDashboardEnabled: false,
                bindAllInterfaces: bindAll
            )
            try? state.save(to: paths)
            return
        }

        do {
            let bound = try await webServer.start(
                configuration: AtriumWebServer.Configuration(port: port, bindAllInterfaces: bindAll)
            )
            let state = AtriumDaemonState(
                pid: pid,
                webPort: bound,
                webDashboardEnabled: true,
                bindAllInterfaces: bindAll
            )
            try? state.save(to: paths)
        } catch {
            await engine.logHub.log(
                source: "web",
                level: .error,
                message: "Failed to start Web Dashboard on port \(port): \(error.localizedDescription)"
            )
            let state = AtriumDaemonState(
                pid: pid,
                webPort: port,
                webDashboardEnabled: false,
                bindAllInterfaces: bindAll
            )
            try? state.save(to: paths)
        }
    }

    func stop() {
        webServer?.stop()
    }
}
