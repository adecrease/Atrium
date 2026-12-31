import AtriumCore
import AtriumHAP
import AtriumSDK
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Headless CoreImage QR PNG Renderer

public enum AtriumWebQRGenerator {
    /// Generates a pixel-aligned PNG QR code for any HomeKit (`X-HM://...`) or Matter (`MT:...`) setup URI.
    public static func makePNG(from text: String, scale: CGFloat = 10) -> Data? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }

        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }
}

// MARK: - Web JSON Snapshot DTOs (Safe: Never Exposes Raw Secret Values)

public struct WebSnapshotDTO: Encodable, Sendable {
    public struct MetricsDTO: Encodable, Sendable {
        public let cpuPercent: Double
        public let residentMemoryMB: Double
        public let uptimeSeconds: Double
        public let childProcessCount: Int
        public let sampledAt: Date
    }

    public struct PluginProcessMetricsDTO: Encodable, Sendable {
        public let pid: Int32
        public let cpuPercent: Double
        public let residentMemoryMB: Double
        public let uptimeSeconds: Double
        public let restartCount: Int
    }

    public struct ConfigFieldDTO: Encodable, Sendable {
        public let key: String
        public let label: String
        public let kind: String
        public let min: Int?
        public let max: Int?
        public let options: [ConfigSelectOption]?
        public let placeholder: String?
        public let helpText: String?
        public let isRequired: Bool
        public let defaultValue: JSONValue?
        public let section: String?
    }

    public struct DeviceControlDTO: Encodable, Sendable {
        public let id: String
        public let kind: String
        public let label: String
        public let boolValue: Bool?
        public let stringValue: String?
        public let options: [ConfigSelectOption]?
        public let actionID: String
        public let payloadKey: String?
    }

    public struct DeviceSummaryDTO: Encodable, Sendable {
        public let id: String
        public let name: String
        public let subtitle: String
        public let iconSymbol: String
        public let statusLabel: String
        public let isHealthy: Bool
        public let isExposedToHomeKit: Bool
        public let metrics: [String: String]
        public let controls: [DeviceControlDTO]
        public let lastError: String?
    }

    public struct PluginDTO: Encodable, Sendable {
        public let id: String
        public let name: String
        public let version: String
        public let author: String
        public let summary: String
        public let iconSymbol: String
        public let runtimeKind: String
        public let supportsChildBridge: Bool
        public let isEnabled: Bool
        public let bridgeMode: String
        public let childBridgeName: String?
        public let childBridgePort: UInt16?
        public let healthState: String
        public let healthLabel: String
        public let isHealthy: Bool
        public let statusDetail: String?
        public let settings: [String: JSONValue]
        public let setSecretKeys: [String]
        public let fields: [ConfigFieldDTO]
        public let actions: [PluginActionDescriptor]
        public let devices: [DeviceSummaryDTO]
        public let exposedAccessoryCount: Int
        public let processMetrics: PluginProcessMetricsDTO?
    }

    public struct BridgeDTO: Encodable, Sendable {
        public let id: String
        public let name: String
        public let model: String
        public let kind: String
        public let pluginID: String?
        public let category: String
        public let accessoryCount: Int
        public let isRunning: Bool
        public let isPaired: Bool
        public let setupURI: String?
        public let setupCode: String?
        public let deviceID: String?
        public let port: UInt16?
        public let configurationNumber: Int
    }

    public struct CharacteristicDTO: Encodable, Sendable {
        public let kind: String
        public let value: JSONValue
        public let valueType: String
        public let displayString: String
        public let isWritable: Bool
        public let minValue: Double?
        public let maxValue: Double?
        public let minStep: Double?
        public let validValues: [Int]?
    }

    public struct ServiceDTO: Encodable, Sendable {
        public let id: String
        public let kind: String
        public let displayName: String
        public let characteristics: [CharacteristicDTO]
    }

    public struct AccessoryDTO: Encodable, Sendable {
        public let id: String
        public let pluginID: String
        public let accessoryID: String
        public let name: String
        public let manufacturer: String
        public let model: String
        public let category: String
        public let bridgeID: String
        public let bridgeName: String
        public let isCamera: Bool
        public let services: [ServiceDTO]
    }

