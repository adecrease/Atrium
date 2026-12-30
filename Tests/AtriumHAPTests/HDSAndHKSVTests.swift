import Foundation
import Network
import Testing
@testable import AtriumHAP
@testable import AtriumMedia

@Suite("HDS Codec, HKSV TLV & Loopback Recording Pipeline")
struct HDSAndHKSVTests {
    @Test("Round-trips HDS binary values and messages including nested packets and large data")
    func roundTripsHDSCodecAndMessages() throws {
        let largeBlob = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let msg = HDSMessage(
            kind: .event,
            protocolName: "dataSend",
            topic: "data",
            body: [
                "streamId": .int(1),
                "packets": .array([
                    .dictionary([
                        "data": .data(largeBlob),
                        "metadata": .dictionary([
                            "dataType": .string("mediaFragment"),
                            "dataSequenceNumber": .int(2),
                            "dataChunkSequenceNumber": .int(1),
                            "isLastDataChunk": .bool(true),
                            "dataTotalSize": .int(4096),
                        ]),
                    ]),
                ]),
            ]
        )

        let encoded = msg.encode()
        let decoded = try HDSMessage.decode(encoded)
        #expect(decoded == msg)
    }

    @Test("Decodes HDS back-reference compressed keys (0xA0..)")
    func decodesHDSBackReferences() throws {
        // Array of 2 strings: ["protocol", back-ref 0] -> ["protocol", "protocol"]
        let raw = Data([0xD2, 0x48]) + Data("protocol".utf8) + Data([0xA0])
        let value = try HDSValueCodec.decode(raw)
        #expect(value == .array([.string("protocol"), .string("protocol")]))
    }

