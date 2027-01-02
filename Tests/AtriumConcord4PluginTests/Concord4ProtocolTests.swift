import AtriumCore
import AtriumHAP
import AtriumSDK
import Foundation
import os
import Testing
@testable import AtriumConcord4Plugin

/// Deterministic in-memory mock transport for Concord 4 protocol & plugin end-to-end tests.
private final class MockConcordTransport: ConcordTransport, @unchecked Sendable {
    let descriptionLabel = "mock://concord4"

    private struct State {
        var connected = false
        var writtenBuffers: [Data] = []
        var autoAck = true
        var handler: (@Sendable (ConcordTransportEvent) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var isConnected: Bool { lock.withLock { $0.connected } }
    var writtenBuffers: [Data] { lock.withLock { $0.writtenBuffers } }

    func setEventHandler(_ handler: @escaping @Sendable (ConcordTransportEvent) -> Void) {
        lock.withLock { $0.handler = handler }
    }

    func connect() async throws {
        let handler = lock.withLock { state -> (@Sendable (ConcordTransportEvent) -> Void)? in
            state.connected = true
            return state.handler
        }
        handler?(.connected)
    }

    func disconnect() async {
        let handler = lock.withLock { state -> (@Sendable (ConcordTransportEvent) -> Void)? in
            state.connected = false
            return state.handler
        }
        handler?(.disconnected(nil))
    }

    func write(_ data: Data) async throws {
        let (autoAck, handler) = lock.withLock { state -> (Bool, (@Sendable (ConcordTransportEvent) -> Void)?) in
            state.writtenBuffers.append(data)
            return (state.autoAck, state.handler)
        }
        if autoAck, data.first == ConcordControlByte.lf {
            Task {
                handler?(.data(Data([ConcordControlByte.ack])))
            }
        }
    }

    func simulatePanelPayload(_ payload: [UInt8]) {
        let wire = ConcordFraming.encodeCommandFrame(payload)
        let handler = lock.withLock { $0.handler }
        handler?(.data(wire))
    }
}

@Suite("AtriumConcord4Plugin Protocol, Client & HomeKit Bridge")
struct Concord4ProtocolTests {
    @Test("Encodes and decodes frames with valid modulo-256 checksums")
    func frameEncodeAndDecode() {
        // 0x02 Equipment List Request -> [0x02, 0x02, 0x04]
        let eqWire = ConcordFraming.encodeCommandFrame([ConcordCommand.equipmentListRequest.rawValue])
        #expect(eqWire.first == ConcordControlByte.lf)
        #expect(String(data: eqWire.dropFirst(), encoding: .ascii) == "020204")

        let decoded = ConcordFraming.decodeHexFrame("020204")
        #expect(decoded.valid == true)
        #expect(decoded.bytes == [0x02, 0x02, 0x04])

        // Dynamic Data Refresh Request -> [0x02, 0x20, 0x22]
        let refreshWire = ConcordFraming.encodeCommandFrame([ConcordCommand.clearAutomationImage.rawValue])
        #expect(String(data: refreshWire.dropFirst(), encoding: .ascii) == "022022")
    }

    @Test("Rejects frames with bad checksums or mismatched lengths")
    func rejectsInvalidFrames() {
        let badChecksum = ConcordFraming.decodeHexFrame("020205")
        #expect(badChecksum.valid == false)
        #expect((badChecksum.reason ?? "").contains("Checksum mismatch"))

        let badLength = ConcordFraming.decodeHexFrame("040204")
        #expect(badLength.valid == false)
        #expect((badLength.reason ?? "").contains("Length mismatch"))
    }

