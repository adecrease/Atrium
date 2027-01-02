import AtriumCore
import AtriumHAP
import AtriumSDK
import Foundation
import os
import Testing
@testable import AtriumNestPlugin

private final class MockSDMTransport: NestHTTPTransport, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: String
        let authorization: String?
        let body: Data?
    }

    private let lock = OSAllocatedUnfairLock(initialState: [RecordedRequest]())
    private let handler: @Sendable (URLRequest) async throws -> (Int, Data)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Int, Data)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url?.absoluteString ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: request.httpBody
        )
        lock.withLock { $0.append(rec) }

        let (status, data) = try await handler(request)
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://smartdevicemanagement.googleapis.com")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, http)
    }

    func recordedRequests() -> [RecordedRequest] {
        lock.withLock { $0 }
    }
}

private func makeSDMDevicesResponse(
    projectID: String = "proj-123",
    deviceID: String = "AVPHwEuBfnPOnTqzVFT4IONX2Qqhu9EJ4ubO-bNnQee",
    customName: String = "",
    roomName: String = "Hallway",
    ambientTemp: Double = 21.2,
    humidity: Double = 46,
    mode: String = "HEAT",
    hvacStatus: String = "HEATING",
    heatCelsius: Double = 22.0,
    coolCelsius: Double = 25.0,
    ecoMode: String = "OFF",
    fanTimerMode: String = "OFF",
    scale: String = "FAHRENHEIT"
) -> Data {
    let payload: [String: Any] = [
        "devices": [
            [
                "name": "enterprises/\(projectID)/devices/\(deviceID)",
                "type": "sdm.devices.types.THERMOSTAT",
                "traits": [
                    "sdm.devices.traits.Connectivity": ["status": "ONLINE"],
                    "sdm.devices.traits.Info": ["customName": customName],
                    "sdm.devices.traits.Temperature": ["ambientTemperatureCelsius": ambientTemp],
                    "sdm.devices.traits.Humidity": ["ambientHumidityPercent": humidity],
                    "sdm.devices.traits.Settings": ["temperatureScale": scale],
                    "sdm.devices.traits.ThermostatMode": [
                        "mode": mode,
                        "availableModes": ["HEAT", "COOL", "HEATCOOL", "OFF"],
                    ],
                    "sdm.devices.traits.ThermostatHvac": ["status": hvacStatus],
                    "sdm.devices.traits.ThermostatTemperatureSetpoint": [
                        "heatCelsius": heatCelsius,
                        "coolCelsius": coolCelsius,
                    ],
                    "sdm.devices.traits.ThermostatEco": [
                        "availableModes": ["OFF", "MANUAL_ECO"],
                        "mode": ecoMode,
                        "heatCelsius": 15.5,
                        "coolCelsius": 27.5,
                    ],
                    "sdm.devices.traits.Fan": [
                        "timerMode": fanTimerMode,
                    ],
                ],
                "parentRelations": [
                    [
                        "parent": "enterprises/\(projectID)/structures/S1/rooms/R1",
                        "displayName": roomName,
                    ],
                ],
            ],
            // Non-thermostat device should be ignored cleanly
            [
                "name": "enterprises/\(projectID)/devices/CAM-IGNORED",
                "type": "sdm.devices.types.CAMERA",
                "traits": [:],
            ],
        ],
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

@Suite("AtriumNestPlugin Official Google SDM API")
struct NestPluginTests {
    @Test("NestSDMStateStore parses SDM thermostat traits, ignores cameras, and merges Pub/Sub deltas")
    func sdmStateStoreParsingAndPubSubMerge() throws {
        struct DevicesWrapper: Decodable {
            let devices: [SDMDevicePayload]
        }
        let data = makeSDMDevicesResponse(
            roomName: "Living Room",
            ambientTemp: 21.11,
            humidity: 48,
            mode: "HEATCOOL",
            hvacStatus: "COOLING",
            heatCelsius: 20.0,
            coolCelsius: 24.5
        )
        let decoded = try JSONDecoder().decode(DevicesWrapper.self, from: data)

        var store = NestSDMStateStore()
        store.replaceDevices(decoded.devices)

        let list = store.buildThermostats()
        #expect(list.count == 1)
        let t1 = try #require(list.first)
        #expect(t1.name == "Living Room Thermostat")
        #expect(t1.temperatureScale == .fahrenheit)
        #expect(t1.thermostatMode == .heatCool)
        #expect(t1.hapTargetHeatingCoolingState == 3)
        #expect(t1.hvacState == .cooling)
        #expect(t1.hapCurrentTemperature == 21.1)
        #expect(t1.hapHeatingThresholdTemperature == 20.0)
        #expect(t1.hapCoolingThresholdTemperature == 24.5)
        #expect(t1.hapCurrentRelativeHumidity == 48)
        #expect(t1.hasFan == true)
        #expect(t1.hasEcoMode == true)
        #expect(t1.hapValidTargetModes == [0, 1, 2, 3])

        // Merge a partial Pub/Sub resourceUpdate switching to MANUAL_ECO
        let merged = store.mergeTraits(
            resourceName: t1.resourceName,
            updatedTraits: [
                "sdm.devices.traits.ThermostatEco": ["mode": .string("MANUAL_ECO")],
                "sdm.devices.traits.Temperature": ["ambientTemperatureCelsius": .double(22.4)],
            ]
        )
        #expect(merged == true)
        let t2 = try #require(store.buildThermostats().first)
        #expect(t2.isEcoActive == true)
        #expect(t2.effectiveMode == .eco)
        #expect(t2.hapCurrentTemperature == 22.4)
        #expect(t2.hapHeatingThresholdTemperature == 15.5)
        #expect(t2.hapCoolingThresholdTemperature == 27.5)
    }

    @Test("NestSDMClient exchanges auth code, retries 401, and enforces 1.5°C deadband on SetRange")
    func sdmClientAuthRetryAndSetRange() async throws {
        let listCalls = OSAllocatedUnfairLock(initialState: 0)
        let capturedRefresh = OSAllocatedUnfairLock<String?>(initialState: nil)
        let lastCommandBody = OSAllocatedUnfairLock<Data?>(initialState: nil)

        let transport = MockSDMTransport { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("oauth2.googleapis.com/token") {
                let bodyStr = String(data: req.httpBody ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("grant_type=authorization_code") {
                    return (200, Data(#"{"access_token":"access-1","refresh_token":"1//saved-refresh","expires_in":3600}"#.utf8))
                }
                return (200, Data(#"{"access_token":"access-2","expires_in":3600}"#.utf8))
            } else if url.contains("/enterprises/proj-123/devices") && !url.contains(":executeCommand") {
                let n = listCalls.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n == 1 {
                    return (401, Data(#"{"error":{"message":"Invalid Credentials"}}"#.utf8))
                }
                return (200, makeSDMDevicesResponse(mode: "HEATCOOL", heatCelsius: 20.0, coolCelsius: 22.0))
            } else if url.contains(":executeCommand") {
                lastCommandBody.withLock { $0 = req.httpBody }
                return (200, Data(#"{}"#.utf8))
            }
            return (404, Data())
        }

        let creds = NestSDMCredentials(
            projectID: "proj-123",
            clientID: "client-abc",
            clientSecret: "secret-xyz",
            refreshToken: "1//old-rest-only-refresh",
            authorizationCode: "4/0A-one-time-code",
            pubsubSubscription: "projects/my-gcp/subscriptions/nest-sub"
        )
        let authURL = try #require(creds.partnerConnectionsAuthURL())
        #expect(authURL.absoluteString.contains("nestservices.google.com/partnerconnections/proj-123/auth"))
        #expect(authURL.absoluteString.contains("sdm.service"))
        #expect(authURL.absoluteString.contains("pubsub"))

        let client = NestSDMClient(
            credentials: creds,
            transport: transport,
            writeDebounceDuration: .milliseconds(20),
            onRefreshTokenAcquired: { token in
                capturedRefresh.withLock { $0 = token }
            }
        )

        // First devices.list returns 401 -> client refreshes with new refresh_token and retries cleanly
        let list = try await client.listThermostats()
        #expect(list.count == 1)
        #expect(listCalls.withLock { $0 } == 2)
        #expect(capturedRefresh.withLock { $0 } == "1//saved-refresh")

        // Set heating threshold to 21.5 when cooling is 22.0 -> deadband enforcement bumps coolCelsius to 23.0
        try await client.setHeatingThreshold(deviceID: list[0].deviceID, celsius: 21.5)
        try await client.flushPendingSetpoints(forDeviceID: list[0].deviceID)

        let cmdData = try #require(lastCommandBody.withLock { $0 })
        let json = try #require(try JSONSerialization.jsonObject(with: cmdData) as? [String: Any])
        #expect(json["command"] as? String == "sdm.devices.commands.ThermostatTemperatureSetpoint.SetRange")
        let params = try #require(json["params"] as? [String: Any])
        #expect(params["heatCelsius"] as? Double == 21.5)
        #expect(params["coolCelsius"] as? Double == 23.0)
    }

    @Test("AtriumNestPlugin integrates end-to-end with AtriumEngine HAP Bridge using official SDM API")
    func nestSDMEndToEndWithEngine() async throws {
        let commandPayloads = OSAllocatedUnfairLock<[Data]>(initialState: [])

        let transport = MockSDMTransport { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("oauth2.googleapis.com/token") {
                return (200, Data(#"{"access_token":"sdm-access-e2e","refresh_token":"1//auto-saved-refresh","expires_in":3600}"#.utf8))
            } else if url.contains("/enterprises/proj-e2e/devices") && !url.contains(":executeCommand") {
                return (200, makeSDMDevicesResponse(
                    projectID: "proj-e2e",
                    deviceID: "THERM-GEN3-1",
                    customName: "Upstairs",
                    ambientTemp: 20.6,
                    humidity: 44,
                    mode: "HEAT",
                    hvacStatus: "HEATING",
                    heatCelsius: 21.5
                ))
            } else if url.contains(":executeCommand") {
                if let body = req.httpBody {
                    commandPayloads.withLock { $0.append(body) }
                }
                return (200, Data(#"{}"#.utf8))
            }
            return (404, Data())
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-nest-sdm-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let secrets = InMemorySecretStore()
        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: secrets,
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = AtriumNestPlugin(transport: transport, writeDebounceDuration: .milliseconds(25))
        await engine.registerPlugin(plugin)
        await engine.start()

        try await engine.updatePluginConfiguration(
            pluginID: "dev.atrium.nest",
            settings: [
                "projectId": .string("proj-e2e"),
                "clientId": .string("client-e2e"),
                "pollIntervalSeconds": .int(60),
                "fanDurationMinutes": .int(30),
                "exposeFan": .bool(true),
                "exposeEcoSwitch": .bool(true),
            ],
            secrets: [
                "clientSecret": "secret-e2e",
                "authorizationCode": "4/0A-e2e-code",
            ]
        )

        // Verify Generate Google Auth URL action works cleanly
        let authAction = try await engine.performPluginAction(pluginID: "dev.atrium.nest", actionID: "buildAuthURL")
        #expect(authAction.ok == true)
        #expect(authAction.message.contains("nestservices.google.com/partnerconnections/proj-e2e/auth"))

        // Wait for SDM device sync -> HomeKit Thermostat registration
        var thermostatAcc: ExposedAccessorySnapshot?
        for _ in 0..<40 {
            let snap = await engine.snapshot()
            if let acc = snap.accessories.first(where: { $0.pluginID == "dev.atrium.nest" }) {
                thermostatAcc = acc
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let acc = try #require(thermostatAcc)
        #expect(acc.name == "Upstairs Thermostat")
        #expect(acc.category == .thermostat)
        #expect(acc.services.contains(where: { $0.id == "thermostat" && $0.kind == .thermostat }))
        #expect(acc.services.contains(where: { $0.id == "fan" && $0.kind == .fan }))
        #expect(acc.services.contains(where: { $0.id == "eco" && $0.kind == .switch }))

        // Confirm authorizationCode was exchanged, refreshToken saved, and one-time code cleared
        let savedRefresh = try await secrets.loadString(account: "plugin.dev.atrium.nest.refreshToken")
        let remainingCode = try await secrets.loadString(account: "plugin.dev.atrium.nest.authorizationCode")
        #expect(savedRefresh == "1//auto-saved-refresh")
        #expect(remainingCode == nil)

        // Write Eco Switch & Fan Switch through HomeKit UI write path -> official SDM executeCommand calls
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.nest",
            accessoryID: acc.accessoryID,
            serviceID: "eco",
            characteristic: .on,
            value: .bool(true)
        )
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.nest",
            accessoryID: acc.accessoryID,
            serviceID: "fan",
            characteristic: .on,
            value: .bool(true)
        )

        try await Task.sleep(for: .milliseconds(100))
        let cmds = commandPayloads.withLock { $0 }.compactMap { String(data: $0, encoding: .utf8) }
        #expect(cmds.contains(where: { $0.contains("ThermostatEco.SetMode") && $0.contains("MANUAL_ECO") }))
        #expect(cmds.contains(where: { $0.contains("Fan.SetTimer") && $0.contains("1800s") }))

        await engine.stop()
    }

    @Test("Debounced setpoint timer executes SetHeat without self-cancelling the HTTP request task")
    func debouncedSetpointDoesNotSelfCancel() async throws {
        let sentCommandBody = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let sawCancelledTask = OSAllocatedUnfairLock<Bool>(initialState: false)

        let transport = MockSDMTransport { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("oauth2.googleapis.com/token") {
                return (200, Data(#"{"access_token":"access-debounce","expires_in":3600}"#.utf8))
            } else if url.contains("/enterprises/proj-deb/devices") && !url.contains(":executeCommand") {
                return (200, makeSDMDevicesResponse(
                    projectID: "proj-deb",
                    deviceID: "THERM-DEB-1",
                    mode: "HEAT",
                    heatCelsius: 21.0
                ))
            } else if url.contains(":executeCommand") {
                if Task.isCancelled {
                    sawCancelledTask.withLock { $0 = true }
                    throw URLError(.cancelled)
                }
                sentCommandBody.withLock { $0 = req.httpBody }
                return (200, Data(#"{}"#.utf8))
            }
            return (404, Data())
        }

        let creds = NestSDMCredentials(
            projectID: "proj-deb",
            clientID: "client-deb",
            clientSecret: "secret-deb",
            refreshToken: "1//refresh-deb"
        )
        let client = NestSDMClient(
            credentials: creds,
            transport: transport,
            writeDebounceDuration: .milliseconds(30)
        )

        let list = try await client.listThermostats()
        #expect(list.count == 1)

        // Trigger debounced target write WITHOUT calling flushPendingSetpoints manually
        try await client.setTargetTemperature(deviceID: list[0].deviceID, celsius: 20.0)
        try await Task.sleep(for: .milliseconds(150))

        #expect(sawCancelledTask.withLock { $0 } == false)
        let body = try #require(sentCommandBody.withLock { $0 })
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["command"] as? String == "sdm.devices.commands.ThermostatTemperatureSetpoint.SetHeat")
        let params = try #require(json["params"] as? [String: Any])
        #expect(params["heatCelsius"] as? Double == 20.0)
    }
}
