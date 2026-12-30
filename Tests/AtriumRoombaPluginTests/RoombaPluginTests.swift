import AtriumCore
import AtriumMatter
import AtriumSDK
import Foundation
import Testing
@testable import AtriumRoombaPlugin

private actor MockRoombaStream: RoombaTLSStream {
    var sentPackets: [Data] = []
    private var incomingQueue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false

    func enqueue(_ data: Data) {
        if let w = waiter {
            waiter = nil
            w.resume(returning: data)
        } else {
            incomingQueue.append(data)
        }
    }

    func send(_ data: Data) async throws {
        sentPackets.append(data)
        // Auto-reply CONNACK when CONNECT arrives
        if let first = data.first, (first >> 4) == 1 {
            enqueue(Data([0x20, 0x02, 0x00, 0x00])) // CONNACK OK
        }
    }

    func receive() async throws -> Data {
        if !incomingQueue.isEmpty {
            return incomingQueue.removeFirst()
        }
        if closed {
            throw NSError(domain: "MockRoomba", code: 1)
        }
        return try await withCheckedThrowingContinuation { cont in
            self.waiter = cont
        }
    }

    func close() async {
        closed = true
        if let w = waiter {
            waiter = nil
            w.resume(throwing: NSError(domain: "MockRoomba", code: 2))
        }
    }
}

private final class MockRoombaStreamFactory: RoombaTLSStreamFactory, @unchecked Sendable {
    let stream = MockRoombaStream()
    func connect(host: String, port: UInt16) async throws -> any RoombaTLSStream {
        stream
    }
}

@Suite("AtriumRoombaPlugin Local MQTT & Matter 1.4 RVC")
struct RoombaPluginTests {
    @Test("Parses Roomba j8+ UDP 5678 discovery JSON and smart-map rooms with Matter AreaTypeTags")
    func discoveryAndRoomParsing() {
        let sample = """
        {"ver":"4","hostname":"iRobot-0123456789ABCDEF0123456789ABCDEF","robotname":"Roomba","robotid":"0123456789ABCDEF0123456789ABCDEF","ip":"192.168.1.50","mac":"AA:BB:CC:DD:EE:FF","sw":"sapphire+24.29.3","sku":"j855020","proto":"mqtt"}
        """
        let dev = RoombaDiscoveredDevice.parseDiscoveryJSON(Data(sample.utf8))
        #expect(dev?.ip == "192.168.1.50")
        #expect(dev?.blid == "0123456789ABCDEF0123456789ABCDEF")
        #expect(dev?.sku == "j855020")

        let rooms = RoombaRoomRegion.parseRoomsString("3:Kitchen, 5:Living Room, 6:Dining Room, 1:Hallway")
        #expect(rooms.count == 4)
        #expect(rooms[0].regionID == "3" && rooms[0].areaID == 3 && rooms[0].areaTypeTag == 48)
        #expect(rooms[1].regionID == "5" && rooms[1].areaID == 5 && rooms[1].areaTypeTag == 51)
        #expect(rooms[2].regionID == "6" && rooms[2].areaID == 6 && rooms[2].areaTypeTag == 20)
        #expect(rooms[3].regionID == "1" && rooms[3].areaID == 1 && rooms[3].areaTypeTag == 37)
    }

    @Test("Roomba MQTT state deltas map cleanly to Matter 1.4 RVC operational states & errors")
    func stateMappingToMatter() {
        var state = RoombaLiveState()
        state.isConnected = true
        let delta = """
        {"state":{"reported":{"batPct":84,"bin":{"present":true,"full":true},"cleanMissionStatus":{"cycle":"clean","phase":"run","error":0,"notReady":0}}}}
        """
        #expect(state.applyMQTTJSON(Data(delta.utf8)) == true)
        let matter = state.toMatterRVCState(rooms: [], selectedAreaIDs: [], cleanMode: "vacuum")
        #expect(matter.runMode == "cleaning")
        #expect(matter.operationalState == "running")
        #expect(matter.operationalError == "dustBinFull")
        #expect(matter.batteryPercent == 84)
    }

    @Test("AtriumRoombaPlugin registers a Matter 1.4 RVC in AtriumEngine and publishes region clean commands")
    func endToEndRoombaWithAtriumEngine() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-roomba-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let factory = MockRoombaStreamFactory()
        let plugin = AtriumRoombaPlugin(streamFactory: factory)
        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )
        await engine.registerPlugin(plugin)
        await engine.start()

        try await engine.updatePluginConfiguration(
            pluginID: "dev.atrium.roomba",
            settings: [
                "host": "192.168.1.50",
                "blid": "TESTBLID1234",
                "robotName": "Roomba j8+",
                "model": "j8+",
                "pmapId": "PMAP123",
                "userPmapvId": "251205T171510",
                "rooms": "3:Kitchen, 5:Living Room",
            ],
            secrets: ["robotPassword": ":1:testpass"]
        )

        // Wait for MQTT CONNECT + CONNACK + delta
        try await Task.sleep(for: .milliseconds(80))
        let deltaPayload = Data(#"{"state":{"reported":{"batPct":95,"bin":{"present":true,"full":false},"cleanMissionStatus":{"cycle":"none","phase":"charge","error":0}}}}"#.utf8)
        await factory.stream.enqueue(RoombaMQTTCodec.encodePublish(topic: "delta", payload: deltaPayload))
        try await Task.sleep(for: .milliseconds(80))

        let snap = await engine.snapshot()
        let matterBridge = try #require(snap.bridges.first(where: { $0.kind == .matterNode }))
        #expect(matterBridge.name == "Roomba j8+")
        #expect(matterBridge.setupURI?.hasPrefix("MT:") == true)
        #expect(matterBridge.setupCode?.count == 13) // XXXX-XXX-XXXX
        #expect(matterBridge.isRunning == true)

        // Trigger Clean via plugin action -> verifies MQTT `cmd` publish
        let res = try await engine.performPluginAction(pluginID: "dev.atrium.roomba", actionID: "cleanNow")
        #expect(res.ok == true)
        let sent = await factory.stream.sentPackets
        #expect(sent.contains(where: { String(data: $0, encoding: .utf8)?.contains("\"command\":\"start\"") == true }))

        await engine.stop()
    }
}
