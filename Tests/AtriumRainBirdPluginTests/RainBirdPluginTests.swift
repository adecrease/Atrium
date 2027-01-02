import AtriumCore
import AtriumHAP
import AtriumRainBirdPlugin
import AtriumSDK
import Foundation
import os
import Testing

private final class MockRainBirdTransport: RainBirdTransport, @unchecked Sendable {
    private let password: String
    private let handler: @Sendable (String) -> (status: Int, json: [String: Any])
    private let sentHexCommands = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(password: String, handler: @escaping @Sendable (String) -> (status: Int, json: [String: Any])) {
        self.password = password
        self.handler = handler
    }

    var commandsSent: [String] {
        sentHexCommands.withLock { $0 }
    }

    func postStick(url: URL, body: Data, timeoutSeconds: TimeInterval) async throws -> (statusCode: Int, data: Data) {
        let plain = try RainBirdCrypto.decrypt(payload: body, password: password)
        guard let obj = try JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let params = obj["params"] as? [String: Any],
              let hex = params["data"] as? String
        else {
            return (400, Data())
        }
        sentHexCommands.withLock { $0.append(hex) }
        let (status, respObj) = handler(hex)
        if status != 200 {
            return (status, Data())
        }
        let respJSON = try JSONSerialization.data(withJSONObject: respObj, options: [])
        let encrypted = try RainBirdCrypto.encrypt(plaintext: respJSON, password: password)
        return (200, encrypted)
    }
}

@Suite("AtriumRainBirdPlugin LNK Crypto, SIP & HomeKit IrrigationSystem")
struct RainBirdPluginTests {
    @Test("RainBirdCrypto AES-256-CBC round-trips JSON-RPC payloads and rejects wrong passwords")
    func cryptoRoundTripAndAuthCheck() throws {
        let sample = Data(#"{"id":1,"jsonrpc":"2.0","method":"tunnelSip","params":{"data":"02","length":1}}"#.utf8)
        let encrypted = try RainBirdCrypto.encrypt(plaintext: sample, password: "my-secret-pin")

        #expect(encrypted.count >= RainBirdCrypto.headerSize + RainBirdCrypto.blockSize)
        #expect((encrypted.count - RainBirdCrypto.headerSize) % RainBirdCrypto.blockSize == 0)

        let decrypted = try RainBirdCrypto.decrypt(payload: encrypted, password: "my-secret-pin")
        #expect(decrypted == sample)

        #expect(throws: RainBirdCrypto.CryptoError.digestMismatch) {
            _ = try RainBirdCrypto.decrypt(payload: encrypted, password: "wrong-password")
        }
    }

