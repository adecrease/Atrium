import AtriumSDK
import Foundation

// MARK: - Official Google SDM Configuration & OAuth Types

/// Official Google Device Access / Smart Device Management (SDM) OAuth 2.0 credentials.
public struct NestSDMCredentials: Sendable, Equatable {
    public let projectID: String
    public let clientID: String
    public let clientSecret: String
    public let refreshToken: String?
    public let authorizationCode: String?
    public let redirectURI: String
    public let pubsubSubscription: String?

    public init(
        projectID: String,
        clientID: String,
        clientSecret: String,
        refreshToken: String? = nil,
        authorizationCode: String? = nil,
        redirectURI: String = "https://www.google.com",
        pubsubSubscription: String? = nil
    ) {
        self.projectID = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRefresh = refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.refreshToken = (trimmedRefresh?.isEmpty == false) ? trimmedRefresh : nil
        let trimmedCode = authorizationCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorizationCode = (trimmedCode?.isEmpty == false) ? trimmedCode : nil
        let trimmedRedirect = redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)
        self.redirectURI = trimmedRedirect.isEmpty ? "https://www.google.com" : trimmedRedirect
        let trimmedSub = pubsubSubscription?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pubsubSubscription = (trimmedSub?.isEmpty == false) ? trimmedSub : nil
    }

    public var hasCoreProjectCredentials: Bool {
        !projectID.isEmpty && !clientID.isEmpty && !clientSecret.isEmpty
    }

    public var hasTokenOrCode: Bool {
        refreshToken != nil || authorizationCode != nil
    }

    public var isReadyToAuthenticate: Bool {
        hasCoreProjectCredentials && hasTokenOrCode
    }

    /// Builds the official Google Partner Connections Manager (PCM) OAuth authorization URL.
    public func partnerConnectionsAuthURL() -> URL? {
        guard !projectID.isEmpty, !clientID.isEmpty else { return nil }
        var components = URLComponents(string: "https://nestservices.google.com/partnerconnections/\(projectID)/auth")
        var scopes = ["https://www.googleapis.com/auth/sdm.service"]
        if pubsubSubscription != nil {
            scopes.append("https://www.googleapis.com/auth/pubsub")
        }
        components?.queryItems = [
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
        ]
        return components?.url
    }
}

public struct NestOAuthToken: Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    public func isExpired(marginSeconds: TimeInterval = 120, now: Date = Date()) -> Bool {
        now.addingTimeInterval(marginSeconds) >= expiresAt
    }
}

// MARK: - Thermostat Domain Models (SDM Trait Projections)

public enum NestTemperatureScale: String, Sendable, Codable, Equatable {
    case celsius = "CELSIUS"
    case fahrenheit = "FAHRENHEIT"

    /// HAP `TemperatureDisplayUnits`: `0` = Celsius, `1` = Fahrenheit.
    public var hapValue: Int {
        self == .fahrenheit ? 1 : 0
    }

    public init(hapValue: Int) {
        self = hapValue == 1 ? .fahrenheit : .celsius
    }

    public init(sdmString: String?) {
        switch (sdmString ?? "FAHRENHEIT").uppercased() {
        case "CELSIUS", "C": self = .celsius
        default: self = .fahrenheit
        }
    }

    public var minSetCelsius: Double {
        self == .fahrenheit ? 10.0 : 9.0
    }

    public var maxSetCelsius: Double {
        self == .fahrenheit ? 32.2 : 32.0
    }

    public var minReadCelsius: Double {
        self == .fahrenheit ? -17.8 : -20.0
    }

    public var maxReadCelsius: Double {
        self == .fahrenheit ? 71.1 : 60.0
    }

    public func format(_ celsius: Double) -> String {
        switch self {
        case .fahrenheit:
            let f = (celsius * 9.0 / 5.0) + 32.0
            return "\(Int(f.rounded()))°F"
        case .celsius:
            let rounded = (celsius * 2.0).rounded() / 2.0
            return String(format: "%.1f°C", rounded)
        }
    }
}

public enum NestHVACMode: String, Sendable, Codable, Equatable, CaseIterable {
    case off = "OFF"
    case heat = "HEAT"
    case cool = "COOL"
    case heatCool = "HEATCOOL"
    case eco = "MANUAL_ECO"

