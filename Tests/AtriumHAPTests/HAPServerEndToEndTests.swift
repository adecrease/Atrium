import CryptoKit
import Foundation
import Network
import Testing
@testable import AtriumHAP

@Suite("HAPServer End-to-End Loopback Pairing & Events")
struct HAPServerEndToEndTests {
    @Test("Completes full Pair-Setup M1-M6, Pair-Verify M1-M4, encrypted GET /accessories, EVENT/1.0 push, and /pairings remove")
    func fullLoopbackHAPSession() async throws {
        let setupCode = try #require(HAPSetupCode("418-29-053"))
        let accessoryState = HAPAccessoryState(
            deviceID: "AA:BB:CC:DD:EE:01",
            setupCode: setupCode,
            setupID: "TRNS"
        )
        let pairingStore = InMemoryHAPPairingStore(state: accessoryState)

        let built = HAPAccessoryDatabase.makeStandaloneSensorAccessory(
            name: "Front Door",
            model: "UVC G4 Doorbell",
            serialNumber: "TEST-001",
            includeDoorbell: true
        )

        let server = HAPServer(
            configuration: HAPServerConfiguration(
                displayName: "Front Door",
                model: "UVC G4 Doorbell",
                category: .videoDoorbell,
                port: nil,
                advertiseBonjour: false
            ),
            database: built.database,
            pairingStore: pairingStore
        )

        let port = try await server.start()
        defer { server.stop() }
        #expect(port > 0)

        let client = try await LoopbackHAPClient.connect(port: port)
        defer { client.close() }

        // Controller long-term identity
        let controllerID = "TEST-CONTROLLER-UUID"
        let controllerSigningKey = Curve25519.Signing.PrivateKey()

        // --- 1. Pair-Setup M1 -> M2 ---
        let m1 = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x01),
            HAPTLVItem(tag: .method, uint8: HAPPairingMethod.pairSetup.rawValue),
        ])
        let m2Resp = try await client.sendPlainHTTP(method: "POST", path: "/pair-setup", contentType: "application/pairing+tlv8", body: m1)
        #expect(m2Resp.statusCode == 200)
        let m2 = try HAPTLV8.decodeDictionary(m2Resp.body)
        #expect(m2.uint8(.state) == 0x02)
        let salt = try #require(m2[.salt])
        let serverPubB = try #require(m2[.publicKey])
        #expect(serverPubB.count == 384)

        // --- 2. Pair-Setup M3 -> M4 ---
        let srpClient = HAPSRP6aClient(password: setupCode.rawValue)
        let srpProof = try #require(srpClient.computeProof(salt: salt, serverPublicKeyB: serverPubB))

        let m3 = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x03),
            HAPTLVItem(tag: .publicKey, value: srpClient.publicKeyA),
            HAPTLVItem(tag: .proof, value: srpProof.proofM1),
        ])
        let m4Resp = try await client.sendPlainHTTP(method: "POST", path: "/pair-setup", contentType: "application/pairing+tlv8", body: m3)
        #expect(m4Resp.statusCode == 200)
        let m4 = try HAPTLV8.decodeDictionary(m4Resp.body)
        #expect(m4.uint8(.state) == 0x04)
        #expect(m4[.proof] == srpProof.expectedServerM2)

        // --- 3. Pair-Setup M5 -> M6 ---
        let controllerIDData = Data(controllerID.utf8)
        let controllerLTPK = controllerSigningKey.publicKey.rawRepresentation
        let iOSDeviceX = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: srpProof.sessionKey,
            salt: "Pair-Setup-Controller-Sign-Salt",
            info: "Pair-Setup-Controller-Sign-Info"
        )
        let controllerSig = try controllerSigningKey.signature(for: iOSDeviceX + controllerIDData + controllerLTPK)
        let m5SubTLV = HAPTLV8.encode([
            HAPTLVItem(tag: .identifier, value: controllerIDData),
            HAPTLVItem(tag: .publicKey, value: controllerLTPK),
            HAPTLVItem(tag: .signature, value: controllerSig),
        ])
        let pairSetupEncryptKey = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: srpProof.sessionKey,
            salt: "Pair-Setup-Encrypt-Salt",
            info: "Pair-Setup-Encrypt-Info"
        )
        let m5Encrypted = try HAPCrypto.sealChaChaPoly(
            plaintext: m5SubTLV,
            key: pairSetupEncryptKey,
            nonce: try HAPCrypto.hapNonce(ascii8: "PS-Msg05")
        )
        let m5 = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x05),
            HAPTLVItem(tag: .encryptedData, value: m5Encrypted),
        ])

        let m6Resp = try await client.sendPlainHTTP(method: "POST", path: "/pair-setup", contentType: "application/pairing+tlv8", body: m5)
        #expect(m6Resp.statusCode == 200)
        let m6 = try HAPTLV8.decodeDictionary(m6Resp.body)
        #expect(m6.uint8(.state) == 0x06)

        let m6Decrypted = try HAPCrypto.openChaChaPoly(
            combinedCiphertextAndTag: try #require(m6[.encryptedData]),
            key: pairSetupEncryptKey,
            nonce: try HAPCrypto.hapNonce(ascii8: "PS-Msg06")
        )
        let m6Sub = try HAPTLV8.decodeDictionary(m6Decrypted)
        let accessoryLTPKData = try #require(m6Sub[.publicKey])
        let accessorySigningPub = try Curve25519.Signing.PublicKey(rawRepresentation: accessoryLTPKData)
        #expect(m6Sub.utf8String(.identifier) == accessoryState.deviceID)

        // Verify state is now paired
        let stateAfterSetup = try await pairingStore.loadState()
        #expect(stateAfterSetup.isPaired)
        #expect(stateAfterSetup.pairings.count == 1)

        // --- 4. Pair-Verify M1 -> M2 ---
        let controllerEphemeral = Curve25519.KeyAgreement.PrivateKey()
        let controllerCurvePub = controllerEphemeral.publicKey.rawRepresentation
        let pv1 = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x01),
            HAPTLVItem(tag: .publicKey, value: controllerCurvePub),
        ])
        let pv2Resp = try await client.sendPlainHTTP(method: "POST", path: "/pair-verify", contentType: "application/pairing+tlv8", body: pv1)
        let pv2 = try HAPTLV8.decodeDictionary(pv2Resp.body)
        #expect(pv2.uint8(.state) == 0x02)
        let accessoryCurvePubData = try #require(pv2[.publicKey])
        let accessoryCurvePub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: accessoryCurvePubData)

        let sharedSecretObj = try controllerEphemeral.sharedSecretFromKeyAgreement(with: accessoryCurvePub)
        let sharedSecret = sharedSecretObj.withUnsafeBytes { Data($0) }
        let pvSessionKey = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: sharedSecret,
            salt: "Pair-Verify-Encrypt-Salt",
            info: "Pair-Verify-Encrypt-Info"
        )
        let pv2Decrypted = try HAPCrypto.openChaChaPoly(
            combinedCiphertextAndTag: try #require(pv2[.encryptedData]),
            key: pvSessionKey,
            nonce: try HAPCrypto.hapNonce(ascii8: "PV-Msg02")
        )
        let pv2Sub = try HAPTLV8.decodeDictionary(pv2Decrypted)
        let accSig = try #require(pv2Sub[.signature])
        #expect(accessorySigningPub.isValidSignature(accSig, for: accessoryCurvePubData + Data(accessoryState.deviceID.utf8) + controllerCurvePub))

        // --- 5. Pair-Verify M3 -> M4 ---
        let pv3Sig = try controllerSigningKey.signature(for: controllerCurvePub + controllerIDData + accessoryCurvePubData)
        let pv3Sub = HAPTLV8.encode([
            HAPTLVItem(tag: .identifier, value: controllerIDData),
            HAPTLVItem(tag: .signature, value: pv3Sig),
        ])
        let pv3Enc = try HAPCrypto.sealChaChaPoly(
            plaintext: pv3Sub,
            key: pvSessionKey,
            nonce: try HAPCrypto.hapNonce(ascii8: "PV-Msg03")
        )
        let pv3 = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x03),
            HAPTLVItem(tag: .encryptedData, value: pv3Enc),
        ])
        let pv4Resp = try await client.sendPlainHTTP(method: "POST", path: "/pair-verify", contentType: "application/pairing+tlv8", body: pv3)
        let pv4 = try HAPTLV8.decodeDictionary(pv4Resp.body)
        #expect(pv4.uint8(.state) == 0x04)

        // Upgrade controller side to encrypted session cipher!
        let ctrlWriteKey = HAPCrypto.hkdfSHA512(inputKeyMaterial: sharedSecret, salt: "Control-Salt", info: "Control-Write-Encryption-Key")
        let ctrlReadKey = HAPCrypto.hkdfSHA512(inputKeyMaterial: sharedSecret, salt: "Control-Salt", info: "Control-Read-Encryption-Key")
        client.enableEncryption(encryptKey: ctrlWriteKey, decryptKey: ctrlReadKey)

        // --- 6. Encrypted GET /accessories ---
        let accResp = try await client.sendEncryptedHTTP(method: "GET", path: "/accessories")
        #expect(accResp.statusCode == 200)
        let accJSON = try #require(try JSONSerialization.jsonObject(with: accResp.body) as? [String: Any])
        let accessories = try #require(accJSON["accessories"] as? [[String: Any]])
        #expect(accessories.count == 1)

        // --- 7. Subscribe to MotionDetected events (`ev: true`) and verify EVENT/1.0 push ---
        let subBody = try JSONSerialization.data(withJSONObject: [
            "characteristics": [
                ["aid": built.motionID.aid, "iid": built.motionID.iid, "ev": true],
            ],
        ])
        let putResp = try await client.sendEncryptedHTTP(
            method: "PUT",
            path: "/characteristics",
            contentType: "application/hap+json",
            body: subBody
        )
        #expect(putResp.statusCode == 204)

        // Trigger motion on the server and await unsolicited encrypted EVENT/1.0 notification!
        await server.updateCharacteristic(built.motionID, value: .bool(true))
        let eventResp = try await client.readEncryptedHTTP()
        #expect(eventResp.protocolVersion == "EVENT/1.0")
        #expect(eventResp.statusCode == 200)
        let eventJSON = try #require(try JSONSerialization.jsonObject(with: eventResp.body) as? [String: Any])
        let eventChars = try #require(eventJSON["characteristics"] as? [[String: Any]])
        #expect(eventChars.count == 1)
        #expect(eventChars[0]["value"] as? Bool == true)

        // --- 7b. HAP R2 §6.7.2.4 Timed Write (PUT /prepare + PUT /characteristics with high-bit UInt64 pid) ---
        let highBitPID: UInt64 = 17_375_809_644_156_931_567 // > Int64.max to verify exact 64-bit decoding
        let prepareBody = Data(#"{"ttl":5000,"pid":\#(highBitPID)}"#.utf8)
        let prepareResp = try await client.sendEncryptedHTTP(
            method: "PUT",
            path: "/prepare",
            contentType: "application/hap+json",
            body: prepareBody
        )
        #expect(prepareResp.statusCode == 200)
        let prepareJSON = try #require(try JSONSerialization.jsonObject(with: prepareResp.body) as? [String: Any])
        #expect(prepareJSON["status"] as? Int == 0)

        let timedWriteBody = Data(#"{"characteristics":[{"aid":1,"iid":2,"value":true}],"pid":\#(highBitPID)}"#.utf8)
        let timedWriteResp = try await client.sendEncryptedHTTP(
            method: "PUT",
            path: "/characteristics",
            contentType: "application/hap+json",
            body: timedWriteBody
        )
        #expect(timedWriteResp.statusCode == 204)

        // Reusing a consumed/unknown PID must be rejected with HAP status -70410
        let stalePIDResp = try await client.sendEncryptedHTTP(
            method: "PUT",
            path: "/characteristics",
            contentType: "application/hap+json",
            body: timedWriteBody
        )
        #expect(stalePIDResp.statusCode == 200)
        let staleJSON = try #require(try JSONSerialization.jsonObject(with: stalePIDResp.body) as? [String: Any])
        #expect(staleJSON["status"] as? Int == -70410)

        // --- 8. Encrypted POST /pairings (removePairing) ---
        let removeReq = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x01),
            HAPTLVItem(tag: .method, uint8: HAPPairingMethod.removePairing.rawValue),
            HAPTLVItem(tag: .identifier, string: controllerID),
        ])
        let removeResp = try await client.sendEncryptedHTTP(
            method: "POST",
            path: "/pairings",
            contentType: "application/pairing+tlv8",
            body: removeReq
        )
        #expect(removeResp.statusCode == 200)
        let stateAfterRemove = try await pairingStore.loadState()
        #expect(!stateAfterRemove.isPaired)
    }
}

