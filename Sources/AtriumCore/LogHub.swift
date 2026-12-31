import AtriumSDK
import Foundation
import OSLog

/// A single structured log entry captured by Atrium for live inspection in the Dashboard and CLI.
public struct AtriumLogEntry: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let source: String
    public let level: PluginLogLevel
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        source: String,
        level: PluginLogLevel,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.level = level
        self.message = message
    }
}

/// Actor-isolated unified logging hub forwarding to `OSLog`, an in-memory ring buffer,
/// and an optional size-rotated on-disk log file (`~/Library/Logs/Atrium/atrium.log`).
public actor LogHub {
    private static let coreLogger = Logger(subsystem: "dev.atrium.Atrium", category: "core")
    private static let pluginLogger = Logger(subsystem: "dev.atrium.Atrium", category: "plugin")

    private let maxEntries: Int
    public nonisolated let logFileURL: URL?
    private let maxFileBytes: Int
    private let maxRotatedFiles: Int

    private var entries: [AtriumLogEntry] = []
    private var fileHandle: FileHandle?
    private var currentFileBytes: Int = 0

    public init(
        maxEntries: Int = 2000,
        fileURL: URL? = nil,
        maxFileBytes: Int = 5 * 1024 * 1024,
        maxRotatedFiles: Int = 3
    ) {
        self.maxEntries = max(50, maxEntries)
        self.logFileURL = fileURL
        self.maxFileBytes = max(16 * 1024, maxFileBytes)
        self.maxRotatedFiles = max(1, maxRotatedFiles)
    }

    deinit {
        try? fileHandle?.close()
    }

    public func log(source: String, level: PluginLogLevel, message: String) {
        let entry = AtriumLogEntry(source: source, level: level, message: message)
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }

        appendToDiskIfConfigured(entry)

        let logger = (source == "core" || source == "hap" || source == "ipc") ? Self.coreLogger : Self.pluginLogger
        let formatted = "[\(source)] \(message)"
        switch level {
        case .debug:
            logger.debug("\(formatted, privacy: .public)")
        case .info:
            logger.info("\(formatted, privacy: .public)")
        case .warning:
            logger.warning("\(formatted, privacy: .public)")
        case .error:
            logger.error("\(formatted, privacy: .public)")
        }
    }

    public func recentEntries(
        limit: Int = 300,
        source: String? = nil,
        minimumLevel: PluginLogLevel = .debug
    ) -> [AtriumLogEntry] {
        let filtered = entries.filter { entry in
            entry.level >= minimumLevel && (source == nil || entry.source == source)
        }
        if filtered.count <= limit {
            return filtered
        }
        return Array(filtered.suffix(limit))
    }

    /// Returns entries appended after the entry with the given `id` (used by SSE live log streaming).
    public func entries(after id: UUID?, limit: Int = 200) -> [AtriumLogEntry] {
        guard let id else {
            return Array(entries.suffix(limit))
        }
        guard let idx = entries.lastIndex(where: { $0.id == id }) else {
            return Array(entries.suffix(limit))
        }
        let nextIndex = entries.index(after: idx)
        guard nextIndex < entries.endIndex else { return [] }
        let slice = entries[nextIndex...]
        if slice.count <= limit {
            return Array(slice)
        }
        return Array(slice.suffix(limit))
    }

    /// Formats all in-memory log entries (or the on-disk log if present) for export.
    public func exportLogsText(includeDiskHistory: Bool = true) -> String {
        if includeDiskHistory,
           let fileURL = logFileURL,
           let diskText = try? String(contentsOf: fileURL, encoding: .utf8),
           !diskText.isEmpty
        {
            return diskText
        }
        return entries.map(Self.formatLine).joined(separator: "\n")
    }

    public func clear() {
        entries.removeAll()
    }

    // MARK: - Rolling Disk Log File

    private static func formatLine(_ entry: AtriumLogEntry) -> String {
        "[\(entry.timestamp.ISO8601Format())] [\(entry.level.rawValue.uppercased())] [\(entry.source)] \(entry.message)"
    }

    private func appendToDiskIfConfigured(_ entry: AtriumLogEntry) {
        guard let fileURL = logFileURL else { return }
        let line = Self.formatLine(entry) + "\n"
        guard let data = line.data(using: .utf8) else { return }

        if fileHandle == nil {
            openOrCreateLogFile(at: fileURL)
        }

        if currentFileBytes + data.count > maxFileBytes {
            rotateLogFiles(at: fileURL)
            openOrCreateLogFile(at: fileURL)
        }

        guard let handle = fileHandle else { return }
        do {
            try handle.write(contentsOf: data)
            currentFileBytes += data.count
        } catch {
            try? handle.close()
            fileHandle = nil
        }
    }

    private func openOrCreateLogFile(at fileURL: URL) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber
        {
            currentFileBytes = size.intValue
        } else {
            currentFileBytes = 0
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            self.fileHandle = handle
        }
    }

    private func rotateLogFiles(at fileURL: URL) {
        try? fileHandle?.close()
        fileHandle = nil
        currentFileBytes = 0

        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        let baseName = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension

        func rotatedURL(_ index: Int) -> URL {
            let name = ext.isEmpty ? "\(baseName).\(index)" : "\(baseName).\(index).\(ext)"
            return dir.appendingPathComponent(name, isDirectory: false)
        }

        let oldest = rotatedURL(maxRotatedFiles)
        try? fm.removeItem(at: oldest)

        if maxRotatedFiles > 1 {
            for idx in stride(from: maxRotatedFiles - 1, through: 1, by: -1) {
                let src = rotatedURL(idx)
                let dst = rotatedURL(idx + 1)
                if fm.fileExists(atPath: src.path) {
                    try? fm.moveItem(at: src, to: dst)
                }
            }
        }

        if fm.fileExists(atPath: fileURL.path) {
            try? fm.moveItem(at: fileURL, to: rotatedURL(1))
        }
    }
}
