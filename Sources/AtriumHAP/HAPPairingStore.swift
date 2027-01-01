import CryptoKit
import Foundation

/// A paired HomeKit controller (iPhone, iPad, Mac, Apple TV, HomePod).
public struct HAPPairedController: Sendable, Codable, Equatable, Identifiable {
    public var id: String { identifier }
    public let identifier: String
    public let publicKey: Data
    /// `0x01` = Admin controller, `0x00` = Regular user.
    public let permissions: UInt8

    public var isAdmin: Bool { (permissions & 0x01) != 0 }

    public init(identifier: String, publicKey: Data, permissions: UInt8) {
        self.identifier = identifier
        self.publicKey = publicKey
        self.permissions = permissions
    }
}

/// Persistent HAP accessory identity (long-term Ed25519 key, Device ID, Setup Code/ID,
/// configuration number, and paired controllers).
public struct HAPAccessoryState: Sendable, Codable, Equatable {
    public let deviceID: String
    public let setupCode: HAPSetupCode
    public let setupID: String
    public let ed25519PrivateKey: Data
    public var configurationNumber: Int
    public var pairings: [HAPPairedController]

    public var isPaired: Bool { !pairings.isEmpty }

    public var signingKey: Curve25519.Signing.PrivateKey {
        try! Curve25519.Signing.PrivateKey(rawRepresentation: ed25519PrivateKey)
    }

    /// Computes the next HAP configuration number (`c#`), wrapping from `65535` back to `1` per HAP R2 §6.4.
    public static func nextConfigurationNumber(after current: Int) -> Int {
        current >= 65_535 ? 1 : max(1, current + 1)
    }

    public init(
        deviceID: String = HAPCrypto.generateDeviceID(),
        setupCode: HAPSetupCode = HAPSetupCode.generateRandom(),
        setupID: String = HAPCrypto.generateSetupID(),
        ed25519PrivateKey: Data = Curve25519.Signing.PrivateKey().rawRepresentation,
        configurationNumber: Int = 1,
        pairings: [HAPPairedController] = []
    ) {
        self.deviceID = deviceID
        self.setupCode = setupCode
        self.setupID = setupID
        self.ed25519PrivateKey = ed25519PrivateKey
        self.configurationNumber = configurationNumber
        self.pairings = pairings
    }
}

/// Abstract actor-safe store for persisting HAP accessory identity & paired controllers.
public protocol HAPPairingStore: Sendable {
    func loadState() async throws -> HAPAccessoryState
    func saveState(_ state: HAPAccessoryState) async throws
    func resetPairings() async throws -> HAPAccessoryState
    func incrementConfigurationNumber() async throws -> HAPAccessoryState
}

/// File-backed `HAPPairingStore` storing atomic `0600` JSON files under Application Support.
public actor FileHAPPairingStore: HAPPairingStore {
    public nonisolated let fileURL: URL
    private let defaultSetupCode: HAPSetupCode?

    public init(fileURL: URL, defaultSetupCode: HAPSetupCode? = nil) {
        self.fileURL = fileURL
        self.defaultSetupCode = defaultSetupCode
    }

    public static func defaultURL(forAccessoryKey key: String) -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)

        let safeKey = key.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return appSupport
            .appendingPathComponent("Atrium", isDirectory: true)
            .appendingPathComponent("pairings", isDirectory: true)
            .appendingPathComponent("\(safeKey).json", isDirectory: false)
    }

    public func loadState() throws -> HAPAccessoryState {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(HAPAccessoryState.self, from: data)
        }
        let fresh = HAPAccessoryState(
            setupCode: defaultSetupCode ?? HAPSetupCode.generateRandom()
        )
        try saveState(fresh)
        return fresh
    }

    public func saveState(_ state: HAPAccessoryState) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func resetPairings() throws -> HAPAccessoryState {
        let existing = try loadState()
        // Rotate deviceID, setupID, and Ed25519 identity while resetting c# to 1 so Apple Home / iOS
        // never blocks re-pairing due to a cached tombstone or stale sf=0 mDNS record for the old ID.
        let fresh = HAPAccessoryState(
            deviceID: HAPCrypto.generateDeviceID(),
            setupCode: existing.setupCode,
            setupID: HAPCrypto.generateSetupID(),
            configurationNumber: 1,
            pairings: []
        )
        try saveState(fresh)
        return fresh
    }

    public func incrementConfigurationNumber() throws -> HAPAccessoryState {
        var state = try loadState()
        state.configurationNumber = HAPAccessoryState.nextConfigurationNumber(after: state.configurationNumber)
        try saveState(state)
        return state
    }
}

/// In-memory `HAPPairingStore` for deterministic unit tests.
public actor InMemoryHAPPairingStore: HAPPairingStore {
    private var state: HAPAccessoryState

    public init(state: HAPAccessoryState = HAPAccessoryState()) {
        self.state = state
    }

    public func loadState() async throws -> HAPAccessoryState {
        state
    }

    public func saveState(_ state: HAPAccessoryState) async throws {
        self.state = state
    }

    public func resetPairings() async throws -> HAPAccessoryState {
        let fresh = HAPAccessoryState(
            deviceID: HAPCrypto.generateDeviceID(),
            setupCode: state.setupCode,
            setupID: HAPCrypto.generateSetupID(),
            configurationNumber: 1,
            pairings: []
        )
        state = fresh
        return fresh
    }

    public func incrementConfigurationNumber() async throws -> HAPAccessoryState {
        state.configurationNumber = HAPAccessoryState.nextConfigurationNumber(after: state.configurationNumber)
        return state
    }
}