    @Test("Encodes HKSV recording capabilities and SetupDataStreamTransport request/response")
    func encodesAndDecodesHKSVTLVs() throws {
        let profile = HAPCameraStreamingProfile.forNativeResolution(width: 1600, height: 1200)
        #expect(!HKSVRecordingTLV.encodeSupportedCameraRecordingConfiguration().isEmpty)
        #expect(!HKSVRecordingTLV.encodeSupportedVideoRecordingConfiguration(profile).isEmpty)
        #expect(!HKSVRecordingTLV.encodeSupportedAudioRecordingConfiguration(sampleRateHz: 48_000).isEmpty)
        #expect(!HKSVRecordingTLV.encodeSupportedDataStreamTransport().isEmpty)

        let ctrlSalt = Data(repeating: 0x11, count: 32)
        let reqBytes = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])),
            HAPTLVItem(tag: 0x02, value: Data([0x00])),
            HAPTLVItem(tag: 0x03, value: ctrlSalt),
        ])
        let req = try #require(try HKSVRecordingTLV.decodeSetupDataStreamRequest(reqBytes))
        #expect(req.controllerKeySalt == ctrlSalt)

        let accSalt = Data(repeating: 0x22, count: 32)
        let respBytes = HKSVRecordingTLV.encodeSetupDataStreamResponse(
            HAPSetupDataStreamResponse(tcpPort: 54321, accessoryKeySalt: accSalt)
        )
        #expect(respBytes.count > 35)
    }

    @Test("Full HDS loopback: control.hello -> dataSend.open -> receives fMP4 init + mediaFragment -> ack/close")
    func loopbackHDSRecordingStream() async throws {
        // 1. Populate GOPRingBuffer with a valid SPS/PPS track config + 2 GOPs
        let sps = try #require(Data(base64Encoded: "Z00AKpWoHgCJ+VA="))
        let pps = try #require(Data(base64Encoded: "aO48gA=="))
        let trackConfig = MediaTrackConfig(
            videoCodec: .h264,
            width: 1920,
            height: 1080,
            sps: sps,
            pps: pps,
            audioCodec: .aacLC,
            audioSampleRate: 48_000,
            audioChannels: 1,
            audioSpecificConfig: Data([0x11, 0x88])
        )

        let ringBuffer = GOPRingBuffer(maxDurationSeconds: 8.0)
        await ringBuffer.updateTrackConfig(trackConfig)

        let idr = EncodedAccessUnit.packAVCC(nalUnits: [Data([0x65, 0x88, 0x84, 0x01])])
        let pFrame = EncodedAccessUnit.packAVCC(nalUnits: [Data([0x41, 0x9A, 0x01])])
        let aac = Data([0x21, 0x10, 0x04, 0x60])

        // GOP 1 + start of GOP 2 (so GOP 1 immediately flushes as a complete fMP4 fragment!)
        await ringBuffer.append(EncodedAccessUnit(kind: .video(isKeyframe: true), pts: 0, timescale: 90_000, payload: idr))
        await ringBuffer.append(EncodedAccessUnit(kind: .audio, pts: 0, timescale: 48_000, payload: aac))
        await ringBuffer.append(EncodedAccessUnit(kind: .video(isKeyframe: false), pts: 3000, timescale: 90_000, payload: pFrame))
        await ringBuffer.append(EncodedAccessUnit(kind: .video(isKeyframe: true), pts: 360_000, timescale: 90_000, payload: idr))

        // 2. Wire HKSVRecordingController onto a standalone camera database + prepare HDS session
        let controller = HKSVRecordingController(ringBuffer: ringBuffer)
        let profile = HAPCameraStreamingProfile.forNativeResolution(width: 1920, height: 1080)
        let handles = HAPAccessoryDatabase.makeStandaloneCameraAccessory(
            name: "HKSV Test",
            model: "UVC G3 Instant",
            serialNumber: "TEST-HKSV",
            streamingProfile: profile,
            enableHKSV: true,
            audioSampleRateHz: 48_000
        )
        let server = HAPServer(
            configuration: HAPServerConfiguration(
                displayName: "HKSV Test",
                model: "UVC G3 Instant",
                category: .ipCamera,
                advertiseBonjour: false
            ),
            database: handles.database,
            pairingStore: InMemoryHAPPairingStore()
        )
        await controller.attach(to: server, handles: handles)

        // Simulate Home Hub writing SetupDataStreamTransport (UUID 131)
        let sharedSecret = HAPCrypto.randomBytes(count: 32)
        let ctrlSalt = HAPCrypto.randomBytes(count: 32)
        let fakeSession = HAPVerifiedSession(
            controllerID: "HOME-HUB-1",
            isAdmin: true,
            sharedSecret: sharedSecret,
            accessoryToControllerKey: Data(repeating: 1, count: 32),
            controllerToAccessoryKey: Data(repeating: 2, count: 32)
        )

        let setupReq = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])),
            HAPTLVItem(tag: 0x02, value: Data([0x00])),
            HAPTLVItem(tag: 0x03, value: ctrlSalt),
        ])
        let putBody = try JSONSerialization.data(withJSONObject: [
            "characteristics": [
                [
                    "aid": handles.hksv!.setupDataStreamTransportID.aid,
                    "iid": handles.hksv!.setupDataStreamTransportID.iid,
                    "value": setupReq.base64EncodedString(),
                    "r": true,
                ],
            ],
        ])
        let putOutcome = await handles.database.handlePutCharacteristics(body: putBody, session: fakeSession)
        #expect(putOutcome.response.statusCode == 200)

        guard case .data(let setupRespData) = await handles.database.value(for: handles.hksv!.setupDataStreamTransportID) else {
            Issue.record("Missing SetupDataStreamTransport response TLV")
            return
        }
        let respDict = try HAPTLV8.decodeDictionary(setupRespData)
        let paramsDict = try HAPTLV8.decodeDictionary(try #require(respDict[0x02]))
        let portBytes = try #require(paramsDict[0x01])
        let hdsPort = UInt16(portBytes[portBytes.startIndex]) | (UInt16(portBytes[portBytes.index(after: portBytes.startIndex)]) << 8)
        let accSalt = try #require(respDict[0x03])
        #expect(hdsPort > 0)
        #expect(accSalt.count == 32)

        // 3. Connect as Home Hub over TCP and run control.hello + dataSend.open
        let hdsKeys = try HDSKeyMaterial(
            hapSharedSecret: sharedSecret,
            controllerKeySalt: ctrlSalt,
            accessoryKeySalt: accSalt
        )
        let hub = try await LoopbackHDSClient.connect(port: hdsPort, keys: hdsKeys)
        defer {
            hub.close()
        }

        // Send control.hello
        try await hub.send(HDSMessage(kind: .request(id: 1), protocolName: "control", topic: "hello", body: [:]))
        let helloReply = try await hub.receive()
        #expect(helloReply.protocolName == "control")
        #expect(helloReply.topic == "hello")
        #expect(helloReply.kind == .response(id: 1, status: 0))

        // Send dataSend.open
        try await hub.send(
            HDSMessage(
                kind: .request(id: 2),
                protocolName: "dataSend",
                topic: "open",
                body: ["reason": .string("motion"), "streamId": .int(7), "target": .string("controller")]
            )
        )

        // Receive open response + mediaInitialization + mediaFragment (response and first event may arrive in either order)
        var gotOpenReply = false
        var initSegmentData: Data?
        var fragmentData: Data?

        for _ in 0..<5 {
            if gotOpenReply && initSegmentData != nil && fragmentData != nil { break }
            let msg = try await hub.receive()
            if msg.protocolName == "dataSend" && msg.topic == "open" && msg.kind == .response(id: 2, status: 0) {
                gotOpenReply = true
            } else if msg.protocolName == "dataSend" && msg.topic == "data",
                      case .array(let packets) = msg.body["packets"],
                      let first = packets.first?.dictionaryValue,
                      let meta = first["metadata"]?.dictionaryValue,
                      let data = first["data"]?.dataValue
            {
                let dataType = meta["dataType"]?.stringValue
                if dataType == "mediaInitialization" {
                    initSegmentData = data
                } else if dataType == "mediaFragment" {
                    fragmentData = data
                }
            }
        }

        #expect(gotOpenReply)
        let initBytes = try #require(initSegmentData)
        let fragBytes = try #require(fragmentData)
        // Verify genuine ISO BMFF boxes received over encrypted HDS!
        #expect(String(data: initBytes.subdata(in: 4..<8), encoding: .ascii) == "ftyp")
        #expect(String(data: fragBytes.subdata(in: 4..<8), encoding: .ascii) == "moof")

        // Send endOfStream ack and confirm clean close
        try await hub.send(
            HDSMessage(
                kind: .event,
                protocolName: "dataSend",
                topic: "ack",
                body: ["endOfStream": .bool(true), "streamId": .int(7)]
            )
        )
        let closeMsg = try await hub.receive()
        #expect(closeMsg.protocolName == "dataSend")
        #expect(closeMsg.topic == "close")

        await controller.stop()
    }
}

