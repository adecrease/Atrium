import CryptoKit
import Foundation

// MARK: - Matter Data Model Clusters (Endpoint 0 Root Node + Endpoint 1 Robotic Vacuum Cleaner 0x0074)

public enum MatterClusterID {
    public static let identify: UInt32 = 0x0003
    public static let descriptor: UInt32 = 0x001D
    public static let accessControl: UInt32 = 0x001F
    public static let basicInformation: UInt32 = 0x0028
    public static let powerSource: UInt32 = 0x002F
    public static let generalCommissioning: UInt32 = 0x0030
    public static let networkCommissioning: UInt32 = 0x0031
    public static let generalDiagnostics: UInt32 = 0x0033
    public static let administratorCommissioning: UInt32 = 0x003C
    public static let operationalCredentials: UInt32 = 0x003E
    public static let groupKeyManagement: UInt32 = 0x003F
    public static let rvcRunMode: UInt32 = 0x0054
    public static let rvcCleanMode: UInt32 = 0x0055
    public static let rvcOperationalState: UInt32 = 0x0061
    public static let serviceArea: UInt32 = 0x0150
}

public enum MatterGlobalAttrID {
    public static let generatedCommandList: UInt32 = 0xFFF8
    public static let acceptedCommandList: UInt32 = 0xFFF9
    public static let attributeList: UInt32 = 0xFFFB
    public static let featureMap: UInt32 = 0xFFFC
    public static let clusterRevision: UInt32 = 0xFFFD
}

public struct MatterDeviceMetadata: Sendable, Equatable {
    public let nodeLabel: String
    public let vendorName: String
    public let vendorID: UInt16
    public let productName: String
    public let productID: UInt16
    public let serialNumber: String
    public let hardwareVersion: UInt16
    public let hardwareVersionString: String
    public let softwareVersion: UInt32
    public let softwareVersionString: String

    public init(
        nodeLabel: String,
        vendorName: String = "Atrium",
        vendorID: UInt16 = 0xFFF1,
        productName: String = "Atrium Robot Vacuum",
        productID: UInt16 = 0x8001,
        serialNumber: String = "ATRIUM-RVC-001",
        hardwareVersion: UInt16 = 1,
        hardwareVersionString: String = "1.0",
        softwareVersion: UInt32 = 1,
        softwareVersionString: String = "1.0.0"
    ) {
        self.nodeLabel = nodeLabel
        self.vendorName = vendorName
        self.vendorID = vendorID
        self.productName = productName
        self.productID = productID
        self.serialNumber = serialNumber
        self.hardwareVersion = hardwareVersion
        self.hardwareVersionString = hardwareVersionString
        self.softwareVersion = softwareVersion
        self.softwareVersionString = softwareVersionString
    }
}

/// Result returned when invoking a Matter cluster command.
public enum MatterInvokeOutcome: Sendable {
    /// Return a specific generated command response (`CommandDataIB`).
    case commandResponse(responseCommandID: UInt32, fields: MatterTLVValue)
    /// Return a generic command status (`CommandStatusIB`).
    case status(MatterIMStatusCode)
}

/// Holds the Matter Data Model for a Standalone Robotic Vacuum Cleaner (`0x0074`) node:
/// - Endpoint 0: Root Node (`0x0016`) with full commissioning & operational clusters
/// - Endpoint 1: Robotic Vacuum Cleaner (`0x0074`) with `RvcRunMode`, `RvcCleanMode`,
///   `RvcOperationalState`, `PowerSource`, and `ServiceArea`.
public final class MatterRVCDataModel: @unchecked Sendable {
    public let metadata: MatterDeviceMetadata
    public let attestation: MatterAttestationCredentials

    public var nodeState: MatterNodeState
    public var rvcState: MatterRVCState
    public var dataVersion: UInt32 = UInt32.random(in: 1...10_000)

    // Commissioning transient state (cleared on CommissioningComplete or fail-safe expiry)
    private var breadcrumb: UInt64 = 0
    private var location: String = "US"
    private var pendingTrustedRootCertTLV: Data?
    private var pendingOperationalKey: P256.Signing.PrivateKey?
    private var pendingFailSafeArmed: Bool = false
    private var pendingAddedFabricIndex: UInt8?

    public init(
        metadata: MatterDeviceMetadata,
        attestation: MatterAttestationCredentials = .developmentFFF1_8001,
        nodeState: MatterNodeState,
        rvcState: MatterRVCState = MatterRVCState()
    ) {
        self.metadata = metadata
        self.attestation = attestation
        self.nodeState = nodeState
        self.rvcState = rvcState
    }

