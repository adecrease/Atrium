import Foundation

public enum ConfigStoreError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedSchemaVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported Atrium config schema version: \(version) (max supported: \(AtriumConfig.currentSchemaVersion))."
        }
    }
}

/// Actor-isolated JSON store for `AtriumConfig` with atomic writes and owner-only (`0600`) permissions.
public actor ConfigStore {
    public nonisolated let fileURL: URL

    public init(fileURL: URL = AtriumPaths().configFileURL) {
        self.fileURL = fileURL
    }

    public func load() throws -> AtriumConfig {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .default
        }
        let data = try Data(contentsOf: fileURL)
        let config = try JSONDecoder().decode(AtriumConfig.self, from: data)
        guard config.schemaVersion <= AtriumConfig.currentSchemaVersion else {
            throw ConfigStoreError.unsupportedSchemaVersion(config.schemaVersion)
        }
        return config
    }

    public func save(_ config: AtriumConfig) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
