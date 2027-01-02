import Darwin
import Foundation

/// Persisted runtime metadata written by headless `atrium-cli run --daemon` to
/// `<baseDirectory>/run/atrium-daemon.json` so `Atrium.app` and CLI diagnostics can detect
/// a running system LaunchDaemon and connect to it instead of binding duplicate HAP/Matter ports.
public struct AtriumDaemonState: Sendable, Codable, Equatable {
    public let pid: Int32
    public let webPort: UInt16
    public let webDashboardEnabled: Bool
    public let bindAllInterfaces: Bool
    public let startedAt: Date

    public init(
        pid: Int32 = getpid(),
        webPort: UInt16,
        webDashboardEnabled: Bool,
        bindAllInterfaces: Bool,
        startedAt: Date = Date()
    ) {
        self.pid = pid
        self.webPort = webPort
        self.webDashboardEnabled = webDashboardEnabled
        self.bindAllInterfaces = bindAllInterfaces
        self.startedAt = startedAt
    }

    /// Writes daemon runtime state atomically (`0644`, non-secret PID/port metadata) to `paths.daemonStateFileURL`
    /// so `Atrium.app` running as the logged-in user can detect a root-owned `LaunchDaemon`.
    public func save(to paths: AtriumPaths = AtriumPaths()) throws {
        try paths.ensureBaseDirectories()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let url = paths.daemonStateFileURL
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    /// Removes the daemon runtime state file if it belongs to `pid` (or unconditionally if `onlyIfOwnedBy` is nil).
    public static func remove(paths: AtriumPaths = AtriumPaths(), onlyIfOwnedBy pid: Int32? = nil) {
        let url = paths.daemonStateFileURL
        if let pid, let existing = load(from: paths), existing.pid != pid {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    /// Reads the daemon state file from disk without verifying process liveness.
    public static func load(from paths: AtriumPaths = AtriumPaths()) -> AtriumDaemonState? {
        let url = paths.daemonStateFileURL
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AtriumDaemonState.self, from: data)
    }

    /// Returns the active daemon state if a live `atrium-cli` process owns `atrium-daemon.json`.
    /// Stale files left behind after an unclean crash or power loss are ignored (and never block startup).
    public static func runningDaemon(paths: AtriumPaths = AtriumPaths()) -> AtriumDaemonState? {
        guard let state = load(from: paths), state.pid > 0 else { return nil }
        guard isLiveAtriumDaemonProcess(pid: state.pid) else { return nil }
        return state
    }

    /// Verifies that `pid` is currently alive and corresponds to an `atrium-cli` executable
    /// (protecting against PID reuse across reboots).
    public static func isLiveAtriumDaemonProcess(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) != 0 && errno != EPERM {
            return false
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else {
            // If proc_pidpath fails due to permissions (different user), trust kill(0) == 0 / EPERM.
            return errno == EPERM
        }
        let path = String(decoding: buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        return name == "atrium-cli" || name.contains("atrium")
    }
}
