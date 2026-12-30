import AtriumSDK
import Foundation

/// Pure-Swift local-LAN Lutron Caséta / Pro / RA2 Select Pico Remote plugin for Atrium.
///
/// Pairs locally with a Lutron Smart Hub via LAP (port 8083, 1-button press — zero cloud/account needed)
/// and maintains an encrypted mTLS LEAP session (port 8081) that auto-discovers every Pico remote and
/// exposes each button to Apple Home as a native multi-button `StatelessProgrammableSwitch` supporting
/// Single Press, Double Press, and Long Press.
public actor AtriumLutronPlugin: AtriumPlugin {
    public nonisolated let manifest = PluginManifest(
        id: "dev.atrium.lutron",
        name: "Lutron Caséta Picos",
        version: "1.0.0",
        summary: "Local Lutron LEAP integration exposing Caséta Pico remotes to Apple Home with Single, Double, and Long Press gestures (zero cloud).",
        author: "Atrium",
        iconSymbol: "av.remote.fill",
        runtimeKind: .inProcess,
        configSchema: PluginConfigSchema(fields: [
            ConfigField(
                key: "bridgeHost",
                label: "Lutron Smart Hub IP",
                kind: .host,
                placeholder: "192.168.0.x",
                helpText: "Local LAN IP address of your Lutron Caséta Smart Hub / Pro Hub (assign a DHCP reservation in your router).",
                isRequired: true
            ),
            ConfigField(
                key: "enableDoublePress",
                label: "Enable Double Press",
                kind: .boolean,
                helpText: "Detect Double Press in addition to Single & Long Press (adds a short ~300ms wait before firing Single Press).",
                isRequired: false,
                defaultValue: .bool(true)
            ),
            ConfigField(
                key: "doublePressWindowMs",
                label: "Double Press Window (ms)",
                kind: .integer(min: 150, max: 800),
                placeholder: "300",
                helpText: "Maximum gap between two taps to trigger Double Press (default: 300ms).",
                isRequired: false,
                defaultValue: .int(300)
            ),
            ConfigField(
                key: "longPressMs",
                label: "Long Press Hold Time (ms)",
                kind: .integer(min: 300, max: 2000),
                placeholder: "500",
                helpText: "How long a Pico button must be held to trigger Long Press (default: 500ms).",
                isRequired: false,
                defaultValue: .int(500)
            ),
            ConfigField(
                key: "autoExposeNewPicos",
                label: "Auto-Expose Discovered Picos",
                kind: .boolean,
                helpText: "Automatically expose newly discovered Pico remotes to Apple Home (you can still toggle individual Picos off below).",
                isRequired: false,
                defaultValue: .bool(true)
            ),
            ConfigField(
                key: "debugProtocol",
                label: "Verbose LEAP Protocol Logging",
                kind: .boolean,
                isRequired: false,
                defaultValue: .bool(false)
            ),
        ]),
        actions: [
            PluginActionDescriptor(
                id: "pairBridge",
                title: "Pair Lutron Hub",
                symbol: "lock.shield"
            ),
            PluginActionDescriptor(
                id: "refresh",
                title: "Refresh Picos",
                symbol: "arrow.clockwise"
            ),
            PluginActionDescriptor(
                id: "reconnect",
                title: "Reconnect Hub",
                symbol: "cable.connector"
            ),
            PluginActionDescriptor(
                id: "clearPairing",
                title: "Clear Hub Pairing",
                symbol: "trash",
                isDestructive: true
            ),
        ]
    )

    private struct PicoPreference: Sendable, Codable, Equatable {
        var isEnabled: Bool?
    }

    private struct RegisteredPicoSignature: Equatable {
        let name: String
        let buttonIDs: [String]
        let enableDoublePress: Bool
    }

    private enum SecretKeys {
        static let privateKey = "lutronKeyPEM"
        static let certificate = "lutronCertPEM"
        static let caCertificate = "lutronCAPEM"
    }

    private let connectionFactory: any LutronConnectionFactory
    private let pairingTimeoutSeconds: TimeInterval

    private var context: (any PluginContext)?
    private var config: [String: JSONValue] = [:]
    private var leapClient: LutronLEAPClient?
    private var gestureDetector: LutronButtonGestureDetector?
    private var pairingTask: Task<Void, Never>?

    private var picos: [String: LutronPicoDevice] = [:]
    private var buttonToPico: [String: (picoID: String, button: LutronPicoButton)] = [:]
    private var registeredSignatures: [String: RegisteredPicoSignature] = [:]
    private var lastActivityByPico: [String: String] = [:]

    public init(
        connectionFactory: any LutronConnectionFactory = NWLutronConnectionFactory(),
        pairingTimeoutSeconds: TimeInterval = 120
    ) {
        self.connectionFactory = connectionFactory
        self.pairingTimeoutSeconds = pairingTimeoutSeconds
    }

    // MARK: - AtriumPlugin Lifecycle

    public func start(context: any PluginContext, config: [String: JSONValue]) async throws {
        self.context = context
        self.config = config
        await connectIfPaired(context: context)
    }

    private func disconnectClientOnly() async {
        pairingTask?.cancel()
        pairingTask = nil
        if let leapClient {
            await leapClient.stop()
            self.leapClient = nil
        }
        if let gestureDetector {
            await gestureDetector.reset()
            self.gestureDetector = nil
        }
    }

    public func stop() async {
        await disconnectClientOnly()
        if let context {
            for picoID in registeredSignatures.keys {
                await context.unregisterAccessory(id: Self.accessoryID(for: picoID))
            }
        }
        registeredSignatures.removeAll()
        picos.removeAll()
        buttonToPico.removeAll()
    }

    public func reconfigure(config: [String: JSONValue]) async throws {
        self.config = config
        guard let context else { return }
        await disconnectClientOnly()
        await connectIfPaired(context: context)
    }

    public func handleNetworkRestored() async {
        guard let context else { return }
        await context.log(.info, "Network restored; reconnecting Lutron LEAP hub")
        await disconnectClientOnly()
        await connectIfPaired(context: context)
    }

    public func performAction(_ actionID: String, payload: [String: JSONValue]) async throws -> PluginActionResult {
        guard let context else {
            return .failure("Lutron Caséta plugin is not started.")
        }

        switch actionID {
        case "pairBridge":
            let host = (config["bridgeHost"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                return .failure("Enter your Lutron Smart Hub IP and click Save & Apply before pairing.")
            }
            startPairingInBackground(host: host, context: context)
            return .success("Pairing started for \(host). Press the small black button on the back of your Lutron Smart Hub within 2 minutes.")

        case "refresh":
            guard let leapClient else {
                await connectIfPaired(context: context)
                return .success("Connecting to Lutron Smart Hub...")
            }
            let updated = try await leapClient.refreshPicos()
            await handlePicosDiscovered(updated, context: context)
            return .success("Discovered \(updated.count) Lutron Pico remote(s).")

        case "reconnect":
            await disconnectClientOnly()
            await connectIfPaired(context: context)
            return .success("Reconnecting to Lutron Smart Hub...")

        case "clearPairing":
            await stop()
            try? await context.deleteSecret(key: SecretKeys.privateKey)
            try? await context.deleteSecret(key: SecretKeys.certificate)
            try? await context.deleteSecret(key: SecretKeys.caCertificate)
            let msg = "Cleared Lutron hub certificates. Click 'Pair Lutron Hub' to pair again."
            await context.publishStatus(.degraded(msg), detail: msg)
            await context.publishDevices([])
            return .success(msg)

        case "setPicoEnabled":
            guard let devID = payload["deviceId"]?.stringValue,
                  let enabled = payload["enabled"]?.boolValue
            else {
                return .failure("Missing Pico deviceId or enabled flag.")
            }
            let rawID = Self.deviceID(fromAccessoryID: devID)
            try await savePreference(PicoPreference(isEnabled: enabled), picoID: rawID, context: context)
            if let pico = picos[rawID] {
                if enabled {
                    await syncAccessory(pico, context: context)
                } else {
                    await unregisterPico(rawID, context: context)
                }
            }
            await publishDeviceSummaries(context: context)
            return .success("\(picos[rawID]?.name ?? rawID) \(enabled ? "enabled" : "disabled") in HomeKit.")

        default:
            return .failure("Unknown Lutron plugin action '\(actionID)'.")
        }
    }

    // MARK: - Pairing & Connection

    private func startPairingInBackground(host: String, context: any PluginContext) {
        pairingTask?.cancel()
        let factory = self.connectionFactory
        let timeout = self.pairingTimeoutSeconds

        pairingTask = Task { [weak self] in
            await context.publishStatus(.starting, detail: "Connecting to \(host):8083 for pairing...")
            await context.log(.info, "Starting local LAP pairing with Lutron hub at \(host):8083")

            do {
                let creds = try await LutronLAPPairingClient.pair(
                    host: host,
                    factory: factory,
                    buttonPressTimeoutSeconds: timeout,
                    onWaitingForButtonPress: {
                        await context.publishStatus(
                            .degraded("Press the small black button on the back of your Lutron Smart Hub now..."),
                            detail: "Press the small black button on the back of your Lutron Smart Hub now..."
                        )
                        await context.log(.info, "Waiting for physical button press on Lutron Smart Hub (\(host))...")
                    }
                )

                try await context.saveSecret(creds.privateKeyPEM, key: SecretKeys.privateKey)
                try await context.saveSecret(creds.certificatePEM, key: SecretKeys.certificate)
                try await context.saveSecret(creds.caCertificatePEM, key: SecretKeys.caCertificate)
                await context.log(.info, "Paired with Lutron Smart Hub at \(host) (LEAP v\(creds.leapVersion ?? "unknown"))")

                guard !Task.isCancelled, let self else { return }
                await self.connectIfPaired(context: context)
            } catch is CancellationError {
                return
            } catch {
                let msg = "Lutron pairing failed: \(error.localizedDescription)"
                await context.log(.error, msg)
                await context.publishStatus(.error(msg), detail: msg)
            }
        }
    }

    private func loadPairingCredentials(context: any PluginContext) async -> LutronPairingCredentials? {
        guard let key = try? await context.loadSecret(key: SecretKeys.privateKey), !key.isEmpty,
              let cert = try? await context.loadSecret(key: SecretKeys.certificate), !cert.isEmpty,
              let ca = try? await context.loadSecret(key: SecretKeys.caCertificate), !ca.isEmpty
        else {
            return nil
        }
        return LutronPairingCredentials(
            privateKeyPEM: key,
            certificatePEM: cert,
            caCertificatePEM: ca
        )
    }

    private func connectIfPaired(context: any PluginContext) async {
        let host = (config["bridgeHost"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            let hint = "Enter your Lutron Smart Hub IP, click Save & Apply, then click Pair Lutron Hub."
            await context.publishStatus(.degraded(hint), detail: hint)
            await context.publishDevices([])
            return
        }

        guard let creds = await loadPairingCredentials(context: context) else {
            let hint = "Not paired with \(host) yet. Click 'Pair Lutron Hub' and press the black button on the back of your hub."
            await context.publishStatus(.degraded(hint), detail: hint)
            await context.publishDevices([])
            return
        }

        let enableDouble = config["enableDoublePress"]?.boolValue ?? true
        let doubleWindowMs = max(150, min(config["doublePressWindowMs"]?.intValue ?? 300, 800))
        let longPressMs = max(300, min(config["longPressMs"]?.intValue ?? 500, 2000))
        let debugProtocol = config["debugProtocol"]?.boolValue ?? false

        let detector = LutronButtonGestureDetector(
            enableDoublePress: enableDouble,
            doublePressWindow: .milliseconds(doubleWindowMs),
            longPressThreshold: .milliseconds(longPressMs),
            onGesture: { [weak self] buttonID, gesture in
                await self?.emitHomeKitGesture(buttonID: buttonID, gesture: gesture, context: context)
            }
        )
        self.gestureDetector = detector

        if let existing = leapClient {
            await existing.stop()
        }

        let client = LutronLEAPClient(
            host: host,
            credentials: creds,
            factory: connectionFactory,
            debugLogging: debugProtocol,
            onLog: { level, msg in
                Task { await context.log(level, msg) }
            }
        )
        self.leapClient = client

        await context.publishStatus(.starting, detail: "Connecting to Lutron hub at \(host)...")
        await client.start(
            onPicosDiscovered: { [weak self] discovered in
                Task { [weak self] in
                    await self?.handlePicosDiscovered(discovered, context: context)
                }
            },
            onButtonEvent: { buttonID, eventType in
                Task {
                    await detector.handleEvent(buttonID: buttonID, eventType: eventType)
                }
            },
            onStatusChange: { isConnected, detail in
                Task {
                    if isConnected {
                        await context.publishStatus(.running, detail: detail)
                    } else {
                        await context.publishStatus(.degraded(detail), detail: detail)
                    }
                }
            }
        )
    }

    // MARK: - Discovery, HomeKit Registration & Gesture Dispatch

    private func handlePicosDiscovered(_ list: [LutronPicoDevice], context: any PluginContext) async {
        var byID: [String: LutronPicoDevice] = [:]
        var btnMap: [String: (picoID: String, button: LutronPicoButton)] = [:]
        for pico in list {
            byID[pico.deviceID] = pico
            for btn in pico.buttons {
                btnMap[btn.buttonID] = (pico.deviceID, btn)
            }
        }

        for oldID in Array(registeredSignatures.keys) where byID[oldID] == nil {
            await unregisterPico(oldID, context: context)
        }

        self.picos = byID
        self.buttonToPico = btnMap

        for pico in list {
            if isPicoEnabled(picoID: pico.deviceID) {
                await syncAccessory(pico, context: context)
            } else {
                await unregisterPico(pico.deviceID, context: context)
            }
        }

        let exposedCount = registeredSignatures.count
        let host = config["bridgeHost"]?.stringValue ?? "Lutron Hub"
        await context.publishStatus(
            .running,
            detail: "Connected to \(host) • \(list.count) Pico remote(s) (\(exposedCount) exposed)"
        )
        await publishDeviceSummaries(context: context)
    }

    private func syncAccessory(_ pico: LutronPicoDevice, context: any PluginContext) async {
        let enableDouble = config["enableDoublePress"]?.boolValue ?? true
        let sig = RegisteredPicoSignature(
            name: pico.name,
            buttonIDs: pico.buttons.map(\.buttonID),
            enableDoublePress: enableDouble
        )
        guard registeredSignatures[pico.deviceID] != sig else { return }

        let validEvents = enableDouble ? [0, 1, 2] : [0, 2]
        let isMultiButton = pico.buttons.count > 1
        var services: [ServiceDescriptor] = []

        // Per Apple HAP R2 Section 9.19:
        // - Multiple StatelessProgrammableSwitch services MUST be linked from a ServiceLabel (CC)
        //   whose ONLY characteristic is ServiceLabelNamespace (CD) (no Name characteristic!).
        // - Single-button accessories MUST omit ServiceLabel and ServiceLabelIndex.
        if isMultiButton {
            services.append(
                ServiceDescriptor(
                    id: "service-label",
                    kind: .serviceLabel,
                    displayName: nil,
                    isPrimary: false,
                    linkedServiceIDs: pico.buttons.map { Self.buttonServiceID(for: $0.buttonID) },
                    characteristics: [
                        CharacteristicDescriptor(
                            kind: .serviceLabelNamespace,
                            format: .uint8,
                            permissions: [.read],
                            initialValue: .int(1), // Arabic numerals (1, 2, 3...)
                            minValue: 0,
                            maxValue: 1,
                            minStep: 1,
                            validValues: [0, 1]
                        ),
                    ]
                )
            )
        }

        for btn in pico.buttons {
            var chars: [CharacteristicDescriptor] = [
                CharacteristicDescriptor(
                    kind: .programmableSwitchEvent,
                    format: .uint8,
                    permissions: [.read, .events],
                    initialValue: .null,
                    minValue: 0,
                    maxValue: 2,
                    minStep: 1,
                    validValues: validEvents
                ),
            ]
            if isMultiButton {
                chars.append(
                    CharacteristicDescriptor(
                        kind: .serviceLabelIndex,
                        format: .uint8,
                        permissions: [.read],
                        initialValue: .int(btn.serviceLabelIndex),
                        minValue: 1,
                        maxValue: 255,
                        minStep: 1
                    )
                )
            }
            services.append(
                ServiceDescriptor(
                    id: Self.buttonServiceID(for: btn.buttonID),
                    kind: .statelessProgrammableSwitch,
                    displayName: String(btn.label.prefix(64)),
                    isPrimary: false,
                    characteristics: chars
                )
            )
        }

        let descriptor = AccessoryDescriptor(
            id: Self.accessoryID(for: pico.deviceID),
            name: String(pico.name.prefix(64)),
            manufacturer: "Lutron",
            model: String(pico.deviceType.friendlyModelName.prefix(64)),
            serialNumber: String(pico.serialNumber.prefix(64)),
            firmwareRevision: "1.0.0",
            category: .programmableSwitch,
            exposure: .mainBridge,
            services: services
        )

        do {
            try await context.registerAccessory(descriptor, onWrite: nil, onRead: nil)
            registeredSignatures[pico.deviceID] = sig
        } catch {
            await context.log(.error, "Failed to register Pico '\(pico.name)': \(error.localizedDescription)")
        }
    }

    private func unregisterPico(_ picoID: String, context: any PluginContext) async {
        guard registeredSignatures.removeValue(forKey: picoID) != nil else { return }
        await context.unregisterAccessory(id: Self.accessoryID(for: picoID))
    }

    private func emitHomeKitGesture(
        buttonID: String,
        gesture: LutronButtonGesture,
        context: any PluginContext
    ) async {
        guard let mapping = buttonToPico[buttonID],
              let pico = picos[mapping.picoID]
        else { return }

        let note = "Btn \(mapping.button.serviceLabelIndex) (\(mapping.button.label)) • \(gesture.label)"
        lastActivityByPico[pico.deviceID] = note

        if registeredSignatures[pico.deviceID] != nil {
            await context.log(.info, "Pico '\(pico.name)' \(note) -> HomeKit")
            await context.updateCharacteristic(
                accessoryID: Self.accessoryID(for: pico.deviceID),
                serviceID: Self.buttonServiceID(for: buttonID),
                characteristic: .programmableSwitchEvent,
                value: .int(gesture.rawValue),
                forceNotify: true
            )
        } else {
            await context.log(.debug, "Pico '\(pico.name)' \(note) (disabled in HomeKit)")
        }

        await publishDeviceSummaries(context: context)
    }

    // MARK: - Managed Devices UI Summaries

    private func publishDeviceSummaries(context: any PluginContext) async {
        let sorted = picos.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        let summaries: [PluginDeviceSummary] = sorted.map { pico in
            let enabled = isPicoEnabled(picoID: pico.deviceID)
            let isExposed = registeredSignatures[pico.deviceID] != nil
            let buttonLabels = pico.buttons.map { "\($0.serviceLabelIndex):\($0.label)" }.joined(separator: ", ")

            var metrics: [String: String] = [
                "Model": pico.modelNumber,
                "Buttons": "\(pico.buttons.count)",
            ]
            if let last = lastActivityByPico[pico.deviceID] {
                metrics["Last Event"] = last
            }

            return PluginDeviceSummary(
                id: Self.accessoryID(for: pico.deviceID),
                name: pico.name,
                subtitle: "\(pico.deviceType.friendlyModelName) • \(buttonLabels)",
                iconSymbol: "av.remote.fill",
                statusLabel: isExposed ? "Ready" : "Hidden",
                isHealthy: true,
                isExposedToHomeKit: isExposed,
                metrics: metrics,
                controls: [
                    .toggle(
                        id: "enable-\(pico.deviceID)",
                        label: "Enable",
                        isOn: enabled,
                        actionID: "setPicoEnabled",
                        payloadKey: "enabled"
                    ),
                ]
            )
        }

        await context.publishDevices(summaries)
    }

    // MARK: - Preferences & Identifiers

    private func isPicoEnabled(picoID: String) -> Bool {
        if let all = config["picoPreferences"]?.objectValue,
           let obj = all[picoID]?.objectValue,
           let explicit = obj["isEnabled"]?.boolValue
        {
            return explicit
        }
        return config["autoExposeNewPicos"]?.boolValue ?? true
    }

    private func savePreference(
        _ pref: PicoPreference,
        picoID: String,
        context: any PluginContext
    ) async throws {
        var all = config["picoPreferences"]?.objectValue ?? [:]
        all[picoID] = .object(["isEnabled": .bool(pref.isEnabled ?? true)])
        config["picoPreferences"] = .object(all)
        try await context.persistConfig(config)
    }

    public static func accessoryID(for picoID: String) -> String {
        "pico-\(picoID)"
    }

    public static func buttonServiceID(for buttonID: String) -> String {
        "button-\(buttonID)"
    }

    private static func deviceID(fromAccessoryID accessoryID: String) -> String {
        if accessoryID.hasPrefix("pico-") {
            return String(accessoryID.dropFirst("pico-".count))
        }
        return accessoryID
    }
}
