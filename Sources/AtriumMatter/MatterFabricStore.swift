import CryptoKit
import Foundation

// MARK: - Persistent Matter Node & Fabric State

/// Persisted operational fabric installed by a Matter Commissioner (e.g., Apple Home) via `AddNOC`.
public struct MatterFabricRecord: Sendable, Codable, Equatable, Identifiable {
    public var id: UInt8 { fabricIndex }

    public let fabricIndex: UInt8
    public let fabricID: UInt64
    public let nodeID: UInt64
    public let compressedFabricID: Data // 8 bytes
    public let vendorID: UInt16
    public var label: String
    public let rootCertTLV: Data
    public let rootPublicKeyUncompressed: Data // 65 bytes
    public let icacTLV: Data?
    public let nocTLV: Data
    public let operationalPrivateKeyRaw: Data // 32 bytes P-256 scalar
    public let ipkEpochKey: Data              // 16 bytes raw IPK passed to AddNOC
    public let operationalIPK: Data           // 16 bytes HKDF("GroupKey v1.0") operational IPK
    public let caseAdminSubject: UInt64

    public init(
        fabricIndex: UInt8,
        fabricID: UInt64,
        nodeID: UInt64,
        compressedFabricID: Data,
        vendorID: UInt16,
        label: String = "",
        rootCertTLV: Data,
        rootPublicKeyUncompressed: Data,
        icacTLV: Data?,
        nocTLV: Data,
        operationalPrivateKeyRaw: Data,
        ipkEpochKey: Data,
        operationalIPK: Data,
        caseAdminSubject: UInt64
    ) {
        self.fabricIndex = fabricIndex
        self.fabricID = fabricID
        self.nodeID = nodeID
        self.compressedFabricID = compressedFabricID
        self.vendorID = vendorID
        self.label = label
        self.rootCertTLV = rootCertTLV
        self.rootPublicKeyUncompressed = rootPublicKeyUncompressed
        self.icacTLV = icacTLV
        self.nocTLV = nocTLV
        self.operationalPrivateKeyRaw = operationalPrivateKeyRaw
        self.ipkEpochKey = ipkEpochKey
        self.operationalIPK = operationalIPK
        self.caseAdminSubject = caseAdminSubject
    }

    /// Operational DNS-SD instance name `<CompressedFabricID-HEX>-<NodeID-HEX>` (`_matter._tcp`).
    public var operationalInstanceName: String {
        let cfidHex = compressedFabricID.map { String(format: "%02X", $0) }.joined()
        let nidHex = String(format: "%016llX", nodeID)
        return "\(cfidHex)-\(nidHex)"
    }
}

/// Persisted Matter Access Control Entry (`0x001F` cluster).
public struct MatterACLEntry: Sendable, Codable, Equatable {
    public let fabricIndex: UInt8
    public let privilege: UInt8  // 1=View, 2=ProxyView, 3=Operate, 4=Manage, 5=Administer
    public let authMode: UInt8   // 1=PASE, 2=CASE, 3=Group
    public let subjects: [UInt64]

    public init(fabricIndex: UInt8, privilege: UInt8, authMode: UInt8, subjects: [UInt64]) {
        self.fabricIndex = fabricIndex
        self.privilege = privilege
        self.authMode = authMode
        self.subjects = subjects
    }
}

/// Root persisted state for a standalone Matter Node (stored in `pairings/matter-<id>.json`).
public struct MatterNodeState: Sendable, Codable, Equatable {
    public var discriminator: UInt16
    public var passcode: UInt32
    public var pbkdfSalt: Data
    public var pbkdfIterations: UInt32
    public var uniqueID: String
    public var fabrics: [MatterFabricRecord]
    public var aclEntries: [MatterACLEntry]

    public var isCommissioned: Bool {
        !fabrics.isEmpty
    }

    public init(
        discriminator: UInt16 = UInt16.random(in: 1...4095),
        passcode: UInt32 = MatterSetupPayload.randomValidPasscode(),
        pbkdfSalt: Data = MatterCrypto.randomBytes(16),
        pbkdfIterations: UInt32 = 2000,
        uniqueID: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""),
        fabrics: [MatterFabricRecord] = [],
        aclEntries: [MatterACLEntry] = []
    ) {
        self.discriminator = discriminator & 0x0FFF
        self.passcode = passcode
        self.pbkdfSalt = pbkdfSalt
        self.pbkdfIterations = pbkdfIterations
        self.uniqueID = uniqueID
        self.fabrics = fabrics
        self.aclEntries = aclEntries
    }
}

public protocol MatterFabricStore: Sendable {
    func load() async throws -> MatterNodeState
    func save(_ state: MatterNodeState) async throws
    func resetFabrics() async throws -> MatterNodeState
}

public actor InMemoryMatterFabricStore: MatterFabricStore {
    private var state: MatterNodeState

    public init(initial: MatterNodeState = MatterNodeState()) {
        self.state = initial
    }

    public func load() -> MatterNodeState { state }

    public func save(_ state: MatterNodeState) {
        self.state = state
    }

    public func resetFabrics() -> MatterNodeState {
        state.fabrics.removeAll()
        state.aclEntries.removeAll()
        return state
    }
}

public actor FileMatterFabricStore: MatterFabricStore {
    private let fileURL: URL
    private var cached: MatterNodeState?

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() throws -> MatterNodeState {
        if let cached { return cached }
        if FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(MatterNodeState.self, from: data)
        {
            self.cached = decoded
            return decoded
        }
        let fresh = MatterNodeState()
        try save(fresh)
        return fresh
    }

    public func save(_ state: MatterNodeState) throws {
        self.cached = state
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func resetFabrics() throws -> MatterNodeState {
        var current = try load()
        current.fabrics.removeAll()
        current.aclEntries.removeAll()
        try save(current)
        return current
    }
}