private final class LoopbackHDSClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.atrium.hds.test-client")
    private let keys: HDSKeyMaterial
    private var writeCounter: UInt64 = 0
    private var readCounter: UInt64 = 0
    private var frameBuffer = HDSFrameBuffer()

    private init(connection: NWConnection, keys: HDSKeyMaterial) {
        self.connection = connection
        self.keys = keys
    }

    static func connect(port: UInt16, keys: HDSKeyMaterial) async throws -> LoopbackHDSClient {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let client = LoopbackHDSClient(connection: conn, keys: keys)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.stateUpdateHandler = nil
                    cont.resume()
                case .failed(let err):
                    conn.stateUpdateHandler = nil
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            conn.start(queue: client.queue)
        }
        return client
    }

    func close() { connection.cancel() }

    func send(_ message: HDSMessage) async throws {
        // Controller encrypts with controllerToAccessoryKey (HDS-Write-Encryption-Key)
        let frame = try HDSFrameCodec.encodeFrame(
            plaintext: message.encode(),
            key: keys.controllerToAccessoryKey,
            counter: writeCounter
        )
        writeCounter &+= 1
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    func receive() async throws -> HDSMessage {
        while true {
            if let rawFrame = try frameBuffer.nextFrame() {
                // Controller decrypts with accessoryToControllerKey (HDS-Read-Encryption-Key)
                let plain = try HDSFrameCodec.decodeFrame(
                    rawFrame,
                    key: keys.accessoryToControllerKey,
                    counter: readCounter
                )
                readCounter &+= 1
                return try HDSMessage.decode(plain)
            }
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, err in
                    if let err { cont.resume(throwing: err) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else { cont.resume(throwing: CancellationError()) }
                }
            }
            frameBuffer.append(chunk)
        }
    }
}
