import Foundation

/// Execution model for a registered Atrium plugin.
public enum PluginRuntimeKind: String, Sendable, Codable, Equatable {
    case inProcess
    case externalIPC
}

/// Operational health of a plugin displayed in the Atrium Dashboard & Menu Bar.
public enum PluginHealthState: Sendable, Codable, Equatable {
    case disabled
    case stopped
    case starting
    case running
    case degraded(String)
    case error(String)

    public var label: String {
        switch self {
        case .disabled: return "Disabled"
        case .stopped: return "Stopped"
        case .starting: return "Starting"
        case .running: return "Running"
        case .degraded(let msg): return "Degraded: \(msg)"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    public var isHealthy: Bool {
        if case .running = self { return true }
        return false
    }
}

public enum PluginLogLevel: String, Sendable, Codable, Equatable, CaseIterable, Comparable {
    case debug
    case info
    case warning
    case error

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: PluginLogLevel, rhs: PluginLogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Static metadata describing an Atrium plugin (in-process or external `manifest.json`).
public struct PluginManifest: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let summary: String
    public let author: String
    public let iconSymbol: String
    public let runtimeKind: PluginRuntimeKind
    public let configSchema: PluginConfigSchema
    public let actions: [PluginActionDescriptor]

    public init(
        id: String,
        name: String,
        version: String,
        summary: String,
        author: String = "Atrium",
        iconSymbol: String = "puzzlepiece.extension",
        runtimeKind: PluginRuntimeKind = .inProcess,
        configSchema: PluginConfigSchema = .empty,
        actions: [PluginActionDescriptor] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.author = author
        self.iconSymbol = iconSymbol
        self.runtimeKind = runtimeKind
        self.configSchema = configSchema
        self.actions = actions
    }
}

/// Optional per-device control exposed by a plugin in the Atrium Dashboard (e.g., toggle enable, channel picker, action button).
public enum PluginDeviceControl: Sendable, Codable, Equatable, Identifiable {
    case toggle(id: String, label: String, isOn: Bool, actionID: String, payloadKey: String)
    case picker(id: String, label: String, selection: String, options: [ConfigSelectOption], actionID: String, payloadKey: String)
    case button(id: String, label: String, symbol: String?, actionID: String)

    public var id: String {
        switch self {
        case .toggle(let id, _, _, _, _): return id
        case .picker(let id, _, _, _, _, _): return id
        case .button(let id, _, _, _): return id
        }
    }
}

/// Structured summary of a plugin-managed device (e.g. a discovered UniFi Protect camera, enabled or disabled)
/// rendered cleanly by the generic Atrium Dashboard without hardcoding plugin types into the UI.
public struct PluginDeviceSummary: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let iconSymbol: String
    public let statusLabel: String
    public let isHealthy: Bool
    public let isExposedToHomeKit: Bool
    public let metrics: [String: String]
    public let controls: [PluginDeviceControl]
    public let lastError: String?

    public init(
        id: String,
        name: String,
        subtitle: String,
        iconSymbol: String = "square.stack.3d.up",
        statusLabel: String,
        isHealthy: Bool = true,
        isExposedToHomeKit: Bool = false,
        metrics: [String: String] = [:],
        controls: [PluginDeviceControl] = [],
        lastError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.iconSymbol = iconSymbol
        self.statusLabel = statusLabel
        self.isHealthy = isHealthy
        self.isExposedToHomeKit = isExposedToHomeKit
        self.metrics = metrics
        self.controls = controls
        self.lastError = lastError
    }
}

/// Callback invoked when Apple Home writes a new value to a characteristic owned by a plugin.
public typealias AccessoryWriteHandler = @Sendable (
    _ accessoryID: String,
    _ serviceID: String,
    _ characteristic: CharacteristicKind,
    _ value: CharacteristicValue
) async throws -> CharacteristicValue?

/// Optional callback invoked when Apple Home explicitly reads a characteristic (`GET /characteristics`).
public typealias AccessoryReadHandler = @Sendable (
    _ accessoryID: String,
    _ serviceID: String,
    _ characteristic: CharacteristicKind
) async throws -> CharacteristicValue?

/// Host capabilities injected into every Atrium plugin (both in-process and external IPC adapters).
public protocol PluginContext: Sendable {
    var pluginID: String { get }

