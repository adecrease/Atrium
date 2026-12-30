import CryptoKit
import Foundation

// MARK: - Matter Secure Session Manager (PASE + CASE Responder)

/// An established encrypted Matter unicast session (either commissioning PASE or operational CASE).
public struct MatterSecureSession: Sendable {
    public enum Kind: Sendable, Equatable {
        case pase
        case `case`(fabricIndex: UInt8, peerNodeID: UInt64, localNodeID: UInt64)
    }

    public let localSessionID: UInt16
    public let peerSessionID: UInt16
    public let kind: Kind
    /// Key used by the initiator (commissioner/controller) -> decrypt incoming packets.
    public let decryptKey: Data // I2RKey
    /// Key used by the responder (us) -> encrypt outgoing packets.
    public let encryptKey: Data // R2IKey
    public let attestationChallenge: Data
    public var nextTXCounter: UInt32
    public var lastActivity: Date

    public var peerNodeID: UInt64 {
        if case .case(_, let peer, _) = kind { return peer }
        return 0
    }

    public var localNodeID: UInt64 {
        if case .case(_, _, let local) = kind { return local }
        return 0
    }

    public var fabricIndex: UInt8? {
        if case .case(let idx, _, _) = kind { return idx }
        return nil
    }
}

/// Manages PASE (SPAKE2+) and CASE (SIGMA1-3) handshakes plus active encrypted Matter sessions.
public final class MatterSessionManager: @unchecked Sendable {
    private struct PendingPASE {
        let exchangeID: UInt16
        let peerSessionID: UInt16
        let localSessionID: UInt16
        let pbkdfRequestBytes: Data
        let pbkdfResponseBytes: Data
        var expectedCA: Data?
        var ke: Data?
    }

    private struct PendingCASE {
        let exchangeID: UInt16
        let peerSessionID: UInt16
        let localSessionID: UInt16
        let fabric: MatterFabricRecord
        let sharedSecret: Data
        let responderEphPubKey: Data
        let initiatorEphPubKey: Data
        let transcriptSigma1And2: Data
    }

    private var nextSessionID: UInt16 = UInt16.random(in: 100...30_000)
    private var unsecuredTXCounter: UInt32 = UInt32.random(in: 1...0x0FFF_FFFF)

    private var pendingPASE: PendingPASE?
    private var pendingCASE: PendingCASE?
    public private(set) var sessions: [UInt16: MatterSecureSession] = [:]

    public init() {}

    public func nextUnsecuredCounter() -> UInt32 {
        unsecuredTXCounter &+= 1
        return unsecuredTXCounter
    }

    public func allocateSessionID() -> UInt16 {
        while true {
            nextSessionID &+= 1
            if nextSessionID == 0 { nextSessionID = 1 }
            if sessions[nextSessionID] == nil {
                return nextSessionID
            }
        }
    }

    public func session(forLocalID id: UInt16) -> MatterSecureSession? {
        sessions[id]
    }

    public func nextTXCounter(forLocalSessionID id: UInt16) -> UInt32 {
        guard var sess = sessions[id] else { return nextUnsecuredCounter() }
        sess.nextTXCounter &+= 1
        sess.lastActivity = Date()
        sessions[id] = sess
        return sess.nextTXCounter
    }

    public func removeSession(localID: UInt16) {
        sessions.removeValue(forKey: localID)
    }

    public func removeSessions(forFabricIndex fabricIndex: UInt8) {
        sessions = sessions.filter { $0.value.fabricIndex != fabricIndex }
    }

    // MARK: - PASE Responder (PBKDFParamRequest -> PBKDFParamResponse -> Pake1 -> Pake2 -> Pake3)

