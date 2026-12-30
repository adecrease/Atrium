import AtriumCore
import AtriumIPC
import AtriumProtectPlugin
import AtriumSDK
import Foundation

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
        case "run":
            return await runHeadless()
        default:
            fputs("Unknown command: \(cmd)\n\n", stderr)
            printUsage()
            return 2
        }
    }

    private static func runHeadless() async -> Int32 {
        let engine = AtriumEngine()
        await engine.registerPlugin(AtriumProtectPlugin())
        let extCount = await engine.discoverExternalPlugins()
        print("Starting Atrium Hub headlessly (1 built-in plugin + \(extCount) external plugin(s))...")
        await engine.start()

        let snap = await engine.snapshot()
        print("Hub '\(snap.hubName)' running with \(snap.bridges.count) HAP server(s):")
        for bridge in snap.bridges {
            print("  - \(bridge.name) [\(bridge.kind.rawValue)] port=\(bridge.port ?? 0) code=\(bridge.setupCode ?? "—") paired=\(bridge.isPaired)")
        }
        print("Press Ctrl-C to stop.")

        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
        await engine.stop()
        return 0
    }

    private static func printUsage() {
        print(
            """
            atrium-cli \(version) — Atrium HomeKit Hub & Hybrid Plugin Platform CLI

            USAGE:
              atrium-cli <command>

            COMMANDS:
              paths     Show Atrium data, config, and external plugins paths
              plugins   List built-in and discovered external JSON-RPC plugins
              run       Run Atrium Hub headlessly in the terminal
              version   Print version
              help      Show this help message
            """
        )
    }
}