    @Test("Parses chunked byte streams immediately upon reaching LI byte count")
    func chunkedStreamParser() {
        var parser = ConcordFrameParser()
        let wire = ConcordFraming.encodeCommandFrame([
            ConcordCommand.zoneStatus.rawValue,
            0x01,
            0x00,
            0x00,
            0x01,
            ConcordZoneStateFlags.tripped.rawValue,
        ])

        var chunk1 = Data([ConcordControlByte.ack])
        chunk1.append(wire.prefix(4))
        let chunk2 = wire.subdata(in: 4..<10)
        let chunk3 = wire.subdata(in: 10..<wire.count)

        let out1 = parser.push(chunk1)
        #expect(out1 == [.ack])

        let out2 = parser.push(chunk2)
        #expect(out2.isEmpty)

        let out3 = parser.push(chunk3)
        #expect(out3.count == 1)
        if case .frame(let frame) = out3.first {
            #expect(frame.valid == true)
            let parsed = ConcordParser.parseFrame(frame.bytes)
            if case .zoneStatus(let pNum, _, let zNum, let state) = parsed {
                #expect(pNum == 1)
                #expect(zNum == 1)
                #expect(state.tripped == true)
            } else {
                Issue.record("Expected zoneStatus, got \(parsed)")
            }
        } else {
            Issue.record("Expected frame token")
        }
    }

    @Test("Decodes text tokens and infers HomeKit sensor types accurately")
    func textTokensAndSensorInference() {
        // 0x6E = FRONT, 0x57 = DOOR
        let frontDoor = ConcordTextDecoder.decode([0x6E, 0x57])
        #expect(frontDoor == "Front Door")
        #expect(ConcordTextDecoder.inferSensorType(groupNumber: 10, zoneName: frontDoor) == .contact)

        // Spelled D, E, N + 0x92 (MOTION)
        let denMotion = ConcordTextDecoder.decode([0x14, 0x15, 0x1E, 0x92])
        #expect(denMotion == "Den Motion")
        #expect(ConcordTextDecoder.inferSensorType(groupNumber: 17, zoneName: denMotion) == .motion)

        // Group 26 Fire/Smoke
        let hallSmoke = ConcordTextDecoder.decode([0x74, 0xB8])
        #expect(hallSmoke == "Hall Smoke")
        #expect(ConcordTextDecoder.inferSensorType(groupNumber: 26, zoneName: hallSmoke) == .smoke)

        // Group 34 CO & Group 38 Leak
        #expect(ConcordTextDecoder.inferSensorType(groupNumber: 34, zoneName: "Basement Detector") == .co)
        #expect(ConcordTextDecoder.inferSensorType(groupNumber: 38, zoneName: "Laundry Sensor") == .leak)
    }

    @Test("ConcordClient tracks zones, Night No-Delay state, and encodes arming keypresses")
    func clientArmingAndStateTracking() async throws {
        let transport = MockConcordTransport()
        let client = ConcordClient(transport: transport)
        try await client.start()

        transport.simulatePanelPayload([
            ConcordCommand.zoneData.rawValue,
            0x01, // Partition 1
            0x00, // Area 0
            17,   // Group 17 Interior Motion
            0x00, 0x03, // Zone 3
            ConcordZoneType.hardwired.rawValue,
            0x00,
            0x8A, // LIVING
            0x92, // MOTION
        ])

        try await Task.sleep(for: .milliseconds(40))
        let z3 = await client.zone(3)
        #expect(z3?.name == "Living Motion")
        #expect(z3?.inferredSensorType == .motion)
        #expect(z3?.tripped == false)

        // Arm Night -> [0x40, 0x01, 0x00, 0x28, 0x04]
        try await client.armNight(partitionNumber: 1)
        let expectedNight = ConcordFraming.encodeCommandFrame([
            ConcordCommand.keypress.rawValue,
            0x01,
            0x00,
            ConcordKeypressCode.keyfobDirectArmStay.rawValue,
            ConcordKeypressCode.digit4NoDelay.rawValue,
        ])
        #expect(transport.writtenBuffers.contains(expectedNight))

        // Panel reports Arming Level = STAY + Feature State = NO_DELAY | CHIME
        transport.simulatePanelPayload([
            ConcordCommand.panelEvent.rawValue,
            PanelEventSubcommand.armingLevel.rawValue,
            0x01, 0x00, 0x00, 0xF9,
            ConcordArmingLevel.stay.rawValue,
        ])
        transport.simulatePanelPayload([
            ConcordCommand.panelEvent.rawValue,
            PanelEventSubcommand.featureState.rawValue,
            0x01, 0x00,
            ConcordFeatureStateFlags.noDelay.rawValue | ConcordFeatureStateFlags.chime.rawValue,
        ])

        try await Task.sleep(for: .milliseconds(40))
        let p1 = await client.partition(1)
        #expect(p1?.armingLevel == .stay)
        #expect(p1?.noDelay == true)
        #expect(p1?.chime == true)

        await client.stop()
    }