    public struct WebConfigDTO: Encodable, Sendable {
        public let enabled: Bool
        public let port: UInt16
        public let bindAllInterfaces: Bool
        public let urls: [String]
    }

    public let hubName: String
    public let mainBridgePort: UInt16?
    public let temperatureUnit: String
    public let preventSystemSleep: Bool
    public let isRunning: Bool
    public let webDashboard: WebConfigDTO
    public let metrics: MetricsDTO
    public let plugins: [PluginDTO]
    public let bridges: [BridgeDTO]
    public let accessories: [AccessoryDTO]
    public let recentLogs: [AtriumLogEntry]

    public static func from(
        _ snap: AtriumEngineSnapshot,
        activeWebPort: UInt16?,
        activeBindAll: Bool?
    ) -> WebSnapshotDTO {
        let effectivePort = activeWebPort ?? snap.webDashboardPort
        let effectiveBindAll = activeBindAll ?? snap.webDashboardBindAllInterfaces
        let urls = AtriumNetworkAddresses.dashboardURLs(port: effectivePort, bindAllInterfaces: effectiveBindAll)

        let pluginDTOs: [PluginDTO] = snap.plugins.map { p in
            let (healthState, healthLabel) = Self.encodeHealth(p.health)
            let fieldDTOs: [ConfigFieldDTO] = p.manifest.configSchema.fields.map { f in
                let kindStr: String
                var minVal: Int?
                var maxVal: Int?
                var opts: [ConfigSelectOption]?
                switch f.kind {
                case .string: kindStr = "string"
                case .secret: kindStr = "secret"
                case .host: kindStr = "host"
                case .integer(let lo, let hi):
                    kindStr = "integer"
                    minVal = lo
                    maxVal = hi
                case .boolean: kindStr = "boolean"
                case .select(let options):
                    kindStr = "select"
                    opts = options
                }
                return ConfigFieldDTO(
                    key: f.key,
                    label: f.label,
                    kind: kindStr,
                    min: minVal,
                    max: maxVal,
                    options: opts,
                    placeholder: f.placeholder,
                    helpText: f.helpText,
                    isRequired: f.isRequired,
                    defaultValue: f.defaultValue,
                    section: f.section
                )
            }

            let pmDTO = p.processMetrics.map {
                PluginProcessMetricsDTO(
                    pid: $0.pid,
                    cpuPercent: $0.cpuPercent,
                    residentMemoryMB: $0.residentMemoryMB,
                    uptimeSeconds: $0.uptimeSeconds,
                    restartCount: $0.restartCount
                )
            }

            let deviceDTOs: [DeviceSummaryDTO] = p.devices.map { d in
                let ctrlDTOs: [DeviceControlDTO] = d.controls.map { c in
                    switch c {
                    case .toggle(let id, let label, let isOn, let actionID, let payloadKey):
                        return DeviceControlDTO(
                            id: id,
                            kind: "toggle",
                            label: label,
                            boolValue: isOn,
                            stringValue: nil,
                            options: nil,
                            actionID: actionID,
                            payloadKey: payloadKey
                        )
                    case .picker(let id, let label, let selection, let options, let actionID, let payloadKey):
                        return DeviceControlDTO(
                            id: id,
                            kind: "select",
                            label: label,
                            boolValue: nil,
                            stringValue: selection,
                            options: options,
                            actionID: actionID,
                            payloadKey: payloadKey
                        )
                    case .button(let id, let label, _, let actionID):
                        return DeviceControlDTO(
                            id: id,
                            kind: "button",
                            label: label,
                            boolValue: nil,
                            stringValue: nil,
                            options: nil,
                            actionID: actionID,
                            payloadKey: nil
                        )
                    }
                }
                return DeviceSummaryDTO(
                    id: d.id,
                    name: d.name,
                    subtitle: d.subtitle,
                    iconSymbol: d.iconSymbol,
                    statusLabel: d.statusLabel,
                    isHealthy: d.isHealthy,
                    isExposedToHomeKit: d.isExposedToHomeKit,
                    metrics: d.metrics,
                    controls: ctrlDTOs,
                    lastError: d.lastError
                )
            }

            return PluginDTO(
                id: p.id,
                name: p.manifest.name,
                version: p.manifest.version,
                author: p.manifest.author,
                summary: p.manifest.summary,
                iconSymbol: p.manifest.iconSymbol,
                runtimeKind: p.manifest.runtimeKind.rawValue,
                supportsChildBridge: true,
                isEnabled: p.isEnabled,
                bridgeMode: p.bridgeMode.rawValue,
                childBridgeName: p.childBridgeName,
                childBridgePort: p.childBridgePort,
                healthState: healthState,
                healthLabel: healthLabel,
                isHealthy: p.health.isHealthy,
                statusDetail: p.statusDetail,
                settings: p.settings,
                setSecretKeys: p.setSecretKeys.sorted(),
                fields: fieldDTOs,
                actions: p.manifest.actions,
                devices: deviceDTOs,
                exposedAccessoryCount: p.exposedAccessoryCount,
                processMetrics: pmDTO
            )
        }

        let bridgeDTOs: [BridgeDTO] = snap.bridges.map { b in
            BridgeDTO(
                id: b.id,
                name: b.name,
                model: b.model,
                kind: b.kind.rawValue,
                pluginID: b.pluginID,
                category: String(describing: b.category),
                accessoryCount: b.accessoryCount,
                isRunning: b.isRunning,
                isPaired: b.isPaired,
                setupURI: b.setupURI,
                setupCode: b.setupCode,
                deviceID: b.deviceID,
                port: b.port,
                configurationNumber: b.configurationNumber
            )
        }

        let accessoryDTOs: [AccessoryDTO] = snap.accessories.map { a in
            let services = a.services.map { s in
                let chars = s.characteristics.map { c -> CharacteristicDTO in
                    let (jsonVal, valType) = Self.encodeCharacteristicValue(c.value)
                    return CharacteristicDTO(
                        kind: c.kind.canonicalName,
                        value: jsonVal,
                        valueType: valType,
                        displayString: c.value.displayString,
                        isWritable: c.isWritable,
                        minValue: c.minValue,
                        maxValue: c.maxValue,
                        minStep: c.minStep,
                        validValues: c.validValues
                    )
                }
                return ServiceDTO(
                    id: s.id,
                    kind: s.kind.canonicalName,
                    displayName: s.displayName,
                    characteristics: chars
                )
            }
            return AccessoryDTO(
                id: a.id,
                pluginID: a.pluginID,
                accessoryID: a.accessoryID,
                name: a.name,
                manufacturer: a.manufacturer,
                model: a.model,
                category: a.category.rawValue,
                bridgeID: a.bridgeID,
                bridgeName: a.bridgeName,
                isCamera: a.isCamera,
                services: services
            )
        }

        return WebSnapshotDTO(
            hubName: snap.hubName,
            mainBridgePort: snap.mainBridgePort,
            temperatureUnit: snap.temperatureUnit.rawValue,
            preventSystemSleep: snap.preventSystemSleep,
            isRunning: snap.isRunning,
            webDashboard: WebConfigDTO(
                enabled: snap.webDashboardEnabled,
                port: snap.webDashboardPort,
                bindAllInterfaces: snap.webDashboardBindAllInterfaces,
                urls: urls
            ),
            metrics: MetricsDTO(
                cpuPercent: snap.metrics.cpuPercent,
                residentMemoryMB: snap.metrics.residentMemoryMB,
                uptimeSeconds: snap.metrics.uptimeSeconds,
                childProcessCount: snap.metrics.childProcessCount,
                sampledAt: Date()
            ),
            plugins: pluginDTOs,
            bridges: bridgeDTOs,
            accessories: accessoryDTOs,
            recentLogs: snap.recentLogs
        )
    }

