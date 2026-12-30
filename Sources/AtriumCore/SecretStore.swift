import Foundation
import Security

public enum SecretStoreError: Error, Sendable, Equatable, LocalizedError {
    case encodingFailed
    case keychainStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode or decode secret data."
        case .keychainStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        }
    }
}

/// Abstract store for sensitive plugin & hub credentials.
public protocol SecretStore: Sendable {
    func saveData(_ data: Data, account: String) async throws
    func loadData(account: String) async throws -> Data?
    func delete(account: String) async throws
}

public extension SecretStore {
    func saveString(_ value: String, account: String) async throws {
        guard let data = value.data(using: .utf8) else {
            throw SecretStoreError.encodingFailed
        }
        try await saveData(data, account: account)
    }

    func loadString(account: String) async throws -> String? {
        guard let data = try await loadData(account: account) else {
            return nil
        }
        guard let string = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.encodingFailed
        }
        return string
    }
}

/// macOS Keychain-backed secret store using `kSecClassGenericPassword`, with optional `0600`
/// local file fallback when running unsigned ad-hoc dev builds without Keychain entitlements.
public actor KeychainSecretStore: SecretStore {
    public nonisolated let service: String
    private let fallbackFileURL: URL?

    public init(service: String = "dev.atrium.Atrium", fallbackFileURL: URL? = nil) {
        self.service = service
        self.fallbackFileURL = fallbackFileURL
    }

    public func saveData(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess {
            try? removeFallback(account: account)
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                try? removeFallback(account: account)
                return
            }
            if let _ = fallbackFileURL {
                try saveFallback(data, account: account)
                return
            }
            throw SecretStoreError.keychainStatus(addStatus)
        }

        if let _ = fallbackFileURL {
            try saveFallback(data, account: account)
            return
        }
        throw SecretStoreError.keychainStatus(updateStatus)
    }

    public func loadData(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return data
        }
        if let fallback = try loadFallback(account: account) {
            return fallback
        }
        if status == errSecItemNotFound {
            return nil
        }
        if fallbackFileURL != nil {
            return nil
        }
        throw SecretStoreError.keychainStatus(status)
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        try? removeFallback(account: account)
        guard status == errSecSuccess || status == errSecItemNotFound || fallbackFileURL != nil else {
            throw SecretStoreError.keychainStatus(status)
        }
    }

    // MARK: - Owner-Only 0600 File Fallback

    private func loadAllFallback() throws -> [String: String] {
        guard let url = fallbackFileURL, FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data = try Data(contentsOf: url)
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func writeAllFallback(_ map: [String: String]) throws {
        guard let url = fallbackFileURL else { return }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(map)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func saveFallback(_ data: Data, account: String) throws {
        var map = try loadAllFallback()
        map[account] = data.base64EncodedString()
        try writeAllFallback(map)
    }

    private func loadFallback(account: String) throws -> Data? {
        let map = try loadAllFallback()
        guard let b64 = map[account] else { return nil }
        return Data(base64Encoded: b64)
    }

    private func removeFallback(account: String) throws {
        guard fallbackFileURL != nil else { return }
        var map = try loadAllFallback()
        guard map.removeValue(forKey: account) != nil else { return }
        try writeAllFallback(map)
    }
}

/// Owner-only (`0600`) file-backed secret store used for ad-hoc signed local builds
/// where macOS Login Keychain ACLs otherwise prompt on every rebuild.
public actor FileSecretStore: SecretStore {
    public nonisolated let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func saveData(_ data: Data, account: String) throws {
        var map = try loadAll()
        map[account] = data.base64EncodedString()
        try writeAll(map)
    }

    public func loadData(account: String) throws -> Data? {
        let map = try loadAll()
        guard let b64 = map[account] else { return nil }
        return Data(base64Encoded: b64)
    }

    public func delete(account: String) throws {
        var map = try loadAll()
        guard map.removeValue(forKey: account) != nil else { return }
        try writeAll(map)
    }

    private func loadAll() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        let data = try Data(contentsOf: fileURL)
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func writeAll(_ map: [String: String]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

public extension KeychainSecretStore {
    /// Returns `true` only when the current binary is signed with a stable Apple Developer Team ID
    /// (preventing macOS Login Keychain from prompting on every ad-hoc local rebuild).
    static func hasStableCodeSigningTeamID() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty
        else {
            return false
        }
        return true
    }

    /// Chooses `KeychainSecretStore` for Developer-ID-signed builds and `FileSecretStore` (`0600`)
    /// for ad-hoc signed local builds so macOS never prompts for Keychain access across rebuilds.
    static func makeDefault(paths: AtriumPaths = AtriumPaths()) -> any SecretStore {
        if hasStableCodeSigningTeamID() {
            return KeychainSecretStore(service: "dev.atrium.Atrium", fallbackFileURL: paths.fallbackSecretsFileURL)
        }
        return FileSecretStore(fileURL: paths.fallbackSecretsFileURL)
    }
}

/// In-memory `SecretStore` for deterministic unit tests.
public actor InMemorySecretStore: SecretStore {
    private var storage: [String: Data] = [:]

    public init() {}

    public func saveData(_ data: Data, account: String) async throws {
        storage[account] = data
    }

    public func loadData(account: String) async throws -> Data? {
        storage[account]
    }

    public func delete(account: String) async throws {
        storage.removeValue(forKey: account)
    }
}