    @Test("AtriumConcord4Plugin integrates end-to-end with AtriumEngine HAP Bridge for partitions & zones")
    func pluginEndToEndWithEngine() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-concord4-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let transport = MockConcordTransport()
        let plugin = AtriumConcord4Plugin(transportFactory: { _ in transport })

        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )
        await engine.registerPlugin(plugin)
        await engine.start()

        // Simulate Concord 4 panel streaming Partition 1 + 2 Zones (Front Door Contact + Basement CO) + Equipment List Complete
        transport.simulatePanelPayload([
            ConcordCommand.partitionData.rawValue,
            0x01, 0x00,
            ConcordArmingLevel.off.rawValue,
            0x8C, 0x7A, // MAIN HOUSE
        ])
        transport.simulatePanelPayload([
            ConcordCommand.zoneData.rawValue,
            0x01, 0x00, 10, 0x00, 0x01,
            ConcordZoneType.hardwired.rawValue, 0x00,
            0x6E, 0x57, // FRONT DOOR
        ])
        transport.simulatePanelPayload([
            ConcordCommand.zoneData.rawValue,
            0x01, 0x00, 34, 0x00, 0x02,
            ConcordZoneType.rf.rawValue, 0x00,
            0x42, // BASEMENT
        ])
        transport.simulatePanelPayload([
            ConcordCommand.equipmentListComplete.rawValue,
        ])

        try await Task.sleep(for: .milliseconds(80))

        let snap1 = await engine.snapshot()
        #expect(snap1.accessories.count == 3)
        #expect(snap1.accessories.contains(where: { $0.category == .securitySystem && $0.name == "Main House" }))
        #expect(snap1.accessories.contains(where: { $0.name == "Front Door" && $0.services.first?.kind == .contactSensor }))
        #expect(snap1.accessories.contains(where: { $0.name == "Basement" && $0.services.first?.kind == .carbonMonoxideSensor }))

        // Trip Front Door (Zone 1) -> verify HAP characteristic updates to 1 (CONTACT_NOT_DETECTED)
        transport.simulatePanelPayload([
            ConcordCommand.zoneStatus.rawValue,
            0x01, 0x00, 0x00, 0x01,
            ConcordZoneStateFlags.tripped.rawValue,
        ])
        try await Task.sleep(for: .milliseconds(60))

        let snap2 = await engine.snapshot()
        let frontDoorAcc = snap2.accessories.first(where: { $0.name == "Front Door" })
        let contactChar = frontDoorAcc?.services.first?.characteristics.first(where: { $0.kind == .contactSensorState })
        #expect(contactChar?.value == .int(1))

        // Arm Partition 1 to Away (1) via HomeKit characteristic write -> sends KEYFOB_DIRECT_ARM_AWAY (0x27)
        await engine.writeCharacteristicFromUI(
            pluginID: AtriumConcord4Plugin.pluginID,
            accessoryID: AtriumConcord4Plugin.partitionAccessoryID(1),
            serviceID: "security",
            characteristic: .securitySystemTargetState,
            value: .int(1)
        )
        try await Task.sleep(for: .milliseconds(60))

        let expectedAway = ConcordFraming.encodeCommandFrame([
            ConcordCommand.keypress.rawValue,
            0x01, 0x00,
            ConcordKeypressCode.keyfobDirectArmAway.rawValue,
        ])
        #expect(transport.writtenBuffers.contains(expectedAway))

        // Raw zoneStatus for an unsynced zone (Zone 4) must NOT synthesize a bogus ContactSensor accessory
        transport.simulatePanelPayload([
            ConcordCommand.zoneStatus.rawValue,
            0x01, 0x00, 0x00, 0x04,
            ConcordZoneStateFlags.tripped.rawValue,
        ])
        try await Task.sleep(for: .milliseconds(60))
        let snap3 = await engine.snapshot()
        #expect(snap3.accessories.count == 3)
        #expect(!snap3.accessories.contains(where: { $0.accessoryID == "zone-4" }))

        await engine.stop()
    }
}