    private static func encodeHealth(_ state: PluginHealthState) -> (String, String) {
        switch state {
        case .running: return ("running", "Running")
        case .starting: return ("starting", "Starting")
        case .degraded(let msg): return ("degraded", msg)
        case .error(let msg): return ("error", msg)
        case .disabled: return ("disabled", "Disabled")
        case .stopped: return ("stopped", "Stopped")
        }
    }

    private static func encodeCharacteristicValue(_ value: CharacteristicValue) -> (JSONValue, String) {
        switch value {
        case .bool(let b): return (.bool(b), "bool")
        case .int(let i): return (.int(i), "int")
        case .double(let d): return (.double(d), "double")
        case .string(let s): return (.string(s), "string")
        case .data(let d): return (.string(d.base64EncodedString()), "data")
        case .null: return (.null, "null")
        }
    }
}

// MARK: - API Request Payloads

struct SetEnabledPayload: Decodable {
    let isEnabled: Bool
}

struct BridgeModePayload: Decodable {
    let mode: String?
    let childBridgeName: String?
    let childBridgePort: UInt16?
}

struct SavePluginConfigPayload: Decodable {
    let settings: [String: JSONValue]
    let secrets: [String: String]?
}

struct PerformActionPayload: Decodable {
    let payload: [String: JSONValue]?
}

