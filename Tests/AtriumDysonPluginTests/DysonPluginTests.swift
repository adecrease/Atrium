import AtriumCore
import AtriumHAP
import AtriumSDK
import CommonCrypto
import Foundation
import os
import Testing
@testable import AtriumDysonPlugin

private func encryptDysonLocalCredentialsForTest(apPasswordHash: String) -> String {
    let plaintext = Data("{\"serial\":\"XX1-US-TEST\",\"apPasswordHash\":\"\(apPasswordHash)\"}".utf8)
    let bufSize = plaintext.count + kCCBlockSizeAES128
    var out = Data(count: bufSize)
    var outLen: size_t = 0
    _ = out.withUnsafeMutableBytes { outBuf in
        plaintext.withUnsafeBytes { inBuf in
            DysonCredentialCrypto.aesKey.withUnsafeBytes { keyBuf in
                DysonCredentialCrypto.aesIV.withUnsafeBytes { ivBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBuf.baseAddress,
                        DysonCredentialCrypto.aesKey.count,
                        ivBuf.baseAddress,
                        inBuf.baseAddress,
                        plaintext.count,
                        outBuf.baseAddress,
                        bufSize,
                        &outLen
                    )
                }
            }
        }
    }
    return out.prefix(outLen).base64EncodedString()
}

private final class MockDysonHTTPTransport: DysonHTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Int, Data)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Int, Data)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (code, data) = try await handler(request)
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://appapi.cp.dyson.com")!,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, http)
    }
}

private final class MockDysonByteStream: DysonByteStream, @unchecked Sendable {
    private struct State {
        var rxQueue: [Data] = []
        var waiters: [CheckedContinuation<Data, any Error>] = []
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onSend: @Sendable (Data, MockDysonByteStream) -> Void

    init(onSend: @escaping @Sendable (Data, MockDysonByteStream) -> Void) {
        self.onSend = onSend
    }

