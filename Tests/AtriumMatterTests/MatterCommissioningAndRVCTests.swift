import CryptoKit
import Foundation
import Testing
@testable import AtriumMatter

private actor CommandRecorder {
    var commands: [MatterRVCCommand] = []
    func record(_ cmd: MatterRVCCommand) { commands.append(cmd) }
}

@Suite("AtriumMatter End-to-End Commissioning, CASE & RVC Interaction Model")
struct MatterCommissioningAndRVCTests {
    @Test("Full end-to-end Matter loopback: PASE -> Attestation -> CSR -> AddNOC -> CASE -> Chunked Wildcard Read -> RVC Invoke")
    func fullCommissioningAndRVCFlow() async throws {
        let recorder = CommandRecorder()
        let initialState = MatterRVCState(
            runMode: .idle,
            cleanMode: .vacuum,
            operationalState: .docked,
            batteryPercent: 92,
            isCharging: false,
            supportedAreas: [
                MatterServiceArea(id: 1, name: "Kitchen", areaTypeTag: 48),
                MatterServiceArea(id: 2, name: "Living Room", areaTypeTag: 51),
            ]
        )

        let passcode: UInt32 = 20_202_021
        let store = InMemoryMatterFabricStore(
            initial: MatterNodeState(discriminator: 3840, passcode: passcode, pbkdfIterations: 1000)
        )
        let server = MatterNodeServer(
            configuration: MatterNodeServerConfiguration(
                metadata: MatterDeviceMetadata(nodeLabel: "Roomba j8+"),
                port: 0,
                advertiseBonjour: false
            ),
            fabricStore: store,
            initialRVCState: initialState,
            onCommand: { cmd in await recorder.record(cmd) }
        )
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let dummyPeer = Data([0x10, 0x02, 0x00, 0x00])
        var txCounter: UInt32 = 1

        func sendUnsecured(opcode: MatterSecureChannelOpcode, exchangeID: UInt16, payload: Data) async throws -> MatterPacket {
            txCounter += 1
            let raw = try MatterPacket(
                plainHeader: MatterPlainHeader(sessionID: 0, messageCounter: txCounter),
                protocolHeader: MatterProtocolHeader(
                    exchangeFlags: [.initiator, .reliable],
                    opcode: opcode.rawValue,
                    exchangeID: exchangeID,
                    protocolID: MatterProtocolID.secureChannel.rawValue
                ),
                payload: payload
            ).encode()
            let replies = await server.processDatagram(raw, fromPeerBytes: dummyPeer)
            #expect(replies.count == 1)
            return try MatterPacket.decode(replies[0]) { _ in nil }
        }

        // ==================== 1. PASE (SPAKE2+) ====================
        let initRandom = MatterCrypto.randomBytes(32)
        let initSessID: UInt16 = 42
        let pbkdfReqPayload = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(initRandom)),
            MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(initSessID))),
            MatterTLVElement(tag: .context(3), value: .unsignedInt(0)),
            MatterTLVElement(tag: .context(4), value: .bool(false)),
        ]))
        let pbkdfRespPkt = try await sendUnsecured(opcode: .pbkdfParamRequest, exchangeID: 1, payload: pbkdfReqPayload)
        #expect(pbkdfRespPkt.protocolHeader.opcode == MatterSecureChannelOpcode.pbkdfParamResponse.rawValue)
        let pbkdfRespTLV = try MatterTLVReader.decodeValue(pbkdfRespPkt.payload)
        let responderSessID = try #require(pbkdfRespTLV[3]?.uint16Value)
        let iterations = try #require(pbkdfRespTLV[4]?[1]?.uint32Value)
        let salt = try #require(pbkdfRespTLV[4]?[2]?.bytesValue)

        let prover = try MatterSPAKE2P.proverStart(passcode: passcode, salt: salt, iterations: iterations)
        let pake1Payload = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(prover.pA)),
        ]))
        let pake2Pkt = try await sendUnsecured(opcode: .pasePake1, exchangeID: 1, payload: pake1Payload)
        #expect(pake2Pkt.protocolHeader.opcode == MatterSecureChannelOpcode.pasePake2.rawValue)
        let pake2TLV = try MatterTLVReader.decodeValue(pake2Pkt.payload)
        let pB = try #require(pake2TLV[1]?.bytesValue)
        let cB = try #require(pake2TLV[2]?.bytesValue)

        let ctxHash = MatterSPAKE2P.contextHash(pbkdfParamRequest: pbkdfReqPayload, pbkdfParamResponse: pbkdfRespPkt.payload)
        let (cA, ke) = try MatterSPAKE2P.proverFinish(contextHash: ctxHash, state: prover, pBBytes: pB, receivedCB: cB)
        let pake3Payload = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(cA)),
        ]))
        let statusPkt = try await sendUnsecured(opcode: .pasePake3, exchangeID: 1, payload: pake3Payload)
        let statusReport = try #require(MatterStatusReport.decode(statusPkt.payload))
        #expect(statusReport.generalCode == MatterGeneralStatusCode.success.rawValue)
        #expect(statusReport.protocolCode == MatterSCStatusCode.sessionEstablishmentSuccess.rawValue)

        let paseKeys = MatterSPAKE2P.deriveSessionKeys(ke: ke)

        func sendEncryptedIM(
            sessionID: UInt16,
            i2rKey: Data,
            r2iKey: Data,
            srcNodeID: UInt64 = 0,
            peerNodeID: UInt64 = 0,
            opcode: MatterIMOpcode,
            exchangeID: UInt16,
            payload: Data
        ) async throws -> MatterPacket {
            txCounter += 1
            let raw = try MatterPacket(
                plainHeader: MatterPlainHeader(sessionID: sessionID, messageCounter: txCounter),
                protocolHeader: MatterProtocolHeader(
                    exchangeFlags: [.initiator, .reliable],
                    opcode: opcode.rawValue,
                    exchangeID: exchangeID,
                    protocolID: MatterProtocolID.interactionModel.rawValue
                ),
                payload: payload
            ).encode(encryptionKey: i2rKey, localNodeID: srcNodeID)
            let replies = await server.processDatagram(raw, fromPeerBytes: dummyPeer)
            #expect(replies.count == 1)
            return try MatterPacket.decode(replies[0]) { _ in (r2iKey, peerNodeID) }
        }

        func invoke(
            sessionID: UInt16,
            i2rKey: Data,
            r2iKey: Data,
            srcNodeID: UInt64 = 0,
            peerNodeID: UInt64 = 0,
            exchangeID: UInt16,
            endpoint: UInt16,
            cluster: UInt32,
            commandID: UInt32,
            fields: MatterTLVValue
        ) async throws -> MatterTLVValue {
            let req = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(0), value: .bool(false)),
                MatterTLVElement(tag: .context(1), value: .bool(false)),
                MatterTLVElement(tag: .context(2), value: .array([
                    MatterTLVElement(value: .structure([
                        MatterTLVElement(tag: .context(0), value: .list([
                            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(endpoint))),
                            MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(cluster))),
                            MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(commandID))),
                        ])),
                        MatterTLVElement(tag: .context(1), value: fields),
                    ])),
                ])),
                MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
            ]))
            let resp = try await sendEncryptedIM(
                sessionID: sessionID,
                i2rKey: i2rKey,
                r2iKey: r2iKey,
                srcNodeID: srcNodeID,
                peerNodeID: peerNodeID,
                opcode: .invokeRequest,
                exchangeID: exchangeID,
                payload: req
            )
            #expect(resp.protocolHeader.opcode == MatterIMOpcode.invokeResponse.rawValue)
            return try MatterTLVReader.decodeValue(resp.payload)
        }

        // ==================== 2. COMMISSIONING OVER PASE ====================
        // ArmFailSafe -> AttestationRequest -> CSRRequest -> AddTrustedRoot -> AddNOC
        let armResp = try await invoke(
            sessionID: responderSessID, i2rKey: paseKeys.i2rKey, r2iKey: paseKeys.r2iKey,
            exchangeID: 2, endpoint: 0, cluster: MatterClusterID.generalCommissioning, commandID: 0x00,
            fields: .structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(60)),
                MatterTLVElement(tag: .context(1), value: .unsignedInt(1)),
            ])
        )
        #expect(armResp[1]?.elements?.first?.value[0]?[1]?[0]?.uint8Value == 0)

        let attResp = try await invoke(
            sessionID: responderSessID, i2rKey: paseKeys.i2rKey, r2iKey: paseKeys.r2iKey,
            exchangeID: 3, endpoint: 0, cluster: MatterClusterID.operationalCredentials, commandID: 0x00,
            fields: .structure([MatterTLVElement(tag: .context(0), value: .bytes(MatterCrypto.randomBytes(32)))])
        )
        let attSig = try #require(attResp[1]?.elements?.first?.value[0]?[1]?[1]?.bytesValue)
        #expect(attSig.count == 64)

        let csrResp = try await invoke(
            sessionID: responderSessID, i2rKey: paseKeys.i2rKey, r2iKey: paseKeys.r2iKey,
            exchangeID: 4, endpoint: 0, cluster: MatterClusterID.operationalCredentials, commandID: 0x04,
            fields: .structure([MatterTLVElement(tag: .context(0), value: .bytes(MatterCrypto.randomBytes(32)))])
        )
        let nocsrBytes = try #require(csrResp[1]?.elements?.first?.value[0]?[1]?[0]?.bytesValue)
        let nocsrTLV = try MatterTLVReader.decodeValue(nocsrBytes)
        let csrDER = try #require(nocsrTLV[1]?.bytesValue)
        #expect(csrDER.count > 100)

        // Extract device operational public key from CSR DER (65-byte 0x04... uncompressed key inside SubjectPublicKeyInfo)
        let caKey = P256.Signing.PrivateKey()
        let fabricID: UInt64 = 0x1122_3344_5566_7788
        let deviceNodeID: UInt64 = 0x0000_0000_0000_1234
        let controllerNodeID: UInt64 = 0x0000_0000_0000_0001
        let rcac = try MatterTLVCertificate.makeTestCertificate(
            issuerRCACID: 1,
            subjectRCACID: 1,
            subjectPublicKey: caKey.publicKey,
            signingKey: caKey,
            isCA: true
        )
        // Extract the 65-byte uncompressed P-256 key from BIT STRING `03 42 00 04 ...` in our CSR DER
        let marker = Data([0x03, 0x42, 0x00, 0x04])
        let markerRange = try #require(csrDER.range(of: marker))
        let devicePubKeyBytes = csrDER.subdata(in: (markerRange.lowerBound + 3)..<(markerRange.lowerBound + 3 + 65))
        let devicePubKey = try P256.Signing.PublicKey(x963Representation: devicePubKeyBytes)

        let deviceNOC = try MatterTLVCertificate.makeTestCertificate(
            issuerRCACID: 1,
            subjectNodeID: deviceNodeID,
            subjectFabricID: fabricID,
            subjectPublicKey: devicePubKey,
            signingKey: caKey
        )
        let controllerKey = P256.Signing.PrivateKey()
        let controllerNOC = try MatterTLVCertificate.makeTestCertificate(
            issuerRCACID: 1,
            subjectNodeID: controllerNodeID,
            subjectFabricID: fabricID,
            subjectPublicKey: controllerKey.publicKey,
            signingKey: caKey
        )

        // AddTrustedRootCertificate
        _ = try await invoke(
            sessionID: responderSessID, i2rKey: paseKeys.i2rKey, r2iKey: paseKeys.r2iKey,
            exchangeID: 5, endpoint: 0, cluster: MatterClusterID.operationalCredentials, commandID: 0x0B,
            fields: .structure([MatterTLVElement(tag: .context(0), value: .bytes(rcac.rawTLV))])
        )

        // AddNOC
        let ipkEpochKey = MatterCrypto.randomBytes(16)
        let addNOCResp = try await invoke(
            sessionID: responderSessID, i2rKey: paseKeys.i2rKey, r2iKey: paseKeys.r2iKey,
            exchangeID: 6, endpoint: 0, cluster: MatterClusterID.operationalCredentials, commandID: 0x06,
            fields: .structure([
                MatterTLVElement(tag: .context(0), value: .bytes(deviceNOC.rawTLV)),
                MatterTLVElement(tag: .context(2), value: .bytes(ipkEpochKey)),
                MatterTLVElement(tag: .context(3), value: .unsignedInt(controllerNodeID)),
                MatterTLVElement(tag: .context(4), value: .unsignedInt(0x1349)), // Apple VID
            ])
        )
        #expect(addNOCResp[1]?.elements?.first?.value[0]?[1]?[0]?.uint8Value == 0)

        // ==================== 3. CASE (SIGMA1 -> SIGMA2 -> SIGMA3) ====================
        let cfid = try MatterCrypto.compressedFabricID(rootPublicKeyUncompressed: rcac.publicKeyUncompressed, fabricID: fabricID)
        let opIPK = MatterCrypto.deriveOperationalIPK(epochKey: ipkEpochKey, compressedFabricID: cfid)

        let caseRandom = MatterCrypto.randomBytes(32)
        let caseEphPriv = P256.KeyAgreement.PrivateKey()
        let caseEphPub = caseEphPriv.publicKey.x963Representation
        let destID = MatterCrypto.computeDestinationID(
            ipk: opIPK,
            initiatorRandom: caseRandom,
            rootPublicKeyUncompressed: rcac.publicKeyUncompressed,
            fabricID: fabricID,
            nodeID: deviceNodeID
        )
        let sigma1Payload = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(caseRandom)),
            MatterTLVElement(tag: .context(2), value: .unsignedInt(77)),
            MatterTLVElement(tag: .context(3), value: .bytes(destID)),
            MatterTLVElement(tag: .context(4), value: .bytes(caseEphPub)),
        ]))
        let sigma2Pkt = try await sendUnsecured(opcode: .caseSigma1, exchangeID: 10, payload: sigma1Payload)
        #expect(sigma2Pkt.protocolHeader.opcode == MatterSecureChannelOpcode.caseSigma2.rawValue)
        let sigma2TLV = try MatterTLVReader.decodeValue(sigma2Pkt.payload)
        let respRandom = try #require(sigma2TLV[1]?.bytesValue)
        let caseResponderSessID = try #require(sigma2TLV[2]?.uint16Value)
        let respEphPubBytes = try #require(sigma2TLV[3]?.bytesValue)
        let encrypted2 = try #require(sigma2TLV[4]?.bytesValue)

        let sharedSecret = try caseEphPriv.sharedSecretFromKeyAgreement(
            with: try P256.KeyAgreement.PublicKey(x963Representation: respEphPubBytes)
        ).withUnsafeBytes { Data($0) }

        // Decrypt TBEData2 to verify device signature
        let s2Salt = opIPK + respRandom + respEphPubBytes + MatterCrypto.sha256(sigma1Payload)
        let s2k = MatterCrypto.hkdfSHA256(ikm: sharedSecret, salt: s2Salt, info: Data("Sigma2".utf8), length: 16)
        let tbe2Bytes = try MatterAESCCM.open(ciphertextAndTag: encrypted2, key: s2k, nonce: Data("NCASE_Sigma2N".utf8), aad: Data())
        let tbe2 = try MatterTLVReader.decodeValue(tbe2Bytes)
        #expect(tbe2[1]?.bytesValue == deviceNOC.rawTLV)

        // Build & send Sigma3
        let tbs3 = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(controllerNOC.rawTLV)),
            MatterTLVElement(tag: .context(3), value: .bytes(caseEphPub)),
            MatterTLVElement(tag: .context(4), value: .bytes(respEphPubBytes)),
        ]))
        let sig3 = try controllerKey.signature(for: tbs3).rawRepresentation
        let tbe3 = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(controllerNOC.rawTLV)),
            MatterTLVElement(tag: .context(3), value: .bytes(sig3)),
        ]))
        let s3Salt = opIPK + MatterCrypto.sha256(sigma1Payload + sigma2Pkt.payload)
        let s3k = MatterCrypto.hkdfSHA256(ikm: sharedSecret, salt: s3Salt, info: Data("Sigma3".utf8), length: 16)
        let enc3 = try MatterAESCCM.seal(plaintext: tbe3, key: s3k, nonce: Data("NCASE_Sigma3N".utf8), aad: Data())
        let sigma3Payload = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(enc3)),
        ]))
        let caseStatusPkt = try await sendUnsecured(opcode: .caseSigma3, exchangeID: 10, payload: sigma3Payload)
        let caseStatus = try #require(MatterStatusReport.decode(caseStatusPkt.payload))
        #expect(caseStatus.protocolCode == MatterSCStatusCode.sessionEstablishmentSuccess.rawValue)

        let caseKeys = MatterCrypto.hkdfSHA256(
            ikm: sharedSecret,
            salt: opIPK + MatterCrypto.sha256(sigma1Payload + sigma2Pkt.payload + sigma3Payload),
            info: Data("SessionKeys".utf8),
            length: 48
        )
        let caseI2R = caseKeys.subdata(in: 0..<16)
        let caseR2I = caseKeys.subdata(in: 16..<32)

        // ==================== 4. CommissioningComplete + Chunked Wildcard Read + RVC Invoke ====================
        let completeResp = try await invoke(
            sessionID: caseResponderSessID, i2rKey: caseI2R, r2iKey: caseR2I,
            srcNodeID: controllerNodeID, peerNodeID: deviceNodeID,
            exchangeID: 11, endpoint: 0, cluster: MatterClusterID.generalCommissioning, commandID: 0x04,
            fields: .structure([])
        )
        #expect(completeResp[1]?.elements?.first?.value[0]?[1]?[0]?.uint8Value == 0)

        // Wildcard ReadRequest across all endpoints & clusters -> exercises chunking!
        let wildcardRead = MatterTLVWriter.encode(.structure([
            MatterTLVElement(tag: .context(0), value: .array([
                MatterTLVElement(value: .list([])),
            ])),
            MatterTLVElement(tag: .context(3), value: .bool(true)),
            MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
        ]))
        var reportPkt = try await sendEncryptedIM(
            sessionID: caseResponderSessID, i2rKey: caseI2R, r2iKey: caseR2I,
            srcNodeID: controllerNodeID, peerNodeID: deviceNodeID,
            opcode: .readRequest, exchangeID: 12, payload: wildcardRead
        )
        var totalAttributes = 0
        var chunkCount = 0
        while true {
            chunkCount += 1
            let reportTLV = try MatterTLVReader.decodeValue(reportPkt.payload)
            totalAttributes += reportTLV[1]?.elements?.count ?? 0
            let moreChunks = reportTLV[3]?.boolValue ?? false
            if !moreChunks { break }
            let statusOK = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
            ]))
            reportPkt = try await sendEncryptedIM(
                sessionID: caseResponderSessID, i2rKey: caseI2R, r2iKey: caseR2I,
                srcNodeID: controllerNodeID, peerNodeID: deviceNodeID,
                opcode: .statusResponse, exchangeID: 12, payload: statusOK
            )
        }
        #expect(chunkCount >= 2)
        #expect(totalAttributes >= 80)

        // Select Area [1] (Kitchen) and Start Cleaning via RvcRunMode.ChangeToMode(1)
        _ = try await invoke(
            sessionID: caseResponderSessID, i2rKey: caseI2R, r2iKey: caseR2I,
            srcNodeID: controllerNodeID, peerNodeID: deviceNodeID,
            exchangeID: 13, endpoint: 1, cluster: MatterClusterID.serviceArea, commandID: 0x00,
            fields: .structure([
                MatterTLVElement(tag: .context(0), value: .array([MatterTLVElement(value: .unsignedInt(1))])),
            ])
        )
        _ = try await invoke(
            sessionID: caseResponderSessID, i2rKey: caseI2R, r2iKey: caseR2I,
            srcNodeID: controllerNodeID, peerNodeID: deviceNodeID,
            exchangeID: 14, endpoint: 1, cluster: MatterClusterID.rvcRunMode, commandID: 0x00,
            fields: .structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(1)), // Cleaning
            ])
        )
        _ = try await invoke(
            sessionID: caseResponderSessID, i2rKey: caseI2R, r2iKey: caseR2I,
            srcNodeID: controllerNodeID, peerNodeID: deviceNodeID,
            exchangeID: 15, endpoint: 1, cluster: MatterClusterID.rvcOperationalState, commandID: 0x80, // GoHome
            fields: .structure([])
        )

        try await Task.sleep(for: .milliseconds(50))
        let recorded = await recorder.commands
        #expect(recorded.contains(.selectAreas([1])))
        #expect(recorded.contains(.startCleaning(areaIDs: [1], cleanMode: .vacuum)))
        #expect(recorded.contains(.goHome))

        let info = try await server.pairingInfo()
        #expect(info.isCommissioned == true)
        #expect(info.fabricCount == 1)
    }
}