struct WriteAccessoryPayload: Decodable {
    let pluginID: String
    let accessoryID: String
    let serviceID: String
    let characteristic: String
    let valueType: String
    let value: JSONValue
}

struct UpdateSettingsPayload: Decodable {
    let hubName: String?
    let mainBridgePort: UInt16?
    let clearMainBridgePort: Bool?
    let temperatureUnit: String?
    let preventSystemSleep: Bool?
    let webDashboardEnabled: Bool?
    let webDashboardPort: UInt16?
    let webDashboardBindAllInterfaces: Bool?
}

struct SimpleOKResponse: Encodable {
    let ok: Bool
    let message: String
}

// MARK: - Router

public struct AtriumWebRouter: Sendable {
    public typealias WebConfigChangedHandler = @Sendable (Bool, UInt16, Bool) async -> Void
    public typealias MutationHook = @Sendable () async -> Void

    private let engine: AtriumEngine
    private let activePortProvider: @Sendable () -> UInt16?
    private let activeBindAllProvider: @Sendable () -> Bool
    private let onWebConfigChanged: WebConfigChangedHandler?
    private let onMutation: MutationHook?

    public init(
        engine: AtriumEngine,
        activePortProvider: @escaping @Sendable () -> UInt16?,
        activeBindAllProvider: @escaping @Sendable () -> Bool,
        onWebConfigChanged: WebConfigChangedHandler? = nil,
        onMutation: MutationHook? = nil
    ) {
        self.engine = engine
        self.activePortProvider = activePortProvider
        self.activeBindAllProvider = activeBindAllProvider
        self.onWebConfigChanged = onWebConfigChanged
        self.onMutation = onMutation
    }