    public var displayLabel: String {
        switch self {
        case .off: return "Off"
        case .heat: return "Heat"
        case .cool: return "Cool"
        case .heatCool: return "Auto"
        case .eco: return "Eco"
        }
    }

    public init(sdmMode: String?) {
        switch (sdmMode ?? "OFF").uppercased() {
        case "HEAT": self = .heat
        case "COOL": self = .cool
        case "HEATCOOL": self = .heatCool
        case "MANUAL_ECO", "ECO": self = .eco
        default: self = .off
        }
    }
}

public enum NestHVACState: String, Sendable, Codable, Equatable {
    case off = "OFF"
    case heating = "HEATING"
    case cooling = "COOLING"

    /// HAP `CurrentHeatingCoolingState`: `0` = Off, `1` = Heat, `2` = Cool.
    public var hapValue: Int {
        switch self {
        case .off: return 0
        case .heating: return 1
        case .cooling: return 2
        }
    }

    public init(sdmStatus: String?) {
        switch (sdmStatus ?? "OFF").uppercased() {
        case "HEATING": self = .heating
        case "COOLING": self = .cooling
        default: self = .off
        }
    }
}

/// Official Google SDM `sdm.devices.types.THERMOSTAT` wire payload.
public struct SDMDevicePayload: Sendable, Codable, Equatable {
    public struct ParentRelation: Sendable, Codable, Equatable {
        public let parent: String?
        public let displayName: String?
    }

    public let name: String
    public let type: String
    public let traits: [String: [String: JSONValue]]?
    public let parentRelations: [ParentRelation]?

    public init(
        name: String,
        type: String,
        traits: [String: [String: JSONValue]]? = nil,
        parentRelations: [ParentRelation]? = nil
    ) {
        self.name = name
        self.type = type
        self.traits = traits
        self.parentRelations = parentRelations
    }
}

/// Strongly-typed Nest Thermostat model parsed from official Google SDM API traits.
public struct NestThermostat: Sendable, Equatable, Identifiable {
    public var id: String { deviceID }

    /// Full SDM resource name (`enterprises/{projectId}/devices/{deviceId}`).
    public let resourceName: String
    /// Short stable device ID (last path component of `resourceName`).
    public let deviceID: String
    public let name: String
    public let roomName: String?
    public let modelName: String

    public let isOnline: Bool
    public let availableModes: Set<NestHVACMode>
    public let canHeat: Bool
    public let canCool: Bool
    public let hasFan: Bool
    public let hasEcoMode: Bool

    public let currentTemperature: Double
    public let currentHumidity: Double

    /// Active thermostat mode (`OFF`, `HEAT`, `COOL`, `HEATCOOL`).
    public let thermostatMode: NestHVACMode
    /// Whether `ThermostatEco` is currently `MANUAL_ECO`.
    public let isEcoActive: Bool
    /// Active HVAC output state (`OFF`, `HEATING`, `COOLING`).
    public let hvacState: NestHVACState
    public let temperatureScale: NestTemperatureScale

    /// Active setpoint for `HEAT` or `HEATCOOL` lower threshold (Celsius).
    public let heatSetpointCelsius: Double?
    /// Active setpoint for `COOL` or `HEATCOOL` upper threshold (Celsius).
    public let coolSetpointCelsius: Double?
    /// Eco band lower heat threshold (Celsius).
    public let ecoHeatCelsius: Double?
    /// Eco band upper cool threshold (Celsius).
    public let ecoCoolCelsius: Double?

    /// Fan timer currently running (`timerMode == "ON"`).
    public let fanTimerActive: Bool
    /// Optional ISO-8601 expiry time for the fan timer.
    public let fanTimerTimeout: String?

    /// Effective mode taking `MANUAL_ECO` into account for UI & HomeKit projections.
    public var effectiveMode: NestHVACMode {
        isEcoActive ? .eco : thermostatMode
    }

    // MARK: - HomeKit Characteristic Projections