    /// Returns all concrete `(endpoint, cluster, attribute)` entries and their TLV values matching `filters`.
    public func readAttributes(
        filters: [MatterAttributePathFilter],
        accessingFabricIndex: UInt8?
    ) -> [(path: MatterConcreteAttributePath, value: MatterTLVValue)] {
        let all = allAttributes(accessingFabricIndex: accessingFabricIndex)
        guard !filters.isEmpty else { return all }
        var seen = Set<MatterConcreteAttributePath>()
        var result: [(MatterConcreteAttributePath, MatterTLVValue)] = []
        for filter in filters {
            for item in all where filter.matches(item.path) {
                if seen.insert(item.path).inserted {
                    result.append(item)
                }
            }
        }
        return result
    }

    /// Handles a Matter Interaction Model `WriteRequest` attribute write.
    public func writeAttribute(
        endpoint: UInt16,
        cluster: UInt32,
        attribute: UInt32,
        value: MatterTLVValue,
        accessingFabricIndex: UInt8?
    ) -> (status: MatterIMStatusCode, stateChanged: Bool) {
        // Basic Information: NodeLabel (0x0005) or Location (0x0006)
        if endpoint == 0 && cluster == MatterClusterID.basicInformation {
            if attribute == 0x0006, let loc = value.stringValue, loc.count == 2 {
                location = loc
                return (.success, false)
            }
            if attribute == 0x0005 {
                return (.success, false)
            }
        }

        // Access Control: ACL (0x0000)
        if endpoint == 0 && cluster == MatterClusterID.accessControl && attribute == 0x0000 {
            if let fabricIndex = accessingFabricIndex, let list = value.elements {
                var updated = nodeState.aclEntries.filter { $0.fabricIndex != fabricIndex }
                for item in list {
                    let priv = item.value[1]?.uint8Value ?? 5
                    let auth = item.value[2]?.uint8Value ?? 2
                    let subs = item.value[3]?.elements?.compactMap { $0.value.uint64Value } ?? []
                    updated.append(MatterACLEntry(fabricIndex: fabricIndex, privilege: priv, authMode: auth, subjects: subs))
                }
                nodeState.aclEntries = updated
                return (.success, true)
            }
            return (.success, false)
        }

        return (.unsupportedWrite, false)
    }

