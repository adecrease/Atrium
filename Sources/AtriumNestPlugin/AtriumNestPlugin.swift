import AtriumSDK
import Foundation

/// Official Google Smart Device Management (SDM) API v1 plugin for Atrium.
///
/// Connects to Google Nest Thermostats (`sdm.devices.types.THERMOSTAT` — including Nest Learning
/// Thermostat Gen 1–3, Thermostat E, and Nest 2020) via official Google OAuth 2.0, SDM REST v1,
/// and optional Google Cloud Pub/Sub real-time event pull.
/// Designed to run out-of-process via `atrium-plugin-nest` (`AtriumExternalPluginRunner`).
public actor AtriumNestPlugin: AtriumPlugin {
    public nonisolated let manifest = PluginManifest(
        id: "dev.atrium.nest",
        name: "Google Nest (SDM)",
        version: "1.0.0",
        summary: "Official Google Smart Device Management (SDM) API for Nest Thermostats with OAuth 2.0, Auto range thresholds, humidity, fan, Eco mode, and optional Pub/Sub push.",
        author: "Atrium",
        iconSymbol: "thermometer.medium",
        runtimeKind: .inProcess,
        configSchema: PluginConfigSchema(fields: [
            ConfigField(
                key: "projectId",
                label: "Device Access Project ID",
                kind: .string,
                placeholder: "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
                helpText: "Project ID from Google Device Access Console (console.nest.google.com/device-access).",
                isRequired: true
            ),
            ConfigField(
                key: "clientId",
                label: "Google OAuth Client ID",
                kind: .string,
                placeholder: "1234567890-xxxx.apps.googleusercontent.com",
                helpText: "OAuth 2.0 Client ID from Google Cloud Console (set OAuth Consent Screen to 'In Production' so refresh tokens never expire after 7 days).",
                isRequired: true
            ),
            ConfigField(
                key: "clientSecret",
                label: "Google OAuth Client Secret",
                kind: .secret,
                placeholder: "GOCSPX-...",
                helpText: "OAuth 2.0 Client Secret paired with your Client ID.",
                isRequired: true
            ),
            ConfigField(
                key: "redirectUri",
                label: "OAuth Redirect URI",
                kind: .string,
                placeholder: "https://www.google.com",
                helpText: "Must match an Authorized Redirect URI on your Google Cloud OAuth client.",
                isRequired: false,
                defaultValue: .string("https://www.google.com")
            ),
            ConfigField(
                key: "authorizationCode",
                label: "One-Time Authorization Code",
                kind: .secret,
                placeholder: "4/0A... (from ?code= in redirect URL)",
                helpText: "Click 'Generate Google Auth URL', authorize your Nest home, and paste the ?code= value here. Atrium automatically exchanges it for a permanent Refresh Token.",
                isRequired: false
            ),
            ConfigField(
                key: "refreshToken",
                label: "OAuth Refresh Token",
                kind: .secret,
                placeholder: "1//0... (auto-saved when exchanging Authorization Code)",
                helpText: "Long-lived Google OAuth 2.0 refresh token. Populated automatically if you paste an Authorization Code above.",
                isRequired: false
            ),
            ConfigField(
                key: "pubsubSubscription",
                label: "Pub/Sub Subscription (Optional)",
                kind: .string,
                placeholder: "projects/my-gcp-project/subscriptions/atrium-nest-sub",
                helpText: "Optional Google Cloud Pub/Sub pull subscription for instant push updates (leave blank to use REST polling).",
                isRequired: false
            ),
            ConfigField(
                key: "pollIntervalSeconds",
                label: "REST Sync Interval (seconds)",
                kind: .integer(min: 10, max: 300),
                placeholder: "30",
                helpText: "How often to poll Google SDM REST API when Pub/Sub is not configured (default: 30s).",
                isRequired: false,
                defaultValue: .int(30)
            ),
            ConfigField(
                key: "fanDurationMinutes",
                label: "Fan Run Duration (minutes)",
                kind: .integer(min: 5, max: 720),
                placeholder: "15",
                helpText: "How long to run the HVAC fan when switched on from Apple Home (5–720 min).",
                isRequired: false,
                defaultValue: .int(15)
            ),
            ConfigField(
                key: "exposeFan",
                label: "Expose Fan Control",
                kind: .boolean,
                helpText: "Add a HomeKit Fan service for thermostats reporting the SDM Fan trait.",
                isRequired: false,
                defaultValue: .bool(true)
            ),
            ConfigField(
                key: "exposeEcoSwitch",
                label: "Expose Eco Mode Switch",
                kind: .boolean,
                helpText: "Add a HomeKit Switch service to toggle Nest Eco mode.",
                isRequired: false,
                defaultValue: .bool(true)
            ),
            ConfigField(
                key: "debugAPI",
                label: "Verbose SDM API Logging",
                kind: .boolean,
                isRequired: false,
                defaultValue: .bool(false)
            ),
        ]),
        actions: [
            PluginActionDescriptor(
                id: "buildAuthURL",
                title: "Generate Google Auth URL",
                symbol: "link.badge.plus"
            ),
            PluginActionDescriptor(
                id: "refresh",
                title: "Refresh Thermostats",
                symbol: "arrow.clockwise"
            ),
            PluginActionDescriptor(
                id: "reconnect",
                title: "Reconnect & Re-auth",
                symbol: "arrow.triangle.2.circlepath"
            ),
        ]
    )

    private struct ThermostatPreference: Sendable, Codable, Equatable {
        var isEnabled: Bool = true
    }

    private struct RegisteredStructureSignature: Equatable {
        let validModes: [Int]
        let hasFanService: Bool
        let hasEcoService: Bool
        let scale: NestTemperatureScale
        let name: String
    }

    private let customTransport: (any NestHTTPTransport)?
    private let writeDebounceDuration: Duration

    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var client: NestSDMClient?
    private var thermostats: [String: NestThermostat] = [:]
    private var registeredSignatures: [String: RegisteredStructureSignature] = [:]

    public init(
        transport: (any NestHTTPTransport)? = nil,
        writeDebounceDuration: Duration = .milliseconds(1000)
    ) {
        self.customTransport = transport
        self.writeDebounceDuration = writeDebounceDuration
    }

    // MARK: - AtriumPlugin Lifecycle

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        await connectSDM(context: context)
    }

    private func disconnectClientOnly() async {
        if let client {
            await client.stopMonitoring()
            self.client = nil
        }
    }

    public func stop() async {
        await disconnectClientOnly()
        if let context {
            for deviceID in registeredSignatures.keys {
                await context.unregisterAccessory(id: Self.accessoryID(for: deviceID))
            }
        }
        registeredSignatures.removeAll()
        thermostats.removeAll()
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        self.config = config
        guard let context else { return }
        await disconnectClientOnly()
        await connectSDM(context: context)
    }

    public func handleNetworkRestored() async {
        guard let context else { return }
        await context.log(.info, "Network restored; reconnecting Google Nest SDM client")
        await disconnectClientOnly()
        await connectSDM(context: context)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else {
            return .failure("Google Nest (SDM) plugin is not started.")
        }

        switch actionID {
        case "buildAuthURL":
            let creds = await loadCredentials(context: context)
            guard let authURL = creds.partnerConnectionsAuthURL() else {
                return .failure("Save your Device Access Project ID and Google OAuth Client ID first.")
            }
            await context.log(.info, "Google Nest Partner Connections Auth URL: \(authURL.absoluteString)")
            return .success(
                "Open in browser (also copied to Logs): \(authURL.absoluteString)",
                data: .object(["authURL": .string(authURL.absoluteString)])
            )

        case "refresh":
            guard let client else {
                await connectSDM(context: context)
                return .success("Connecting to Google Nest SDM...")
            }
            let updated = try await client.listThermostats()
            await handleThermostatUpdates(updated, context: context)
            return .success("Refreshed \(updated.count) Nest thermostat(s) via Google SDM.")

        case "reconnect":
            await disconnectClientOnly()
            await connectSDM(context: context)
            return .success("Reconnecting to Google Nest SDM...")

        case "setThermostatEnabled":
            guard let devID = payload["deviceId"]?.stringValue,
                  let enabled = payload["enabled"]?.boolValue
            else {
                return .failure("Missing thermostat deviceId or enabled flag.")
            }
            let rawID = Self.deviceID(fromAccessoryID: devID)
            var pref = loadPreference(deviceID: rawID)
            pref.isEnabled = enabled
            try await savePreference(pref, deviceID: rawID, context: context)

            if let thermostat = thermostats[rawID] {
                if enabled {
                    await syncAccessory(thermostat, context: context)
                } else {
                    await unregisterThermostat(rawID, context: context)
                }
            }
            await publishDeviceSummaries(context: context)
            return .success("\(thermostats[rawID]?.name ?? rawID) \(enabled ? "enabled" : "disabled") in HomeKit.")

        case "setThermostatMode":
            guard let client,
                  let devID = payload["deviceId"]?.stringValue,
                  let rawMode = payload["mode"]?.stringValue,
                  let mode = NestHVACMode(rawValue: rawMode)
            else {
                return .failure("Missing thermostat deviceId or valid HVAC mode.")
            }
            let rawID = Self.deviceID(fromAccessoryID: devID)
            try await client.setHVACMode(deviceID: rawID, mode: mode)
            return .success("Set \(thermostats[rawID]?.name ?? rawID) mode to \(mode.displayLabel).")

        default:
            return .failure("Unknown Nest plugin action '\(actionID)'.")
        }
    }

    // MARK: - Connection & Credentials

    private func loadCredentials(context: any PluginContext) async -> NestSDMCredentials {
        let projectID = config["projectId"]?.stringValue ?? ""
        let clientID = config["clientId"]?.stringValue ?? ""
        let clientSecret = (try? await context.loadSecret(key: "clientSecret")) ?? ""
        let refreshToken = try? await context.loadSecret(key: "refreshToken")
        let authCode = try? await context.loadSecret(key: "authorizationCode")
        let redirectURI = config["redirectUri"]?.stringValue ?? "https://www.google.com"
        let pubsubSub = config["pubsubSubscription"]?.stringValue

        return NestSDMCredentials(
            projectID: projectID,
            clientID: clientID,
            clientSecret: clientSecret,
            refreshToken: refreshToken,
            authorizationCode: authCode,
            redirectURI: redirectURI,
            pubsubSubscription: pubsubSub
        )
    }

    private func connectSDM(context: any PluginContext) async {
        let credentials = await loadCredentials(context: context)

        guard credentials.hasCoreProjectCredentials else {
            let hint = "Enter your Google Device Access Project ID, OAuth Client ID, and Client Secret, then Save & Apply."
            await context.publishStatus(.degraded(hint), detail: hint)
            await context.publishDevices([])
            return
        }

        guard credentials.hasTokenOrCode else {
            let hint = "Click 'Generate Google Auth URL', authorize your Nest home, paste the ?code= into Authorization Code, and Save & Apply."
            await context.publishStatus(.degraded(hint), detail: hint)
            await context.publishDevices([])
            return
        }

        let pollInterval = config["pollIntervalSeconds"]?.intValue ?? 30
        let debugAPI = config["debugAPI"]?.boolValue ?? false
        await context.publishStatus(.starting, detail: "Authenticating with Google Nest SDM...")

        let sdmClient = NestSDMClient(
            credentials: credentials,
            transport: customTransport ?? URLSessionNestHTTPTransport(),
            pollIntervalSeconds: pollInterval,
            debugLogging: debugAPI,
            writeDebounceDuration: writeDebounceDuration,
            onRefreshTokenAcquired: { newRefreshToken in
                try? await context.saveSecret(newRefreshToken, key: "refreshToken")
                try? await context.deleteSecret(key: "authorizationCode")
            },
            onLog: { level, msg in
                Task { await context.log(level, msg) }
            }
        )
        self.client = sdmClient

        await sdmClient.startMonitoring(
            onUpdate: { [weak self] list in
                Task { [weak self] in
                    await self?.handleThermostatUpdates(list, context: context)
                }
            },
            onError: { errorMsg in
                Task {
                    await context.publishStatus(.degraded(errorMsg), detail: errorMsg)
                }
            }
        )
    }

    // MARK: - State Sync & HomeKit Registration

    private func handleThermostatUpdates(_ list: [NestThermostat], context: any PluginContext) async {
        var latestByID: [String: NestThermostat] = [:]
        for item in list {
            latestByID[item.deviceID] = item
        }

        for existingID in Array(registeredSignatures.keys) where latestByID[existingID] == nil {
            await unregisterThermostat(existingID, context: context)
        }

        self.thermostats = latestByID

        for thermostat in list {
            if loadPreference(deviceID: thermostat.deviceID).isEnabled {
                await syncAccessory(thermostat, context: context)
            } else {
                await unregisterThermostat(thermostat.deviceID, context: context)
            }
        }

        let exposedCount = registeredSignatures.count
        let onlineCount = list.filter(\.isOnline).count
        let modeNote = (config["pubsubSubscription"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? "Pub/Sub + REST"
            : "SDM REST"
        let summary = list.isEmpty
            ? "Connected (\(modeNote)) • No thermostats found"
            : "Connected (\(modeNote)) • \(list.count) thermostat(s) (\(onlineCount) online, \(exposedCount) exposed)"
        await context.publishStatus(.running, detail: summary)
        await publishDeviceSummaries(context: context)
    }

    private func syncAccessory(_ t: NestThermostat, context: any PluginContext) async {
        let exposeFan = (config["exposeFan"]?.boolValue ?? true) && t.hasFan
        let exposeEco = (config["exposeEcoSwitch"]?.boolValue ?? true) && t.hasEcoMode
        let sig = RegisteredStructureSignature(
            validModes: t.hapValidTargetModes,
            hasFanService: exposeFan,
            hasEcoService: exposeEco,
            scale: t.temperatureScale,
            name: t.name
        )

        let accID = Self.accessoryID(for: t.deviceID)
        if registeredSignatures[t.deviceID] != sig {
            let descriptor = buildDescriptor(for: t, exposeFan: exposeFan, exposeEco: exposeEco)
            do {
                try await context.registerAccessory(
                    descriptor,
                    onWrite: { [weak self] _, serviceID, kind, value in
                        guard let self else { return nil }
                        return await self.handleHAPWrite(
                            deviceID: t.deviceID,
                            serviceID: serviceID,
                            characteristic: kind,
                            value: value
                        )
                    },
                    onRead: nil
                )
                registeredSignatures[t.deviceID] = sig
            } catch {
                await context.log(.error, "Failed to register thermostat '\(t.name)': \(error.localizedDescription)")
                return
            }
        }

        // Push live HomeKit characteristic values
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .currentHeatingCoolingState,
            value: .int(t.hvacState.hapValue),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .targetHeatingCoolingState,
            value: .int(t.hapTargetHeatingCoolingState),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .currentTemperature,
            value: .double(t.hapCurrentTemperature),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .targetTemperature,
            value: .double(t.hapTargetTemperature),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .coolingThresholdTemperature,
            value: .double(t.hapCoolingThresholdTemperature),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .heatingThresholdTemperature,
            value: .double(t.hapHeatingThresholdTemperature),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .temperatureDisplayUnits,
            value: .int(t.temperatureScale.hapValue),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .currentRelativeHumidity,
            value: .double(t.hapCurrentRelativeHumidity),
            forceNotify: false
        )
        await context.updateCharacteristic(
            accessoryID: accID,
            serviceID: "thermostat",
            characteristic: .statusActive,
            value: .bool(t.isOnline),
            forceNotify: false
        )

        if exposeFan {
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "fan",
                characteristic: .on,
                value: .bool(t.fanTimerActive),
                forceNotify: false
            )
        }
        if exposeEco {
            await context.updateCharacteristic(
                accessoryID: accID,
                serviceID: "eco",
                characteristic: .on,
                value: .bool(t.isEcoActive),
                forceNotify: false
            )
        }
    }

    private func unregisterThermostat(_ deviceID: String, context: any PluginContext) async {
        guard registeredSignatures.removeValue(forKey: deviceID) != nil else { return }
        await context.unregisterAccessory(id: Self.accessoryID(for: deviceID))
    }

    private func buildDescriptor(
        for t: NestThermostat,
        exposeFan: Bool,
        exposeEco: Bool
    ) -> AccessoryDescriptor {
        let scale = t.temperatureScale
        var services: [ServiceDescriptor] = [
            ServiceDescriptor(
                id: "thermostat",
                kind: .thermostat,
                displayName: t.name,
                isPrimary: true,
                characteristics: [
                    CharacteristicDescriptor(
                        kind: .currentHeatingCoolingState,
                        format: .uint8,
                        permissions: [.read, .events],
                        initialValue: .int(t.hvacState.hapValue),
                        minValue: 0,
                        maxValue: 2,
                        minStep: 1
                    ),
                    CharacteristicDescriptor(
                        kind: .targetHeatingCoolingState,
                        format: .uint8,
                        permissions: [.read, .write, .events],
                        initialValue: .int(t.hapTargetHeatingCoolingState),
                        minValue: 0,
                        maxValue: 3,
                        minStep: 1,
                        validValues: t.hapValidTargetModes
                    ),
                    CharacteristicDescriptor(
                        kind: .currentTemperature,
                        format: .float,
                        permissions: [.read, .events],
                        initialValue: .double(t.hapCurrentTemperature),
                        minValue: scale.minReadCelsius,
                        maxValue: scale.maxReadCelsius,
                        minStep: 0.1
                    ),
                    CharacteristicDescriptor(
                        kind: .targetTemperature,
                        format: .float,
                        permissions: [.read, .write, .events],
                        initialValue: .double(t.hapTargetTemperature),
                        minValue: scale.minSetCelsius,
                        maxValue: scale.maxSetCelsius,
                        minStep: 0.1
                    ),
                    CharacteristicDescriptor(
                        kind: .coolingThresholdTemperature,
                        format: .float,
                        permissions: [.read, .write, .events],
                        initialValue: .double(t.hapCoolingThresholdTemperature),
                        minValue: scale.minSetCelsius,
                        maxValue: scale.maxSetCelsius,
                        minStep: 0.1
                    ),
                    CharacteristicDescriptor(
                        kind: .heatingThresholdTemperature,
                        format: .float,
                        permissions: [.read, .write, .events],
                        initialValue: .double(t.hapHeatingThresholdTemperature),
                        minValue: scale.minSetCelsius,
                        maxValue: scale.maxSetCelsius,
                        minStep: 0.1
                    ),
                    CharacteristicDescriptor(
                        kind: .temperatureDisplayUnits,
                        format: .uint8,
                        permissions: [.read, .write, .events],
                        initialValue: .int(scale.hapValue),
                        minValue: 0,
                        maxValue: 1,
                        minStep: 1,
                        validValues: [0, 1]
                    ),
                    CharacteristicDescriptor(
                        kind: .currentRelativeHumidity,
                        format: .float,
                        permissions: [.read, .events],
                        initialValue: .double(t.hapCurrentRelativeHumidity),
                        minValue: 0,
                        maxValue: 100,
                        minStep: 1
                    ),
                    CharacteristicDescriptor(
                        kind: .statusActive,
                        format: .bool,
                        permissions: [.read, .events],
                        initialValue: .bool(t.isOnline)
                    ),
                ]
            ),
        ]

        if exposeFan {
            services.append(
                ServiceDescriptor(
                    id: "fan",
                    kind: .fan,
                    displayName: "\(t.name) Fan",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .on,
                            format: .bool,
                            permissions: [.read, .write, .events],
                            initialValue: .bool(t.fanTimerActive)
                        ),
                    ]
                )
            )
        }

        if exposeEco {
            services.append(
                ServiceDescriptor(
                    id: "eco",
                    kind: .switch,
                    displayName: "\(t.name) Eco Mode",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .on,
                            format: .bool,
                            permissions: [.read, .write, .events],
                            initialValue: .bool(t.isEcoActive)
                        ),
                    ]
                )
            )
        }

        return AccessoryDescriptor(
            id: Self.accessoryID(for: t.deviceID),
            name: t.name,
            manufacturer: "Google Nest",
            model: t.modelName,
            serialNumber: String(t.deviceID.prefix(64)),
            firmwareRevision: "1.0.0",
            category: .thermostat,
            exposure: .mainBridge,
            services: services
        )
    }

    // MARK: - Inbound HomeKit Characteristic Writes

    private func handleHAPWrite(
        deviceID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async -> CharacteristicValue? {
        guard let client, let context else { return nil }
        let fanMinutes = config["fanDurationMinutes"]?.intValue ?? 15

        do {
            switch (serviceID, characteristic) {
            case ("thermostat", .targetHeatingCoolingState):
                guard let raw = value.intValue else { return nil }
                let targetMode: NestHVACMode
                switch raw {
                case 1: targetMode = .heat
                case 2: targetMode = .cool
                case 3: targetMode = .heatCool
                default: targetMode = .off
                }
                if let current = thermostats[deviceID],
                   !current.isEcoActive,
                   current.hapTargetHeatingCoolingState == raw
                {
                    return value
                }
                await context.log(.info, "HomeKit -> Nest SDM '\(thermostats[deviceID]?.name ?? deviceID)' mode = \(targetMode.displayLabel)")
                try await client.setHVACMode(deviceID: deviceID, mode: targetMode)
                return value

            case ("thermostat", .targetTemperature):
                guard let celsius = value.doubleValue else { return nil }
                await context.log(.info, "HomeKit -> Nest SDM '\(thermostats[deviceID]?.name ?? deviceID)' target = \(String(format: "%.1f°C", celsius))")
                try await client.setTargetTemperature(deviceID: deviceID, celsius: celsius)
                return .double(celsius)

            case ("thermostat", .coolingThresholdTemperature):
                guard let celsius = value.doubleValue else { return nil }
                await context.log(.info, "HomeKit -> Nest SDM '\(thermostats[deviceID]?.name ?? deviceID)' cool threshold = \(String(format: "%.1f°C", celsius))")
                try await client.setCoolingThreshold(deviceID: deviceID, celsius: celsius)
                return .double(celsius)

            case ("thermostat", .heatingThresholdTemperature):
                guard let celsius = value.doubleValue else { return nil }
                await context.log(.info, "HomeKit -> Nest SDM '\(thermostats[deviceID]?.name ?? deviceID)' heat threshold = \(String(format: "%.1f°C", celsius))")
                try await client.setHeatingThreshold(deviceID: deviceID, celsius: celsius)
                return .double(celsius)

            case ("thermostat", .temperatureDisplayUnits):
                // Google SDM Settings.temperatureScale is read-only; return the device's scale cleanly.
                if let current = thermostats[deviceID] {
                    return .int(current.temperatureScale.hapValue)
                }
                return value

            case ("fan", .on):
                guard let active = value.boolValue else { return nil }
                await context.log(.info, "HomeKit -> Nest SDM '\(thermostats[deviceID]?.name ?? deviceID)' fan = \(active ? "On (\(fanMinutes)m)" : "Off")")
                try await client.setFanActive(deviceID: deviceID, active: active, durationMinutes: fanMinutes)
                return .bool(active)

            case ("eco", .on):
                guard let enabled = value.boolValue else { return nil }
                await context.log(.info, "HomeKit -> Nest SDM '\(thermostats[deviceID]?.name ?? deviceID)' eco = \(enabled ? "On" : "Off")")
                try await client.setEcoMode(deviceID: deviceID, enabled: enabled)
                return .bool(enabled)

            default:
                return nil
            }
        } catch {
            await context.log(.error, "Nest SDM write failed for \(deviceID) (\(serviceID).\(characteristic.canonicalName)): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Managed Devices UI Summaries

    private func publishDeviceSummaries(context: any PluginContext) async {
        let sorted = thermostats.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        let summaries: [PluginDeviceSummary] = sorted.map { t in
            let pref = loadPreference(deviceID: t.deviceID)
            let isExposed = registeredSignatures[t.deviceID] != nil

            var metrics: [String: String] = [
                "Current": t.temperatureScale.format(t.currentTemperature),
                "Target": t.formattedTargetSummary,
                "Humidity": "\(Int(t.hapCurrentRelativeHumidity))%",
            ]
            if t.hasFan {
                metrics["Fan"] = t.fanTimerActive ? "Running" : "Auto"
            }

            var modeOptions: [ConfigSelectOption] = [
                ConfigSelectOption(value: NestHVACMode.off.rawValue, label: "Off"),
            ]
            if t.canHeat {
                modeOptions.append(ConfigSelectOption(value: NestHVACMode.heat.rawValue, label: "Heat"))
            }
            if t.canCool {
                modeOptions.append(ConfigSelectOption(value: NestHVACMode.cool.rawValue, label: "Cool"))
            }
            if t.canHeat && t.canCool {
                modeOptions.append(ConfigSelectOption(value: NestHVACMode.heatCool.rawValue, label: "Auto"))
            }
            if t.hasEcoMode {
                modeOptions.append(ConfigSelectOption(value: NestHVACMode.eco.rawValue, label: "Eco"))
            }

            return PluginDeviceSummary(
                id: Self.accessoryID(for: t.deviceID),
                name: t.name,
                subtitle: "\(t.roomName ?? "Nest") • \(t.temperatureScale.format(t.currentTemperature)) → \(t.formattedTargetSummary) • \(Int(t.hapCurrentRelativeHumidity))% RH",
                iconSymbol: "thermometer.medium",
                statusLabel: t.statusSummary,
                isHealthy: t.isOnline,
                isExposedToHomeKit: isExposed,
                metrics: metrics,
                controls: [
                    .toggle(
                        id: "enable-\(t.deviceID)",
                        label: "Enable",
                        isOn: pref.isEnabled,
                        actionID: "setThermostatEnabled",
                        payloadKey: "enabled"
                    ),
                    .picker(
                        id: "mode-\(t.deviceID)",
                        label: "Mode",
                        selection: t.effectiveMode.rawValue,
                        options: modeOptions,
                        actionID: "setThermostatMode",
                        payloadKey: "mode"
                    ),
                ],
                lastError: t.isOnline ? nil : "Thermostat reported OFFLINE by Google SDM"
            )
        }

        await context.publishDevices(summaries)
    }

    // MARK: - Preferences & Helpers

    private func loadPreference(deviceID: String) -> ThermostatPreference {
        guard let all = config["thermostatPreferences"]?.objectValue,
              let obj = all[deviceID]?.objectValue
        else {
            return ThermostatPreference()
        }
        return ThermostatPreference(isEnabled: obj["isEnabled"]?.boolValue ?? true)
    }

    private func savePreference(
        _ pref: ThermostatPreference,
        deviceID: String,
        context: any PluginContext
    ) async throws {
        var all = config["thermostatPreferences"]?.objectValue ?? [:]
        all[deviceID] = .object(["isEnabled": .bool(pref.isEnabled)])
        config["thermostatPreferences"] = .object(all)
        try await context.persistConfig(config)
    }

    public static func accessoryID(for deviceID: String) -> String {
        "thermostat-\(deviceID)"
    }

    private static func deviceID(fromAccessoryID accessoryID: String) -> String {
        if accessoryID.hasPrefix("thermostat-") {
            return String(accessoryID.dropFirst("thermostat-".count))
        }
        return accessoryID
    }
}