    /// HAP `TargetHeatingCoolingState`: `0` = Off, `1` = Heat, `2` = Cool, `3` = Auto.
    public var hapTargetHeatingCoolingState: Int {
        switch thermostatMode {
        case .off: return 0
        case .heat: return 1
        case .cool: return 2
        case .heatCool: return 3
        case .eco: return canHeat && canCool ? 3 : (canHeat ? 1 : (canCool ? 2 : 0))
        }
    }

    /// Valid HAP `TargetHeatingCoolingState` values based on `ThermostatMode.availableModes`.
    public var hapValidTargetModes: [Int] {
        var values: [Int] = [0]
        if canHeat { values.append(1) }
        if canCool { values.append(2) }
        if availableModes.contains(.heatCool) || (canHeat && canCool) { values.append(3) }
        return values
    }

    public var hapCurrentTemperature: Double {
        clampAndRound(currentTemperature, min: temperatureScale.minReadCelsius, max: temperatureScale.maxReadCelsius)
    }

    public var hapTargetTemperature: Double {
        let raw: Double
        if isEcoActive {
            switch thermostatMode {
            case .heat:
                raw = ecoHeatCelsius ?? heatSetpointCelsius ?? currentTemperature
            case .cool:
                raw = ecoCoolCelsius ?? coolSetpointCelsius ?? currentTemperature
            case .heatCool:
                if let low = ecoHeatCelsius, let high = ecoCoolCelsius {
                    raw = (low + high) / 2.0
                } else {
                    raw = currentTemperature
                }
            case .off, .eco:
                raw = currentTemperature
            }
        } else {
            switch thermostatMode {
            case .heat:
                raw = heatSetpointCelsius ?? currentTemperature
            case .cool:
                raw = coolSetpointCelsius ?? currentTemperature
            case .heatCool:
                if let low = heatSetpointCelsius, let high = coolSetpointCelsius {
                    raw = (low + high) / 2.0
                } else {
                    raw = heatSetpointCelsius ?? coolSetpointCelsius ?? currentTemperature
                }
            case .off, .eco:
                raw = currentTemperature
            }
        }
        return clampAndRound(raw, min: temperatureScale.minSetCelsius, max: temperatureScale.maxSetCelsius)
    }

    public var hapHeatingThresholdTemperature: Double {
        let raw: Double
        if isEcoActive {
            raw = ecoHeatCelsius ?? heatSetpointCelsius ?? 18.0
        } else {
            raw = heatSetpointCelsius ?? (coolSetpointCelsius.map { $0 - 2.0 }) ?? currentTemperature
        }
        return clampAndRound(raw, min: temperatureScale.minSetCelsius, max: temperatureScale.maxSetCelsius)
    }

    public var hapCoolingThresholdTemperature: Double {
        let raw: Double
        if isEcoActive {
            raw = ecoCoolCelsius ?? coolSetpointCelsius ?? 24.0
        } else {
            raw = coolSetpointCelsius ?? (heatSetpointCelsius.map { $0 + 2.0 }) ?? currentTemperature
        }
        return clampAndRound(raw, min: temperatureScale.minSetCelsius, max: temperatureScale.maxSetCelsius)
    }

    public var hapCurrentRelativeHumidity: Double {
        min(max(currentHumidity.rounded(), 0), 100)
    }

    public var statusSummary: String {
        if !isOnline { return "Offline" }
        if isEcoActive { return "Eco" }
        switch hvacState {
        case .heating: return "Heating"
        case .cooling: return "Cooling"
        case .off:
            return thermostatMode == .off ? "Off" : "Idle (\(thermostatMode.displayLabel))"
        }
    }

    public var formattedTargetSummary: String {
        if isEcoActive {
            if let low = ecoHeatCelsius, let high = ecoCoolCelsius {
                return "Eco \(temperatureScale.format(low))–\(temperatureScale.format(high))"
            } else if let low = ecoHeatCelsius {
                return "Eco ≥ \(temperatureScale.format(low))"
            } else if let high = ecoCoolCelsius {
                return "Eco ≤ \(temperatureScale.format(high))"
            }
            return "Eco"
        }
        switch thermostatMode {
        case .off:
            return "Off"
        case .heat:
            return temperatureScale.format(heatSetpointCelsius ?? currentTemperature)
        case .cool:
            return temperatureScale.format(coolSetpointCelsius ?? currentTemperature)
        case .heatCool:
            let low = heatSetpointCelsius ?? currentTemperature
            let high = coolSetpointCelsius ?? currentTemperature
            return "\(temperatureScale.format(low))–\(temperatureScale.format(high))"
        case .eco:
            return "Eco"
        }
    }