    @Test("RainBirdSIP encodes commands and decodes ESP-Me model, LSB station bitmasks, and NAKs")
    func sipCodecRoundTrip() throws {
        let runCmd = RainBirdSIP.manuallyRunStationRequest(zone: 2, minutes: 15)
        #expect(runCmd.hexData == "3900020F")
        #expect(runCmd.byteLength == 4)

        let delayCmd = RainBirdSIP.rainDelaySetRequest(days: 3)
        #expect(delayCmd.hexData == "370003")
        #expect(delayCmd.byteLength == 3)

        let model = try RainBirdSIP.decodeModelAndVersion("820007020A")
        #expect(model.modelID == 0x0007)
        #expect(model.modelName == "ESP-Me")
        #expect(model.protocolVersionString == "2.10")

        // 0x0F = zones 1..4, 0x03 in byte 1 = zones 9..10
        let zones = try RainBirdSIP.decodeAvailableStations("83000F030000")
        #expect(zones == [1, 2, 3, 4, 9, 10])

        let active = try RainBirdSIP.decodeActiveStations("BF0002000000")
        #expect(active == [2])

        #expect(try RainBirdSIP.decodeRainDelay("B60002") == 2)
        #expect(try RainBirdSIP.decodeRainSensor("BE01") == true)
        #expect(try RainBirdSIP.decodeIrrigationState("C801") == true)
        try RainBirdSIP.decodeAck("0139", expectedCommandEcho: 0x39)

        #expect(throws: RainBirdSIP.DecodeError.nak(commandEcho: 0x39, nakCode: 0x02)) {
            try RainBirdSIP.decodeAck("003902", expectedCommandEcho: 0x39)
        }
    }

    @Test("AtriumRainBirdPlugin retries busy 503, exposes IrrigationSystem + linked Valves, and runs/stops zones")
    func endToEndWithAtriumEngine() async throws {
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let activeZone = OSAllocatedUnfairLock<Int?>(initialState: nil)

        let transport = MockRainBirdTransport(password: "123456") { hex in
            let n = attempts.withLock { c -> Int in
                c += 1
                return c
            }
            // Simulate transient LNK busy 503 on very first request to verify retry logic
            if n == 1 {
                return (503, [:])
            }
            switch hex {
            case "02":
                return (200, ["jsonrpc": "2.0", "result": ["data": "820007020A", "length": 5]])
            case "05":
                return (200, ["jsonrpc": "2.0", "result": ["data": "850011223344556677", "length": 9]])
            case "0300":
                // Zones 1, 2, 3, 4
                return (200, ["jsonrpc": "2.0", "result": ["data": "83000F000000", "length": 6]])
            case "3F00":
                let mask: UInt8 = activeZone.withLock { z in
                    guard let z, z >= 1 && z <= 8 else { return 0 }
                    return UInt8(1 << (z - 1))
                }
                let maskHex = String(format: "BF00%02X000000", mask)
                return (200, ["jsonrpc": "2.0", "result": ["data": maskHex, "length": 6]])
            case "36":
                return (200, ["jsonrpc": "2.0", "result": ["data": "B60000", "length": 3]])
            case "3E":
                return (200, ["jsonrpc": "2.0", "result": ["data": "BE00", "length": 2]])
            case "48":
                return (200, ["jsonrpc": "2.0", "result": ["data": "C801", "length": 2]])
            case "40":
                activeZone.withLock { $0 = nil }
                return (200, ["jsonrpc": "2.0", "result": ["data": "0140", "length": 2]])
            default:
                if hex.hasPrefix("39"), hex.count == 8,
                   let zone = Int(hex.dropFirst(2).prefix(4), radix: 16)
                {
                    activeZone.withLock { $0 = zone }
                    return (200, ["jsonrpc": "2.0", "result": ["data": "0139", "length": 2]])
                }
                if hex.hasPrefix("37") {
                    return (200, ["jsonrpc": "2.0", "result": ["data": "0137", "length": 2]])
                }
                return (200, ["jsonrpc": "2.0", "result": ["data": "0100", "length": 2]])
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-rainbird-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )
        let plugin = AtriumRainBirdPlugin { host, password in
            RainBirdClient(host: host, password: password, transport: transport, retryDelay: .milliseconds(10))
        }

        await engine.registerPlugin(plugin)
        await engine.start()

        try await engine.updatePluginConfiguration(
            pluginID: AtriumRainBirdPlugin.pluginID,
            settings: [
                "host": .string("192.168.0.28"),
                "controllerName": .string("Lawn Sprinklers"),
                "defaultDurationMinutes": .int(10),
                "zoneNames": .string("1:Front Lawn, 2:Backyard"),
            ],
            secrets: ["password": "123456"]
        )

        var irrigationAcc: ExposedAccessorySnapshot?
        for _ in 0..<40 {
            let snap = await engine.snapshot()
            if let acc = snap.accessories.first(where: { $0.pluginID == AtriumRainBirdPlugin.pluginID }) {
                irrigationAcc = acc
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let acc = try #require(irrigationAcc)
        #expect(acc.name == "Lawn Sprinklers")
        #expect(acc.category == .sprinkler)
        let irrigationSvc = try #require(acc.services.first(where: { $0.id == "irrigation" && $0.kind == .irrigationSystem }))
        let sysActive = try #require(irrigationSvc.characteristics.first(where: { $0.kind == .active }))
        #expect(sysActive.isWritable == true)
        #expect(sysActive.value == .int(1))
        #expect(acc.services.contains(where: { $0.id == "service-label" && $0.kind == .serviceLabel }))
        #expect(acc.services.filter { $0.kind == .valve }.count == 4)
        #expect(acc.services.first(where: { $0.id == "zone-1" })?.displayName == "Front Lawn")
        #expect(acc.services.first(where: { $0.id == "zone-2" })?.displayName == "Backyard")
        #expect(acc.services.first(where: { $0.id == "zone-3" })?.displayName == "Zone 3")

        // Change Zone 2 SetDuration to 15 min (900s), then turn Zone 2 Active -> sends SIP 3900020F
        await engine.writeCharacteristicFromUI(
            pluginID: AtriumRainBirdPlugin.pluginID,
            accessoryID: acc.accessoryID,
            serviceID: "zone-2",
            characteristic: .setDuration,
            value: .int(900)
        )
        await engine.writeCharacteristicFromUI(
            pluginID: AtriumRainBirdPlugin.pluginID,
            accessoryID: acc.accessoryID,
            serviceID: "zone-2",
            characteristic: .active,
            value: .int(1)
        )
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.commandsSent.contains("3900020F"))

        // Turn Zone 2 Active = 0 -> sends SIP 40 (StopIrrigation)
        await engine.writeCharacteristicFromUI(
            pluginID: AtriumRainBirdPlugin.pluginID,
            accessoryID: acc.accessoryID,
            serviceID: "zone-2",
            characteristic: .active,
            value: .int(0)
        )
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.commandsSent.contains("40"))

        // Switch to separate Valve tile mode + expose Rain Sensor as its own accessory
        try await engine.updatePluginConfiguration(
            pluginID: AtriumRainBirdPlugin.pluginID,
            settings: [
                "host": .string("192.168.0.28"),
                "controllerName": .string("Lawn Sprinklers"),
                "defaultDurationMinutes": .int(10),
                "zoneNames": .string("1:Front Lawn, 2:Backyard"),
                "zoneDisplayMode": .string("separate"),
                "exposeRainSensor": .bool(true),
            ],
            secrets: ["password": "123456"]
        )
        var separateCount = 0
        for _ in 0..<40 {
            let snap = await engine.snapshot()
            let rbAccs = snap.accessories.filter { $0.pluginID == AtriumRainBirdPlugin.pluginID }
            if rbAccs.count == 5 {
                separateCount = rbAccs.count
                #expect(rbAccs.filter { $0.services.contains(where: { $0.kind == .valve }) }.count == 4)
                #expect(rbAccs.filter { $0.services.contains(where: { $0.kind == .leakSensor }) }.count == 1)
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(separateCount == 5)

        await engine.stop()
    }
}
