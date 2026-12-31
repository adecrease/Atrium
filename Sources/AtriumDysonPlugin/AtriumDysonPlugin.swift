import AtriumSDK
import Foundation

/// Pure-Swift local-LAN Dyson Air Purifier / Fan / Hot+Cool plugin for Atrium
/// (Pure Cool 438*, HP7C / Hot+Cool 527*, Pure Cool Link 475, Hot+Cool Link 455, Humidify+Cool 358*, Big+Quiet 664).
///
/// Communicates 100% locally with each Dyson fan's built-in MQTT v3.1 broker (TCP port 1883) with
/// automatic Bonjour (`_dyson_mqtt._tcp`) LAN IP & topic-prefix discovery, plus both:
/// - **Option 1**: One-time MyDyson Email OTP importer (`appapi.cp.dyson.com`) to decrypt local MQTT passwords
/// - **Option 2**: Manual entry for existing local MQTT credentials (e.g. from Homebridge config)
public actor AtriumDysonPlugin: AtriumPlugin {
    public nonisolated let manifest = PluginManifest(
        id: "dev.atrium.dyson",
        name: "Dyson Air Purifiers",
        version: "1.0.0",
        summary: "Local MQTT control for Dyson Pure Cool & Hot+Cool (HP7C) fans with Air Purifier, Heater, Air Quality, Temp/Humidity, Night Mode, and 1-time MyDyson OTP import.",
        author: "Atrium",
        iconSymbol: "fan.fill",
        runtimeKind: .inProcess,
        configSchema: PluginConfigSchema(fields: [
            // HomeKit exposure options (shown first & expanded by default)
            ConfigField(
                key: "exposeHeater",
                label: "Expose Heater Control (Hot+Cool models)",
                kind: .boolean,
                helpText: "Adds a HomeKit Heater-Cooler service on Hot+Cool models (HP04, HP07, HP7C, HP09, HP02).",
                isRequired: false,
                defaultValue: .bool(true),
                section: "HomeKit Options"
            ),
            ConfigField(
                key: "exposeAirQualitySensor",
                label: "Expose Air Quality Sensor",
                kind: .boolean,
                helpText: "Expose PM2.5, PM10, VOC, NO₂, and overall Air Quality rating.",
                isRequired: false,
                defaultValue: .bool(true),
                section: "HomeKit Options"
            ),
            ConfigField(
                key: "exposeTempHumiditySensors",
                label: "Expose Temperature & Humidity Sensors",
                kind: .boolean,
                isRequired: false,
                defaultValue: .bool(true),
                section: "HomeKit Options"
            ),
            ConfigField(
                key: "exposeNightModeSwitch",
                label: "Expose Night Mode Switch",
                kind: .boolean,
                isRequired: false,
                defaultValue: .bool(true),
                section: "HomeKit Options"
            ),
            ConfigField(
                key: "exposeJetFocusSwitch",
                label: "Expose Front Airflow / Jet Focus Switch",
                kind: .boolean,
                isRequired: false,
                defaultValue: .bool(true),
                section: "HomeKit Options"
            ),
            ConfigField(
                key: "debugMQTT",
                label: "Verbose Dyson MQTT Logging",
                kind: .boolean,
                isRequired: false,
                defaultValue: .bool(false),
                section: "HomeKit Options"
            ),

            // Option 1: One-time MyDyson Cloud Email OTP importer
            ConfigField(
                key: "dysonEmail",
                label: "Email",
                kind: .string,
                placeholder: "you@example.com",
                helpText: "Optional 1-time cloud import: enter Email & Country, click '1. Send Dyson Email OTP', then enter OTP + Password and click '2. Verify OTP & Import Fans'.",
                isRequired: false,
                section: "MyDyson Cloud Import (1-Time OTP)"
            ),
            ConfigField(
                key: "dysonCountry",
                label: "Country Code",
                kind: .string,
                placeholder: "US",
                isRequired: false,
                defaultValue: .string("US"),
                section: "MyDyson Cloud Import (1-Time OTP)"
            ),
            ConfigField(
                key: "dysonPassword",
                label: "Account Password",
                kind: .secret,
                placeholder: "Used once to verify OTP, then deleted automatically",
                isRequired: false,
                section: "MyDyson Cloud Import (1-Time OTP)"
            ),
            ConfigField(
                key: "dysonOtpCode",
                label: "6-Digit Email OTP",
                kind: .string,
                placeholder: "123456",
                isRequired: false,
                section: "MyDyson Cloud Import (1-Time OTP)"
            ),

            // Option 2: Direct local credentials (e.g. copied from Homebridge config)
            ConfigField(
                key: "manualSerial",
                label: "Serial Number",
                kind: .string,
                placeholder: "XX1-US-XXXXX00A",
                helpText: "Paste a fan's Serial Number, Product Type, and Local MQTT Password below, then click 'Add / Update Manual Fan'.",
                isRequired: false,
                section: "Add / Update Manual Fan"
            ),
            ConfigField(
                key: "manualName",
                label: "Display Name",
                kind: .string,
                placeholder: "Living Room Dyson",
                isRequired: false,
                section: "Add / Update Manual Fan"
            ),
            ConfigField(
                key: "manualProductType",
                label: "Product Type",
                kind: .select(options: [
                    ConfigSelectOption(value: "438", label: "438 — Pure Cool (TP04 / TP07 / TP09)"),
                    ConfigSelectOption(value: "438E", label: "438E — Purifier Cool E"),
                    ConfigSelectOption(value: "438K", label: "438K — Purifier Cool K"),
                    ConfigSelectOption(value: "438M", label: "438M — Purifier Cool M"),
                    ConfigSelectOption(value: "527", label: "527 — Hot+Cool (HP04 / HP07 / HP7C / HP09)"),
                    ConfigSelectOption(value: "527E", label: "527E — Purifier Hot+Cool E"),
                    ConfigSelectOption(value: "527K", label: "527K — Purifier Hot+Cool K (HP7C)"),
                    ConfigSelectOption(value: "527M", label: "527M — Purifier Hot+Cool M"),
                    ConfigSelectOption(value: "475", label: "475 — Pure Cool Link (TP01 / TP02)"),
                    ConfigSelectOption(value: "469", label: "469 — Pure Cool Link Desk (DP01 / DP02)"),
                    ConfigSelectOption(value: "455", label: "455 — Pure Hot+Cool Link (HP02)"),
                    ConfigSelectOption(value: "358", label: "358 — Purifier Humidify+Cool (PH01–PH04)"),
                    ConfigSelectOption(value: "664", label: "664 — Purifier Big+Quiet (BP02–BP04)"),
                ]),
                helpText: "If left on the base type (e.g. 438 or 527), Bonjour discovery automatically upgrades to the exact variant (e.g. 527K) when found on LAN.",
                isRequired: false,
                defaultValue: .string("438"),
                section: "Add / Update Manual Fan"
            ),
            ConfigField(
                key: "manualHost",
                label: "Local IP (Optional)",
                kind: .host,
                placeholder: "Auto-discover via Bonjour, or 192.168.0.x",
                helpText: "Optional static LAN IP; leave blank to discover automatically via mDNS (_dyson_mqtt._tcp).",
                isRequired: false,
                section: "Add / Update Manual Fan"
            ),
            ConfigField(
                key: "manualPassword",
                label: "Local MQTT Password",
                kind: .secret,
                placeholder: "Base64 MQTT password (or 8-char Link Wi-Fi password)",
                helpText: "Stored per-serial in Atrium's secret store once you click 'Add / Update Manual Fan'.",
                isRequired: false,
                section: "Add / Update Manual Fan"
            ),
        ]),
        actions: [
            PluginActionDescriptor(
                id: "addManualFan",
                title: "Add / Update Manual Fan",
                symbol: "plus.circle"
            ),
            PluginActionDescriptor(
                id: "requestDysonOTP",
                title: "1. Send Dyson Email OTP",
                symbol: "envelope.badge"
            ),
            PluginActionDescriptor(
                id: "verifyDysonOTP",
                title: "2. Verify OTP & Import Fans",
                symbol: "arrow.down.circle"
            ),
            PluginActionDescriptor(
                id: "refresh",
                title: "Refresh All Fans",
                symbol: "arrow.clockwise"
            ),
        ]
    )

    private struct RegisteredFanSignature: Equatable {
        let name: String
        let family: DysonDeviceFamily
        let exposeHeater: Bool
        let exposeAQ: Bool
        let exposeTempHum: Bool
        let exposeNight: Bool
        let exposeJet: Bool
    }

    private let streamFactory: any DysonStreamFactory
    private let httpTransport: any DysonHTTPTransport
    private let enableBonjourDiscovery: Bool

    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var storedDevices: [String: DysonStoredDevice] = [:]
    private var lanDiscovered: [String: DysonDiscoveredLANDevice] = [:]
    private var clients: [String: DysonFanMQTTClient] = [:]
    private var states: [String: DysonDeviceState] = [:]
    private var registeredSignatures: [String: RegisteredFanSignature] = [:]
    private var discovery: DysonBonjourDiscovery?
    private var pendingOTPChallengeID: String?

    public init(
        streamFactory: any DysonStreamFactory = NWDysonStreamFactory(),
        httpTransport: any DysonHTTPTransport = URLSessionDysonHTTPTransport(),
        enableBonjourDiscovery: Bool = true
    ) {
        self.streamFactory = streamFactory
        self.httpTransport = httpTransport
        self.enableBonjourDiscovery = enableBonjourDiscovery
    }

    // MARK: - AtriumPlugin Lifecycle

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        loadStoredDevicesFromConfig()

        if enableBonjourDiscovery {
            let browser = DysonBonjourDiscovery { [weak self] found in
                Task { [weak self] in
                    await self?.handleBonjourDiscovery(found, context: context)
                }
            }
            self.discovery = browser
            browser.start()
        }

        await connectAllConfiguredDevices(context: context)
    }

    public func stop() async {
        discovery?.stop()
        discovery = nil

        for client in clients.values {
            await client.stop()
        }
        clients.removeAll()

        if let context {
            for serial in registeredSignatures.keys {
                await context.unregisterAccessory(id: Self.accessoryID(for: serial))
            }
        }
        registeredSignatures.removeAll()
        states.removeAll()
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        // Preserve persisted devices list if form submission didn't carry hidden keys
        let preservedDevices = config["devices"] ?? self.config["devices"]
        self.config = config
        if let preservedDevices {
            self.config["devices"] = preservedDevices
        }
        guard let context else { return }
        loadStoredDevicesFromConfig()
        await reconnectAllDevices(context: context)
    }

    public func handleNetworkRestored() async {
        guard let context else { return }
        await context.log(.info, "Network restored; reconnecting Dyson local MQTT clients")
        await reconnectAllDevices(context: context)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else {
            return .failure("Dyson plugin is not started.")
        }

        switch actionID {
        case "addManualFan":
            return try await handleAddManualFan(context: context)

        case "requestDysonOTP":
            return try await handleRequestDysonOTP(context: context)

        case "verifyDysonOTP":
            return try await handleVerifyDysonOTP(context: context)

        case "refresh":
            for client in clients.values {
                try? await client.requestRefresh()
            }
            return .success("Requested state & sensor refresh for \(clients.count) connected Dyson fan(s).")

        case "setFanEnabled":
            guard let devID = payload["deviceId"]?.stringValue,
                  let enabled = payload["enabled"]?.boolValue
            else {
                return .failure("Missing fan deviceId or enabled flag.")
            }
            let serial = Self.serial(fromAccessoryID: devID)
            guard var dev = storedDevices[serial] else {
                return .failure("Unknown Dyson fan '\(serial)'.")
            }
            dev.isEnabled = enabled
            storedDevices[serial] = dev
            try await saveStoredDevicesToConfig(context: context)
            if enabled {
                await ensureClientConnected(for: dev, context: context)
                await syncAccessory(for: dev, state: states[serial] ?? DysonDeviceState(), context: context)
            } else {
                await stopClient(forSerial: serial)
                await unregisterFan(serial: serial, context: context)
            }
            await publishStatusAndDevices(context: context)
            return .success("\(dev.name) \(enabled ? "enabled" : "disabled") in HomeKit.")

        case "setFanPower":
            guard let devID = payload["deviceId"]?.stringValue,
                  let on = payload["power"]?.boolValue
            else {
                return .failure("Missing fan deviceId or power flag.")
            }
            let serial = Self.serial(fromAccessoryID: devID)
            guard let client = clients[serial] else {
                return .failure("Dyson fan '\(serial)' is not connected.")
            }
            try await client.setPower(on)
            return .success("Turned \(storedDevices[serial]?.name ?? serial) \(on ? "On" : "Off").")

        case "removeFan":
            guard let devID = payload["deviceId"]?.stringValue else {
                return .failure("Missing fan deviceId.")
            }
            let serial = Self.serial(fromAccessoryID: devID)
            await stopClient(forSerial: serial)
            await unregisterFan(serial: serial, context: context)
            let removedName = storedDevices.removeValue(forKey: serial)?.name ?? serial
            states.removeValue(forKey: serial)
            try? await context.deleteSecret(key: Self.passwordSecretKey(for: serial))
            try await saveStoredDevicesToConfig(context: context)
            await publishStatusAndDevices(context: context)
            return .success("Removed Dyson fan '\(removedName)'.")

        default:
            return .failure("Unknown Dyson plugin action '\(actionID)'.")
        }
    }

    // MARK: - Option 2: Manual Fan Entry & Option 1: MyDyson Email OTP Import

    private func handleAddManualFan(context: any PluginContext) async throws -> PluginActionResult {
        let serial = (config["manualSerial"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serial.isEmpty else {
            return .failure("Enter 'Manual Fan: Serial Number' and click Save & Apply before clicking Add / Update Manual Fan.")
        }

        let nameInput = (config["manualName"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let productType = (config["manualProductType"]?.stringValue ?? "438").trimmingCharacters(in: .whitespacesAndNewlines)
        let host = (config["manualHost"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let passwordRaw = (try? await context.loadSecret(key: "manualPassword")) ?? ""

        let existingPassword = try? await context.loadSecret(key: Self.passwordSecretKey(for: serial))
        let finalPassword: String
        if !passwordRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPassword = DysonCredentialCrypto.normalizeLocalPassword(passwordRaw)
            try await context.saveSecret(finalPassword, key: Self.passwordSecretKey(for: serial))
            try? await context.deleteSecret(key: "manualPassword")
        } else if let existingPassword, !existingPassword.isEmpty {
            finalPassword = existingPassword
        } else {
            return .failure("Enter 'Manual Fan: Local MQTT Password' and click Save & Apply first.")
        }

        _ = finalPassword
        let device = DysonStoredDevice(
            serial: serial,
            name: nameInput.isEmpty ? "Dyson \(serial)" : nameInput,
            productType: productType,
            host: host.isEmpty ? nil : host,
            isEnabled: true
        )
        storedDevices[serial] = device
        config.removeValue(forKey: "manualSerial")
        config.removeValue(forKey: "manualName")
        config.removeValue(forKey: "manualHost")
        try await saveStoredDevicesToConfig(context: context)

        await stopClient(forSerial: serial)
        await ensureClientConnected(for: device, context: context)
        await publishStatusAndDevices(context: context)
        return .success("Saved Dyson fan '\(device.name)' (\(device.productType)/\(device.serial)).")
    }

    private func handleRequestDysonOTP(context: any PluginContext) async throws -> PluginActionResult {
        let email = (config["dysonEmail"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let country = (config["dysonCountry"]?.stringValue ?? "US").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else {
            return .failure("Enter your MyDyson email and click Save & Apply first.")
        }

        let cloud = DysonCloudClient(countryCode: country, transport: httpTransport)
        let challengeID = try await cloud.requestEmailOTP(email: email, countryCode: country)
        self.pendingOTPChallengeID = challengeID
        await context.log(.info, "Sent MyDyson verification email to \(email) (\(country))")
        return .success("Verification code sent to \(email). Enter the 6-digit OTP & MyDyson password, click Save & Apply, then click '2. Verify OTP & Import Fans'.")
    }

    private func handleVerifyDysonOTP(context: any PluginContext) async throws -> PluginActionResult {
        let email = (config["dysonEmail"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let country = (config["dysonCountry"]?.stringValue ?? "US").trimmingCharacters(in: .whitespacesAndNewlines)
        let otp = (config["dysonOtpCode"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = (try? await context.loadSecret(key: "dysonPassword")) ?? ""

        guard let challengeID = pendingOTPChallengeID, !challengeID.isEmpty else {
            return .failure("Click '1. Send Dyson Email OTP' first to start verification.")
        }
        guard !email.isEmpty, !otp.isEmpty, !password.isEmpty else {
            return .failure("Fill in MyDyson Email, Account Password, and 6-Digit Email OTP, click Save & Apply, then click Verify.")
        }

        let cloud = DysonCloudClient(countryCode: country, transport: httpTransport)
        let imported = try await cloud.verifyOTPAndFetchDevices(
            email: email,
            password: password,
            challengeID: challengeID,
            otpCode: otp
        )

        // Immediately clear MyDyson account password & one-time OTP; we only keep local MQTT credentials!
        pendingOTPChallengeID = nil
        try? await context.deleteSecret(key: "dysonPassword")
        config.removeValue(forKey: "dysonOtpCode")

        for item in imported {
            var merged = item.device
            if let existing = storedDevices[merged.serial] {
                if merged.host == nil { merged.host = existing.host }
                merged.isEnabled = existing.isEnabled
            }
            storedDevices[merged.serial] = merged
            try await context.saveSecret(item.localMQTTPassword, key: Self.passwordSecretKey(for: merged.serial))
        }
        try await saveStoredDevicesToConfig(context: context)

        await reconnectAllDevices(context: context)
        return .success("Imported \(imported.count) Dyson fan(s) with permanent local MQTT credentials (MyDyson password cleared).")
    }

    // MARK: - Bonjour Discovery & Local MQTT Supervision

    private func handleBonjourDiscovery(_ found: DysonDiscoveredLANDevice, context: any PluginContext) async {
        lanDiscovered[found.serial] = found
        await context.log(.info, "Bonjour discovered Dyson \(found.mqttProductType)/\(found.serial) at \(found.ipAddress)")

        guard var dev = storedDevices[found.serial] else { return }
        var updated = false
        // Upgrade base productType (e.g. "527" -> "527K") to match what the fan advertises on LAN
        if dev.productType != found.mqttProductType && found.mqttProductType.hasPrefix(dev.productType) {
            dev.productType = found.mqttProductType
            storedDevices[found.serial] = dev
            updated = true
        }
        if updated {
            try? await saveStoredDevicesToConfig(context: context)
        }
        if dev.isEnabled && clients[found.serial] == nil {
            await ensureClientConnected(for: dev, context: context)
        }
    }

    private func reconnectAllDevices(context: any PluginContext) async {
        for serial in Array(clients.keys) {
            await stopClient(forSerial: serial)
        }
        await connectAllConfiguredDevices(context: context)
    }

    private func connectAllConfiguredDevices(context: any PluginContext) async {
        guard !storedDevices.isEmpty else {
            let hint = "Add your Dyson fans manually (Serial + Local MQTT Password) or use 1-time MyDyson Email OTP import."
            await context.publishStatus(.degraded(hint), detail: hint)
            await context.publishDevices([])
            return
        }

        for dev in storedDevices.values {
            if dev.isEnabled {
                await ensureClientConnected(for: dev, context: context)
            } else {
                await unregisterFan(serial: dev.serial, context: context)
            }
        }
        await publishStatusAndDevices(context: context)
    }

    private func ensureClientConnected(for device: DysonStoredDevice, context: any PluginContext) async {
        guard device.isEnabled else { return }

        guard let password = try? await context.loadSecret(key: Self.passwordSecretKey(for: device.serial)),
              !password.isEmpty
        else {
            await context.log(.warning, "Missing local MQTT password for Dyson '\(device.name)' (\(device.serial))")
            return
        }

        let effectiveHost: String
        let effectiveProductType: String
        let bonjourType = lanDiscovered[device.serial]?.mqttProductType
        // Never downgrade a cloud-resolved variant topic (e.g. "527K" on HP7C) to Bonjour's
        // shorter base prefix ("527"), because variant firmware disconnects on the base topic!
        if let bonjourType, bonjourType.count > device.productType.count, bonjourType.hasPrefix(device.productType) {
            effectiveProductType = bonjourType
        } else {
            effectiveProductType = device.productType
        }

        if let staticHost = device.host, !staticHost.isEmpty {
            effectiveHost = staticHost
        } else if let found = lanDiscovered[device.serial] {
            effectiveHost = found.ipAddress
        } else {
            await context.log(.info, "Waiting for Bonjour (_dyson_mqtt._tcp) to resolve LAN IP for Dyson '\(device.name)' (\(device.serial))...")
            await publishStatusAndDevices(context: context)
            return
        }

        var runtimeDevice = device
        runtimeDevice.productType = effectiveProductType

        let debugMQTT = config["debugMQTT"]?.boolValue ?? false
        let client = DysonFanMQTTClient(
            device: runtimeDevice,
            host: effectiveHost,
            password: password,
            factory: streamFactory,
            debugLogging: debugMQTT,
            onLog: { level, msg in
                Task { await context.log(level, msg) }
            }
        )
        clients[device.serial] = client

        await client.start { [weak self] newState in
            Task { [weak self] in
                await self?.handleDeviceStateUpdate(serial: device.serial, state: newState, context: context)
            }
        }
    }

    private func stopClient(forSerial serial: String) async {
        if let client = clients.removeValue(forKey: serial) {
            await client.stop()
        }
    }

    // MARK: - HomeKit Accessory Registration & Live Updates

    private func handleDeviceStateUpdate(
        serial: String,
        state: DysonDeviceState,
        context: any PluginContext
    ) async {
        states[serial] = state
        guard let dev = storedDevices[serial], dev.isEnabled else { return }
        await syncAccessory(for: dev, state: state, context: context)
        await publishStatusAndDevices(context: context)
    }

    private func syncAccessory(
        for dev: DysonStoredDevice,
        state: DysonDeviceState,
        context: any PluginContext
    ) async {
        let exposeHeater = (config["exposeHeater"]?.boolValue ?? true) && dev.family.supportsHeating
        let exposeAQ = config["exposeAirQualitySensor"]?.boolValue ?? true
        let exposeTempHum = config["exposeTempHumiditySensors"]?.boolValue ?? true
        let exposeNight = config["exposeNightModeSwitch"]?.boolValue ?? true
        let exposeJet = (config["exposeJetFocusSwitch"]?.boolValue ?? true)
            && (dev.family.supportsFrontAirflow || dev.family.supportsJetFocus)

        let sig = RegisteredFanSignature(
            name: dev.name,
            family: dev.family,
            exposeHeater: exposeHeater,
            exposeAQ: exposeAQ,
            exposeTempHum: exposeTempHum,
            exposeNight: exposeNight,
            exposeJet: exposeJet
        )

        let accID = Self.accessoryID(for: dev.serial)
        if registeredSignatures[dev.serial] != sig {
            let descriptor = buildDescriptor(
                for: dev,
                state: state,
                exposeHeater: exposeHeater,
                exposeAQ: exposeAQ,
                exposeTempHum: exposeTempHum,
                exposeNight: exposeNight,
                exposeJet: exposeJet
            )
            do {
                try await context.registerAccessory(
                    descriptor,
                    onWrite: { [weak self] _, serviceID, kind, val in
                        guard let self else { return nil }
                        return await self.handleHAPWrite(
                            serial: dev.serial,
                            serviceID: serviceID,
                            characteristic: kind,
                            value: val
                        )
                    },
                    onRead: nil
                )
                registeredSignatures[dev.serial] = sig
            } catch {
                await context.log(.error, "Failed to register Dyson '\(dev.name)': \(error.localizedDescription)")
                return
            }
        }

        // Push live AirPurifier characteristics (primary service on all Dyson models)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .active, value: .int(state.isOn ? 1 : 0), forceNotify: false)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .currentAirPurifierState, value: .int(state.hapCurrentAirPurifierState), forceNotify: false)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .targetAirPurifierState, value: .int(state.hapTargetAirPurifierState), forceNotify: false)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .rotationSpeed, value: .double(state.hapRotationSpeedPercent), forceNotify: false)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .swingMode, value: .int(state.isOscillating ? 1 : 0), forceNotify: false)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .filterLifeLevel, value: .double(state.effectiveFilterLifePercent), forceNotify: false)
        await context.updateCharacteristic(accessoryID: accID, serviceID: "purifier", characteristic: .filterChangeIndication, value: .int(state.effectiveFilterLifePercent <= 10 ? 1 : 0), forceNotify: false)

        if exposeHeater {
            // Secondary Thermostat (Off / Heat only) paired with AirPurifier on Hot+Cool models
            await context.updateCharacteristic(accessoryID: accID, serviceID: "thermostat", characteristic: .currentHeatingCoolingState, value: .int(state.hapCurrentHeatingCoolingState), forceNotify: false)
            await context.updateCharacteristic(accessoryID: accID, serviceID: "thermostat", characteristic: .targetHeatingCoolingState, value: .int(state.hapTargetHeatingCoolingState), forceNotify: false)
            await context.updateCharacteristic(accessoryID: accID, serviceID: "thermostat", characteristic: .currentTemperature, value: .double(state.temperatureCelsius ?? 21.0), forceNotify: false)
            await context.updateCharacteristic(accessoryID: accID, serviceID: "thermostat", characteristic: .targetTemperature, value: .double(state.hapThermostatTargetCelsius), forceNotify: false)
            if let hum = state.humidityPercent {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "thermostat", characteristic: .currentRelativeHumidity, value: .double(hum), forceNotify: false)
            }
        }

        if exposeAQ {
            await context.updateCharacteristic(accessoryID: accID, serviceID: "airquality", characteristic: .airQuality, value: .int(state.homeKitAirQualityRating), forceNotify: false)
            if let pm25 = state.pm25 {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "airquality", characteristic: .pm25Density, value: .double(pm25), forceNotify: false)
            }
            if let pm10 = state.pm10 {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "airquality", characteristic: .pm10Density, value: .double(pm10), forceNotify: false)
            }
            if let voc = state.vocIndex {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "airquality", characteristic: .vocDensity, value: .double(voc), forceNotify: false)
            }
            if let no2 = state.no2Index {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "airquality", characteristic: .nitrogenDioxideDensity, value: .double(no2), forceNotify: false)
            }
        }

        if exposeTempHum {
            if let temp = state.temperatureCelsius {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "temperature", characteristic: .currentTemperature, value: .double(temp), forceNotify: false)
            }
            if let hum = state.humidityPercent {
                await context.updateCharacteristic(accessoryID: accID, serviceID: "humidity", characteristic: .currentRelativeHumidity, value: .double(hum), forceNotify: false)
            }
        }

        if exposeNight {
            await context.updateCharacteristic(accessoryID: accID, serviceID: "nightmode", characteristic: .on, value: .bool(state.isNightMode), forceNotify: false)
        }
        if exposeJet {
            await context.updateCharacteristic(accessoryID: accID, serviceID: "jetfocus", characteristic: .on, value: .bool(state.isFrontAirflow), forceNotify: false)
        }
    }

    private func buildDescriptor(
        for dev: DysonStoredDevice,
        state: DysonDeviceState,
        exposeHeater: Bool,
        exposeAQ: Bool,
        exposeTempHum: Bool,
        exposeNight: Bool,
        exposeJet: Bool
    ) -> AccessoryDescriptor {
        var services: [ServiceDescriptor] = [
            ServiceDescriptor(
                id: "purifier",
                kind: .airPurifier,
                displayName: dev.name,
                isPrimary: true,
                characteristics: [
                    CharacteristicDescriptor(kind: .active, format: .uint8, permissions: [.read, .write, .events], initialValue: .int(state.isOn ? 1 : 0), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                    CharacteristicDescriptor(kind: .currentAirPurifierState, format: .uint8, permissions: [.read, .events], initialValue: .int(state.hapCurrentAirPurifierState), minValue: 0, maxValue: 2, minStep: 1, validValues: [0, 1, 2]),
                    CharacteristicDescriptor(kind: .targetAirPurifierState, format: .uint8, permissions: [.read, .write, .events], initialValue: .int(state.hapTargetAirPurifierState), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                    CharacteristicDescriptor(kind: .rotationSpeed, format: .float, permissions: [.read, .write, .events], initialValue: .double(state.hapRotationSpeedPercent), minValue: 0, maxValue: 100, minStep: 10),
                    CharacteristicDescriptor(kind: .swingMode, format: .uint8, permissions: [.read, .write, .events], initialValue: .int(state.isOscillating ? 1 : 0), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                    CharacteristicDescriptor(kind: .filterLifeLevel, format: .float, permissions: [.read, .events], initialValue: .double(state.effectiveFilterLifePercent), minValue: 0, maxValue: 100, minStep: 1),
                    CharacteristicDescriptor(kind: .filterChangeIndication, format: .uint8, permissions: [.read, .events], initialValue: .int(state.effectiveFilterLifePercent <= 10 ? 1 : 0), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                ]
            ),
        ]

        if exposeHeater {
            // Secondary Thermostat (Off / Heat only) paired with primary AirPurifier so all Dyson fans
            // share the same Air Purifier icon while Hot+Cool models gain a dedicated Heat temperature dial.
            services.append(
                ServiceDescriptor(
                    id: "thermostat",
                    kind: .thermostat,
                    displayName: "\(dev.name) Heater",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(kind: .currentHeatingCoolingState, format: .uint8, permissions: [.read, .events], initialValue: .int(state.hapCurrentHeatingCoolingState), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                        CharacteristicDescriptor(kind: .targetHeatingCoolingState, format: .uint8, permissions: [.read, .write, .events], initialValue: .int(state.hapTargetHeatingCoolingState), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                        CharacteristicDescriptor(kind: .currentTemperature, format: .float, permissions: [.read, .events], initialValue: .double(state.temperatureCelsius ?? 21.0), minValue: -10, maxValue: 60, minStep: 0.1),
                        CharacteristicDescriptor(kind: .targetTemperature, format: .float, permissions: [.read, .write, .events], initialValue: .double(state.hapThermostatTargetCelsius), minValue: 10, maxValue: 37, minStep: 0.1),
                        CharacteristicDescriptor(kind: .temperatureDisplayUnits, format: .uint8, permissions: [.read, .write, .events], initialValue: .int(1), minValue: 0, maxValue: 1, minStep: 1, validValues: [0, 1]),
                        CharacteristicDescriptor(kind: .currentRelativeHumidity, format: .float, permissions: [.read, .events], initialValue: .double(state.humidityPercent ?? 45.0), minValue: 0, maxValue: 100, minStep: 1),
                    ]
                )
            )
        }

        if exposeAQ {
            services.append(
                ServiceDescriptor(
                    id: "airquality",
                    kind: .airQualitySensor,
                    displayName: "\(dev.name) Air Quality",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(kind: .airQuality, format: .uint8, permissions: [.read, .events], initialValue: .int(state.homeKitAirQualityRating), minValue: 0, maxValue: 5, minStep: 1),
                        CharacteristicDescriptor(kind: .pm25Density, format: .float, permissions: [.read, .events], initialValue: .double(state.pm25 ?? 0), minValue: 0, maxValue: 1000, minStep: 1),
                        CharacteristicDescriptor(kind: .pm10Density, format: .float, permissions: [.read, .events], initialValue: .double(state.pm10 ?? 0), minValue: 0, maxValue: 1000, minStep: 1),
                        CharacteristicDescriptor(kind: .vocDensity, format: .float, permissions: [.read, .events], initialValue: .double(state.vocIndex ?? 0), minValue: 0, maxValue: 1000, minStep: 1),
                        CharacteristicDescriptor(kind: .nitrogenDioxideDensity, format: .float, permissions: [.read, .events], initialValue: .double(state.no2Index ?? 0), minValue: 0, maxValue: 1000, minStep: 1),
                    ]
                )
            )
        }

        if exposeTempHum {
            services.append(
                ServiceDescriptor(
                    id: "temperature",
                    kind: .temperatureSensor,
                    displayName: "\(dev.name) Temperature",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(kind: .currentTemperature, format: .float, permissions: [.read, .events], initialValue: .double(state.temperatureCelsius ?? 21.0), minValue: -10, maxValue: 60, minStep: 0.1),
                    ]
                )
            )
            services.append(
                ServiceDescriptor(
                    id: "humidity",
                    kind: .humiditySensor,
                    displayName: "\(dev.name) Humidity",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(kind: .currentRelativeHumidity, format: .float, permissions: [.read, .events], initialValue: .double(state.humidityPercent ?? 45.0), minValue: 0, maxValue: 100, minStep: 1),
                    ]
                )
            )
        }

        if exposeNight {
            services.append(
                ServiceDescriptor(
                    id: "nightmode",
                    kind: .switch,
                    displayName: "\(dev.name) Night Mode",
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(kind: .on, format: .bool, permissions: [.read, .write, .events], initialValue: .bool(state.isNightMode)),
                    ]
                )
            )
        }

        if exposeJet {
            let label = dev.family.supportsJetFocus ? "\(dev.name) Jet Focus" : "\(dev.name) Front Airflow"
            services.append(
                ServiceDescriptor(
                    id: "jetfocus",
                    kind: .switch,
                    displayName: label,
                    isPrimary: false,
                    characteristics: [
                        CharacteristicDescriptor(kind: .on, format: .bool, permissions: [.read, .write, .events], initialValue: .bool(state.isFrontAirflow)),
                    ]
                )
            )
        }

        return AccessoryDescriptor(
            id: Self.accessoryID(for: dev.serial),
            name: dev.name,
            manufacturer: "Dyson",
            model: dev.family.friendlyName,
            serialNumber: String(dev.serial.prefix(64)),
            firmwareRevision: dev.firmwareVersion ?? "1.0.0",
            category: .airPurifier,
            exposure: .mainBridge,
            services: services
        )
    }

    private func unregisterFan(serial: String, context: any PluginContext) async {
        guard registeredSignatures.removeValue(forKey: serial) != nil else { return }
        await context.unregisterAccessory(id: Self.accessoryID(for: serial))
    }

    // MARK: - Inbound HomeKit Writes -> Local Dyson MQTT Commands

    private func handleHAPWrite(
        serial: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async -> CharacteristicValue? {
        guard let client = clients[serial], let context else { return nil }

        do {
            switch (serviceID, characteristic) {
            case ("thermostat", .targetHeatingCoolingState):
                guard let raw = value.intValue else { return nil }
                let clamped = raw == 1 ? 1 : 0
                let label = clamped == 1 ? "Heat" : "Off"
                await context.log(.info, "HomeKit -> Dyson '\(storedDevices[serial]?.name ?? serial)' mode = \(label)")
                try await client.setThermostatMode(clamped)
                if var st = states[serial] {
                    if clamped == 1 {
                        st.isOn = true
                        st.isAutoMode = false
                        st.isHeatModeEnabled = true
                    } else {
                        st.isOn = false
                        st.isHeatModeEnabled = false
                    }
                    states[serial] = st
                }
                return .int(clamped)

            case ("thermostat", .targetTemperature):
                guard let celsius = value.doubleValue else { return nil }
                let currentState = states[serial]
                guard currentState?.isHeatModeEnabled == true else {
                    return .double(currentState?.hapThermostatTargetCelsius ?? celsius)
                }
                await context.log(.info, "HomeKit -> Dyson '\(storedDevices[serial]?.name ?? serial)' target = \(String(format: "%.1f°C", celsius))")
                try await client.setHeatTarget(celsius: celsius)
                return .double(celsius)

            case ("thermostat", .temperatureDisplayUnits):
                return value

            case ("fan", .active):
                guard let raw = value.intValue else { return nil }
                try await client.setPower(raw == 1)
                if var st = states[serial] {
                    if raw == 0 {
                        st.isOn = false
                        st.isHeatModeEnabled = false
                    } else if !st.isOn {
                        st.isOn = true
                        st.isHeatModeEnabled = false
                    }
                    states[serial] = st
                }
                return .int(raw)

            case ("fan", .rotationSpeed):
                guard let pct = value.doubleValue else { return nil }
                if pct <= 0 {
                    try await client.setPower(false)
                    if var st = states[serial] {
                        st.isOn = false
                        st.isHeatModeEnabled = false
                        states[serial] = st
                    }
                } else {
                    let speed = min(max(Int((pct / 10.0).rounded()), 1), 10)
                    try await client.setFanSpeed(speed)
                    if var st = states[serial] {
                        if !st.isOn {
                            st.isHeatModeEnabled = false
                        }
                        st.isOn = true
                        st.isAutoMode = false
                        st.fanSpeed = speed
                        states[serial] = st
                    }
                }
                return .double(pct)

            case ("fan", .swingMode):
                guard let raw = value.intValue else { return nil }
                try await client.setOscillation(raw == 1)
                return .int(raw)

            case ("purifier", .active):
                guard let raw = value.intValue else { return nil }
                try await client.setPower(raw == 1)
                if var st = states[serial] {
                    if raw == 0 {
                        st.isOn = false
                        st.isHeatModeEnabled = false
                    } else if !st.isOn {
                        st.isOn = true
                        st.isHeatModeEnabled = false
                    }
                    states[serial] = st
                }
                return .int(raw)

            case ("purifier", .targetAirPurifierState):
                guard let raw = value.intValue else { return nil }
                try await client.setAutoMode(raw == 1)
                if var st = states[serial] {
                    st.isAutoMode = (raw == 1)
                    if raw == 1 { st.isOn = true }
                    states[serial] = st
                }
                return .int(raw)

            case ("purifier", .rotationSpeed):
                guard let pct = value.doubleValue else { return nil }
                if pct <= 0 {
                    try await client.setPower(false)
                    if var st = states[serial] {
                        st.isOn = false
                        st.isHeatModeEnabled = false
                        states[serial] = st
                    }
                } else {
                    let speed = min(max(Int((pct / 10.0).rounded()), 1), 10)
                    try await client.setFanSpeed(speed)
                    if var st = states[serial] {
                        if !st.isOn {
                            st.isHeatModeEnabled = false
                        }
                        st.isOn = true
                        st.isAutoMode = false
                        st.fanSpeed = speed
                        states[serial] = st
                    }
                }
                return .double(pct)

            case ("purifier", .swingMode):
                guard let raw = value.intValue else { return nil }
                try await client.setOscillation(raw == 1)
                return .int(raw)

            case ("heater", .active):
                guard let raw = value.intValue else { return nil }
                try await client.setPower(raw == 1)
                return .int(raw)

            case ("heater", .targetHeaterCoolerState):
                guard let raw = value.intValue else { return nil }
                try await client.setHeatMode(raw == 1)
                return .int(raw)

            case ("heater", .heatingThresholdTemperature):
                guard let celsius = value.doubleValue else { return nil }
                try await client.setHeatTarget(celsius: celsius)
                return .double(celsius)

            case ("nightmode", .on):
                guard let on = value.boolValue else { return nil }
                try await client.setNightMode(on)
                return .bool(on)

            case ("jetfocus", .on):
                guard let on = value.boolValue else { return nil }
                try await client.setFrontAirflow(on)
                return .bool(on)

            default:
                return nil
            }
        } catch {
            await context.log(.error, "Dyson write failed for \(serial) (\(serviceID).\(characteristic.canonicalName)): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Managed Devices UI & Persistence

    private func publishStatusAndDevices(context: any PluginContext) async {
        let sorted = storedDevices.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        let connectedCount = sorted.filter { states[$0.serial]?.isConnected == true }.count
        let exposedCount = registeredSignatures.count

        if sorted.isEmpty {
            let hint = "Add your Dyson fans manually or import via 1-time MyDyson Email OTP."
            await context.publishStatus(.degraded(hint), detail: hint)
        } else if connectedCount > 0 {
            await context.publishStatus(
                .running,
                detail: "Local MQTT • \(connectedCount)/\(sorted.count) fan(s) online (\(exposedCount) exposed)"
            )
        } else {
            await context.publishStatus(
                .degraded("Connecting to \(sorted.count) Dyson fan(s) over local MQTT..."),
                detail: "Connecting to \(sorted.count) Dyson fan(s) over local MQTT..."
            )
        }

        let summaries: [PluginDeviceSummary] = sorted.map { dev in
            let st = states[dev.serial] ?? DysonDeviceState()
            let resolvedIP = dev.host ?? lanDiscovered[dev.serial]?.ipAddress ?? "Discovering..."
            var metrics: [String: String] = [
                "Type": dev.productType,
                "IP": resolvedIP,
            ]
            if st.isConnected {
                metrics["Fan"] = st.isOn ? (st.isAutoMode ? "Auto" : "Speed \(st.fanSpeed)") : "Off"
                if let temp = st.temperatureCelsius {
                    let f = Int(((temp * 9.0 / 5.0) + 32.0).rounded())
                    metrics["Temp"] = "\(f)°F"
                }
                if let hum = st.humidityPercent {
                    metrics["Humidity"] = "\(Int(hum.rounded()))%"
                }
                if st.homeKitAirQualityRating > 0 {
                    metrics["Air"] = st.airQualityLabel
                }
                if dev.family.supportsHeating && st.isHeatModeEnabled {
                    let targetF = Int(((st.heatTargetCelsius * 9.0 / 5.0) + 32.0).rounded())
                    metrics["Heat"] = st.isActivelyHeating ? "Heating (\(targetF)°F)" : "Idle (\(targetF)°F)"
                }
            }

            let statusLabel: String
            if !dev.isEnabled {
                statusLabel = "Disabled"
            } else if !st.isConnected {
                statusLabel = "Connecting"
            } else if dev.family.supportsHeating && st.isHeatModeEnabled && st.isActivelyHeating {
                statusLabel = "Heating"
            } else if st.isOn {
                statusLabel = st.isAutoMode ? "Auto" : "Speed \(st.fanSpeed)"
            } else {
                statusLabel = "Standby"
            }

            var controls: [PluginDeviceControl] = [
                .toggle(
                    id: "enable-\(dev.serial)",
                    label: "Enable",
                    isOn: dev.isEnabled,
                    actionID: "setFanEnabled",
                    payloadKey: "enabled"
                ),
            ]
            if st.isConnected {
                controls.append(
                    .toggle(
                        id: "power-\(dev.serial)",
                        label: "Power",
                        isOn: st.isOn,
                        actionID: "setFanPower",
                        payloadKey: "power"
                    )
                )
            }
            controls.append(
                .button(
                    id: "remove-\(dev.serial)",
                    label: "Remove",
                    symbol: "trash",
                    actionID: "removeFan"
                )
            )

            return PluginDeviceSummary(
                id: Self.accessoryID(for: dev.serial),
                name: dev.name,
                subtitle: "\(dev.family.friendlyName) • \(dev.serial) • \(resolvedIP)",
                iconSymbol: "fan.fill",
                statusLabel: statusLabel,
                isHealthy: st.isConnected || !dev.isEnabled,
                isExposedToHomeKit: registeredSignatures[dev.serial] != nil,
                metrics: metrics,
                controls: controls
            )
        }

        await context.publishDevices(summaries)
    }

    private func loadStoredDevicesFromConfig() {
        var loaded: [String: DysonStoredDevice] = [:]
        if let arr = config["devices"]?.arrayValue {
            for entry in arr {
                if let dev = DysonStoredDevice.fromJSONValue(entry) {
                    loaded[dev.serial] = dev
                }
            }
        }
        storedDevices = loaded
    }

    private func saveStoredDevicesToConfig(context: any PluginContext) async throws {
        let sorted = storedDevices.values.sorted { $0.serial < $1.serial }
        config["devices"] = .array(sorted.map { $0.toJSONValue() })
        try await context.persistConfig(config)
    }

    public static func accessoryID(for serial: String) -> String {
        "dyson-\(serial)"
    }

    public static func passwordSecretKey(for serial: String) -> String {
        "dysonPassword.\(serial)"
    }

    private static func serial(fromAccessoryID id: String) -> String {
        if id.hasPrefix("dyson-") {
            return String(id.dropFirst("dyson-".count))
        }
        return id
    }
}