    private func clampAndRound(_ value: Double, min minVal: Double, max maxVal: Double) -> Double {
        let clamped = Swift.min(Swift.max(value, minVal), maxVal)
        return (clamped * 10.0).rounded() / 10.0
    }
}

// MARK: - SDM Trait State Store & Pub/Sub Event Merger

/// Maintains raw SDM device payloads, applies real-time Pub/Sub `resourceUpdate` trait deltas
/// and short-lived optimistic write overlays, and projects typed `NestThermostat` models.
public struct NestSDMStateStore: Sendable {
    public static let thermostatType = "sdm.devices.types.THERMOSTAT"

    private struct PendingTraitOverlay: Sendable {
        let resourceName: String
        let traitName: String
        let fields: [String: JSONValue]
        let expiresAt: Date
    }

    private var devicesByResourceName: [String: SDMDevicePayload] = [:]
    private var overlays: [PendingTraitOverlay] = []

    public init() {}

    /// Replaces the known thermostat inventory from `GET /v1/enterprises/{projectId}/devices`.
    public mutating func replaceDevices(_ payloads: [SDMDevicePayload]) {
        var next: [String: SDMDevicePayload] = [:]
        for dev in payloads where dev.type == Self.thermostatType {
            next[dev.name] = dev
        }
        devicesByResourceName = next
    }

    /// Merges a single device response or a Pub/Sub `resourceUpdate` partial trait map.
    @discardableResult
    public mutating func mergeTraits(
        resourceName: String,
        updatedTraits: [String: [String: JSONValue]]
    ) -> Bool {
        guard let existing = devicesByResourceName[resourceName] else { return false }
        var mergedTraits = existing.traits ?? [:]
        for (traitKey, incomingFields) in updatedTraits {
            var currentFields = mergedTraits[traitKey] ?? [:]
            for (k, v) in incomingFields {
                currentFields[k] = v
            }
            mergedTraits[traitKey] = currentFields
        }
        devicesByResourceName[resourceName] = SDMDevicePayload(
            name: existing.name,
            type: existing.type,
            traits: mergedTraits,
            parentRelations: existing.parentRelations
        )
        return true
    }

    /// Records a short-lived optimistic trait overlay so HomeKit sliders stay responsive while SDM settles.
    public mutating func recordOptimisticOverlay(
        resourceName: String,
        traitName: String,
        fields: [String: JSONValue],
        ttl: TimeInterval = 8.0,
        now: Date = Date()
    ) {
        overlays.removeAll { $0.expiresAt <= now }
        overlays.append(
            PendingTraitOverlay(
                resourceName: resourceName,
                traitName: traitName,
                fields: fields,
                expiresAt: now.addingTimeInterval(ttl)
            )
        )
    }

    public mutating func reset() {
        devicesByResourceName.removeAll()
        overlays.removeAll()
    }