    /// Registers or updates a general HomeKit accessory (main bridge, child bridge, or standalone).
    func registerAccessory(
        _ descriptor: AccessoryDescriptor,
        onWrite: AccessoryWriteHandler?,
        onRead: AccessoryReadHandler?
    ) async throws

    /// Registers a standalone HomeKit Camera / Doorbell / HKSV / Two-Way Audio accessory backed by `AtriumMedia`.
    func registerCameraAccessory(_ descriptor: CameraAccessoryDescriptor) async throws -> any CameraAccessoryHandle

    /// Unregisters an accessory previously registered by this plugin.
    func unregisterAccessory(id: String) async

    /// Pushes an updated characteristic value into HAP and notifies subscribed Apple Home controllers.
    func updateCharacteristic(
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue,
        forceNotify: Bool
    ) async

    /// Registers a standalone Matter 1.4 Robotic Vacuum Cleaner node (`0x0074`).
    func registerMatterRVC(
        _ descriptor: MatterRVCDescriptor,
        onCommand: MatterRVCCommandHandler?
    ) async throws

    /// Pushes an updated live state to a registered Matter Robotic Vacuum Cleaner node.
    func updateMatterRVCState(id: String, state: MatterRVCStateSnapshot) async

    /// Unregisters a previously registered Matter Robotic Vacuum Cleaner node.
    func unregisterMatterRVC(id: String) async

    /// Loads a secret scoped to this plugin (backed by macOS Keychain).
    func loadSecret(key: String) async throws -> String?

    /// Saves a secret scoped to this plugin (backed by macOS Keychain).
    func saveSecret(_ value: String, key: String) async throws

    /// Deletes a secret scoped to this plugin.
    func deleteSecret(key: String) async throws

    /// Returns a writable per-plugin data directory (`~/Library/Application Support/Atrium/plugin-data/<id>/`).
    func storageDirectoryURL() async throws -> URL

    /// Persists updated non-secret config fields for this plugin (e.g. pinned TLS fingerprint or discovered device preferences).
    func persistConfig(_ config: [String: JSONValue]) async throws

    /// Reports the plugin's operational health and status detail to the Atrium Dashboard.
    func publishStatus(_ state: PluginHealthState, detail: String?) async

    /// Publishes rich per-device summaries (discovered devices, stream metrics, interactive controls) for the Dashboard.
    func publishDevices(_ devices: [PluginDeviceSummary]) async

    /// Emits a structured log message captured by `OSLog` and the Dashboard's Live Logs viewer.
    func log(_ level: PluginLogLevel, _ message: String) async
}

public extension PluginContext {
    func updateCharacteristic(
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async {
        await updateCharacteristic(
            accessoryID: accessoryID,
            serviceID: serviceID,
            characteristic: characteristic,
            value: value,
            forceNotify: false
        )
    }

    func registerAccessory(
        _ descriptor: AccessoryDescriptor,
        onWrite: AccessoryWriteHandler? = nil
    ) async throws {
        try await registerAccessory(descriptor, onWrite: onWrite, onRead: nil)
    }

    func registerMatterRVC(
        _ descriptor: MatterRVCDescriptor,
        onCommand: MatterRVCCommandHandler? = nil
    ) async throws {}

    func updateMatterRVCState(id: String, state: MatterRVCStateSnapshot) async {}

    func unregisterMatterRVC(id: String) async {}
}

/// Core protocol conformed to by every Atrium plugin (both native Swift plugins and external IPC adapters).
public protocol AtriumPlugin: Sendable {
    var manifest: PluginManifest { get }

    /// Starts the plugin with its persisted non-secret config and scoped `PluginContext`.
    func start(context: any PluginContext, config: [String: JSONValue]) async throws

    /// Stops all background tasks, network connections, and releases resources.
    func stop() async

    /// Applies updated configuration (default restarts the plugin cleanly if not overridden).
    func reconfigure(config: [String: JSONValue]) async throws

    /// Handles a network path restoration (e.g. Mac wake from sleep or LAN reconnect).
    func handleNetworkRestored() async

    /// Executes a declarative action triggered by the Dashboard or CLI.
    func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult
}

public extension AtriumPlugin {
    func handleNetworkRestored() async {}

    func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        .failure("Unsupported action '\(actionID)' on plugin '\(manifest.id)'.")
    }
}