// MARK: - Minimal Test Loopback TCP Client

private final class LoopbackHAPClient: @unchecked Sendable {
    struct RawHTTPResponse {
        let protocolVersion: String
        let statusCode: Int
        let body: Data
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.atrium.hap.test-client")
    private var cipher: HAPSessionCipher?
    private var plainBuffer = Data()

    private init(connection: NWConnection) {
        self.connection = connection
    }

    static func connect(port: UInt16) async throws -> LoopbackHAPClient {
        let conn = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let client = LoopbackHAPClient(connection: conn)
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

    func enableEncryption(encryptKey: Data, decryptKey: Data) {
        self.cipher = HAPSessionCipher(encryptKey: encryptKey, decryptKey: decryptKey)
    }

    func close() {
        connection.cancel()
    }

    func sendPlainHTTP(method: String, path: String, contentType: String? = nil, body: Data = Data()) async throws -> RawHTTPResponse {
        let wire = buildHTTP(method: method, path: path, contentType: contentType, body: body)
        try await sendRaw(wire)
        return try await readHTTP(encrypted: false)
    }

    func sendEncryptedHTTP(method: String, path: String, contentType: String? = nil, body: Data = Data()) async throws -> RawHTTPResponse {
        let plain = buildHTTP(method: method, path: path, contentType: contentType, body: body)
        let enc = try cipher!.encrypt(plain)
        try await sendRaw(enc)
        return try await readHTTP(encrypted: true)
    }

    func readEncryptedHTTP() async throws -> RawHTTPResponse {
        try await readHTTP(encrypted: true)
    }

    private func buildHTTP(method: String, path: String, contentType: String?, body: Data) -> Data {
        var lines = [
            "\(method) \(path) HTTP/1.1",
            "Host: 127.0.0.1",
        ]
        if let contentType {
            lines.append("Content-Type: \(contentType)")
        }
        if !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        }
        lines.append("")
        lines.append("")
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        return data
    }

