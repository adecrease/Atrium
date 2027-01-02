import Foundation

/// Canonical on-disk directory layout for Atrium (`~/Library/Application Support/Atrium/` by default).
public struct AtriumPaths: Sendable, Equatable {
    public let baseDirectory: URL
    private let explicitLogsDirectory: URL?

    public init(baseDirectory: URL = Self.defaultBaseDirectory(), logsDirectory: URL? = nil) {
        self.baseDirectory = baseDirectory
        self.explicitLogsDirectory = logsDirectory
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Atrium", isDirectory: true)
    }

    public var configFileURL: URL {
        baseDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public var accessoryMapFileURL: URL {
        baseDirectory.appendingPathComponent("accessory-map.json", isDirectory: false)
    }

    public var pairingsDirectoryURL: URL {
        baseDirectory.appendingPathComponent("pairings", isDirectory: true)
    }

    public var externalPluginsDirectoryURL: URL {
        baseDirectory.appendingPathComponent("plugins", isDirectory: true)
    }

    public var pluginDataDirectoryURL: URL {
        baseDirectory.appendingPathComponent("plugin-data", isDirectory: true)
    }

    public var runDirectoryURL: URL {
        baseDirectory.appendingPathComponent("run", isDirectory: true)
    }

    public var daemonStateFileURL: URL {
        runDirectoryURL.appendingPathComponent("atrium-daemon.json", isDirectory: false)
    }

    public var fallbackSecretsFileURL: URL {
        baseDirectory.appendingPathComponent("secrets.json", isDirectory: false)
    }

    /// Rolling disk log directory (`~/Library/Logs/Atrium/` for the default install, or `<baseDirectory>/logs/` for isolated test paths).
    public var logsDirectoryURL: URL {
        if let explicitLogsDirectory {
            return explicitLogsDirectory
        }
        if baseDirectory.standardizedFileURL == Self.defaultBaseDirectory().standardizedFileURL {
            let libraryLogs = FileManager.default.urls(
                for: .libraryDirectory,
                in: .userDomainMask
            ).first?.appendingPathComponent("Logs/Atrium", isDirectory: true)
            if let libraryLogs {
                return libraryLogs
            }
        }
        return baseDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    public var currentLogFileURL: URL {
        logsDirectoryURL.appendingPathComponent("atrium.log", isDirectory: false)
    }

    public func pairingFileURL(forKey key: String) -> URL {
        let safeKey = key
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return pairingsDirectoryURL.appendingPathComponent("\(safeKey).json", isDirectory: false)
    }

    public func pluginDataDirectory(forPluginID id: String) -> URL {
        let safeID = id
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return pluginDataDirectoryURL.appendingPathComponent(safeID, isDirectory: true)
    }

    public func ensureBaseDirectories() throws {
        let fm = FileManager.default
        for dir in [baseDirectory, pairingsDirectoryURL, externalPluginsDirectoryURL, pluginDataDirectoryURL, runDirectoryURL, logsDirectoryURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}