    public func handle(_ request: WebHTTPRequest) async -> WebHTTPResponse {
        // Reject cross-site mutating requests using Fetch Metadata (CSRF protection).
        if request.method != "GET" && request.method != "HEAD" {
            if let site = request.header("sec-fetch-site"),
               site != "same-origin" && site != "none"
            {
                return .error(statusCode: 403, reason: "Forbidden", message: "Cross-site requests are blocked.")
            }
        }

        let path = request.path

        // Static SPA & assets
        if request.method == "GET" {
            switch path {
            case "/", "/index.html":
                let nonce = WebHTTPResponse.generateCSPNonce()
                let html = AtriumWebAssets.indexHTML.replacingOccurrences(of: "__CSP_NONCE__", with: nonce)
                return .html(html, cspNonce: nonce)
            case "/assets/app.css":
                return .asset(AtriumWebAssets.appCSS, contentType: "text/css; charset=utf-8")
            case "/assets/app.js":
                return .asset(AtriumWebAssets.appJS, contentType: "application/javascript; charset=utf-8")
            case "/favicon.svg":
                return .asset(AtriumWebAssets.faviconSVG, contentType: "image/svg+xml; charset=utf-8")
            case "/api/snapshot":
                let limit = min(max(Int(request.queryItems["logLimit"] ?? "300") ?? 300, 10), 1000)
                let snap = await engine.snapshot(logLimit: limit)
                let dto = WebSnapshotDTO.from(
                    snap,
                    activeWebPort: activePortProvider(),
                    activeBindAll: activeBindAllProvider()
                )
                return .jsonEncodable(dto)
            case "/api/qr":
                guard let bridgeID = request.queryItems["bridgeId"], !bridgeID.isEmpty else {
                    return .error(statusCode: 400, reason: "Bad Request", message: "Missing bridgeId query parameter.")
                }
                let snap = await engine.snapshot(logLimit: 1)
                guard let bridge = snap.bridges.first(where: { $0.id == bridgeID }),
                      let uri = bridge.setupURI,
                      let png = AtriumWebQRGenerator.makePNG(from: uri)
                else {
                    return .error(statusCode: 404, reason: "Not Found", message: "QR code unavailable for bridge.")
                }
                return .binary(png, contentType: "image/png", cacheControl: "no-store")
            case "/api/logs/export":
                let text = await engine.logHub.exportLogsText(includeDiskHistory: true)
                let stamp = Self.fileDateStamp()
                return .binary(
                    Data(text.utf8),
                    contentType: "text/plain; charset=utf-8",
                    downloadFilename: "Atrium-Logs-\(stamp).log"
                )
            case "/api/backup/export":
                let includeSecrets = request.queryItems["includeSecrets"] != "0" && request.queryItems["includeSecrets"] != "false"
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Atrium-WebBackup-\(UUID().uuidString).zip")
                defer { try? FileManager.default.removeItem(at: tmpURL) }
                do {
                    _ = try await engine.exportBackup(to: tmpURL, includeSecrets: includeSecrets)
                    let data = try Data(contentsOf: tmpURL)
                    let stamp = Self.fileDateStamp()
                    return .binary(
                        data,
                        contentType: "application/zip",
                        downloadFilename: "Atrium-Backup-\(stamp).zip"
                    )
                } catch {
                    return .error(statusCode: 500, reason: "Internal Server Error", message: "Backup failed: \(error.localizedDescription)")
                }
            default:
                // GET /api/cameras/<bridgeId>/snapshot.jpg
                if path.hasPrefix("/api/cameras/") && path.hasSuffix("/snapshot.jpg") {
                    let mid = path
                        .dropFirst("/api/cameras/".count)
                        .dropLast("/snapshot.jpg".count)
                    let bridgeID = String(mid).removingPercentEncoding ?? String(mid)
                    let maxSize = min(max(Int(request.queryItems["maxSize"] ?? "720") ?? 720, 160), 1920)
                    guard let jpeg = await engine.fetchCameraSnapshot(bridgeID: bridgeID, maxPixelSize: maxSize) else {
                        return .error(statusCode: 404, reason: "Not Found", message: "Camera snapshot unavailable.")
                    }
                    return .binary(jpeg, contentType: "image/jpeg", cacheControl: "no-store")
                }
                return .error(statusCode: 404, reason: "Not Found", message: "Route not found: \(path)")
            }
        }

        // Mutating POST routes
        if request.method == "POST" {
            let response = await handlePOST(request)
            if response.statusCode < 400 {
                await onMutation?()
            }
            return response
        }

        return .error(statusCode: 405, reason: "Method Not Allowed", message: "Method \(request.method) not supported.")
    }