    private func sendRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    private func readHTTP(encrypted: Bool) async throws -> RawHTTPResponse {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while true {
            if let headerEnd = plainBuffer.range(of: delimiter) {
                let headerText = String(data: plainBuffer[..<headerEnd.lowerBound], encoding: .utf8)!
                let lines = headerText.components(separatedBy: "\r\n")
                let statusParts = lines[0].split(separator: " ")
                let proto = String(statusParts[0])
                let code = Int(statusParts[1])!

                var contentLength = 0
                for line in lines.dropFirst() {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLength = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }

                let bodyStart = headerEnd.upperBound
                if plainBuffer.distance(from: bodyStart, to: plainBuffer.endIndex) >= contentLength {
                    let bodyEnd = plainBuffer.index(bodyStart, offsetBy: contentLength)
                    let body = Data(plainBuffer[bodyStart..<bodyEnd])
                    plainBuffer.removeFirst(plainBuffer.distance(from: plainBuffer.startIndex, to: bodyEnd))
                    return RawHTTPResponse(protocolVersion: proto, statusCode: code, body: body)
                }
            }

            let chunk = try await receiveChunk()
            if encrypted {
                plainBuffer.append(try cipher!.decrypt(chunk))
            } else {
                plainBuffer.append(chunk)
            }
        }
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else {
                    cont.resume(throwing: CancellationError())
                }
            }
        }
    }
}
