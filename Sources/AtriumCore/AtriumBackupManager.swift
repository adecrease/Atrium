import Foundation

/// Metadata written into every Atrium backup archive (`backup-manifest.json`).
public struct AtriumBackupManifest: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let createdAt: Date
    public let hubName: String
    public let includesSecrets: Bool
    public let includedItems: [String]

    public init(
        version: Int = Self.currentVersion,
        createdAt: Date = Date(),
        hubName: String,
        includesSecrets: Bool,
        includedItems: [String]
    ) {
        self.version = version
        self.createdAt = createdAt
        self.hubName = hubName
        self.includesSecrets = includesSecrets
        self.includedItems = includedItems
    }
}

/// Summary returned after exporting or restoring an Atrium backup archive.
public struct AtriumBackupSummary: Sendable, Equatable {
    public let archiveURL: URL
    public let manifest: AtriumBackupManifest

    public init(archiveURL: URL, manifest: AtriumBackupManifest) {
        self.archiveURL = archiveURL
        self.manifest = manifest
    }
}

public enum AtriumBackupError: Error, Sendable, LocalizedError {
    case archiveToolFailed(String)
    case invalidArchive(String)

    public var errorDescription: String? {
        switch self {
        case .archiveToolFailed(let msg):
            return "Backup archive operation failed: \(msg)"
        case .invalidArchive(let msg):
            return "Invalid Atrium backup archive: \(msg)"
        }
    }
}

/// Creates and restores `.zip` backup archives of Atrium's hub configuration, stable HomeKit
/// accessory IDs, HomeKit pairings, plugin data, and (optionally) saved secrets.
public enum AtriumBackupManager {
    private static let manifestFileName = "backup-manifest.json"

    public static func exportBackup(
        from paths: AtriumPaths,
        hubName: String,
        to destinationURL: URL,
        includeSecrets: Bool = true
    ) throws -> AtriumBackupSummary {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("atrium-backup-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stagingDir) }

        var included: [String] = []

        func copyIfPresent(_ sourceURL: URL, relativeName: String) throws {
            guard fm.fileExists(atPath: sourceURL.path) else { return }
            let target = stagingDir.appendingPathComponent(relativeName)
            try fm.copyItem(at: sourceURL, to: target)
            included.append(relativeName)
        }

        try copyIfPresent(paths.configFileURL, relativeName: "config.json")
        try copyIfPresent(paths.accessoryMapFileURL, relativeName: "accessory-map.json")
        try copyIfPresent(paths.pairingsDirectoryURL, relativeName: "pairings")
        try copyIfPresent(paths.pluginDataDirectoryURL, relativeName: "plugin-data")

        var secretsIncluded = false
        if includeSecrets, fm.fileExists(atPath: paths.fallbackSecretsFileURL.path) {
            try copyIfPresent(paths.fallbackSecretsFileURL, relativeName: "secrets.json")
            secretsIncluded = true
        }

        let manifest = AtriumBackupManifest(
            hubName: hubName,
            includesSecrets: secretsIncluded,
            includedItems: included
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: stagingDir.appendingPathComponent(manifestFileName), options: .atomic)

        let parentDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        try runDitto(arguments: ["-c", "-k", "--sequesterRsrc", stagingDir.path, destinationURL.path])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)

        return AtriumBackupSummary(archiveURL: destinationURL, manifest: manifest)
    }

    public static func restoreBackup(
        from archiveURL: URL,
        to paths: AtriumPaths
    ) throws -> AtriumBackupSummary {
        let fm = FileManager.default
        guard fm.fileExists(atPath: archiveURL.path) else {
            throw AtriumBackupError.invalidArchive("Backup file does not exist.")
        }

        let extractDir = fm.temporaryDirectory
            .appendingPathComponent("atrium-backup-restore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: extractDir) }

        try runDitto(arguments: ["-x", "-k", archiveURL.path, extractDir.path])

        // Locate backup-manifest.json at root or one folder deep (if Finder re-zipped it)
        let payloadRoot: URL
        if fm.fileExists(atPath: extractDir.appendingPathComponent(manifestFileName).path) {
            payloadRoot = extractDir
        } else if let nested = try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: [.isDirectoryKey])
            .first(where: { fm.fileExists(atPath: $0.appendingPathComponent(manifestFileName).path) })
        {
            payloadRoot = nested
        } else {
            throw AtriumBackupError.invalidArchive("Missing \(manifestFileName). This does not appear to be an Atrium backup.")
        }

        let manifestData = try Data(contentsOf: payloadRoot.appendingPathComponent(manifestFileName))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: AtriumBackupManifest
        do {
            manifest = try decoder.decode(AtriumBackupManifest.self, from: manifestData)
        } catch {
            throw AtriumBackupError.invalidArchive("Corrupt \(manifestFileName): \(error.localizedDescription)")
        }

        try paths.ensureBaseDirectories()

        func replaceItem(relativeName: String, destination: URL, isDirectory: Bool) throws {
            let source = payloadRoot.appendingPathComponent(relativeName)
            guard fm.fileExists(atPath: source.path) else { return }
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: source, to: destination)
            let perms: Int = isDirectory ? 0o700 : 0o600
            try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: destination.path)
        }

        try replaceItem(relativeName: "config.json", destination: paths.configFileURL, isDirectory: false)
        try replaceItem(relativeName: "accessory-map.json", destination: paths.accessoryMapFileURL, isDirectory: false)
        try replaceItem(relativeName: "pairings", destination: paths.pairingsDirectoryURL, isDirectory: true)
        try replaceItem(relativeName: "plugin-data", destination: paths.pluginDataDirectoryURL, isDirectory: true)
        try replaceItem(relativeName: "secrets.json", destination: paths.fallbackSecretsFileURL, isDirectory: false)

        return AtriumBackupSummary(archiveURL: archiveURL, manifest: manifest)
    }

    private static func runDitto(arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = arguments

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice

        try proc.run()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
            throw AtriumBackupError.archiveToolFailed(errMsg)
        }
    }
}
