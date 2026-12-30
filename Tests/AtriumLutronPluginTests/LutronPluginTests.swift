import AtriumCore
import AtriumHAP
import AtriumSDK
import Foundation
import os
import Testing
@testable import AtriumLutronPlugin

private final class MockLutronLineConnection: LutronLineConnection, @unchecked Sendable {
    private struct State {
        var inbound: [[String: JSONValue]] = []
        var waiters: [CheckedContinuation<[String: JSONValue], any Error>] = []
        var closed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onSend: @Sendable ([String: JSONValue], MockLutronLineConnection) -> Void

    init(onSend: @escaping @Sendable ([String: JSONValue], MockLutronLineConnection) -> Void) {
        self.onSend = onSend
    }

    func pushInbound(_ msg: [String: JSONValue]) {
        let waiter: CheckedContinuation<[String: JSONValue], any Error>? = state.withLock { st in
            if !st.waiters.isEmpty {
                return st.waiters.removeFirst()
            }
            st.inbound.append(msg)
            return nil
        }
        waiter?.resume(returning: msg)
    }

    func sendJSON(_ object: [String: JSONValue]) async throws {
        onSend(object, self)
    }

    func readJSON(timeoutSeconds: TimeInterval) async throws -> [String: JSONValue] {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<[String: JSONValue], any Error>? = state.withLock { st in
                if !st.inbound.isEmpty {
                    return .success(st.inbound.removeFirst())
                }
                if st.closed {
                    return .failure(LutronLEAPError.disconnected)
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
        let pending = state.withLock { st -> [CheckedContinuation<[String: JSONValue], any Error>] in
            st.closed = true
            let w = st.waiters
            st.waiters.removeAll()
            return w
        }
        for w in pending {
            w.resume(throwing: LutronLEAPError.disconnected)
        }
    }
}

private final class MockLutronConnectionFactory: LutronConnectionFactory, @unchecked Sendable {
    private let handler: @Sendable (UInt16) -> MockLutronLineConnection

    init(handler: @escaping @Sendable (UInt16) -> MockLutronLineConnection) {
        self.handler = handler
    }

    func connect(
        host: String,
        port: UInt16,
        certificatePEM: String,
        privateKeyPEM: String,
        caCertificatesPEM: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> any LutronLineConnection {
        handler(port)
    }
}

@Suite("AtriumLutronPlugin Crypto, LAP Pairing, LEAP & Gestures")
struct LutronPluginTests {
    @Test("Pure-Swift RSA-2048 CSR verifies with OpenSSL and LAP bootstrap certs build zero-prompt SecIdentity")
    func csrAndTLSIdentityGeneration() throws {
        let pair = try LutronCSRGenerator.generateKeyAndCSR(commonName: "atrium_lutron")
        #expect(pair.privateKeyPEM.contains("BEGIN RSA PRIVATE KEY"))
        #expect(pair.csrPEM.contains("BEGIN CERTIFICATE REQUEST"))

        // Verify the generated PKCS#10 CSR signature using macOS /usr/bin/openssl
        let tmpCSR = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-test-\(UUID().uuidString).csr")
        defer { try? FileManager.default.removeItem(at: tmpCSR) }
        try pair.csrPEM.write(to: tmpCSR, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = ["req", "-in", tmpCSR.path, "-noout", "-verify"]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        // Verify zero-prompt mTLS identity creation using embedded Lutron LAP bootstrap certs
        let identity = try LutronTLSIdentity(
            certificatePEM: LutronBootstrapAssets.lapCertPEM,
            privateKeyPEM: LutronBootstrapAssets.lapKeyPEM,
            caCertificatesPEM: [LutronBootstrapAssets.lapCAPEM]
        )
        #expect(identity.caCertificates.count == 1)
    }

    @Test("LutronLEAPParser discovers Caséta 5-button Pico with accurate top-to-bottom physical button ordering")
    func casetaPicoParsingAndPhysicalOrder() throws {
        let areasBody: [String: JSONValue] = [
            "Areas": .array([
                .object(["href": .string("/area/2"), "Name": .string("Master Bedroom")]),
            ]),
        ]
        let devicesBody: [String: JSONValue] = [
            "Devices": .array([
                // Non-Pico dimmer should be ignored
                .object([
                    "href": .string("/device/2"),
                    "Name": .string("Overhead Lights"),
                    "DeviceType": .string("WallDimmer"),
                    "ModelNumber": .string("PD-6WCL"),
                ]),
                // 5-button Caséta Pico
                .object([
                    "href": .string("/device/5"),
                    "Name": .string("Nightstand Pico"),
                    "FullyQualifiedName": .array([.string("Master Bedroom"), .string("Nightstand Pico")]),
                    "DeviceType": .string("Pico3ButtonRaiseLower"),
                    "ModelNumber": .string("PJ2-3BRL-GXX-X01"),
                    "SerialNumber": .int(55_123_456),
                    "AssociatedArea": .object(["href": .string("/area/2")]),
                    "ButtonGroups": .array([.object(["href": .string("/buttongroup/3")])]),
                ]),
            ]),
        ]
        // LEAP returns ButtonNumber 0=On, 1=Fav, 2=Off, 3=Raise, 4=Lower
        let buttonsBody: [String: JSONValue] = [
            "Buttons": .array([
                .object(["href": .string("/button/10"), "Parent": .object(["href": .string("/buttongroup/3")]), "ButtonNumber": .int(0)]),
                .object(["href": .string("/button/11"), "Parent": .object(["href": .string("/buttongroup/3")]), "ButtonNumber": .int(1)]),
                .object(["href": .string("/button/12"), "Parent": .object(["href": .string("/buttongroup/3")]), "ButtonNumber": .int(2)]),
                .object(["href": .string("/button/13"), "Parent": .object(["href": .string("/buttongroup/3")]), "ButtonNumber": .int(3)]),
                .object(["href": .string("/button/14"), "Parent": .object(["href": .string("/buttongroup/3")]), "ButtonNumber": .int(4)]),
            ]),
        ]

        let areas = LutronLEAPParser.parseAreas(from: areasBody)
        let picos = LutronLEAPParser.parseCasetaPicos(
            devicesBody: devicesBody,
            buttonsBody: buttonsBody,
            areas: areas
        )
        #expect(picos.count == 1)
        let pico = try #require(picos.first)
        #expect(pico.name == "Master Bedroom Nightstand Pico")
        #expect(pico.buttons.map(\.label) == ["On", "Raise", "Favorite", "Lower", "Off"])
        #expect(pico.buttons.map(\.serviceLabelIndex) == [1, 2, 3, 4, 5])
        #expect(pico.buttons.map(\.buttonID) == ["10", "13", "11", "14", "12"])
    }

    @Test("LutronButtonGestureDetector distinguishes Single Press, Double Press, and Long Press cleanly")
    func gestureDetectorStateMachine() async throws {
        let events = OSAllocatedUnfairLock<[(String, LutronButtonGesture)]>(initialState: [])

        let detector = LutronButtonGestureDetector(
            enableDoublePress: true,
            doublePressWindow: .milliseconds(80),
            longPressThreshold: .milliseconds(120),
            onGesture: { btn, gesture in
                events.withLock { $0.append((btn, gesture)) }
            }
        )

        // 1. Single press
        await detector.handleEvent(buttonID: "10", eventType: "Press")
        await detector.handleEvent(buttonID: "10", eventType: "Release")
        try await Task.sleep(for: .milliseconds(120))

        // 2. Double press
        await detector.handleEvent(buttonID: "10", eventType: "Press")
        await detector.handleEvent(buttonID: "10", eventType: "Release")
        try await Task.sleep(for: .milliseconds(25))
        await detector.handleEvent(buttonID: "10", eventType: "Press")
        await detector.handleEvent(buttonID: "10", eventType: "Release")
        try await Task.sleep(for: .milliseconds(120))

        // 3. Long press (hold past 120ms threshold, then release)
        await detector.handleEvent(buttonID: "10", eventType: "Press")
        try await Task.sleep(for: .milliseconds(160))
        await detector.handleEvent(buttonID: "10", eventType: "Release")
        try await Task.sleep(for: .milliseconds(40))

        let recorded = events.withLock { $0 }
        #expect(recorded.count == 3)
        #expect(recorded[0].1 == .singlePress)
        #expect(recorded[1].1 == .doublePress)
        #expect(recorded[2].1 == .longPress)
    }

    @Test("AtriumLutronPlugin pairs via LAP, registers multi-button Pico in AtriumEngine, and dispatches button presses")
    func lutronPluginEndToEndWithEngine() async throws {
        let leapConnBox = OSAllocatedUnfairLock<MockLutronLineConnection?>(initialState: nil)
        let subscribedButtons = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        let factory = MockLutronConnectionFactory { port in
            if port == LutronLAPPairingClient.lapPort {
                let conn = MockLutronLineConnection { msg, c in
                    if msg["Header"]?.objectValue?["ClientTag"]?.stringValue == "get-cert" {
                        c.pushInbound([
                            "Header": .object(["ClientTag": .string("get-cert")]),
                            "Body": .object([
                                "SigningResult": .object([
                                    "Certificate": .string(LutronBootstrapAssets.lapCertPEM),
                                    "RootCertificate": .string(LutronBootstrapAssets.lapCAPEM),
                                ]),
                            ]),
                        ])
                    }
                }
                // Immediately simulate physical button press on hub
                conn.pushInbound([
                    "Header": .object(["ContentType": .string("status;version=1")]),
                    "Body": .object([
                        "Status": .object(["Permissions": .array([.string("PhysicalAccess")])]),
                    ]),
                ])
                return conn
            } else {
                let conn = MockLutronLineConnection { msg, c in
                    let header = msg["Header"]?.objectValue
                    let tag = header?["ClientTag"]?.stringValue
                    let url = header?["Url"]?.stringValue ?? ""
                    let reqType = msg["CommuniqueType"]?.stringValue ?? ""

                    func reply(body: [String: JSONValue]) {
                        var respHeader: [String: JSONValue] = [
                            "StatusCode": .string("200 OK"),
                            "Url": .string(url),
                        ]
                        if let tag { respHeader["ClientTag"] = .string(tag) }
                        c.pushInbound([
                            "CommuniqueType": .string(reqType == "SubscribeRequest" ? "SubscribeResponse" : "ReadResponse"),
                            "Header": .object(respHeader),
                            "Body": .object(body),
                        ])
                    }

                    if url == "/server/1/status/ping" {
                        reply(body: ["PingResponse": .object(["LEAPVersion": .double(1.132)])])
                    } else if url == "/area" {
                        reply(body: ["Areas": .array([.object(["href": .string("/area/2"), "Name": .string("Office")])])])
                    } else if url == "/device" {
                        reply(body: [
                            "Devices": .array([
                                .object([
                                    "href": .string("/device/7"),
                                    "Name": .string("Desk Pico"),
                                    "FullyQualifiedName": .array([.string("Office"), .string("Desk Pico")]),
                                    "DeviceType": .string("Pico2Button"),
                                    "ModelNumber": .string("PJ2-2B"),
                                    "SerialNumber": .int(99_887_766),
                                    "AssociatedArea": .object(["href": .string("/area/2")]),
                                    "ButtonGroups": .array([.object(["href": .string("/buttongroup/4")])]),
                                ]),
                            ]),
                        ])
                    } else if url == "/button" {
                        reply(body: [
                            "Buttons": .array([
                                .object(["href": .string("/button/21"), "Parent": .object(["href": .string("/buttongroup/4")]), "ButtonNumber": .int(0)]),
                                .object(["href": .string("/button/22"), "Parent": .object(["href": .string("/buttongroup/4")]), "ButtonNumber": .int(2)]),
                            ]),
                        ])
                    } else if url.hasPrefix("/button/") && url.hasSuffix("/status/event") {
                        if let id = LutronLEAPParser.idFromHref(url) {
                            _ = subscribedButtons.withLock { $0.insert(id) }
                        }
                        reply(body: [:])
                    }
                }
                leapConnBox.withLock { $0 = conn }
                return conn
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-lutron-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let secrets = InMemorySecretStore()
        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: secrets,
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = AtriumLutronPlugin(connectionFactory: factory, pairingTimeoutSeconds: 10)
        await engine.registerPlugin(plugin)
        await engine.start()

        try await engine.updatePluginConfiguration(
            pluginID: "dev.atrium.lutron",
            settings: [
                "bridgeHost": .string("192.168.0.55"),
                "enableDoublePress": .bool(false),
                "longPressMs": .int(400),
            ]
        )

        // Trigger LAP pairing action
        let pairRes = try await engine.performPluginAction(pluginID: "dev.atrium.lutron", actionID: "pairBridge")
        #expect(pairRes.ok == true)

        // Wait for pairing + LEAP discovery + HomeKit accessory registration
        var picoAcc: ExposedAccessorySnapshot?
        for _ in 0..<60 {
            let snap = await engine.snapshot()
            if let acc = snap.accessories.first(where: { $0.pluginID == "dev.atrium.lutron" }) {
                picoAcc = acc
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let acc = try #require(picoAcc)
        #expect(acc.name == "Office Desk Pico")
        #expect(acc.category == .programmableSwitch)
        #expect(acc.services.contains(where: { $0.kind == .serviceLabel }))
        #expect(acc.services.filter { $0.kind == .statelessProgrammableSwitch }.count == 2)
        #expect(subscribedButtons.withLock { $0 } == Set(["21", "22"]))

        // Verify strict HAP R2 ServiceLabel & ProgrammableSwitchEvent compliance:
        // - NO Name char on ServiceLabel (CC) + linked IIDs present
        // - Every ProgrammableSwitchEvent (73) explicitly serializes `"value": null` in GET /accessories JSON
        let mainServer = try #require(await engine.bridgeManager.server(forBridgeID: HAPBridgeManager.mainBridgeID))
        let hapAccs = await mainServer.database.allAccessories()
        let hapPico = try #require(hapAccs.first(where: { $0.aid >= 2 }))
        let serviceLabelSvc = try #require(hapPico.services.first(where: { $0.type == HAPUUID.serviceLabel }))
        #expect(serviceLabelSvc.characteristics.contains(where: { $0.type == HAPUUID.name }) == false)
        let switchIIDs = hapPico.services.filter { $0.type == HAPUUID.statelessProgrammableSwitch }.map(\.iid)
        #expect(serviceLabelSvc.linkedServiceIIDs == switchIIDs)

        let accJSON = hapPico.toJSONObject()
        let svcJSONs = try #require(accJSON["services"] as? [[String: Any]])
        let switchJSONs = svcJSONs.filter { ($0["type"] as? String) == HAPUUID.statelessProgrammableSwitch }
        #expect(switchJSONs.count == 2)
        for sw in switchJSONs {
            let chars = try #require(sw["characteristics"] as? [[String: Any]])
            let evt = try #require(chars.first(where: { ($0["type"] as? String) == HAPUUID.programmableSwitchEvent }))
            #expect(evt["value"] is NSNull)
        }

        // Simulate physical button press + release over LEAP -> updates Managed Devices Last Event
        let activeConn = try #require(leapConnBox.withLock { $0 })
        activeConn.pushInbound([
            "CommuniqueType": .string("ReadResponse"),
            "Header": .object(["StatusCode": .string("200 OK"), "Url": .string("/button/21/status/event")]),
            "Body": .object([
                "ButtonStatus": .object([
                    "Button": .object(["href": .string("/button/21")]),
                    "ButtonEvent": .object(["EventType": .string("Press")]),
                ]),
            ]),
        ])
        activeConn.pushInbound([
            "CommuniqueType": .string("ReadResponse"),
            "Header": .object(["StatusCode": .string("200 OK"), "Url": .string("/button/21/status/event")]),
            "Body": .object([
                "ButtonStatus": .object([
                    "Button": .object(["href": .string("/button/21")]),
                    "ButtonEvent": .object(["EventType": .string("Release")]),
                ]),
            ]),
        ])

        var sawLastEvent = false
        for _ in 0..<30 {
            let snap = await engine.snapshot()
            if let dev = snap.plugins.first(where: { $0.id == "dev.atrium.lutron" })?.devices.first,
               dev.metrics["Last Event"]?.contains("Single Press") == true
            {
                sawLastEvent = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(sawLastEvent == true)

        await engine.stop()
    }
}
