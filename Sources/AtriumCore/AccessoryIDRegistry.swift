import Foundation

/// Persists stable HomeKit Accessory IDs (`aid`) and Service/Characteristic Instance IDs (`iid`)
/// across restarts so Apple Home rooms, scenes, and automations never break when plugins reload.
public actor AccessoryIDRegistry {
    private struct AccessoryAllocation: Codable {
        var aid: Int
        var nextIID: Int
        /// Maps logical key (e.g. `"svc:<serviceID>"`, `"chr:<serviceID>:<charCanonical>"`) -> stable `iid`.
        var iids: [String: Int]
    }

    private struct BridgeAllocation: Codable {
        var nextAID: Int = 2
        /// Maps `"\(pluginID):\(accessoryID)"` -> stable `AccessoryAllocation`.
        var accessories: [String: AccessoryAllocation] = [:]
    }

    private struct RegistryFile: Codable {
        var bridges: [String: BridgeAllocation] = [:]
        var cameraSignatures: [String: String]? = nil
        var bridgePorts: [String: UInt16]? = nil
        var accessorySignatures: [String: [String: String]]? = nil
    }

    public nonisolated let fileURL: URL?
    private var state: RegistryFile = RegistryFile()
    private var isLoaded = false

    public init(fileURL: URL? = AtriumPaths().accessoryMapFileURL) {
        self.fileURL = fileURL
    }

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(RegistryFile.self, from: data)
        {
            state = decoded
        }
    }

    private func persist() {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(state) {
            try? data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    /// Returns (or allocates) a stable `aid` for a bridged accessory. Standalone accessories always use `aid = 1`.
    public func allocateAID(bridgeID: String, accessoryKey: String, isStandalone: Bool) -> Int {
        loadIfNeeded()
        if isStandalone {
            if state.bridges[bridgeID]?.accessories[accessoryKey] == nil {
                var b = state.bridges[bridgeID] ?? BridgeAllocation()
                b.accessories[accessoryKey] = AccessoryAllocation(aid: 1, nextIID: 10, iids: [:])
                state.bridges[bridgeID] = b
                persist()
            }
            return 1
        }

        var bridge = state.bridges[bridgeID] ?? BridgeAllocation()
        if let existing = bridge.accessories[accessoryKey] {
            return existing.aid
        }

        let aid = max(2, bridge.nextAID)
        bridge.nextAID = aid + 1
        // Reserve IIDs 1..9 for AccessoryInformation (+ optional HAPProtocolInformation on standalone).
        bridge.accessories[accessoryKey] = AccessoryAllocation(aid: aid, nextIID: 10, iids: [:])
        state.bridges[bridgeID] = bridge
        persist()
        return aid
    }

    /// Returns (or allocates) a stable `iid` for a logical service or characteristic key within an accessory.
    public func allocateIID(bridgeID: String, accessoryKey: String, itemKey: String) -> Int {
        loadIfNeeded()
        var bridge = state.bridges[bridgeID] ?? BridgeAllocation()
        var acc = bridge.accessories[accessoryKey] ?? AccessoryAllocation(aid: 2, nextIID: 10, iids: [:])
        if let existing = acc.iids[itemKey] {
            return existing
        }
        let iid = max(10, acc.nextIID)
        acc.nextIID = iid + 1
        acc.iids[itemKey] = iid
        bridge.accessories[accessoryKey] = acc
        state.bridges[bridgeID] = bridge
        persist()
        return iid
    }

    /// Looks up a previously allocated `aid` without creating one.
    public func existingAID(bridgeID: String, accessoryKey: String) -> Int? {
        loadIfNeeded()
        return state.bridges[bridgeID]?.accessories[accessoryKey]?.aid
    }

    /// Records a standalone camera's structural signature and returns `true` if it changed
    /// since the previous run (so `HAPBridgeManager` bumps `c#` once for Apple Home discovery).
    public func updateCameraSignature(bridgeID: String, signature: String) -> Bool {
        loadIfNeeded()
        var sigs = state.cameraSignatures ?? [:]
        let previous = sigs[bridgeID]
        if previous == signature {
            return false
        }
        sigs[bridgeID] = signature
        state.cameraSignatures = sigs
        persist()
        return previous != nil
    }

    /// Returns the previously bound TCP port for a bridge or standalone camera, if any,
    /// so restarts re-bind the same port instead of churning ephemeral ports in Apple Home.
    public func preferredPort(forBridgeID bridgeID: String) -> UInt16? {
        loadIfNeeded()
        return state.bridgePorts?[bridgeID]
    }

    /// Persists the actual bound TCP port for a bridge or standalone camera.
    public func recordPort(_ port: UInt16, forBridgeID bridgeID: String) {
        guard port > 0 else { return }
        loadIfNeeded()
        var ports = state.bridgePorts ?? [:]
        guard ports[bridgeID] != port else { return }
        ports[bridgeID] = port
        state.bridgePorts = ports
        persist()
    }

    /// True if this bridge already has persisted bridged accessories from a prior run.
    public func hasPersistedAccessories(forBridgeID bridgeID: String) -> Bool {
        persistedAccessoryCount(forBridgeID: bridgeID) > 0
    }

    /// Number of active persisted bridged accessories expected on this bridge at startup.
    public func persistedAccessoryCount(forBridgeID bridgeID: String) -> Int {
        loadIfNeeded()
        if let sigs = state.accessorySignatures?[bridgeID], !sigs.isEmpty {
            return sigs.count
        }
        return state.bridges[bridgeID]?.accessories.count ?? 0
    }

    /// Records the structural signature of a bridged accessory and returns `true` only if the
    /// accessory is genuinely new or changed compared to the last persisted run (preventing
    /// spurious `c#` increments on every restart).
    public func updateAccessorySignature(
        bridgeID: String,
        accessoryKey: String,
        signature: String
    ) -> Bool {
        loadIfNeeded()
        var byBridge = state.accessorySignatures ?? [:]
        var map = byBridge[bridgeID] ?? [:]
        if map[accessoryKey] == signature {
            return false
        }
        let hadPriorRecord = map[accessoryKey] != nil
        let hadAnyPriorRecords = !map.isEmpty
        map[accessoryKey] = signature
        byBridge[bridgeID] = map
        state.accessorySignatures = byBridge
        persist()
        // First time ever migrating existing accessories into `accessorySignatures` (map was empty
        // while `bridges[bridgeID]` already existed) shouldn't bump unnecessarily; genuine additions
        // or modifications return `true`.
        if hadPriorRecord {
            return true
        }
        if hadAnyPriorRecords {
            return true
        }
        let existedBeforeMigration = (state.bridges[bridgeID]?.accessories[accessoryKey] != nil)
        return !existedBeforeMigration
    }
}