    private func handlePOST(_ request: WebHTTPRequest) async -> WebHTTPResponse {
        let path = request.path
        let decoder = JSONDecoder()

        switch path {
        case "/api/hub/restart":
            await engine.restartHub()
            return .jsonEncodable(SimpleOKResponse(ok: true, message: "Restarted Atrium Hub."))

        case "/api/plugins/rescan":
            let count = await engine.discoverExternalPlugins()
            let msg = count > 0
                ? "Discovered \(count) new external plugin(s)."
                : "No new external plugins found in plugins folder."
            return .jsonEncodable(SimpleOKResponse(ok: true, message: msg))

        case "/api/logs/clear":
            await engine.logHub.clear()
            return .jsonEncodable(SimpleOKResponse(ok: true, message: "Cleared live log buffer."))

        case "/api/accessories/write":
            guard let body = try? decoder.decode(WriteAccessoryPayload.self, from: request.body) else {
                return .error(statusCode: 400, reason: "Bad Request", message: "Invalid accessory write payload.")
            }
            let kind = CharacteristicKind(canonicalName: body.characteristic)
            guard let typedValue = Self.decodeCharacteristicValue(type: body.valueType, json: body.value) else {
                return .error(statusCode: 400, reason: "Bad Request", message: "Invalid characteristic value.")
            }
            await engine.writeCharacteristicFromUI(
                pluginID: body.pluginID,
                accessoryID: body.accessoryID,
                serviceID: body.serviceID,
                characteristic: kind,
                value: typedValue
            )
            return .jsonEncodable(SimpleOKResponse(ok: true, message: "Updated accessory."))

        case "/api/settings":
            guard let body = try? decoder.decode(UpdateSettingsPayload.self, from: request.body) else {
                return .error(statusCode: 400, reason: "Bad Request", message: "Invalid settings payload.")
            }
            do {
                let current = await engine.snapshot(logLimit: 1)
                if let unitRaw = body.temperatureUnit, let unit = TemperatureDisplayUnit(rawValue: unitRaw) {
                    try await engine.setTemperatureUnit(unit)
                }
                if let preventSleep = body.preventSystemSleep {
                    try await engine.setPreventSystemSleep(preventSleep)
                }
                if body.hubName != nil || body.mainBridgePort != nil || body.clearMainBridgePort == true {
                    let nextName = body.hubName ?? current.hubName
                    let nextPort: UInt16? = (body.clearMainBridgePort == true) ? nil : (body.mainBridgePort ?? current.mainBridgePort)
                    try await engine.updateMainBridgeConfig(name: nextName, port: nextPort)
                }
                if body.webDashboardEnabled != nil || body.webDashboardPort != nil || body.webDashboardBindAllInterfaces != nil {
                    let enabled = body.webDashboardEnabled ?? current.webDashboardEnabled
                    let port = body.webDashboardPort ?? current.webDashboardPort
                    let bindAll = body.webDashboardBindAllInterfaces ?? current.webDashboardBindAllInterfaces
                    try await engine.updateWebDashboardConfig(enabled: enabled, port: port, bindAllInterfaces: bindAll)
                    // Defer rebinding slightly so the HTTP response finishes flushing first.
                    let handler = onWebConfigChanged
                    Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        await handler?(enabled, port, bindAll)
                    }
                }
                return .jsonEncodable(SimpleOKResponse(ok: true, message: "Settings saved."))
            } catch {
                return .error(statusCode: 500, reason: "Internal Server Error", message: error.localizedDescription)
            }

        case "/api/backup/restore":
            guard !request.body.isEmpty else {
                return .error(statusCode: 400, reason: "Bad Request", message: "Empty backup archive upload.")
            }
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("Atrium-WebRestore-\(UUID().uuidString).zip")
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            do {
                try request.body.write(to: tmpURL, options: .atomic)
                let summary = try await engine.restoreBackup(from: tmpURL)
                return .jsonEncodable(
                    SimpleOKResponse(
                        ok: true,
                        message: "Restored backup for '\(summary.manifest.hubName)' and restarted Atrium Hub."
                    )
                )
            } catch {
                return .error(statusCode: 400, reason: "Bad Request", message: "Restore failed: \(error.localizedDescription)")
            }

        default:
            break
        }

