import AtriumSDK
import Foundation

/// On-disk `manifest.json` describing an out-of-process Atrium plugin located inside
/// `~/Library/Application Support/Atrium/plugins/<plugin-folder>/manifest.json`.
public struct ExternalPluginFileManifest: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let summary: String
    public let author: String?
    public let iconSymbol: String?
    /// Executable path (relative to the plugin folder or absolute path such as `/usr/bin/python3`).
    public let executable: String
    public let args: [String]?
    public let configSchema: PluginConfigSchema?
    public let actions: [PluginActionDescriptor]?

    public init(
        id: String,
        name: String,
        version: String,
        summary: String,
        author: String? = nil,
        iconSymbol: String? = nil,
        executable: String,
        args: [String]? = nil,
        configSchema: PluginConfigSchema? = nil,
        actions: [PluginActionDescriptor]? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.author = author
        self.iconSymbol = iconSymbol
        self.executable = executable
        self.args = args
        self.configSchema = configSchema
        self.actions = actions
    }

    public func toPluginManifest() -> PluginManifest {
        PluginManifest(
            id: id,
            name: name,
            version: version,
            summary: summary,
            author: author ?? "External",
            iconSymbol: iconSymbol ?? "terminal",
            runtimeKind: .externalIPC,
            configSchema: configSchema ?? .empty,
            actions: actions ?? []
        )
    }
}

/// Discovered external plugin package on disk.
public struct DiscoveredExternalPlugin: Sendable, Equatable {
    public let directoryURL: URL
    public let fileManifest: ExternalPluginFileManifest

    public var resolvedExecutableURL: URL {
        if fileManifest.executable.hasPrefix("/") {
            return URL(fileURLWithPath: fileManifest.executable)
        }
        return directoryURL.appendingPathComponent(fileManifest.executable)
    }

    public var resolvedArgs: [String] {
        (fileManifest.args ?? []).map { arg in
            arg.replacingOccurrences(of: "${PLUGIN_DIR}", with: directoryURL.path)
        }
    }

    public init(directoryURL: URL, fileManifest: ExternalPluginFileManifest) {
        self.directoryURL = directoryURL
        self.fileManifest = fileManifest
    }
}

/// Scans a directory (default `~/Library/Application Support/Atrium/plugins/`) for external plugin bundles.
public enum ExternalPluginDiscovery {
    public static func discover(in pluginsDirectory: URL) -> [DiscoveredExternalPlugin] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var found: [DiscoveredExternalPlugin] = []
        let decoder = JSONDecoder()

        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let manifestURL = child.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  let parsed = try? decoder.decode(ExternalPluginFileManifest.self, from: data)
            else {
                continue
            }
            found.append(DiscoveredExternalPlugin(directoryURL: child, fileManifest: parsed))
        }

        return found.sorted { $0.fileManifest.id < $1.fileManifest.id }
    }
}
