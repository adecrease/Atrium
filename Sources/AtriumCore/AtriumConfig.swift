import AtriumSDK
import Foundation

/// How a plugin exposes its bridged HomeKit accessories.
public enum PluginBridgeMode: String, Sendable, Codable, Equatable, CaseIterable {
    /// Bridged behind Atrium's default Main Hub Bridge (`main-bridge`).
    case mainBridge
    /// Bridged behind a dedicated per-plugin Child Bridge with its own HomeKit QR code.
    case childBridge

    public var displayName: String {
        switch self {
        case .mainBridge: return "Main Bridge (Atrium Hub)"
        case .childBridge: return "Child Bridge (Dedicated QR)"
        }
    }
}

/// Temperature display unit used in the Atrium Dashboard UI (HomeKit HAP always uses Celsius on the wire).
public enum TemperatureDisplayUnit: String, Sendable, Codable, Equatable, CaseIterable {
    case fahrenheit
    case celsius

    public var symbol: String {
        switch self {
        case .fahrenheit: return "°F"
        case .celsius: return "°C"
        }
    }

    public var displayName: String {
        switch self {
        case .fahrenheit: return "Fahrenheit (°F)"
        case .celsius: return "Celsius (°C)"
        }
    }

    public func format(celsius: Double, decimals: Int = 1) -> String {
        let value = self == .fahrenheit ? (celsius * 9.0 / 5.0 + 32.0) : celsius
        return String(format: "%.\(decimals)f%@", value, symbol)
    }
}

/// Persisted configuration for an individual installed plugin.
public struct PluginInstanceConfig: Sendable, Codable, Equatable {
    public var isEnabled: Bool
    /// Controls whether this plugin's bridged accessories share the Main Bridge or use a dedicated Child Bridge.
    public var bridgeMode: PluginBridgeMode
    /// Optional custom HomeKit display name when `bridgeMode == .childBridge`.
    public var childBridgeName: String?
    /// Optional fixed TCP port when `bridgeMode == .childBridge`; `nil` lets macOS pick an ephemeral port.
    public var childBridgePort: UInt16?
    /// Non-secret plugin settings matching the plugin's `ConfigSchema` (secrets live in Keychain/secret store).
    public var settings: [String: JSONValue]

    public init(
        isEnabled: Bool = true,
        bridgeMode: PluginBridgeMode = .mainBridge,
        childBridgeName: String? = nil,
        childBridgePort: UInt16? = nil,
        settings: [String: JSONValue] = [:]
    ) {
        self.isEnabled = isEnabled
        self.bridgeMode = bridgeMode
        self.childBridgeName = childBridgeName
        self.childBridgePort = childBridgePort
        self.settings = settings
    }

    enum CodingKeys: String, CodingKey {
        case isEnabled
        case bridgeMode
        case childBridgeName
        case childBridgePort
        case settings
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.bridgeMode = try container.decodeIfPresent(PluginBridgeMode.self, forKey: .bridgeMode) ?? .mainBridge
        self.childBridgeName = try container.decodeIfPresent(String.self, forKey: .childBridgeName)
        self.childBridgePort = try container.decodeIfPresent(UInt16.self, forKey: .childBridgePort)
        self.settings = try container.decodeIfPresent([String: JSONValue].self, forKey: .settings) ?? [:]
    }
}

/// Root persisted hub configuration (`~/Library/Application Support/Atrium/config.json`).
public struct AtriumConfig: Sendable, Codable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var hubName: String
    /// Optional fixed TCP port for the main Atrium HAP Bridge; `nil` lets macOS pick an ephemeral port.
    public var mainBridgePort: UInt16?
    /// Preferred temperature unit for displaying and adjusting temperatures in Atrium's UI.
    public var temperatureUnit: TemperatureDisplayUnit
    /// When true, Atrium holds a macOS `PreventUserIdleSystemSleep` assertion while running so
    /// HomeKit/Matter bridges and remote access stay reachable (display sleep is still allowed).
    public var preventSystemSleep: Bool
    /// Enables the built-in Web Dashboard HTTP/SSE server for remote browser access.
    public var webDashboardEnabled: Bool
    /// TCP port for the built-in Web Dashboard (default `8581`).
    public var webDashboardPort: UInt16
    /// When true, binds the Web Dashboard on all interfaces (`0.0.0.0`, LAN & VPN); when false, `127.0.0.1` only.
    public var webDashboardBindAllInterfaces: Bool
    /// Per-plugin configuration keyed by `plugin.manifest.id`.
    public var plugins: [String: PluginInstanceConfig]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        hubName: String = "Atrium Hub",
        mainBridgePort: UInt16? = nil,
        temperatureUnit: TemperatureDisplayUnit = .fahrenheit,
        preventSystemSleep: Bool = true,
        webDashboardEnabled: Bool = true,
        webDashboardPort: UInt16 = 8581,
        webDashboardBindAllInterfaces: Bool = true,
        plugins: [String: PluginInstanceConfig] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.hubName = hubName
        self.mainBridgePort = mainBridgePort
        self.temperatureUnit = temperatureUnit
        self.preventSystemSleep = preventSystemSleep
        self.webDashboardEnabled = webDashboardEnabled
        self.webDashboardPort = webDashboardPort
        self.webDashboardBindAllInterfaces = webDashboardBindAllInterfaces
        self.plugins = plugins
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case hubName
        case mainBridgePort
        case temperatureUnit
        case preventSystemSleep
        case webDashboardEnabled
        case webDashboardPort
        case webDashboardBindAllInterfaces
        case plugins
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.hubName = try container.decodeIfPresent(String.self, forKey: .hubName) ?? "Atrium Hub"
        self.mainBridgePort = try container.decodeIfPresent(UInt16.self, forKey: .mainBridgePort)
        self.temperatureUnit = try container.decodeIfPresent(TemperatureDisplayUnit.self, forKey: .temperatureUnit) ?? .fahrenheit
        self.preventSystemSleep = try container.decodeIfPresent(Bool.self, forKey: .preventSystemSleep) ?? true
        self.webDashboardEnabled = try container.decodeIfPresent(Bool.self, forKey: .webDashboardEnabled) ?? true
        self.webDashboardPort = try container.decodeIfPresent(UInt16.self, forKey: .webDashboardPort) ?? 8581
        self.webDashboardBindAllInterfaces = try container.decodeIfPresent(Bool.self, forKey: .webDashboardBindAllInterfaces) ?? true
        self.plugins = try container.decodeIfPresent([String: PluginInstanceConfig].self, forKey: .plugins) ?? [:]
    }

    public static let `default` = AtriumConfig()
}