    func pushRx(_ data: Data) {
        let waiter: CheckedContinuation<Data, any Error>? = state.withLock { st in
            if !st.waiters.isEmpty {
                return st.waiters.removeFirst()
            }
            st.rxQueue.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    func send(_ data: Data) async throws {
        onSend(data, self)
    }

    func receiveChunk(timeoutSeconds: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<Data, any Error>? = state.withLock { st in
                if !st.rxQueue.isEmpty {
                    return .success(st.rxQueue.removeFirst())
                }
                if st.closed {
                    return .failure(DysonMQTTError.disconnected)
                }
                st.waiters.append(cont)
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    func close() async {
        let pending = state.withLock { st -> [CheckedContinuation<Data, any Error>] in
            st.closed = true
            let w = st.waiters
            st.waiters.removeAll()
            return w
        }
        for w in pending {
            w.resume(throwing: DysonMQTTError.disconnected)
        }
    }
}

private final class MockDysonStreamFactory: DysonStreamFactory, @unchecked Sendable {
    private let handler: @Sendable (String) -> MockDysonByteStream

    init(handler: @escaping @Sendable (String) -> MockDysonByteStream) {
        self.handler = handler
    }

    func connect(host: String, port: UInt16, timeoutSeconds: TimeInterval) async throws -> any DysonByteStream {
        handler(host)
    }
}

@Suite("AtriumDysonPlugin AES Crypto, MyDyson OTP, MQTT 3.1 & HomeKit")
struct DysonPluginTests {
    @Test("AES-256-CBC decrypts Dyson LocalCredentials and Link SHA-512 normalizes 8-char passwords")
    func cryptoAndCloudOTPImport() async throws {
        let encrypted = encryptDysonLocalCredentialsForTest(apPasswordHash: "Base64LocalMqttPasswordHash1234567890==")
        let decrypted = try DysonCredentialCrypto.decryptLocalCredentials(encrypted)
        #expect(decrypted == "Base64LocalMqttPasswordHash1234567890==")

        // 8-char Wi-Fi sticker password gets SHA-512 base64 hashed; existing base64 hash stays untouched
        let hashedLink = DysonCredentialCrypto.normalizeLocalPassword("abcd1234")
        #expect(hashedLink.count == 88) // 64-byte SHA-512 base64
        #expect(DysonCredentialCrypto.normalizeLocalPassword(decrypted) == decrypted)

        // End-to-end 2-step MyDyson email OTP + manifest import (HP7C 527K + Pure Cool 438)
        let manifestPayload: [[String: Any]] = [
            [
                "Serial": "HP7-US-AAA1111A",
                "Name": "Bedroom HP7C",
                "ProductType": "527",
                "Version": "527KPF.01.02.003.0001",
                "LocalCredentials": encrypted,
            ],
            [
                "Serial": "PC1-US-BBB2222B",
                "Name": "Office Pure Cool",
                "ProductType": "438",
                "Version": "438EPF.02.01.001.0001",
                "LocalCredentials": encrypted,
            ],
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestPayload)

        let transport = MockDysonHTTPTransport { req in
            let path = req.url?.path ?? ""
            if path.contains("Android/version") {
                return (200, Data(#""5.0.21061""#.utf8))
            } else if path.contains("email/userstatus") {
                return (200, Data(#"{"accountStatus":"ACTIVE"}"#.utf8))
            } else if path.contains("email/auth") {
                return (200, Data(#"{"challengeId":"chal-xyz-99"}"#.utf8))
            } else if path.contains("email/verify") {
                return (200, Data(#"{"token":"bearer-dyson-tok","tokenType":"Bearer"}"#.utf8))
            } else if path.contains("provisioningservice/manifest") {
                return (200, manifestData)
            }
            return (404, Data())
        }

        let cloud = DysonCloudClient(countryCode: "US", transport: transport)
        let challenge = try await cloud.requestEmailOTP(email: "user@example.com", countryCode: "US")
        #expect(challenge == "chal-xyz-99")

        let imported = try await cloud.verifyOTPAndFetchDevices(
            email: "user@example.com",
            password: "secret",
            challengeID: challenge,
            otpCode: "654321"
        )
        #expect(imported.count == 2)
        #expect(imported[0].device.productType == "527K")
        #expect(imported[0].device.family == .pureHotCool)
        #expect(imported[0].localMQTTPassword == "Base64LocalMqttPasswordHash1234567890==")
        #expect(imported[1].device.productType == "438E")
        #expect(imported[1].device.family == .pureCool)
    }

    @Test("MQTTCodec round-trips CONNECT, SUBSCRIBE, PUBLISH QoS 0/1 and DysonDeviceState parses HP7C telemetry")
    func mqttCodecAndHP7CStateParsing() throws {
        let pub = MQTTCodec.encodePublish(
            topic: "527K/HP7-US-AAA1111A/status/current",
            payload: Data(#"{"msg":"CURRENT-STATE"}"#.utf8),
            qos: 1,
            packetID: 42
        )
        var buf = pub
        let decoded = try MQTTCodec.decodeNextPacket(from: &buf)
        #expect(decoded == .publish(
            topic: "527K/HP7-US-AAA1111A/status/current",
            payload: Data(#"{"msg":"CURRENT-STATE"}"#.utf8),
            qos: 1,
            packetID: 42
        ))
        #expect(buf.isEmpty)

        var state = DysonDeviceState()
        let stateMsg: [String: JSONValue] = [
            "msg": .string("CURRENT-STATE"),
            "product-state": .object([
                "fpwr": .string("ON"),
                "fnst": .string("FAN"),
                "fnsp": .string("0006"),
                "auto": .string("OFF"),
                "oson": .string("OION"),
                "nmod": .string("ON"),
                "fdir": .string("ON"),
                "hmod": .string("HEAT"),
                "hsta": .string("HEAT"),
                "hmax": .string("2962"), // 296.2 K = 23.05°C -> 23.1°C
                "hflr": .string("0082"),
            ]),
        ]
        state.applyMQTTMessage(stateMsg, family: .pureHotCool)
        #expect(state.isOn == true)
        #expect(state.fanSpeed == 6)
        #expect(state.hapRotationSpeedPercent == 60)
        #expect(state.isOscillating == true)
        #expect(state.oscillationUsesOION == true)
        #expect(state.isNightMode == true)
        #expect(state.isHeatModeEnabled == true)
        #expect(state.isActivelyHeating == true)
        #expect(state.heatTargetCelsius == 23.1)
        #expect(state.effectiveFilterLifePercent == 82)

        let envMsg: [String: JSONValue] = [
            "msg": .string("ENVIRONMENTAL-CURRENT-SENSOR-DATA"),
            "data": .object([
                "tact": .string("2947"), // 294.7 K = 21.55°C -> 21.6°C
                "hact": .string("0044"),
                "p25r": .string("0008"),
                "p10r": .string("0014"),
                "va10": .string("0020"), // 2.0
                "noxl": .string("0010"), // 1.0
            ]),
        ]
        state.applyMQTTMessage(envMsg, family: .pureHotCool)
        #expect(state.temperatureCelsius == 21.6)
        #expect(state.humidityPercent == 44)
        #expect(state.pm25 == 8)
        #expect(state.homeKitAirQualityRating == 1) // Excellent
    }

    @Test("AtriumDysonPlugin connects to HP7C over local MQTT, exposes AirPurifier + HeaterCooler + Sensors, and sends STATE-SET")
    func dysonPluginEndToEndWithEngine() async throws {
        let sentCommands = OSAllocatedUnfairLock<[String]>(initialState: [])

        let streamFactory = MockDysonStreamFactory { _ in
            MockDysonByteStream { rawOut, stream in
                var rx = rawOut
                guard let firstByte = rx.first else { return }
                let pktType = (firstByte >> 4) & 0x0F
                if pktType == 1 {
                    // CONNECT -> send CONNACK accepted
                    stream.pushRx(Data([0x20, 0x02, 0x00, 0x00]))
                } else if pktType == 8 {
                    // SUBSCRIBE -> send SUBACK + initial CURRENT-STATE + ENVIRONMENTAL-CURRENT-SENSOR-DATA
                    stream.pushRx(Data([0x90, 0x03, 0x00, 0x01, 0x00]))
                    let curState = Data(#"{"msg":"CURRENT-STATE","product-state":{"fpwr":"ON","fnst":"FAN","fnsp":"0004","auto":"OFF","oson":"OFF","nmod":"OFF","fdir":"ON","hmod":"OFF","hsta":"OFF","hmax":"2952","hflr":"0090"}}"#.utf8)
                    let envState = Data(#"{"msg":"ENVIRONMENTAL-CURRENT-SENSOR-DATA","data":{"tact":"2942","hact":"0045","p25r":"0007","p10r":"0012","va10":"0015","noxl":"0010"}}"#.utf8)
                    stream.pushRx(MQTTCodec.encodePublish(topic: "527K/HP7-US-TEST1/status/current", payload: curState))
                    stream.pushRx(MQTTCodec.encodePublish(topic: "527K/HP7-US-TEST1/status/current", payload: envState))
                } else if pktType == 3 {
                    // Outbound PUBLISH from plugin
                    if let pkt = try? MQTTCodec.decodeNextPacket(from: &rx),
                       case .publish(_, let payload, let qos, let pid) = pkt,
                       let text = String(data: payload, encoding: .utf8)
                    {
                        if qos == 1, let pid {
                            stream.pushRx(MQTTCodec.encodePuback(packetID: pid))
                        }
                        if text.contains("STATE-SET") {
                            sentCommands.withLock { $0.append(text) }
                        }
                    }
                }
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-dyson-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = AtriumDysonPlugin(streamFactory: streamFactory, enableBonjourDiscovery: false)
        await engine.registerPlugin(plugin)
        await engine.start()

        try await engine.updatePluginConfiguration(
            pluginID: "dev.atrium.dyson",
            settings: [
                "manualSerial": .string("HP7-US-TEST1"),
                "manualName": .string("Master HP7C"),
                "manualProductType": .string("527K"),
                "manualHost": .string("192.168.0.77"),
                "exposeHeater": .bool(true),
                "exposeAirQualitySensor": .bool(true),
                "exposeTempHumiditySensors": .bool(true),
                "exposeNightModeSwitch": .bool(true),
                "exposeJetFocusSwitch": .bool(true),
            ],
            secrets: ["manualPassword": "MyBase64LocalMqttPasswordHashValue1234567890=="]
        )

        let addRes = try await engine.performPluginAction(pluginID: "dev.atrium.dyson", actionID: "addManualFan")
        #expect(addRes.ok == true)

        // Wait for local MQTT connect + HomeKit accessory registration
        var dysonAcc: ExposedAccessorySnapshot?
        for _ in 0..<40 {
            let snap = await engine.snapshot()
            if let acc = snap.accessories.first(where: { $0.pluginID == "dev.atrium.dyson" }) {
                dysonAcc = acc
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let acc = try #require(dysonAcc)
        #expect(acc.name == "Master HP7C")
        #expect(acc.category == .airPurifier)
        #expect(acc.services.contains(where: { $0.id == "purifier" && $0.kind == .airPurifier }))
        let thermoSvc = try #require(acc.services.first(where: { $0.id == "thermostat" && $0.kind == .thermostat }))
        let targetModeCh = try #require(thermoSvc.characteristics.first(where: { $0.kind == .targetHeatingCoolingState }))
        #expect(targetModeCh.validValues == [0, 1]) // Off / Heat only; Cool uses AirPurifier slider
        #expect(acc.services.contains(where: { $0.kind == .airQualitySensor }))
        #expect(acc.services.contains(where: { $0.kind == .temperatureSensor }))
        #expect(acc.services.contains(where: { $0.kind == .humiditySensor }))
        #expect(acc.services.contains(where: { $0.id == "nightmode" && $0.kind == .switch }))
        #expect(acc.services.contains(where: { $0.id == "jetfocus" && $0.kind == .switch }))

        // While in Cool mode (hmod=OFF initially), changing targetTemperature must NOT enable the heater
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.dyson",
            accessoryID: acc.accessoryID,
            serviceID: "thermostat",
            characteristic: .targetTemperature,
            value: .double(25.0)
        )
        try await Task.sleep(for: .milliseconds(60))
        #expect(sentCommands.withLock { $0 }.contains(where: { $0.contains("\"hmax\"") }) == false)

        // Switch Thermostat to Heat mode -> sends atomic STATE-SET with hmod=HEAT & fpwr=ON
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.dyson",
            accessoryID: acc.accessoryID,
            serviceID: "thermostat",
            characteristic: .targetHeatingCoolingState,
            value: .int(1)
        )

        // Now in Heat mode, changing targetTemperature sends hmax
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.dyson",
            accessoryID: acc.accessoryID,
            serviceID: "thermostat",
            characteristic: .targetTemperature,
            value: .double(24.0)
        )

        // Toggle Night Mode ON via HomeKit UI write -> sends STATE-SET {"nmod":"ON"}
        await engine.writeCharacteristicFromUI(
            pluginID: "dev.atrium.dyson",
            accessoryID: acc.accessoryID,
            serviceID: "nightmode",
            characteristic: .on,
            value: .bool(true)
        )

        try await Task.sleep(for: .milliseconds(80))
        let cmds = sentCommands.withLock { $0 }
        #expect(cmds.contains(where: { $0.contains("\"hmod\":\"HEAT\"") && $0.contains("\"fpwr\":\"ON\"") }))
        #expect(cmds.contains(where: { $0.contains("\"hmax\":\"2972\"") }))
        #expect(cmds.contains(where: { $0.contains("\"nmod\":\"ON\"") }))

        await engine.stop()
    }
}