    /// Handles a Matter Interaction Model `InvokeRequest` command.
    public func invokeCommand(
        endpoint: UInt16,
        cluster: UInt32,
        commandID: UInt32,
        fields: MatterTLVValue,
        session: MatterSecureSession
    ) -> (outcome: MatterInvokeOutcome, rvcCommand: MatterRVCCommand?, fabricsChanged: Bool, commissioningCompleted: Bool) {
        switch (endpoint, cluster) {
        // MARK: Endpoint 0 — General Commissioning (0x0030)
        case (0, MatterClusterID.generalCommissioning):
            switch commandID {
            case 0x00: // ArmFailSafe
                let expiry = fields[0]?.uint16Value ?? 60
                breadcrumb = fields[1]?.uint64Value ?? 0
                pendingFailSafeArmed = expiry > 0
                return (.commandResponse(responseCommandID: 0x01, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                    MatterTLVElement(tag: .context(1), value: .utf8("")),
                ])), nil, false, false)

            case 0x02: // SetRegulatoryConfig
                if let cc = fields[1]?.stringValue, cc.count == 2 {
                    location = cc
                }
                if let bc = fields[2]?.uint64Value {
                    breadcrumb = bc
                }
                return (.commandResponse(responseCommandID: 0x03, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                    MatterTLVElement(tag: .context(1), value: .utf8("")),
                ])), nil, false, false)

            case 0x04: // CommissioningComplete
                pendingFailSafeArmed = false
                pendingAddedFabricIndex = nil
                breadcrumb = 0
                return (.commandResponse(responseCommandID: 0x05, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                    MatterTLVElement(tag: .context(1), value: .utf8("")),
                ])), nil, true, true)

            default:
                return (.status(.unsupportedCommand), nil, false, false)
            }

        // MARK: Endpoint 0 — Operational Credentials (0x003E)
        case (0, MatterClusterID.operationalCredentials):
            return handleOperationalCredentialsCommand(
                commandID: commandID,
                fields: fields,
                session: session
            )

        // MARK: Endpoint 0 — Administrator Commissioning (0x003C)
        case (0, MatterClusterID.administratorCommissioning):
            return (.status(.success), nil, false, false)

        // MARK: Endpoint 0 — Group Key Management (0x003F)
        case (0, MatterClusterID.groupKeyManagement):
            if commandID == 0x00 { // KeySetWrite
                return (.status(.success), nil, false, false)
            }
            if commandID == 0x03 { // KeySetReadAllIndices
                return (.commandResponse(responseCommandID: 0x04, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .array([MatterTLVElement(value: .unsignedInt(0))])),
                ])), nil, false, false)
            }
            return (.status(.unsupportedCommand), nil, false, false)

        // MARK: Endpoint 1 — Identify (0x0003)
        case (1, MatterClusterID.identify):
            return (.status(.success), nil, false, false)

        // MARK: Endpoint 1 — RVC Run Mode (0x0054)
        case (1, MatterClusterID.rvcRunMode):
            guard commandID == 0x00, let newModeRaw = fields[0]?.uint8Value,
                  let newMode = MatterRVCRunMode(rawValue: newModeRaw)
            else {
                return (.commandResponse(responseCommandID: 0x01, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(1)), // UnsupportedMode
                    MatterTLVElement(tag: .context(1), value: .utf8("Unsupported run mode")),
                ])), nil, false, false)
            }
            rvcState.runMode = newMode
            dataVersion &+= 1
            let cmd: MatterRVCCommand?
            switch newMode {
            case .cleaning:
                rvcState.operationalState = .running
                cmd = .startCleaning(areaIDs: rvcState.selectedAreaIDs, cleanMode: rvcState.cleanMode)
            case .idle:
                cmd = .stopToIdle
            case .mapping:
                cmd = .startCleaning(areaIDs: [], cleanMode: rvcState.cleanMode)
            }
            return (.commandResponse(responseCommandID: 0x01, fields: .structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(0)), // Success
                MatterTLVElement(tag: .context(1), value: .utf8("")),
            ])), cmd, false, false)

        // MARK: Endpoint 1 — RVC Clean Mode (0x0055)
        case (1, MatterClusterID.rvcCleanMode):
            guard commandID == 0x00, let newModeRaw = fields[0]?.uint8Value,
                  let newMode = MatterRVCCleanMode(rawValue: newModeRaw)
            else {
                return (.commandResponse(responseCommandID: 0x01, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(1)),
                    MatterTLVElement(tag: .context(1), value: .utf8("Unsupported clean mode")),
                ])), nil, false, false)
            }
            rvcState.cleanMode = newMode
            dataVersion &+= 1
            return (.commandResponse(responseCommandID: 0x01, fields: .structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                MatterTLVElement(tag: .context(1), value: .utf8("")),
            ])), .setCleanMode(newMode), false, false)

        // MARK: Endpoint 1 — RVC Operational State (0x0061)
        case (1, MatterClusterID.rvcOperationalState):
            let respSuccess = MatterTLVValue.structure([
                MatterTLVElement(tag: .context(0), value: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0)), // NoError
                ])),
            ])
            switch commandID {
            case 0x00: // Pause
                rvcState.operationalState = .paused
                dataVersion &+= 1
                return (.commandResponse(responseCommandID: 0x04, fields: respSuccess), .pause, false, false)
            case 0x03: // Resume
                rvcState.operationalState = .running
                rvcState.runMode = .cleaning
                dataVersion &+= 1
                return (.commandResponse(responseCommandID: 0x04, fields: respSuccess), .resume, false, false)
            case 0x80: // GoHome
                rvcState.operationalState = .seekingCharger
                rvcState.runMode = .idle
                dataVersion &+= 1
                return (.commandResponse(responseCommandID: 0x04, fields: respSuccess), .goHome, false, false)
            default:
                return (.status(.unsupportedCommand), nil, false, false)
            }

        // MARK: Endpoint 1 — Service Area (0x0150)
        case (1, MatterClusterID.serviceArea):
            switch commandID {
            case 0x00: // SelectAreas
                let ids = fields[0]?.elements?.compactMap { $0.value.uint32Value } ?? []
                let validIDs = Set(rvcState.supportedAreas.map(\.id))
                let invalid = ids.first(where: { !validIDs.contains($0) })
                if invalid != nil && !ids.isEmpty {
                    return (.commandResponse(responseCommandID: 0x02, fields: .structure([
                        MatterTLVElement(tag: .context(0), value: .unsignedInt(1)), // UnsupportedArea
                        MatterTLVElement(tag: .context(1), value: .utf8("Unknown area ID")),
                    ])), nil, false, false)
                }
                rvcState.selectedAreaIDs = ids
                dataVersion &+= 1
                return (.commandResponse(responseCommandID: 0x02, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0)), // Success
                    MatterTLVElement(tag: .context(1), value: .utf8("")),
                ])), .selectAreas(ids), false, false)

            case 0x01: // SkipArea
                return (.commandResponse(responseCommandID: 0x03, fields: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                    MatterTLVElement(tag: .context(1), value: .utf8("")),
                ])), nil, false, false)

            default:
                return (.status(.unsupportedCommand), nil, false, false)
            }

        default:
            return (.status(.unsupportedCommand), nil, false, false)
        }
    }

    // MARK: - Operational Credentials Command Implementations

    private func handleOperationalCredentialsCommand(
        commandID: UInt32,
        fields: MatterTLVValue,
        session: MatterSecureSession
    ) -> (outcome: MatterInvokeOutcome, rvcCommand: MatterRVCCommand?, fabricsChanged: Bool, commissioningCompleted: Bool) {
        switch commandID {
        case 0x00: // AttestationRequest
            guard let nonce = fields[0]?.bytesValue, nonce.count == 32 else {
                return (.status(.constraintError), nil, false, false)
            }
            let elements = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(1), value: .bytes(attestation.certificationDeclaration)),
                MatterTLVElement(tag: .context(2), value: .bytes(nonce)),
                MatterTLVElement(tag: .context(3), value: .unsignedInt(0)), // timestamp
            ]))
            guard let sig = try? attestation.signAttestation(
                tbs: elements,
                attestationChallenge: session.attestationChallenge
            ) else {
                return (.status(.failure), nil, false, false)
            }
            return (.commandResponse(responseCommandID: 0x01, fields: .structure([
                MatterTLVElement(tag: .context(0), value: .bytes(elements)),
                MatterTLVElement(tag: .context(1), value: .bytes(sig)),
            ])), nil, false, false)

        case 0x02: // CertificateChainRequest (1 = DAC, 2 = PAI)
            let certType = fields[0]?.uint8Value ?? 1
            let der: Data
            switch certType {
            case 1: der = attestation.dacCertificateDER
            case 2: der = attestation.paiCertificateDER
            default: return (.status(.constraintError), nil, false, false)
            }
            return (.commandResponse(responseCommandID: 0x03, fields: .structure([
                MatterTLVElement(tag: .context(0), value: .bytes(der)),
            ])), nil, false, false)

        case 0x04: // CSRRequest
            guard let csrNonce = fields[0]?.bytesValue, csrNonce.count == 32 else {
                return (.status(.constraintError), nil, false, false)
            }
            let opKey = P256.Signing.PrivateKey()
            pendingOperationalKey = opKey
            guard let csrDER = try? MatterCSRGenerator.generateDERCSR(privateKey: opKey) else {
                return (.status(.failure), nil, false, false)
            }
            let nocsrElements = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(1), value: .bytes(csrDER)),
                MatterTLVElement(tag: .context(2), value: .bytes(csrNonce)),
            ]))
            guard let sig = try? attestation.signAttestation(
                tbs: nocsrElements,
                attestationChallenge: session.attestationChallenge
            ) else {
                return (.status(.failure), nil, false, false)
            }
            return (.commandResponse(responseCommandID: 0x05, fields: .structure([
                MatterTLVElement(tag: .context(0), value: .bytes(nocsrElements)),
                MatterTLVElement(tag: .context(1), value: .bytes(sig)),
            ])), nil, false, false)

        case 0x0B: // AddTrustedRootCertificate
            guard let rootCert = fields[0]?.bytesValue else {
                return (.status(.constraintError), nil, false, false)
            }
            pendingTrustedRootCertTLV = rootCert
            return (.status(.success), nil, false, false)

        case 0x06: // AddNOC
            guard let nocTLV = fields[0]?.bytesValue,
                  let ipkEpochKey = fields[2]?.bytesValue, ipkEpochKey.count == 16,
                  let adminSubject = fields[3]?.uint64Value,
                  let adminVendorID = fields[4]?.uint16Value,
                  let rootTLV = pendingTrustedRootCertTLV,
                  let opKey = pendingOperationalKey
            else {
                return (nocResponse(statusCode: 7, fabricIndex: nil, debugText: "Missing root/CSR/NOC parameters"), nil, false, false)
            }
            let icacTLV = fields[1]?.bytesValue

            guard let parsedNOC = try? MatterTLVCertificate(rawTLV: nocTLV),
                  let parsedRoot = try? MatterTLVCertificate(rawTLV: rootTLV),
                  let fabricID = parsedNOC.subjectFabricID,
                  let nodeID = parsedNOC.subjectNodeID,
                  let compressedFabricID = try? MatterCrypto.compressedFabricID(
                    rootPublicKeyUncompressed: parsedRoot.publicKeyUncompressed,
                    fabricID: fabricID
                  )
            else {
                return (nocResponse(statusCode: 2, fabricIndex: nil, debugText: "Invalid NOC or RCAC"), nil, false, false)
            }

            let opIPK = MatterCrypto.deriveOperationalIPK(epochKey: ipkEpochKey, compressedFabricID: compressedFabricID)
            let usedIndices = Set(nodeState.fabrics.map(\.fabricIndex))
            guard let nextIdx = (UInt8(1)...UInt8(16)).first(where: { !usedIndices.contains($0) }) else {
                return (nocResponse(statusCode: 5, fabricIndex: nil, debugText: "Fabric table full"), nil, false, false)
            }

            let record = MatterFabricRecord(
                fabricIndex: nextIdx,
                fabricID: fabricID,
                nodeID: nodeID,
                compressedFabricID: compressedFabricID,
                vendorID: adminVendorID,
                label: "",
                rootCertTLV: rootTLV,
                rootPublicKeyUncompressed: parsedRoot.publicKeyUncompressed,
                icacTLV: icacTLV,
                nocTLV: nocTLV,
                operationalPrivateKeyRaw: opKey.rawRepresentation,
                ipkEpochKey: ipkEpochKey,
                operationalIPK: opIPK,
                caseAdminSubject: adminSubject
            )
            nodeState.fabrics.append(record)
            nodeState.aclEntries.append(
                MatterACLEntry(fabricIndex: nextIdx, privilege: 5, authMode: 2, subjects: [adminSubject])
            )
            pendingAddedFabricIndex = nextIdx
            pendingTrustedRootCertTLV = nil
            pendingOperationalKey = nil
            dataVersion &+= 1

            return (nocResponse(statusCode: 0, fabricIndex: nextIdx, debugText: ""), nil, true, false)

        case 0x09: // UpdateFabricLabel
            guard let label = fields[0]?.stringValue,
                  let fabIdx = session.fabricIndex,
                  let idx = nodeState.fabrics.firstIndex(where: { $0.fabricIndex == fabIdx })
            else {
                return (nocResponse(statusCode: 11, fabricIndex: nil, debugText: "Invalid fabric"), nil, false, false)
            }
            nodeState.fabrics[idx].label = String(label.prefix(32))
            return (nocResponse(statusCode: 0, fabricIndex: fabIdx, debugText: ""), nil, true, false)

        case 0x0A: // RemoveFabric
            guard let targetIdx = fields[0]?.uint8Value,
                  nodeState.fabrics.contains(where: { $0.fabricIndex == targetIdx })
            else {
                return (nocResponse(statusCode: 11, fabricIndex: nil, debugText: "Fabric not found"), nil, false, false)
            }
            nodeState.fabrics.removeAll { $0.fabricIndex == targetIdx }
            nodeState.aclEntries.removeAll { $0.fabricIndex == targetIdx }
            dataVersion &+= 1
            return (nocResponse(statusCode: 0, fabricIndex: targetIdx, debugText: ""), nil, true, false)

        default:
            return (.status(.unsupportedCommand), nil, false, false)
        }
    }

    private func nocResponse(statusCode: UInt8, fabricIndex: UInt8?, debugText: String) -> MatterInvokeOutcome {
        var els: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(statusCode))),
        ]
        if let fab = fabricIndex {
            els.append(MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(fab))))
        }
        if !debugText.isEmpty {
            els.append(MatterTLVElement(tag: .context(2), value: .utf8(debugText)))
        }
        return .commandResponse(responseCommandID: 0x08, fields: .structure(els))
    }

    // MARK: - Complete Attribute Snapshot (Endpoint 0 + Endpoint 1)

    private func allAttributes(accessingFabricIndex: UInt8?) -> [(path: MatterConcreteAttributePath, value: MatterTLVValue)] {
        var out: [(MatterConcreteAttributePath, MatterTLVValue)] = []

        func addCluster(
            ep: UInt16,
            cluster: UInt32,
            revision: UInt16,
            featureMap: UInt32 = 0,
            acceptedCommands: [UInt32] = [],
            generatedCommands: [UInt32] = [],
            attrs: [(UInt32, MatterTLVValue)]
        ) {
            var attrIDs: [UInt32] = []
            for (aid, val) in attrs {
                attrIDs.append(aid)
                out.append((MatterConcreteAttributePath(endpoint: ep, cluster: cluster, attribute: aid), val))
            }
            let globals: [(UInt32, MatterTLVValue)] = [
                (MatterGlobalAttrID.generatedCommandList, uint32Array(generatedCommands)),
                (MatterGlobalAttrID.acceptedCommandList, uint32Array(acceptedCommands)),
                (MatterGlobalAttrID.attributeList, uint32Array(attrIDs + [0xFFF8, 0xFFF9, 0xFFFB, 0xFFFC, 0xFFFD])),
                (MatterGlobalAttrID.featureMap, .unsignedInt(UInt64(featureMap))),
                (MatterGlobalAttrID.clusterRevision, .unsignedInt(UInt64(revision))),
            ]
            for (gid, gval) in globals {
                out.append((MatterConcreteAttributePath(endpoint: ep, cluster: cluster, attribute: gid), gval))
            }
        }

        // ==================== ENDPOINT 0: ROOT NODE (0x0016) ====================

        let ep0Servers: [UInt32] = [
            MatterClusterID.descriptor,
            MatterClusterID.accessControl,
            MatterClusterID.basicInformation,
            MatterClusterID.generalCommissioning,
            MatterClusterID.networkCommissioning,
            MatterClusterID.generalDiagnostics,
            MatterClusterID.administratorCommissioning,
            MatterClusterID.operationalCredentials,
            MatterClusterID.groupKeyManagement,
        ]

        // Descriptor (0x001D)
        addCluster(ep: 0, cluster: MatterClusterID.descriptor, revision: 2, attrs: [
            (0x0000, .array([
                MatterTLVElement(value: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0x0016)), // Root Node
                    MatterTLVElement(tag: .context(1), value: .unsignedInt(2)),
                ])),
            ])),
            (0x0001, uint32Array(ep0Servers)),
            (0x0002, .array([])), // ClientList
            (0x0003, .array([MatterTLVElement(value: .unsignedInt(1))])), // PartsList -> Endpoint 1
        ])

        // Access Control (0x001F)
        let aclArray = nodeState.aclEntries.map { entry in
            MatterTLVElement(value: .structure([
                MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(entry.privilege))),
                MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(entry.authMode))),
                MatterTLVElement(tag: .context(3), value: .array(entry.subjects.map { MatterTLVElement(value: .unsignedInt($0)) })),
                MatterTLVElement(tag: .context(4), value: .null),
                MatterTLVElement(tag: .context(254), value: .unsignedInt(UInt64(entry.fabricIndex))),
            ]))
        }
        addCluster(ep: 0, cluster: MatterClusterID.accessControl, revision: 1, attrs: [
            (0x0000, .array(aclArray)),
            (0x0001, .array([])), // Extension
            (0x0002, .unsignedInt(4)), // SubjectsPerAccessControlEntry
            (0x0003, .unsignedInt(3)), // TargetsPerAccessControlEntry
            (0x0004, .unsignedInt(4)), // AccessControlEntriesPerFabric
        ])

        // Basic Information (0x0028)
        addCluster(ep: 0, cluster: MatterClusterID.basicInformation, revision: 3, attrs: [
            (0x0000, .unsignedInt(18)), // DataModelRevision
            (0x0001, .utf8(metadata.vendorName)),
            (0x0002, .unsignedInt(UInt64(metadata.vendorID))),
            (0x0003, .utf8(metadata.productName)),
            (0x0004, .unsignedInt(UInt64(metadata.productID))),
            (0x0005, .utf8(metadata.nodeLabel)),
            (0x0006, .utf8(location)),
            (0x0007, .unsignedInt(UInt64(metadata.hardwareVersion))),
            (0x0008, .utf8(metadata.hardwareVersionString)),
            (0x0009, .unsignedInt(UInt64(metadata.softwareVersion))),
            (0x000A, .utf8(metadata.softwareVersionString)),
            (0x000F, .utf8(metadata.serialNumber)),
            (0x0012, .utf8(nodeState.uniqueID)),
            (0x0013, .structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(3)), // CaseSessionsPerFabric
                MatterTLVElement(tag: .context(1), value: .unsignedInt(3)), // SubscriptionsPerFabric
            ])),
            (0x0015, .unsignedInt(0x0104_0000)), // SpecificationVersion (1.4.0)
            (0x0016, .unsignedInt(1)), // MaxPathsPerInvoke
        ])

        // General Commissioning (0x0030)
        addCluster(
            ep: 0,
            cluster: MatterClusterID.generalCommissioning,
            revision: 1,
            acceptedCommands: [0x00, 0x02, 0x04],
            generatedCommands: [0x01, 0x03, 0x05],
            attrs: [
                (0x0000, .unsignedInt(breadcrumb)),
                (0x0001, .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(60)),
                    MatterTLVElement(tag: .context(1), value: .unsignedInt(900)),
                ])),
                (0x0002, .unsignedInt(0)), // RegulatoryConfig: Indoor
                (0x0003, .unsignedInt(0)), // LocationCapability: Indoor
                (0x0004, .bool(true)),     // SupportsConcurrentConnection
            ]
        )

        // Network Commissioning (0x0031) — FeatureMap = 0x04 (Ethernet)
        addCluster(
            ep: 0,
            cluster: MatterClusterID.networkCommissioning,
            revision: 2,
            featureMap: 0x04,
            attrs: [
                (0x0000, .unsignedInt(1)), // MaxNetworks
                (0x0001, .array([
                    MatterTLVElement(value: .structure([
                        MatterTLVElement(tag: .context(0), value: .bytes(Data("en0".utf8))),
                        MatterTLVElement(tag: .context(1), value: .bool(true)),
                    ])),
                ])),
                (0x0004, .bool(true)), // InterfaceEnabled
                (0x0005, .null),       // LastNetworkingStatus
                (0x0006, .null),       // LastNetworkID
                (0x0007, .null),       // LastConnectErrorValue
            ]
        )

        // General Diagnostics (0x0033)
        addCluster(ep: 0, cluster: MatterClusterID.generalDiagnostics, revision: 2, attrs: [
            (0x0000, .array([])),          // NetworkInterfaces
            (0x0001, .unsignedInt(1)),     // RebootCount
            (0x0008, .bool(false)),        // TestEventTriggersEnabled
        ])

        // Administrator Commissioning (0x003C)
        addCluster(
            ep: 0,
            cluster: MatterClusterID.administratorCommissioning,
            revision: 1,
            acceptedCommands: [0x00, 0x02],
            attrs: [
                (0x0000, .unsignedInt(0)), // WindowStatus: WindowNotOpen
                (0x0001, .null),           // AdminFabricIndex
                (0x0002, .null),           // AdminVendorId
            ]
        )

        // Operational Credentials (0x003E)
        let nocsArray = nodeState.fabrics.map { fab in
            let els: [MatterTLVElement] = [
                MatterTLVElement(tag: .context(1), value: .bytes(fab.nocTLV)),
                MatterTLVElement(tag: .context(2), value: fab.icacTLV.map(MatterTLVValue.bytes) ?? .null),
                MatterTLVElement(tag: .context(254), value: .unsignedInt(UInt64(fab.fabricIndex))),
            ]
            return MatterTLVElement(value: .structure(els))
        }
        let fabricsArray = nodeState.fabrics.map { fab in
            MatterTLVElement(value: .structure([
                MatterTLVElement(tag: .context(1), value: .bytes(fab.rootPublicKeyUncompressed)),
                MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(fab.vendorID))),
                MatterTLVElement(tag: .context(3), value: .unsignedInt(fab.fabricID)),
                MatterTLVElement(tag: .context(4), value: .unsignedInt(fab.nodeID)),
                MatterTLVElement(tag: .context(5), value: .utf8(fab.label)),
                MatterTLVElement(tag: .context(254), value: .unsignedInt(UInt64(fab.fabricIndex))),
            ]))
        }
        let rootsArray = nodeState.fabrics.map { fab in
            MatterTLVElement(value: .bytes(fab.rootCertTLV))
        }
        addCluster(
            ep: 0,
            cluster: MatterClusterID.operationalCredentials,
            revision: 1,
            acceptedCommands: [0x00, 0x02, 0x04, 0x06, 0x07, 0x09, 0x0A, 0x0B],
            generatedCommands: [0x01, 0x03, 0x05, 0x08],
            attrs: [
                (0x0000, .array(nocsArray)),
                (0x0001, .array(fabricsArray)),
                (0x0002, .unsignedInt(16)), // SupportedFabrics
                (0x0003, .unsignedInt(UInt64(nodeState.fabrics.count))), // CommissionedFabrics
                (0x0004, .array(rootsArray)),
                (0x0005, .unsignedInt(UInt64(accessingFabricIndex ?? 0))), // CurrentFabricIndex
            ]
        )

        // Group Key Management (0x003F)
        addCluster(
            ep: 0,
            cluster: MatterClusterID.groupKeyManagement,
            revision: 1,
            acceptedCommands: [0x00, 0x03],
            generatedCommands: [0x04],
            attrs: [
                (0x0000, .array([])), // GroupKeyMap
                (0x0001, .array([])), // GroupTable
                (0x0002, .unsignedInt(4)), // MaxGroupsPerFabric
                (0x0003, .unsignedInt(4)), // MaxGroupKeysPerFabric
            ]
        )

        // ==================== ENDPOINT 1: ROBOTIC VACUUM CLEANER (0x0074) ====================

        var ep1Servers: [UInt32] = [
            MatterClusterID.descriptor,
            MatterClusterID.identify,
            MatterClusterID.powerSource,
            MatterClusterID.rvcRunMode,
            MatterClusterID.rvcCleanMode,
            MatterClusterID.rvcOperationalState,
        ]
        if !rvcState.supportedAreas.isEmpty {
            ep1Servers.append(MatterClusterID.serviceArea)
        }

        // Descriptor (0x001D)
        addCluster(ep: 1, cluster: MatterClusterID.descriptor, revision: 2, attrs: [
            (0x0000, .array([
                MatterTLVElement(value: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(0x0074)), // Robotic Vacuum Cleaner
                    MatterTLVElement(tag: .context(1), value: .unsignedInt(3)),      // Revision 3 (Matter 1.4)
                ])),
            ])),
            (0x0001, uint32Array(ep1Servers)),
            (0x0002, .array([])),
            (0x0003, .array([])),
        ])

        // Identify (0x0003)
        addCluster(
            ep: 1,
            cluster: MatterClusterID.identify,
            revision: 4,
            acceptedCommands: [0x00],
            attrs: [
                (0x0000, .unsignedInt(0)), // IdentifyTime
                (0x0001, .unsignedInt(2)), // IdentifyType: VisibleIndicator
            ]
        )

        // Power Source (0x002F) — FeatureMap = 0x06 (BAT=0x02 | RECHG=0x04)
        let chargeLevel: UInt8 = rvcState.batteryPercent <= 15 ? 2 : (rvcState.batteryPercent <= 30 ? 1 : 0)
        let chargeState: UInt8 = rvcState.isCharging ? 1 : (rvcState.operationalState == .docked ? 2 : 3)
        addCluster(ep: 1, cluster: MatterClusterID.powerSource, revision: 2, featureMap: 0x06, attrs: [
            (0x0000, .unsignedInt(1)), // Status: Active
            (0x0001, .unsignedInt(0)), // Order
            (0x0002, .utf8("Battery")),
            (0x000C, .unsignedInt(UInt64(min(200, Int(rvcState.batteryPercent) * 2)))), // BatPercentRemaining (0.5% units -> 0..200)
            (0x000E, .unsignedInt(UInt64(chargeLevel))), // BatChargeLevel (0=OK, 1=Warning, 2=Critical)
            (0x000F, .bool(false)),                      // BatReplacementNeeded
            (0x0010, .unsignedInt(0)),                   // BatReplaceability
            (0x001A, .unsignedInt(UInt64(chargeState))), // BatChargeState (1=IsCharging, 2=IsAtFullCharge, 3=IsNotCharging)
            (0x001F, .array([MatterTLVElement(value: .unsignedInt(1))])), // EndpointList
        ])

        // RVC Run Mode (0x0054)
        let runModes = MatterRVCRunMode.allCases.map { mode in
            MatterTLVElement(value: .structure([
                MatterTLVElement(tag: .context(0), value: .utf8(mode.label)),
                MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(mode.rawValue))),
                MatterTLVElement(tag: .context(2), value: .array([
                    MatterTLVElement(value: .structure([
                        MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(mode.semanticTag))),
                    ])),
                ])),
            ]))
        }
        addCluster(
            ep: 1,
            cluster: MatterClusterID.rvcRunMode,
            revision: 3,
            acceptedCommands: [0x00],
            generatedCommands: [0x01],
            attrs: [
                (0x0000, .array(runModes)),
                (0x0001, .unsignedInt(UInt64(rvcState.runMode.rawValue))),
            ]
        )

        // RVC Clean Mode (0x0055)
        let cleanModes = MatterRVCCleanMode.allCases.map { mode in
            MatterTLVElement(value: .structure([
                MatterTLVElement(tag: .context(0), value: .utf8(mode.label)),
                MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(mode.rawValue))),
                MatterTLVElement(tag: .context(2), value: .array(mode.semanticTags.map { tag in
                    MatterTLVElement(value: .structure([
                        MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(tag))),
                    ]))
                })),
            ]))
        }
        addCluster(
            ep: 1,
            cluster: MatterClusterID.rvcCleanMode,
            revision: 3,
            acceptedCommands: [0x00],
            generatedCommands: [0x01],
            attrs: [
                (0x0000, .array(cleanModes)),
                (0x0001, .unsignedInt(UInt64(rvcState.cleanMode.rawValue))),
            ]
        )

        // RVC Operational State (0x0061)
        let opStates = MatterRVCOperationalState.allCases.map { st in
            MatterTLVElement(value: .structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(st.rawValue))),
            ]))
        }
        var errStructEls: [MatterTLVElement] = [
            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(rvcState.operationalError.rawValue))),
        ]
        if !rvcState.operationalErrorDetails.isEmpty {
            errStructEls.append(MatterTLVElement(tag: .context(2), value: .utf8(rvcState.operationalErrorDetails)))
        }
        addCluster(
            ep: 1,
            cluster: MatterClusterID.rvcOperationalState,
            revision: 2,
            acceptedCommands: [0x00, 0x03, 0x80], // Pause, Resume, GoHome
            generatedCommands: [0x04],            // OperationalCommandResponse
            attrs: [
                (0x0000, .null), // PhaseList
                (0x0001, .null), // CurrentPhase
                (0x0002, .null), // CountdownTime
                (0x0003, .array(opStates)),
                (0x0004, .unsignedInt(UInt64(rvcState.operationalState.rawValue))),
                (0x0005, .structure(errStructEls)),
            ]
        )

        // Service Area (0x0150) — exposed whenever rooms/regions are configured
        if !rvcState.supportedAreas.isEmpty {
            let areasTLV = rvcState.supportedAreas.map { area in
                let locationInfoEls: [MatterTLVElement] = [
                    MatterTLVElement(tag: .context(0), value: .utf8(area.name)),
                    MatterTLVElement(tag: .context(1), value: .null), // FloorNumber
                    MatterTLVElement(tag: .context(2), value: area.areaTypeTag.map { .unsignedInt(UInt64($0)) } ?? .null),
                ]
                let areaInfo = MatterTLVValue.structure([
                    MatterTLVElement(tag: .context(0), value: .structure(locationInfoEls)),
                    MatterTLVElement(tag: .context(1), value: .null), // LandmarkInfo
                ])
                return MatterTLVElement(value: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(area.id))),
                    MatterTLVElement(tag: .context(1), value: area.mapID.map { .unsignedInt(UInt64($0)) } ?? .null),
                    MatterTLVElement(tag: .context(2), value: areaInfo),
                ]))
            }
            addCluster(
                ep: 1,
                cluster: MatterClusterID.serviceArea,
                revision: 1,
                featureMap: 0x00,
                acceptedCommands: [0x00], // SelectAreas
                generatedCommands: [0x02], // SelectAreasResponse
                attrs: [
                    (0x0000, .array(areasTLV)),
                    (0x0001, .array([])), // SupportedMaps
                    (0x0002, uint32Array(rvcState.selectedAreaIDs)),
                    (0x0003, rvcState.currentAreaID.map { .unsignedInt(UInt64($0)) } ?? .null),
                ]
            )
        }

        return out
    }

    private func uint32Array(_ values: [UInt32]) -> MatterTLVValue {
        .array(values.map { MatterTLVElement(value: .unsignedInt(UInt64($0))) })
    }
}