    public func handlePBKDFParamRequest(
        exchangeID: UInt16,
        rawPayload: Data,
        passcode: UInt32,
        salt: Data,
        iterations: UInt32
    ) throws -> Data {
        let req = try MatterTLVReader.decodeValue(rawPayload)
        guard let initiatorRandom = req[1]?.bytesValue,
              let initiatorSessionID = req[2]?.uint16Value
        else {
            throw MatterCryptoError.invalidParameters("PBKDFParamRequest missing random/sessionId")
        }
        let hasPBKDFParams = req[4]?.boolValue ?? false

        let localSessID = allocateSessionID()
        let responderRandom = MatterCrypto.randomBytes(32)

        var respFields: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(1), value: .bytes(initiatorRandom)),
            MatterTLVElement(tag: .context(2), value: .bytes(responderRandom)),
            MatterTLVElement(tag: .context(3), value: .unsignedInt(UInt64(localSessID))),
        ]

        if !hasPBKDFParams {
            let pbkdfParams = MatterTLVValue.structure([
                MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(iterations))),
                MatterTLVElement(tag: .context(2), value: .bytes(salt)),
            ])
            respFields.append(MatterTLVElement(tag: .context(4), value: pbkdfParams))
        }

        // Responder Session Parameters (Tag 5): SII=500ms, SAI=300ms, DataModelRev=18, IMRev=12, SpecVer=0x01040000
        respFields.append(MatterTLVElement(tag: .context(5), value: Self.localSessionParamsTLV()))

        let respBytes = MatterTLVWriter.encode(.structure(respFields))

        pendingPASE = PendingPASE(
            exchangeID: exchangeID,
            peerSessionID: initiatorSessionID,
            localSessionID: localSessID,
            pbkdfRequestBytes: rawPayload,
            pbkdfResponseBytes: respBytes
        )
        return respBytes
    }

    public func handlePASEPake1(
        rawPayload: Data,
        verifier: MatterSPAKE2PVerifier
    ) throws -> Data {
        guard var state = pendingPASE else {
            throw MatterCryptoError.invalidParameters("Received Pake1 without PBKDFParamRequest")
        }
        let req = try MatterTLVReader.decodeValue(rawPayload)
        guard let pA = req[1]?.bytesValue else {
            throw MatterCryptoError.invalidParameters("Pake1 missing pA")
        }

        let ctxHash = MatterSPAKE2P.contextHash(
            pbkdfParamRequest: state.pbkdfRequestBytes,
            pbkdfParamResponse: state.pbkdfResponseBytes
        )
        let out = try MatterSPAKE2P.verifierRespond(
            contextHash: ctxHash,
            verifier: verifier,
            pABytes: pA
        )

        state.expectedCA = out.expectedCA
        state.ke = out.ke
        pendingPASE = state

        let pake2 = MatterTLVValue.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(out.pB)),
            MatterTLVElement(tag: .context(2), value: .bytes(out.cB)),
        ])
        return MatterTLVWriter.encode(pake2)
    }

    public func handlePASEPake3(rawPayload: Data) -> (status: MatterStatusReport, session: MatterSecureSession?) {
        guard let state = pendingPASE,
              let expectedCA = state.expectedCA,
              let ke = state.ke,
              let req = try? MatterTLVReader.decodeValue(rawPayload),
              let receivedCA = req[1]?.bytesValue
        else {
            pendingPASE = nil
            return (.invalidParameter, nil)
        }
        pendingPASE = nil

        guard MatterSPAKE2P.constantTimeEqual(expectedCA, receivedCA) else {
            return (.invalidParameter, nil)
        }

        let keys = MatterSPAKE2P.deriveSessionKeys(ke: ke)
        let session = MatterSecureSession(
            localSessionID: state.localSessionID,
            peerSessionID: state.peerSessionID,
            kind: .pase,
            decryptKey: keys.i2rKey,
            encryptKey: keys.r2iKey,
            attestationChallenge: keys.attestationChallenge,
            nextTXCounter: UInt32.random(in: 1...0x0FFF_FFFF),
            lastActivity: Date()
        )
        sessions[session.localSessionID] = session
        return (.sessionEstablishmentSuccess, session)
    }

    // MARK: - CASE Responder (Sigma1 -> Sigma2 -> Sigma3 -> StatusReport)

    public func handleCASESigma1(
        exchangeID: UInt16,
        rawPayload: Data,
        fabrics: [MatterFabricRecord]
    ) throws -> (opcode: MatterSecureChannelOpcode, payload: Data) {
        let req = try MatterTLVReader.decodeValue(rawPayload)
        guard let initiatorRandom = req[1]?.bytesValue,
              let initiatorSessionID = req[2]?.uint16Value,
              let destinationID = req[3]?.bytesValue,
              let initiatorEphPubKey = req[4]?.bytesValue,
              initiatorEphPubKey.count == 65
        else {
            return (.statusReport, MatterStatusReport.invalidParameter.encode())
        }

        // Match destinationID against every installed fabric using its operational IPK
        guard let matchedFabric = fabrics.first(where: { fabric in
            let expected = MatterCrypto.computeDestinationID(
                ipk: fabric.operationalIPK,
                initiatorRandom: initiatorRandom,
                rootPublicKeyUncompressed: fabric.rootPublicKeyUncompressed,
                fabricID: fabric.fabricID,
                nodeID: fabric.nodeID
            )
            return MatterSPAKE2P.constantTimeEqual(expected, destinationID)
        }) else {
            return (.statusReport, MatterStatusReport.noSharedTrustRoots.encode())
        }

        // Generate ephemeral P-256 keypair and perform ECDH
        let ourEphPriv = P256.KeyAgreement.PrivateKey()
        let ourEphPubBytes = ourEphPriv.publicKey.x963Representation
        let peerEphPub = try P256.KeyAgreement.PublicKey(x963Representation: initiatorEphPubKey)
        let sharedSecretObj = try ourEphPriv.sharedSecretFromKeyAgreement(with: peerEphPub)
        let sharedSecret = sharedSecretObj.withUnsafeBytes { Data($0) }

        let responderRandom = MatterCrypto.randomBytes(32)
        let resumptionID = MatterCrypto.randomBytes(16)
        let localSessionID = allocateSessionID()

        // Sign TBSData2 using the node's operational private key:
        // Tag 1: responderNOC, Tag 2: responderICAC (opt), Tag 3: responderEphPubKey, Tag 4: initiatorEphPubKey
        var tbs2Fields: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(1), value: .bytes(matchedFabric.nocTLV)),
        ]
        if let icac = matchedFabric.icacTLV, !icac.isEmpty {
            tbs2Fields.append(MatterTLVElement(tag: .context(2), value: .bytes(icac)))
        }
        tbs2Fields.append(MatterTLVElement(tag: .context(3), value: .bytes(ourEphPubBytes)))
        tbs2Fields.append(MatterTLVElement(tag: .context(4), value: .bytes(initiatorEphPubKey)))
        let tbs2Bytes = MatterTLVWriter.encode(.structure(tbs2Fields))

        let opSigningKey = try P256.Signing.PrivateKey(rawRepresentation: matchedFabric.operationalPrivateKeyRaw)
        let signature2 = try opSigningKey.signature(for: tbs2Bytes).rawRepresentation

        // Build TBEData2: Tag 1: responderNOC, Tag 2: responderICAC (opt), Tag 3: signature2, Tag 4: resumptionID
        var tbe2Fields: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(1), value: .bytes(matchedFabric.nocTLV)),
        ]
        if let icac = matchedFabric.icacTLV, !icac.isEmpty {
            tbe2Fields.append(MatterTLVElement(tag: .context(2), value: .bytes(icac)))
        }
        tbe2Fields.append(MatterTLVElement(tag: .context(3), value: .bytes(signature2)))
        tbe2Fields.append(MatterTLVElement(tag: .context(4), value: .bytes(resumptionID)))
        let tbe2Bytes = MatterTLVWriter.encode(.structure(tbe2Fields))

        // S2K = HKDF-SHA256(ikm = SharedSecret, salt = IPK || responderRandom || responderEphPubKey || SHA256(sigma1), info = "Sigma2", len = 16)
        let sigma1Hash = MatterCrypto.sha256(rawPayload)
        var s2Salt = Data()
        s2Salt.append(matchedFabric.operationalIPK)
        s2Salt.append(responderRandom)
        s2Salt.append(ourEphPubBytes)
        s2Salt.append(sigma1Hash)
        let s2k = MatterCrypto.hkdfSHA256(ikm: sharedSecret, salt: s2Salt, info: Data("Sigma2".utf8), length: 16)

        let encrypted2 = try MatterAESCCM.seal(
            plaintext: tbe2Bytes,
            key: s2k,
            nonce: Data("NCASE_Sigma2N".utf8),
            aad: Data()
        )

        let sigma2 = MatterTLVValue.structure([
            MatterTLVElement(tag: .context(1), value: .bytes(responderRandom)),
            MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(localSessionID))),
            MatterTLVElement(tag: .context(3), value: .bytes(ourEphPubBytes)),
            MatterTLVElement(tag: .context(4), value: .bytes(encrypted2)),
            MatterTLVElement(tag: .context(5), value: Self.localSessionParamsTLV()),
        ])
        let sigma2Bytes = MatterTLVWriter.encode(sigma2)

        pendingCASE = PendingCASE(
            exchangeID: exchangeID,
            peerSessionID: initiatorSessionID,
            localSessionID: localSessionID,
            fabric: matchedFabric,
            sharedSecret: sharedSecret,
            responderEphPubKey: ourEphPubBytes,
            initiatorEphPubKey: initiatorEphPubKey,
            transcriptSigma1And2: rawPayload + sigma2Bytes
        )
        return (.caseSigma2, sigma2Bytes)
    }

    public func handleCASESigma3(rawPayload: Data) -> (status: MatterStatusReport, session: MatterSecureSession?) {
        guard let state = pendingCASE,
              let req = try? MatterTLVReader.decodeValue(rawPayload),
              let encrypted3 = req[1]?.bytesValue
        else {
            pendingCASE = nil
            return (.invalidParameter, nil)
        }
        pendingCASE = nil

        // S3K = HKDF-SHA256(ikm = SharedSecret, salt = IPK || SHA256(sigma1 || sigma2), info = "Sigma3", len = 16)
        let tt12Hash = MatterCrypto.sha256(state.transcriptSigma1And2)
        var s3Salt = Data()
        s3Salt.append(state.fabric.operationalIPK)
        s3Salt.append(tt12Hash)
        let s3k = MatterCrypto.hkdfSHA256(ikm: state.sharedSecret, salt: s3Salt, info: Data("Sigma3".utf8), length: 16)

        guard let tbe3Bytes = try? MatterAESCCM.open(
            ciphertextAndTag: encrypted3,
            key: s3k,
            nonce: Data("NCASE_Sigma3N".utf8),
            aad: Data()
        ),
            let tbe3 = try? MatterTLVReader.decodeValue(tbe3Bytes),
            let initiatorNOCBytes = tbe3[1]?.bytesValue,
            let signature3 = tbe3[3]?.bytesValue
        else {
            return (.invalidParameter, nil)
        }

        let initiatorICACBytes = tbe3[2]?.bytesValue

        // Parse initiator NOC & verify fabric ID + TBSData3 ECDSA signature
        guard let initiatorNOC = try? MatterTLVCertificate(rawTLV: initiatorNOCBytes),
              initiatorNOC.subjectFabricID == state.fabric.fabricID,
              let peerNodeID = initiatorNOC.subjectNodeID,
              let peerPubKey = try? initiatorNOC.p256PublicKey(),
              let ecdsaSig = try? P256.Signing.ECDSASignature(rawRepresentation: signature3)
        else {
            return (.invalidParameter, nil)
        }

        var tbs3Fields: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(1), value: .bytes(initiatorNOCBytes)),
        ]
        if let icac = initiatorICACBytes, !icac.isEmpty {
            tbs3Fields.append(MatterTLVElement(tag: .context(2), value: .bytes(icac)))
        }
        tbs3Fields.append(MatterTLVElement(tag: .context(3), value: .bytes(state.initiatorEphPubKey)))
        tbs3Fields.append(MatterTLVElement(tag: .context(4), value: .bytes(state.responderEphPubKey)))
        let tbs3Bytes = MatterTLVWriter.encode(.structure(tbs3Fields))

        guard peerPubKey.isValidSignature(ecdsaSig, for: tbs3Bytes) else {
            return (.invalidParameter, nil)
        }

        // SessionKeys = HKDF-SHA256(ikm = SharedSecret, salt = IPK || SHA256(sigma1 || sigma2 || sigma3), info = "SessionKeys", len = 48)
        let tt123Hash = MatterCrypto.sha256(state.transcriptSigma1And2 + rawPayload)
        var sessSalt = Data()
        sessSalt.append(state.fabric.operationalIPK)
        sessSalt.append(tt123Hash)
        let sessionKeys = MatterCrypto.hkdfSHA256(
            ikm: state.sharedSecret,
            salt: sessSalt,
            info: Data("SessionKeys".utf8),
            length: 48
        )

        let session = MatterSecureSession(
            localSessionID: state.localSessionID,
            peerSessionID: state.peerSessionID,
            kind: .case(
                fabricIndex: state.fabric.fabricIndex,
                peerNodeID: peerNodeID,
                localNodeID: state.fabric.nodeID
            ),
            decryptKey: sessionKeys.subdata(in: 0..<16),
            encryptKey: sessionKeys.subdata(in: 16..<32),
            attestationChallenge: sessionKeys.subdata(in: 32..<48),
            nextTXCounter: UInt32.random(in: 1...0x0FFF_FFFF),
            lastActivity: Date()
        )
        sessions[session.localSessionID] = session
        return (.sessionEstablishmentSuccess, session)
    }

    private static func localSessionParamsTLV() -> MatterTLVValue {
        .structure([
            MatterTLVElement(tag: .context(1), value: .unsignedInt(500)),        // SESSION_IDLE_INTERVAL (ms)
            MatterTLVElement(tag: .context(2), value: .unsignedInt(300)),        // SESSION_ACTIVE_INTERVAL (ms)
            MatterTLVElement(tag: .context(4), value: .unsignedInt(18)),         // DATA_MODEL_REVISION
            MatterTLVElement(tag: .context(5), value: .unsignedInt(12)),         // INTERACTION_MODEL_REVISION
            MatterTLVElement(tag: .context(6), value: .unsignedInt(0x0104_0000)), // SPECIFICATION_VERSION (1.4.0)
            MatterTLVElement(tag: .context(7), value: .unsignedInt(1)),          // MAX_PATHS_PER_INVOKE
        ])
    }
}
