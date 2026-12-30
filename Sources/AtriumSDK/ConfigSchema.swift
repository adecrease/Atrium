import Foundation

/// Selectable option for a `.select` config field.
public struct ConfigSelectOption: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { value }
    public let value: String
    public let label: String

    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }
}

/// Input widget / validation kind for a declarative plugin configuration field.
public enum ConfigFieldKind: Sendable, Codable, Equatable, Hashable {
    case string
    case secret
    case host
    case integer(min: Int? = nil, max: Int? = nil)
    case boolean
    case select(options: [ConfigSelectOption])
}

/// A single field in a plugin's declarative configuration schema, automatically rendered by AtriumApp.
public struct ConfigField: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { key }
    public let key: String
    public let label: String
    public let kind: ConfigFieldKind
    public let placeholder: String?
    public let helpText: String?
    public let isRequired: Bool
    public let defaultValue: JSONValue?
    /// Optional logical section title used by AtriumApp to group related fields into collapsible sections.
    public let section: String?

    public init(
        key: String,
        label: String,
        kind: ConfigFieldKind,
        placeholder: String? = nil,
        helpText: String? = nil,
        isRequired: Bool = false,
        defaultValue: JSONValue? = nil,
        section: String? = nil
    ) {
        self.key = key
        self.label = label
        self.kind = kind
        self.placeholder = placeholder
        self.helpText = helpText
        self.isRequired = isRequired
        self.defaultValue = defaultValue
        self.section = section
    }
}

/// Declarative schema describing a plugin's configurable settings.
public struct PluginConfigSchema: Sendable, Codable, Equatable, Hashable {
    public let fields: [ConfigField]

    public init(fields: [ConfigField] = []) {
        self.fields = fields
    }

    public static let empty = PluginConfigSchema(fields: [])
}

/// Declarative action button exposed by a plugin in the Atrium Dashboard (e.g. "Test Connection", "Refresh Devices").
public struct PluginActionDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let symbol: String?
    public let isDestructive: Bool

    public init(
        id: String,
        title: String,
        symbol: String? = nil,
        isDestructive: Bool = false
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.isDestructive = isDestructive
    }
}

/// Result returned when invoking a plugin action.
public struct PluginActionResult: Sendable, Codable, Equatable {
    public let ok: Bool
    public let message: String
    public let data: JSONValue?

    public init(ok: Bool, message: String, data: JSONValue? = nil) {
        self.ok = ok
        self.message = message
        self.data = data
    }

    public static func success(_ message: String, data: JSONValue? = nil) -> PluginActionResult {
        PluginActionResult(ok: true, message: message, data: data)
    }

    public static func failure(_ message: String, data: JSONValue? = nil) -> PluginActionResult {
        PluginActionResult(ok: false, message: message, data: data)
    }
}