        // Dynamic path routes:
        // POST /api/plugins/<pluginID>/enabled
        // POST /api/plugins/<pluginID>/restart
        // POST /api/plugins/<pluginID>/bridge-mode
        // POST /api/plugins/<pluginID>/config
        // POST /api/plugins/<pluginID>/actions/<actionID>
        // POST /api/bridges/<bridgeID>/reset-pairing
        let segments = path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }

        if segments.count == 4 && segments[0] == "api" && segments[1] == "bridges" && segments[3] == "reset-pairing" {
            let bridgeID = segments[2]
            do {
                try await engine.resetPairing(forBridgeID: bridgeID)
                return .jsonEncodable(SimpleOKResponse(ok: true, message: "HomeKit pairing reset. Ready to pair again."))
            } catch {
                return .error(statusCode: 500, reason: "Internal Server Error", message: error.localizedDescription)
            }
        }

        if segments.count >= 4 && segments[0] == "api" && segments[1] == "plugins" {
            let pluginID = segments[2]
            let sub = segments[3]

            switch sub {
            case "enabled":
                guard let body = try? decoder.decode(SetEnabledPayload.self, from: request.body) else {
                    return .error(statusCode: 400, reason: "Bad Request", message: "Invalid enabled payload.")
                }
                await engine.setPluginEnabled(pluginID, isEnabled: body.isEnabled)
                return .jsonEncodable(SimpleOKResponse(ok: true, message: body.isEnabled ? "Plugin enabled." : "Plugin disabled."))

            case "restart":
                await engine.restartPlugin(pluginID)
                return .jsonEncodable(SimpleOKResponse(ok: true, message: "Restarted plugin."))

            case "bridge-mode":
                guard let body = try? decoder.decode(BridgeModePayload.self, from: request.body) else {
                    return .error(statusCode: 400, reason: "Bad Request", message: "Invalid bridge-mode payload.")
                }
                do {
                    if let modeStr = body.mode, let mode = PluginBridgeMode(rawValue: modeStr) {
                        await engine.setPluginBridgeMode(pluginID, mode: mode)
                    }
                    if body.childBridgeName != nil || body.childBridgePort != nil {
                        try await engine.updateChildBridgeConfig(
                            pluginID: pluginID,
                            name: body.childBridgeName,
                            port: body.childBridgePort
                        )
                    }
                    return .jsonEncodable(SimpleOKResponse(ok: true, message: "Updated bridge settings."))
                } catch {
                    return .error(statusCode: 500, reason: "Internal Server Error", message: error.localizedDescription)
                }

            case "config":
                guard let body = try? decoder.decode(SavePluginConfigPayload.self, from: request.body) else {
                    return .error(statusCode: 400, reason: "Bad Request", message: "Invalid plugin configuration payload.")
                }
                do {
                    try await engine.updatePluginConfiguration(
                        pluginID: pluginID,
                        settings: body.settings,
                        secrets: body.secrets ?? [:]
                    )
                    return .jsonEncodable(SimpleOKResponse(ok: true, message: "Saved configuration."))
                } catch {
                    return .error(statusCode: 400, reason: "Bad Request", message: error.localizedDescription)
                }

            case "actions" where segments.count == 5:
                let actionID = segments[4]
                let body = (try? decoder.decode(PerformActionPayload.self, from: request.body))
                do {
                    let result = try await engine.performPluginAction(
                        pluginID: pluginID,
                        actionID: actionID,
                        payload: body?.payload ?? [:]
                    )
                    return .jsonEncodable(result, statusCode: result.ok ? 200 : 400, reason: result.ok ? "OK" : "Bad Request")
                } catch {
                    return .error(statusCode: 500, reason: "Internal Server Error", message: error.localizedDescription)
                }

            default:
                break
            }
        }

        return .error(statusCode: 404, reason: "Not Found", message: "POST route not found: \(path)")
    }

    private static func decodeCharacteristicValue(type: String, json: JSONValue) -> CharacteristicValue? {
        switch type {
        case "bool":
            if let b = json.boolValue { return .bool(b) }
            if let i = json.intValue { return .bool(i != 0) }
            return nil
        case "int":
            if let i = json.intValue { return .int(i) }
            if let d = json.doubleValue { return .int(Int(d.rounded())) }
            if let b = json.boolValue { return .int(b ? 1 : 0) }
            return nil
        case "double":
            if let d = json.doubleValue { return .double(d) }
            if let i = json.intValue { return .double(Double(i)) }
            return nil
        case "string":
            if let s = json.stringValue { return .string(s) }
            return nil
        default:
            if let b = json.boolValue { return .bool(b) }
            if let i = json.intValue { return .int(i) }
            if let d = json.doubleValue { return .double(d) }
            if let s = json.stringValue { return .string(s) }
            return nil
        }
    }

    private static func fileDateStamp() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd-HHmmss"
        return fmt.string(from: Date())
    }
}