    public func buildThermostats(now: Date = Date()) -> [NestThermostat] {
        var effectiveMap = devicesByResourceName
        for ov in overlays where ov.expiresAt > now {
            guard let dev = effectiveMap[ov.resourceName] else { continue }
            var traits = dev.traits ?? [:]
            var fields = traits[ov.traitName] ?? [:]
            for (k, v) in ov.fields {
                fields[k] = v
            }
            traits[ov.traitName] = fields
            effectiveMap[ov.resourceName] = SDMDevicePayload(
                name: dev.name,
                type: dev.type,
                traits: traits,
                parentRelations: dev.parentRelations
            )
        }

        return effectiveMap.values
            .map(Self.parseThermostat)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func shortDeviceID(from resourceName: String) -> String {
        if let last = resourceName.split(separator: "/").last {
            return String(last)
        }
        return resourceName
    }

    private static func parseThermostat(_ payload: SDMDevicePayload) -> NestThermostat {
        let traits = payload.traits ?? [:]
        let deviceID = shortDeviceID(from: payload.name)

        let info = traits["sdm.devices.traits.Info"]
        let connectivity = traits["sdm.devices.traits.Connectivity"]
        let temperature = traits["sdm.devices.traits.Temperature"]
        let humidity = traits["sdm.devices.traits.Humidity"]
        let settings = traits["sdm.devices.traits.Settings"]
        let modeTrait = traits["sdm.devices.traits.ThermostatMode"]
        let hvacTrait = traits["sdm.devices.traits.ThermostatHvac"]
        let setpointTrait = traits["sdm.devices.traits.ThermostatTemperatureSetpoint"]
        let ecoTrait = traits["sdm.devices.traits.ThermostatEco"]
        let fanTrait = traits["sdm.devices.traits.Fan"]

        let customName = info?["customName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let roomName = payload.parentRelations?.first?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName: String
        if let customName, !customName.isEmpty {
            baseName = customName
        } else if let roomName, !roomName.isEmpty {
            baseName = roomName
        } else {
            baseName = "Nest"
        }
        let displayName = baseName.lowercased().contains("thermostat") ? baseName : "\(baseName) Thermostat"

        let isOnline = (connectivity?["status"]?.stringValue?.uppercased() ?? "ONLINE") == "ONLINE"
        let currentTemp = temperature?["ambientTemperatureCelsius"]?.doubleValue ?? 20.0
        let currentHumidity = humidity?["ambientHumidityPercent"]?.doubleValue ?? 0.0
        let scale = NestTemperatureScale(sdmString: settings?["temperatureScale"]?.stringValue)

        let rawAvailableModes = modeTrait?["availableModes"]?.arrayValue?.compactMap(\.stringValue) ?? ["HEAT", "COOL", "HEATCOOL", "OFF"]
        let availableModes = Set(rawAvailableModes.map { NestHVACMode(sdmMode: $0) })
        let canHeat = availableModes.contains(.heat) || availableModes.contains(.heatCool)
        let canCool = availableModes.contains(.cool) || availableModes.contains(.heatCool)
        let thermostatMode = NestHVACMode(sdmMode: modeTrait?["mode"]?.stringValue)
        let hvacState = NestHVACState(sdmStatus: hvacTrait?["status"]?.stringValue)

        let heatSetpoint = setpointTrait?["heatCelsius"]?.doubleValue
        let coolSetpoint = setpointTrait?["coolCelsius"]?.doubleValue

        let ecoAvailable = ecoTrait?["availableModes"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let hasEcoMode = ecoTrait != nil && (ecoAvailable.isEmpty || ecoAvailable.contains("MANUAL_ECO"))
        let isEcoActive = (ecoTrait?["mode"]?.stringValue?.uppercased() == "MANUAL_ECO")
        let ecoHeat = ecoTrait?["heatCelsius"]?.doubleValue
        let ecoCool = ecoTrait?["coolCelsius"]?.doubleValue

        let hasFan = fanTrait != nil
        let fanActive = (fanTrait?["timerMode"]?.stringValue?.uppercased() == "ON")
        let fanTimeout = fanTrait?["timerTimeout"]?.stringValue

        return NestThermostat(
            resourceName: payload.name,
            deviceID: deviceID,
            name: displayName,
            roomName: roomName,
            modelName: "Google Nest Thermostat",
            isOnline: isOnline,
            availableModes: availableModes,
            canHeat: canHeat,
            canCool: canCool,
            hasFan: hasFan,
            hasEcoMode: hasEcoMode,
            currentTemperature: currentTemp,
            currentHumidity: currentHumidity,
            thermostatMode: thermostatMode,
            isEcoActive: isEcoActive,
            hvacState: hvacState,
            temperatureScale: scale,
            heatSetpointCelsius: heatSetpoint,
            coolSetpointCelsius: coolSetpoint,
            ecoHeatCelsius: ecoHeat,
            ecoCoolCelsius: ecoCool,
            fanTimerActive: fanActive,
            fanTimerTimeout: fanTimeout
        )
    }
}
