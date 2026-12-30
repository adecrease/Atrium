import CryptoKit
import Foundation

/// Cryptographic keys established by a successful `/pair-verify` handshake.
public struct HAPVerifiedSession: Sendable, Equatable {
    public let controllerID: String
    public let isAdmin: Bool
    /// Raw 32-byte X25519 shared secret (retained for HDS key derivation in Phase 5).
    public let sharedSecret: Data
    /// Key used by the accessory to ENCRYPT outgoing frames (`Control-Read-Encryption-Key`).
    public let accessoryToControllerKey: Data
    /// Key used by the accessory to DECRYPT incoming frames (`Control-Write-Encryption-Key`).
    public let controllerToAccessoryKey: Data
}

/// Stateful per-connection handler for HAP-IP `/pair-setup`, `/pair-verify`, and `/pairings`
/// (HAP Specification R2 §4.7, §4.8, §4.10–§4.12).
public actor HAPPairingProtocol {
    private struct ActivePairSetup {
        let srp: HAPSRP6aServer
        var sessionKey: Data?
    }

    private struct ActivePairVerify {
        let sharedSecret: Data
        let sessionKey: Data
        let accessoryCurvePublic: Data
        let controllerCurvePublic: Data
    }

    private let store: any HAPPairingStore
    private var activeSetup: ActivePairSetup?
    private var activeVerify: ActivePairVerify?
    private let onPairingStateChanged: (@Sendable (Bool) -> Void)?

    public init(
        store: any HAPPairingStore,
        onPairingStateChanged: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.store = store
        self.onPairingStateChanged = onPairingStateChanged
    }

    // MARK: - /pair-setup (M1 -> M6)

    public func handlePairSetup(_ requestBody: Data) async -> Data {
        guard let tlv = try? HAPTLV8.decodeDictionary(requestBody),
              let stateNum = tlv.uint8(.state)
        else {
            return errorTLV(state: 0x02, error: .unknown)
        }

        switch stateNum {
        case 0x01:
            return await handlePairSetupM1(tlv)
        case 0x03:
            return handlePairSetupM3(tlv)
        case 0x05:
            return await handlePairSetupM5(tlv)
        default:
            activeSetup = nil
            return errorTLV(state: stateNum &+ 1, error: .unknown)
        }
    }

    private func handlePairSetupM1(_ tlv: [UInt8: Data]) async -> Data {
        guard let state = try? await store.loadState() else {
            return errorTLV(state: 0x02, error: .unknown)
        }
        // HAP Spec R2 §4.7.2: reject if already paired.
        if state.isPaired {
            return errorTLV(state: 0x02, error: .unavailable)
        }

        let srp = HAPSRP6aServer(username: "Pair-Setup", password: state.setupCode.rawValue)
        activeSetup = ActivePairSetup(srp: srp, sessionKey: nil)

        return HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x02),
            HAPTLVItem(tag: .publicKey, value: srp.publicKeyB),
            HAPTLVItem(tag: .salt, value: srp.salt),
        ])
    }

    private func handlePairSetupM3(_ tlv: [UInt8: Data]) -> Data {
        guard var setup = activeSetup,
              let clientPubA = tlv[.publicKey],
              let clientProofM1 = tlv[.proof]
        else {
            activeSetup = nil
            return errorTLV(state: 0x04, error: .unknown)
        }

        guard let verified = setup.srp.verifyClient(publicKeyA: clientPubA, proofM1: clientProofM1) else {
            activeSetup = nil
            return errorTLV(state: 0x04, error: .authentication)
        }

        setup.sessionKey = verified.sessionKey
        activeSetup = setup

        return HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x04),
            HAPTLVItem(tag: .proof, value: verified.serverProofM2),
        ])
    }

    private func handlePairSetupM5(_ tlv: [UInt8: Data]) async -> Data {
        defer { activeSetup = nil }

        guard let setup = activeSetup,
              let srpKey = setup.sessionKey,
              let encryptedData = tlv[.encryptedData],
              var accState = try? await store.loadState()
        else {
            return errorTLV(state: 0x06, error: .unknown)
        }

        // 1. Decrypt M5 sub-TLV using Pair-Setup-Encrypt-Salt/Info & nonce "PS-Msg05"
        let encryptKey = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: srpKey,
            salt: "Pair-Setup-Encrypt-Salt",
            info: "Pair-Setup-Encrypt-Info"
        )

        let decryptedM5: Data
        do {
            let nonce = try HAPCrypto.hapNonce(ascii8: "PS-Msg05")
            decryptedM5 = try HAPCrypto.openChaChaPoly(
                combinedCiphertextAndTag: encryptedData,
                key: encryptKey,
                nonce: nonce
            )
        } catch {
            return errorTLV(state: 0x06, error: .authentication)
        }

        guard let subTLV = try? HAPTLV8.decodeDictionary(decryptedM5),
              let controllerIDData = subTLV[.identifier],
              let controllerID = String(data: controllerIDData, encoding: .utf8),
              let controllerLTPK = subTLV[.publicKey],
              let controllerSignature = subTLV[.signature],
              let controllerPubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: controllerLTPK)
        else {
            return errorTLV(state: 0x06, error: .authentication)
        }

        // 2. Verify controller's Ed25519 signature over iOSDeviceInfo = iOSDeviceX || iOSDevicePairingID || iOSDeviceLTPK
        let iOSDeviceX = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: srpKey,
            salt: "Pair-Setup-Controller-Sign-Salt",
            info: "Pair-Setup-Controller-Sign-Info"
        )
        let iOSDeviceInfo = iOSDeviceX + controllerIDData + controllerLTPK
        guard controllerPubKey.isValidSignature(controllerSignature, for: iOSDeviceInfo) else {
            return errorTLV(state: 0x06, error: .authentication)
        }

        // 3. Persist admin pairing
        let newPairing = HAPPairedController(
            identifier: controllerID,
            publicKey: controllerLTPK,
            permissions: 0x01 // Admin
        )
        accState.pairings.removeAll { $0.identifier == controllerID }
        accState.pairings.append(newPairing)
        do {
            try await store.saveState(accState)
        } catch {
            return errorTLV(state: 0x06, error: .unknown)
        }
        onPairingStateChanged?(true)

        // 4. Construct M6 signed accessory info and encrypt with nonce "PS-Msg06"
        let signingKey = accState.signingKey
        let accessoryLTPK = signingKey.publicKey.rawRepresentation
        let accessoryIDData = Data(accState.deviceID.utf8)

        let accessoryX = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: srpKey,
            salt: "Pair-Setup-Accessory-Sign-Salt",
            info: "Pair-Setup-Accessory-Sign-Info"
        )
        let accessoryInfo = accessoryX + accessoryIDData + accessoryLTPK
        guard let signature = try? signingKey.signature(for: accessoryInfo) else {
            return errorTLV(state: 0x06, error: .unknown)
        }

        let m6SubTLV = HAPTLV8.encode([
            HAPTLVItem(tag: .identifier, value: accessoryIDData),
            HAPTLVItem(tag: .publicKey, value: accessoryLTPK),
            HAPTLVItem(tag: .signature, value: signature),
        ])

        guard let m6Nonce = try? HAPCrypto.hapNonce(ascii8: "PS-Msg06"),
              let m6Encrypted = try? HAPCrypto.sealChaChaPoly(plaintext: m6SubTLV, key: encryptKey, nonce: m6Nonce)
        else {
            return errorTLV(state: 0x06, error: .unknown)
        }

        return HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x06),
            HAPTLVItem(tag: .encryptedData, value: m6Encrypted),
        ])
    }

    // MARK: - /pair-verify (M1 -> M4)

    public struct PairVerifyOutcome: Sendable {
        public let responseTLV: Data
        public let verifiedSession: HAPVerifiedSession?
    }

    public func handlePairVerify(_ requestBody: Data) async -> PairVerifyOutcome {
        guard let tlv = try? HAPTLV8.decodeDictionary(requestBody),
              let stateNum = tlv.uint8(.state)
        else {
            return PairVerifyOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), verifiedSession: nil)
        }

        switch stateNum {
        case 0x01:
            return PairVerifyOutcome(responseTLV: await handlePairVerifyM1(tlv), verifiedSession: nil)
        case 0x03:
            return await handlePairVerifyM3(tlv)
        default:
            activeVerify = nil
            return PairVerifyOutcome(responseTLV: errorTLV(state: stateNum &+ 1, error: .unknown), verifiedSession: nil)
        }
    }

    private func handlePairVerifyM1(_ tlv: [UInt8: Data]) async -> Data {
        guard let controllerPubData = tlv[.publicKey],
              let controllerPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: controllerPubData),
              let accState = try? await store.loadState()
        else {
            return errorTLV(state: 0x02, error: .unknown)
        }

        let accessoryEphemeral = Curve25519.KeyAgreement.PrivateKey()
        let accessoryCurvePub = accessoryEphemeral.publicKey.rawRepresentation

        guard let sharedSecretObj = try? accessoryEphemeral.sharedSecretFromKeyAgreement(with: controllerPubKey) else {
            return errorTLV(state: 0x02, error: .authentication)
        }
        let sharedSecret = sharedSecretObj.withUnsafeBytes { Data($0) }

        let accessoryIDData = Data(accState.deviceID.utf8)
        let accessoryInfo = accessoryCurvePub + accessoryIDData + controllerPubData
        guard let signature = try? accState.signingKey.signature(for: accessoryInfo) else {
            return errorTLV(state: 0x02, error: .unknown)
        }

        let subTLV = HAPTLV8.encode([
            HAPTLVItem(tag: .identifier, value: accessoryIDData),
            HAPTLVItem(tag: .signature, value: signature),
        ])

        let sessionKey = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: sharedSecret,
            salt: "Pair-Verify-Encrypt-Salt",
            info: "Pair-Verify-Encrypt-Info"
        )

        guard let nonce = try? HAPCrypto.hapNonce(ascii8: "PV-Msg02"),
              let encrypted = try? HAPCrypto.sealChaChaPoly(plaintext: subTLV, key: sessionKey, nonce: nonce)
        else {
            return errorTLV(state: 0x02, error: .unknown)
        }

        activeVerify = ActivePairVerify(
            sharedSecret: sharedSecret,
            sessionKey: sessionKey,
            accessoryCurvePublic: accessoryCurvePub,
            controllerCurvePublic: controllerPubData
        )

        return HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x02),
            HAPTLVItem(tag: .publicKey, value: accessoryCurvePub),
            HAPTLVItem(tag: .encryptedData, value: encrypted),
        ])
    }

    private func handlePairVerifyM3(_ tlv: [UInt8: Data]) async -> PairVerifyOutcome {
        defer { activeVerify = nil }

        guard let verify = activeVerify,
              let encryptedData = tlv[.encryptedData],
              let accState = try? await store.loadState()
        else {
            return PairVerifyOutcome(responseTLV: errorTLV(state: 0x04, error: .unknown), verifiedSession: nil)
        }

        let decrypted: Data
        do {
            let nonce = try HAPCrypto.hapNonce(ascii8: "PV-Msg03")
            decrypted = try HAPCrypto.openChaChaPoly(
                combinedCiphertextAndTag: encryptedData,
                key: verify.sessionKey,
                nonce: nonce
            )
        } catch {
            return PairVerifyOutcome(responseTLV: errorTLV(state: 0x04, error: .authentication), verifiedSession: nil)
        }

        guard let subTLV = try? HAPTLV8.decodeDictionary(decrypted),
              let controllerIDData = subTLV[.identifier],
              let controllerID = String(data: controllerIDData, encoding: .utf8),
              let signature = subTLV[.signature],
              let pairing = accState.pairings.first(where: { $0.identifier == controllerID }),
              let controllerPubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pairing.publicKey)
        else {
            return PairVerifyOutcome(responseTLV: errorTLV(state: 0x04, error: .authentication), verifiedSession: nil)
        }

        let iOSDeviceInfo = verify.controllerCurvePublic + controllerIDData + verify.accessoryCurvePublic
        guard controllerPubKey.isValidSignature(signature, for: iOSDeviceInfo) else {
            return PairVerifyOutcome(responseTLV: errorTLV(state: 0x04, error: .authentication), verifiedSession: nil)
        }

        // Derive HAP-IP Control Session keys (HAP Spec R2 §6.5.2)
        // Controller reads what Accessory writes -> Control-Read-Encryption-Key
        let accessoryToControllerKey = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: verify.sharedSecret,
            salt: "Control-Salt",
            info: "Control-Read-Encryption-Key"
        )
        // Controller writes what Accessory reads -> Control-Write-Encryption-Key
        let controllerToAccessoryKey = HAPCrypto.hkdfSHA512(
            inputKeyMaterial: verify.sharedSecret,
            salt: "Control-Salt",
            info: "Control-Write-Encryption-Key"
        )

        let session = HAPVerifiedSession(
            controllerID: controllerID,
            isAdmin: pairing.isAdmin,
            sharedSecret: verify.sharedSecret,
            accessoryToControllerKey: accessoryToControllerKey,
            controllerToAccessoryKey: controllerToAccessoryKey
        )

        let response = HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: 0x04),
        ])
        return PairVerifyOutcome(responseTLV: response, verifiedSession: session)
    }

    // MARK: - /pairings (Add / Remove / List)

    public struct PairingsOutcome: Sendable {
        public let responseTLV: Data
        public let removedControllerID: String?
        public let becameUnpaired: Bool
    }

    public func handlePairings(_ requestBody: Data, session: HAPVerifiedSession) async -> PairingsOutcome {
        guard let tlv = try? HAPTLV8.decodeDictionary(requestBody),
              let methodRaw = tlv.uint8(.method),
              let method = HAPPairingMethod(rawValue: methodRaw)
        else {
            return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), removedControllerID: nil, becameUnpaired: false)
        }

        guard session.isAdmin else {
            return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .authentication), removedControllerID: nil, becameUnpaired: false)
        }

        guard var accState = try? await store.loadState() else {
            return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), removedControllerID: nil, becameUnpaired: false)
        }

        switch method {
        case .addPairing:
            guard let id = tlv.utf8String(.identifier),
                  let pubKey = tlv[.publicKey],
                  let perms = tlv.uint8(.permissions)
            else {
                return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), removedControllerID: nil, becameUnpaired: false)
            }

            if let existingIdx = accState.pairings.firstIndex(where: { $0.identifier == id }) {
                guard accState.pairings[existingIdx].publicKey == pubKey else {
                    return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), removedControllerID: nil, becameUnpaired: false)
                }
                accState.pairings[existingIdx] = HAPPairedController(identifier: id, publicKey: pubKey, permissions: perms)
            } else {
                accState.pairings.append(HAPPairedController(identifier: id, publicKey: pubKey, permissions: perms))
            }

            try? await store.saveState(accState)
            return PairingsOutcome(
                responseTLV: HAPTLV8.encode([HAPTLVItem(tag: .state, uint8: 0x02)]),
                removedControllerID: nil,
                becameUnpaired: false
            )

        case .removePairing:
            guard let targetID = tlv.utf8String(.identifier) else {
                return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), removedControllerID: nil, becameUnpaired: false)
            }

            accState.pairings.removeAll { $0.identifier == targetID }
            // HAP Spec R2 §4.11: if no admin controllers remain, delete all pairings.
            let hasAdmin = accState.pairings.contains(where: \.isAdmin)
            if !hasAdmin {
                accState.pairings.removeAll()
            }

            let unpaired = !accState.isPaired
            try? await store.saveState(accState)
            if unpaired {
                onPairingStateChanged?(false)
            }

            return PairingsOutcome(
                responseTLV: HAPTLV8.encode([HAPTLVItem(tag: .state, uint8: 0x02)]),
                removedControllerID: targetID,
                becameUnpaired: unpaired
            )

        case .listPairings:
            var items: [HAPTLVItem] = [HAPTLVItem(tag: .state, uint8: 0x02)]
            for (index, pairing) in accState.pairings.enumerated() {
                if index > 0 {
                    items.append(HAPTLVItem(tag: .separator, value: Data()))
                }
                items.append(HAPTLVItem(tag: .identifier, string: pairing.identifier))
                items.append(HAPTLVItem(tag: .publicKey, value: pairing.publicKey))
                items.append(HAPTLVItem(tag: .permissions, uint8: pairing.permissions))
            }
            return PairingsOutcome(
                responseTLV: HAPTLV8.encode(items),
                removedControllerID: nil,
                becameUnpaired: false
            )

        default:
            return PairingsOutcome(responseTLV: errorTLV(state: 0x02, error: .unknown), removedControllerID: nil, becameUnpaired: false)
        }
    }

    private func errorTLV(state: UInt8, error: HAPTLVErrorCode) -> Data {
        HAPTLV8.encode([
            HAPTLVItem(tag: .state, uint8: state),
            HAPTLVItem(tag: .error, uint8: error.rawValue),
        ])
    }
}
