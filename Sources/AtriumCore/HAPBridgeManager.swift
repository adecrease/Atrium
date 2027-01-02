import AtriumHAP
import AtriumMatter
import AtriumMedia
import AtriumSDK
import Foundation

/// Runtime summary of a HomeKit Bridge, Standalone Accessory, or Matter Node exposed by Atrium.
public struct BridgeRuntimeSnapshot: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case mainBridge
        case childBridge
        case standaloneCamera
        case standaloneAccessory
        case matterNode
    }

    public let id: String
    public let name: String
    public let model: String
    public let kind: Kind
    public let pluginID: String?
    public let category: HAPAccessoryCategory
    public let accessoryCount: Int
    public let isRunning: Bool
    public let isPaired: Bool
    public let setupURI: String?
    public let setupCode: String?
    public let deviceID: String?
    public let port: UInt16?
    public let configurationNumber: Int

    public init(
        id: String,
        name: String,
        model: String,
        kind: Kind,
        pluginID: String?,
        category: HAPAccessoryCategory,
        accessoryCount: Int,
        isRunning: Bool,
        isPaired: Bool,
        setupURI: String?,
        setupCode: String?,
        deviceID: String?,
        port: UInt16?,
        configurationNumber: Int
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.kind = kind
        self.pluginID = pluginID
        self.category = category
        self.accessoryCount = accessoryCount
        self.isRunning = isRunning
        self.isPaired = isPaired
        self.setupURI = setupURI
        self.setupCode = setupCode
        self.deviceID = deviceID
        self.port = port
        self.configurationNumber = configurationNumber
    }
}

/// Snapshot of an individual HomeKit accessory exposed through any Atrium bridge or standalone server.
public struct ExposedAccessorySnapshot: Sendable, Equatable, Identifiable {
    public struct ServiceState: Sendable, Equatable, Identifiable {
        public let id: String
        public let kind: ServiceKind
        public let displayName: String
        public let characteristics: [CharacteristicState]
    }

    public struct CharacteristicState: Sendable, Equatable, Identifiable {
        public var id: String { kind.canonicalName }
        public let kind: CharacteristicKind
        public let value: CharacteristicValue
        public let isWritable: Bool
        public let minValue: Double?
        public let maxValue: Double?
        public let minStep: Double?
        public let validValues: [Int]?

        public init(
            kind: CharacteristicKind,
            value: CharacteristicValue,
            isWritable: Bool,
            minValue: Double? = nil,
            maxValue: Double? = nil,
            minStep: Double? = nil,
            validValues: [Int]? = nil
        ) {
            self.kind = kind
            self.value = value
            self.isWritable = isWritable
            self.minValue = minValue
            self.maxValue = maxValue
            self.minStep = minStep
            self.validValues = validValues
        }
    }

    public let id: String
    public let pluginID: String
    public let accessoryID: String
    public let name: String
    public let manufacturer: String
    public let model: String
    public let category: AccessoryCategory
    public let bridgeID: String
    public let bridgeName: String
    public let isCamera: Bool
    public let services: [ServiceState]
}

/// Concrete `CameraAccessoryHandle` backed by `HAPServer` and `HAPCameraAccessoryHandles`.
public final class ManagedCameraHandle: CameraAccessoryHandle, @unchecked Sendable {
    public let accessoryID: String
    private let server: HAPServer
    private let handles: HAPCameraAccessoryHandles
    private let onReachabilityChanged: @Sendable (Bool) async -> Void

    init(
        accessoryID: String,
        server: HAPServer,
        handles: HAPCameraAccessoryHandles,
        onReachabilityChanged: @escaping @Sendable (Bool) async -> Void
    ) {
        self.accessoryID = accessoryID
        self.server = server
        self.handles = handles
        self.onReachabilityChanged = onReachabilityChanged
    }

    public func setMotionDetected(_ isActive: Bool) async {
        await server.updateCharacteristic(handles.motionID, value: .bool(isActive))
    }

    public func triggerDoorbellRing() async {
        guard let doorbellID = handles.doorbellID else { return }
        await server.updateCharacteristic(doorbellID, value: .int(0), forceNotify: true)
    }

    public func setSmartDetection(_ type: String, isActive: Bool) async {
        let key = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let cid = handles.smartDetectMotionIDs[key] else { return }
        await server.updateCharacteristic(cid, value: .bool(isActive))
    }

    public func setStatusLight(_ isOn: Bool) async {
        guard let cid = handles.statusLightID else { return }
        await server.updateCharacteristic(cid, value: .int(isOn ? 1 : 0))
    }

    public func setReachable(_ isReachable: Bool) async {
        await onReachabilityChanged(isReachable)
    }
}

/// Manages all HAP-IP servers across Atrium:
/// - Main Bridge (`bridge-main`) for `.mainBridge` plugin accessories
/// - Child Bridges (`child-<id>`) for `.childBridge` plugins
/// - Standalone HAP servers (`standalone-<pluginID>-<accessoryID>`) for cameras, doorbells, and standalone accessories
public actor HAPBridgeManager {
    public static let mainBridgeID = "main-bridge"

    private struct ManagedServer {
        let id: String
        let kind: BridgeRuntimeSnapshot.Kind
        let pluginID: String?
        var server: HAPServer
        let pairingStore: any HAPPairingStore
        var explicitPort: UInt16? = nil
        var preferredPort: UInt16? = nil
        var expectedStartupAccessoryCount: Int = 0
        var isListening: Bool = true
        var isPausedOffline: Bool = false
        var snapshotProvider: HAPSnapshotProvider?
        var liveStreamManager: HAPLiveStreamManager?
        var hksvController: HKSVRecordingController?
    }

    private struct RegisteredAccessoryRecord {
        let compositeKey: String
        let pluginID: String
        let accessoryID: String
        let bridgeID: String
        let aid: Int
        let descriptor: AccessoryDescriptor?
        let cameraDescriptorName: String?
        let cameraManufacturer: String?
        let cameraModel: String?
        let cameraIsDoorbell: Bool
        /// Maps `"\(serviceID):\(characteristicKind.canonicalName)"` -> `HAPCharacteristicID`
        let characteristicMap: [String: HAPCharacteristicID]
        let isStandalone: Bool
    }

    private struct ManagedMatterRVC {
        let bridgeID: String
        let compositeKey: String
        let pluginID: String
        let descriptor: MatterRVCDescriptor
        let server: MatterNodeServer
        let onCommand: MatterRVCCommandHandler?
    }

    private let paths: AtriumPaths
    private let idRegistry: AccessoryIDRegistry
    private let logHub: LogHub
    private let advertiseBonjour: Bool
    private let useInMemoryPairingStores: Bool

    private var hubName: String
    private var mainBridgePort: UInt16?
    private var servers: [String: ManagedServer] = [:]
    private var accessories: [String: RegisteredAccessoryRecord] = [:]
    private var matterRVCs: [String: ManagedMatterRVC] = [:]
    private var deferredBonjourTasks: [String: Task<Void, Never>] = [:]
    private var pendingConfigBumpTasks: [String: Task<Void, Never>] = [:]
    private var bridgesNeedingConfigBumpBeforePublish: Set<String> = []

    public init(
        paths: AtriumPaths = AtriumPaths(),
        idRegistry: AccessoryIDRegistry? = nil,
        logHub: LogHub,
        hubName: String = "Atrium Hub",
        mainBridgePort: UInt16? = nil,
        advertiseBonjour: Bool = true,
        useInMemoryPairingStores: Bool = false
    ) {
        self.paths = paths
        self.idRegistry = idRegistry ?? AccessoryIDRegistry(fileURL: useInMemoryPairingStores ? nil : paths.accessoryMapFileURL)
        self.logHub = logHub
        self.hubName = hubName
        self.mainBridgePort = mainBridgePort
        self.advertiseBonjour = advertiseBonjour
        self.useInMemoryPairingStores = useInMemoryPairingStores
    }

    /// Starts the default Main Atrium HAP Bridge (`aid = 1`).
    public func startMainBridge(hubName: String? = nil, port: UInt16? = nil) async throws {
        if let hubName { self.hubName = hubName }
        if let port { self.mainBridgePort = port }
        _ = try await ensureBridgeServer(
            bridgeID: Self.mainBridgeID,
            displayName: self.hubName,
            model: "Atrium Bridge",
            kind: .mainBridge,
            pluginID: nil,
            port: self.mainBridgePort
        )
    }

    /// Ensures a dedicated Child Bridge HAP server is running for a plugin (even before it registers accessories).
    @discardableResult
    public func ensureChildBridge(
        pluginID: String,
        childID: String = "default",
        displayName: String,
        port: UInt16? = nil
    ) async throws -> String {
        let bridgeID = Self.childBridgeID(pluginID: pluginID, childID: childID)
        _ = try await ensureBridgeServer(
            bridgeID: bridgeID,
            displayName: displayName,
            model: "Atrium Child Bridge",
            kind: .childBridge,
            pluginID: pluginID,
            port: port
        )
        return bridgeID
    }

    public static func childBridgeID(pluginID: String, childID: String = "default") -> String {
        "child-\(pluginID)-\(childID)"
    }

    /// Stops all HAP bridges, standalone servers, and Matter nodes gracefully.
    public func stopAll() async {
        for task in deferredBonjourTasks.values { task.cancel() }
        deferredBonjourTasks.removeAll()
        for task in pendingConfigBumpTasks.values { task.cancel() }
        pendingConfigBumpTasks.removeAll()
        bridgesNeedingConfigBumpBeforePublish.removeAll()

        for managed in servers.values {
            await managed.hksvController?.stop()
            await managed.liveStreamManager?.stopAllStreams()
            managed.server.stop()
        }
        servers.removeAll()
        accessories.removeAll()

        for node in matterRVCs.values {
            await node.server.stop()
        }
        matterRVCs.removeAll()
    }

    // MARK: - General Accessory Registration

    public func registerAccessory(
        pluginID: String,
        descriptor: AccessoryDescriptor,
        onWrite: AccessoryWriteHandler?,
        onRead: AccessoryReadHandler?
    ) async throws {
        let compositeKey = "\(pluginID):\(descriptor.id)"

        let bridgeID: String
        let isStandalone: Bool
        let managed: ManagedServer

        switch descriptor.exposure {
        case .mainBridge:
            bridgeID = Self.mainBridgeID
            isStandalone = false
            managed = try await ensureBridgeServer(
                bridgeID: bridgeID,
                displayName: hubName,
                model: "Atrium Bridge",
                kind: .mainBridge,
                pluginID: nil,
                port: mainBridgePort
            )

        case .childBridge(let childID, let childName):
            bridgeID = Self.childBridgeID(pluginID: pluginID, childID: childID)
            isStandalone = false
            managed = try await ensureBridgeServer(
                bridgeID: bridgeID,
                displayName: childName,
                model: "Atrium Child Bridge",
                kind: .childBridge,
                pluginID: pluginID,
                port: nil
            )

        case .standalone(let port):
            bridgeID = "standalone-\(pluginID)-\(descriptor.id)"
            isStandalone = true
            // Stop existing standalone server if re-registering
            if let existing = servers.removeValue(forKey: bridgeID) {
                existing.server.stop()
            }
            let db = HAPAccessoryDatabase(accessories: [])
            let store = makePairingStore(key: bridgeID)
            let server = HAPServer(
                configuration: HAPServerConfiguration(
                    displayName: descriptor.name,
                    model: descriptor.model,
                    category: SDKToHAPMapper.category(descriptor.category),
                    port: port,
                    advertiseBonjour: advertiseBonjour
                ),
                database: db,
                pairingStore: store
            )
            managed = ManagedServer(
                id: bridgeID,
                kind: .standaloneAccessory,
                pluginID: pluginID,
                server: server,
                pairingStore: store
            )
            servers[bridgeID] = managed
        }

        let aid = await idRegistry.allocateAID(
            bridgeID: bridgeID,
            accessoryKey: compositeKey,
            isStandalone: isStandalone
        )

        var baseIID = 1
        var services: [HAPService] = [
            HAPCatalog.makeAccessoryInformationService(
                startIID: &baseIID,
                name: descriptor.name,
                manufacturer: descriptor.manufacturer,
                model: descriptor.model,
                serialNumber: descriptor.serialNumber,
                firmwareRevision: descriptor.firmwareRevision
            ),
        ]
        if isStandalone {
            services.append(HAPCatalog.makeProtocolInformationService(startIID: &baseIID))
        }

        var charMap: [String: HAPCharacteristicID] = [:]
        var writeBindings: [(HAPCharacteristicID, String, CharacteristicKind)] = []
        var readBindings: [(HAPCharacteristicID, String, CharacteristicKind)] = []

        // Pre-allocate stable service IIDs so `linkedServiceIDs` can resolve across services cleanly.
        var serviceIIDByID: [String: Int] = [:]
        for svcDesc in descriptor.services {
            serviceIIDByID[svcDesc.id] = await idRegistry.allocateIID(
                bridgeID: bridgeID,
                accessoryKey: compositeKey,
                itemKey: "svc:\(svcDesc.id)"
            )
        }

        for svcDesc in descriptor.services {
            let svcIID = serviceIIDByID[svcDesc.id]!

            var hapChars: [HAPCharacteristic] = []
            if let svcName = svcDesc.displayName,
               !svcDesc.characteristics.contains(where: { $0.kind == .name })
            {
                let nameIID = await idRegistry.allocateIID(
                    bridgeID: bridgeID,
                    accessoryKey: compositeKey,
                    itemKey: "chr:\(svcDesc.id):__name"
                )
                hapChars.append(
                    HAPCharacteristic(
                        iid: nameIID,
                        type: HAPUUID.name,
                        perms: [.pairedRead],
                        format: .string,
                        value: .string(svcName),
                        maxLen: 64
                    )
                )
            }

            for chDesc in svcDesc.characteristics {
                let chIID = await idRegistry.allocateIID(
                    bridgeID: bridgeID,
                    accessoryKey: compositeKey,
                    itemKey: "chr:\(svcDesc.id):\(chDesc.kind.canonicalName)"
                )
                let cid = HAPCharacteristicID(aid: aid, iid: chIID)
                charMap["\(svcDesc.id):\(chDesc.kind.canonicalName)"] = cid

                let initialHAPValue: HAPValue?
                if let iv = chDesc.initialValue {
                    initialHAPValue = SDKToHAPMapper.hapValue(iv)
                } else if chDesc.permissions.contains(.read) {
                    initialHAPValue = .null
                } else {
                    initialHAPValue = nil
                }

                hapChars.append(
                    HAPCharacteristic(
                        iid: chIID,
                        type: SDKToHAPMapper.characteristicUUID(chDesc.kind),
                        perms: SDKToHAPMapper.permissions(chDesc.permissions),
                        format: SDKToHAPMapper.format(chDesc.format),
                        value: initialHAPValue,
                        unit: SDKToHAPMapper.unit(chDesc.kind),
                        maxLen: chDesc.maxLen,
                        minValue: chDesc.minValue,
                        maxValue: chDesc.maxValue,
                        minStep: chDesc.minStep,
                        validValues: chDesc.validValues
                    )
                )

                if chDesc.permissions.contains(.write) {
                    writeBindings.append((cid, svcDesc.id, chDesc.kind))
                }
                if chDesc.permissions.contains(.read), onRead != nil {
                    readBindings.append((cid, svcDesc.id, chDesc.kind))
                }
            }

            let linkedIIDs = svcDesc.linkedServiceIDs.compactMap { serviceIIDByID[$0] }
            services.append(
                HAPService(
                    iid: svcIID,
                    type: SDKToHAPMapper.serviceUUID(svcDesc.kind),
                    isPrimary: svcDesc.isPrimary,
                    isHidden: svcDesc.isHidden,
                    linkedServiceIIDs: linkedIIDs,
                    characteristics: hapChars
                )
            )
        }

        let hapAccessory = HAPAccessory(aid: aid, services: services)
        let structureChanged = await managed.server.database.upsertAccessory(hapAccessory)

        if let onWrite {
            let accID = descriptor.id
            let accName = descriptor.name
            let hubLog = logHub
            for (cid, svcID, kind) in writeBindings {
                await managed.server.database.setWriteHandler(for: cid) { _, newVal in
                    let sdkVal = SDKToHAPMapper.sdkValue(newVal)
                    do {
                        if let reply = try await onWrite(accID, svcID, kind, sdkVal) {
                            return SDKToHAPMapper.hapValue(reply)
                        }
                    } catch {
                        await hubLog.log(
                            source: "hap",
                            level: .warning,
                            message: "Write handler error for '\(accName)' (\(svcID).\(kind.canonicalName)): \(error.localizedDescription)"
                        )
                    }
                    return nil
                }
            }
        }

        if let onRead {
            let accID = descriptor.id
            for (cid, svcID, kind) in readBindings {
                await managed.server.database.setReadHandler(for: cid) { _ in
                    guard let val = try? await onRead(accID, svcID, kind) else { return nil }
                    return SDKToHAPMapper.hapValue(val)
                }
            }
        }

        accessories[compositeKey] = RegisteredAccessoryRecord(
            compositeKey: compositeKey,
            pluginID: pluginID,
            accessoryID: descriptor.id,
            bridgeID: bridgeID,
            aid: aid,
            descriptor: descriptor,
            cameraDescriptorName: nil,
            cameraManufacturer: nil,
            cameraModel: nil,
            cameraIsDoorbell: false,
            characteristicMap: charMap,
            isStandalone: isStandalone
        )

        if isStandalone {
            let bound = try await managed.server.start()
            await idRegistry.recordPort(bound, forBridgeID: bridgeID)
        } else {
            let signature = Self.accessoryStructureSignature(hapAccessory)
            let persistedChanged = await idRegistry.updateAccessorySignature(
                bridgeID: bridgeID,
                accessoryKey: compositeKey,
                signature: signature
            )
            let shouldBump = persistedChanged && structureChanged

            if !managed.isListening {
                if shouldBump {
                    bridgesNeedingConfigBumpBeforePublish.insert(bridgeID)
                }
                let registeredCount = accessories.values.filter { $0.bridgeID == bridgeID }.count
                let delayMs = (registeredCount >= managed.expectedStartupAccessoryCount) ? 250 : 8000
                scheduleDeferredBridgeStart(bridgeID: bridgeID, delayMilliseconds: delayMs)
            } else if shouldBump {
                scheduleDebouncedConfigBump(bridgeID: bridgeID)
            }
        }

        await logHub.log(
            source: "hap",
            level: .info,
            message: "Registered '\(descriptor.name)' (plugin=\(pluginID), bridge=\(bridgeID), aid=\(aid))"
        )
    }

    // MARK: - First-Class Standalone Camera Registration

    public func registerCameraAccessory(
        pluginID: String,
        descriptor: CameraAccessoryDescriptor
    ) async throws -> ManagedCameraHandle {
        let compositeKey = "\(pluginID):\(descriptor.id)"
        let bridgeID = "camera-\(pluginID)-\(descriptor.id)"

        let wasReplacingExisting = servers[bridgeID] != nil
        if let existing = servers.removeValue(forKey: bridgeID) {
            await existing.hksvController?.stop()
            await existing.liveStreamManager?.stopAllStreams()
            existing.server.stop()
        }

        let profile = HAPCameraStreamingProfile.forNativeResolution(
            width: descriptor.nativeWidth,
            height: descriptor.nativeHeight,
            maxFPS: descriptor.maxFPS
        )
        let includeStatusLight = descriptor.initialStatusLightOn != nil
        let built = HAPAccessoryDatabase.makeStandaloneCameraAccessory(
            name: descriptor.name,
            manufacturer: descriptor.manufacturer,
            model: descriptor.model,
            serialNumber: descriptor.serialNumber,
            firmwareRevision: descriptor.firmwareRevision,
            streamingProfile: profile,
            streamCount: descriptor.streamCount,
            includeDoorbell: descriptor.isDoorbell,
            includeSpeaker: descriptor.hasSpeaker,
            enableHKSV: descriptor.enableHKSV,
            audioSampleRateHz: descriptor.audioSampleRateHz,
            smartDetectSensorTypes: descriptor.smartDetectSensorTypes,
            includeStatusLight: includeStatusLight,
            initialStatusLightOn: descriptor.initialStatusLightOn ?? true
        )

        let fetchSnap = descriptor.fetchSnapshot
        let snapshotProvider = HAPSnapshotProvider(
            cacheTTLSeconds: 5.0,
            staleWhileRevalidateSeconds: 45.0,
            staleFallbackSeconds: 180.0
        ) {
            try await fetchSnap()
        }

        let store = makePairingStore(key: bridgeID)
        let category: HAPAccessoryCategory = descriptor.isDoorbell ? .videoDoorbell : .ipCamera
        let persistedPort = await idRegistry.preferredPort(forBridgeID: bridgeID)
        let preferredPort = descriptor.standalonePort ?? persistedPort
        let resourceHandler: HAPServer.ResourceHandler = { body, _ in
            await snapshotProvider.handleResourceRequest(body)
        }
        let server: HAPServer
        let isInitiallyListening: Bool
        if descriptor.isInitiallyReachable {
            server = try await startHAPServerWithStablePort(
                bridgeID: bridgeID,
                displayName: descriptor.name,
                model: descriptor.model,
                category: category,
                explicitPort: descriptor.standalonePort,
                preferredPort: preferredPort,
                deferBonjour: false,
                database: built.database,
                pairingStore: store,
                resourceHandler: resourceHandler
            )
            isInitiallyListening = true
        } else {
            server = makeHAPServer(
                displayName: descriptor.name,
                model: descriptor.model,
                category: category,
                port: preferredPort,
                deferBonjour: false,
                database: built.database,
                pairingStore: store,
                resourceHandler: resourceHandler
            )
            isInitiallyListening = false
        }

        let talkbackProvider: HAPLiveStreamManager.TalkbackProvider?
        if descriptor.hasSpeaker, let createTalkback = descriptor.createTalkbackEndpoint {
            talkbackProvider = { @Sendable in
                let endpoint = try await createTalkback()
                return SDKToHAPMapper.talkbackTarget(endpoint)
            }
        } else {
            talkbackProvider = nil
        }

        let liveMgr = HAPLiveStreamManager(
            ringBuffer: descriptor.ringBuffer,
            talkbackProvider: talkbackProvider,
            onActiveStreamCountChanged: descriptor.onLiveStreamActiveChanged
        )
        await liveMgr.attach(to: server, handles: built)

        var hksv: HKSVRecordingController?
        if descriptor.enableHKSV {
            let controller = HKSVRecordingController(ringBuffer: descriptor.ringBuffer)
            await controller.attach(to: server, handles: built)
            hksv = controller
        }

        if let statusLightCID = built.statusLightID, let onStatusLightChanged = descriptor.onStatusLightChanged {
            await built.database.setWriteHandler(for: statusLightCID) { _, newValue in
                let isOn: Bool
                switch newValue {
                case .int(let i): isOn = (i != 0)
                case .bool(let b): isOn = b
                default: return nil
                }
                if let confirmed = await onStatusLightChanged(isOn) {
                    return .int(confirmed ? 1 : 0)
                }
                return .int(isOn ? 1 : 0)
            }
        }

        let camSig = "hksv=\(descriptor.enableHKSV);spk=\(descriptor.hasSpeaker);db=\(descriptor.isDoorbell);led=\(includeStatusLight);smart=\(descriptor.smartDetectSensorTypes.joined(separator: ","))"
        let structureChanged = await idRegistry.updateCameraSignature(bridgeID: bridgeID, signature: camSig)
        let pairingState = try? await store.loadState()
        let needsInitialStatusLightBump = (pairingState?.isPaired == true) && includeStatusLight && (pairingState?.configurationNumber == 1)
        if wasReplacingExisting || structureChanged || needsInitialStatusLightBump {
            _ = try? await server.bumpConfigurationNumberAndRefreshBonjour()
        }

        servers[bridgeID] = ManagedServer(
            id: bridgeID,
            kind: .standaloneCamera,
            pluginID: pluginID,
            server: server,
            pairingStore: store,
            explicitPort: descriptor.standalonePort,
            preferredPort: preferredPort,
            isListening: isInitiallyListening,
            isPausedOffline: !isInitiallyListening,
            snapshotProvider: snapshotProvider,
            liveStreamManager: liveMgr,
            hksvController: hksv
        )

        var charMap: [String: HAPCharacteristicID] = [
            "motion:\(CharacteristicKind.motionDetected.canonicalName)": built.motionID,
        ]
        if let dbID = built.doorbellID {
            charMap["doorbell:\(CharacteristicKind.programmableSwitchEvent.canonicalName)"] = dbID
        }
        for (smartType, smartCID) in built.smartDetectMotionIDs {
            charMap["smart-\(smartType):\(CharacteristicKind.motionDetected.canonicalName)"] = smartCID
        }

        accessories[compositeKey] = RegisteredAccessoryRecord(
            compositeKey: compositeKey,
            pluginID: pluginID,
            accessoryID: descriptor.id,
            bridgeID: bridgeID,
            aid: 1,
            descriptor: nil,
            cameraDescriptorName: descriptor.name,
            cameraManufacturer: descriptor.manufacturer,
            cameraModel: descriptor.model,
            cameraIsDoorbell: descriptor.isDoorbell,
            characteristicMap: charMap,
            isStandalone: true
        )

        if isInitiallyListening {
            await logHub.log(
                source: "hap",
                level: .info,
                message: "Started standalone camera '\(descriptor.name)' on port \(server.listeningPort ?? 0) (HKSV=\(descriptor.enableHKSV), speaker=\(descriptor.hasSpeaker))"
            )
        } else {
            await logHub.log(
                source: "hap",
                level: .info,
                message: "Registered offline standalone camera '\(descriptor.name)' (HAP paused until camera comes back online)"
            )
        }

        return ManagedCameraHandle(
            accessoryID: descriptor.id,
            server: server,
            handles: built,
            onReachabilityChanged: { [weak self] reachable in
                await self?.setCameraReachable(bridgeID: bridgeID, isReachable: reachable)
            }
        )
    }

    /// Pauses or resumes a standalone camera's HAP-IP server when the underlying device goes offline/online.
    /// Pausing disconnects HomeKit controllers and unpublishes Bonjour so Apple Home cleanly reports
    /// steady Offline / No Response (enabling native Camera Offline notifications) instead of flickering
    /// between No Response and stale cached snapshots.
    public func setCameraReachable(bridgeID: String, isReachable: Bool) async {
        guard var managed = servers[bridgeID], managed.kind == .standaloneCamera else { return }
        let displayName = managed.server.configuration.displayName

        if !isReachable {
            guard managed.isListening || !managed.isPausedOffline else { return }
            await managed.hksvController?.stop()
            await managed.liveStreamManager?.stopAllStreams()
            managed.server.stop()
            managed.isListening = false
            managed.isPausedOffline = true
            servers[bridgeID] = managed
            await logHub.log(
                source: "hap",
                level: .info,
                message: "Paused HomeKit HAP server for offline camera '\(displayName)' (Apple Home will show Offline until camera reconnects)"
            )
            return
        }

        guard !managed.isListening || managed.isPausedOffline else { return }
        do {
            let boundPort: UInt16
            do {
                boundPort = try await managed.server.start()
            } catch {
                if managed.explicitPort != nil { throw error }
                managed.server.stop()
                boundPort = try await managed.server.start(portOverride: 0)
            }
            await idRegistry.recordPort(boundPort, forBridgeID: bridgeID)
            managed.preferredPort = boundPort
            managed.isListening = true
            managed.isPausedOffline = false
            servers[bridgeID] = managed
            await logHub.log(
                source: "hap",
                level: .info,
                message: "Resumed standalone camera '\(displayName)' on port \(boundPort)"
            )
        } catch {
            await logHub.log(
                source: "hap",
                level: .error,
                message: "Failed to resume standalone camera '\(displayName)': \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Standalone Matter 1.4 Robotic Vacuum Cleaner Registration

    public func registerMatterRVC(
        pluginID: String,
        descriptor: MatterRVCDescriptor,
        onCommand: MatterRVCCommandHandler?
    ) async throws {
        let compositeKey = "\(pluginID):\(descriptor.id)"
        let bridgeID = "matter-\(pluginID)-\(descriptor.id)"

        if let existing = matterRVCs.removeValue(forKey: bridgeID) {
            await existing.server.stop()
        }

        let fabricStore: any MatterFabricStore = useInMemoryPairingStores
            ? InMemoryMatterFabricStore()
            : FileMatterFabricStore(fileURL: paths.pairingFileURL(forKey: bridgeID))

        let metadata = MatterDeviceMetadata(
            nodeLabel: descriptor.name,
            vendorName: descriptor.manufacturer,
            vendorID: 0xFFF1,
            productName: descriptor.model,
            productID: 0x8001,
            serialNumber: descriptor.serialNumber,
            softwareVersionString: descriptor.firmwareRevision
        )
        let initialMatterState = Self.toMatterRVCState(descriptor.initialState)
        let logHub = self.logHub

        let server = MatterNodeServer(
            configuration: MatterNodeServerConfiguration(
                metadata: metadata,
                port: descriptor.port,
                advertiseBonjour: advertiseBonjour
            ),
            fabricStore: fabricStore,
            initialRVCState: initialMatterState,
            onCommand: { cmd in
                guard let onCommand else { return }
                await onCommand(descriptor.id, Self.toSDKCommandEvent(cmd))
            },
            onLog: { msg in
                Task { await logHub.log(source: "matter", level: .info, message: msg) }
            }
        )

        let port = try await server.start()
        let info = try? await server.pairingInfo()
        matterRVCs[bridgeID] = ManagedMatterRVC(
            bridgeID: bridgeID,
            compositeKey: compositeKey,
            pluginID: pluginID,
            descriptor: descriptor,
            server: server,
            onCommand: onCommand
        )

        await logHub.log(
            source: "matter",
            level: .info,
            message: "Started Matter 1.4 RVC '\(descriptor.name)' on UDP port \(port) (code=\(info?.formattedManualCode ?? "—"), commissioned=\(info?.isCommissioned ?? false))"
        )
    }

    public func updateMatterRVCState(
        pluginID: String,
        accessoryID: String,
        state: MatterRVCStateSnapshot
    ) async {
        let bridgeID = "matter-\(pluginID)-\(accessoryID)"
        guard let node = matterRVCs[bridgeID] else { return }
        await node.server.updateRVCState(Self.toMatterRVCState(state))
    }

    public func unregisterMatterRVC(pluginID: String, accessoryID: String) async {
        let bridgeID = "matter-\(pluginID)-\(accessoryID)"
        if let node = matterRVCs.removeValue(forKey: bridgeID) {
            await node.server.stop()
        }
    }

    // MARK: - Unregistration & Updates

    public func unregisterAccessory(pluginID: String, accessoryID: String) async {
        let compositeKey = "\(pluginID):\(accessoryID)"
        guard let record = accessories.removeValue(forKey: compositeKey) else { return }

        if record.isStandalone {
            if let managed = servers.removeValue(forKey: record.bridgeID) {
                await managed.hksvController?.stop()
                await managed.liveStreamManager?.stopAllStreams()
                managed.server.stop()
            }
        } else if let managed = servers[record.bridgeID] {
            let removed = await managed.server.database.removeAccessory(aid: record.aid)
            if removed {
                _ = try? await managed.server.bumpConfigurationNumberAndRefreshBonjour()
            }
        }
    }

    public func unregisterAllAccessories(forPlugin pluginID: String) async {
        let matching = accessories.values.filter { $0.pluginID == pluginID }
        for rec in matching {
            await unregisterAccessory(pluginID: pluginID, accessoryID: rec.accessoryID)
        }
        // Stop empty child bridges owned by this plugin
        let childBridgeIDs = servers.values
            .filter { $0.kind == .childBridge && $0.pluginID == pluginID }
            .map(\.id)
        for bid in childBridgeIDs {
            if let managed = servers.removeValue(forKey: bid) {
                managed.server.stop()
            }
        }
        // Stop any Matter nodes owned by this plugin
        let matterIDs = matterRVCs.values
            .filter { $0.pluginID == pluginID }
            .map(\.bridgeID)
        for mid in matterIDs {
            if let node = matterRVCs.removeValue(forKey: mid) {
                await node.server.stop()
            }
        }
    }

    public func updateCharacteristic(
        pluginID: String,
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue,
        forceNotify: Bool
    ) async {
        let compositeKey = "\(pluginID):\(accessoryID)"
        guard let record = accessories[compositeKey],
              let cid = record.characteristicMap["\(serviceID):\(characteristic.canonicalName)"],
              let managed = servers[record.bridgeID]
        else { return }

        await managed.server.updateCharacteristic(
            cid,
            value: SDKToHAPMapper.hapValue(value),
            forceNotify: forceNotify
        )
    }

    /// Writes a characteristic value from the local Atrium Dashboard UI (invokes the plugin's write handler too).
    public func writeCharacteristicFromUI(
        pluginID: String,
        accessoryID: String,
        serviceID: String,
        characteristic: CharacteristicKind,
        value: CharacteristicValue
    ) async {
        let matterBridgeID = "matter-\(pluginID)-\(accessoryID)"
        if let node = matterRVCs[matterBridgeID], let onCommand = node.onCommand {
            if characteristic == .active, case .int(let v) = value {
                let evt = v != 0
                    ? MatterRVCCommandEvent(kind: "startCleaning")
                    : MatterRVCCommandEvent(kind: "goHome")
                await onCommand(accessoryID, evt)
                return
            }
        }

        let compositeKey = "\(pluginID):\(accessoryID)"
        guard let record = accessories[compositeKey],
              let cid = record.characteristicMap["\(serviceID):\(characteristic.canonicalName)"],
              let managed = servers[record.bridgeID]
        else { return }

        let hapVal = SDKToHAPMapper.hapValue(value)
        let payload: [String: Any] = [
            "characteristics": [
                [
                    "aid": cid.aid,
                    "iid": cid.iid,
                    "value": hapVal.toJSONObject(),
                ],
            ],
        ]
        if let body = try? JSONSerialization.data(withJSONObject: payload) {
            _ = await managed.server.database.handlePutCharacteristics(body: body, session: nil)
        }
        await managed.server.updateCharacteristic(cid, value: hapVal, forceNotify: true)
    }

    /// Resets HomeKit pairings or Matter fabrics for a specific bridge, standalone server, or Matter node.
    public func resetPairing(forBridgeID bridgeID: String) async throws {
        if let node = matterRVCs[bridgeID] {
            try await node.server.resetCommissioning()
            await logHub.log(source: "matter", level: .info, message: "Reset Matter fabrics for '\(node.descriptor.name)'")
            return
        }
        guard let managed = servers[bridgeID] else { return }
        managed.server.disconnectAllClients()
        let freshState = try await managed.pairingStore.resetPairings()
        await managed.server.refreshBonjourAdvertisement(forceReannounce: true)
        await logHub.log(
            source: "hap",
            level: .info,
            message: "Reset HomeKit pairings for '\(managed.server.configuration.displayName)' (new deviceID=\(freshState.deviceID), c#=1)"
        )
    }

    /// Returns a running `HAPServer` by bridge ID (useful for loopback integration tests & diagnostics).
    public func server(forBridgeID bridgeID: String) -> HAPServer? {
        servers[bridgeID]?.server
    }

    /// Fetches a live JPEG preview thumbnail from a standalone camera accessory's snapshot provider.
    public func fetchCameraSnapshot(bridgeID: String, maxPixelSize: Int = 640) async -> Data? {
        guard let managed = servers[bridgeID],
              !managed.isPausedOffline,
              let provider = managed.snapshotProvider
        else { return nil }
        return try? await provider.fetchJPEG(maxPixelSize: maxPixelSize)
    }

    // MARK: - Snapshots for UI & CLI

    public func bridgeSnapshots() async -> [BridgeRuntimeSnapshot] {
        var results: [BridgeRuntimeSnapshot] = []
        for managed in servers.values {
            let state = try? await managed.pairingStore.loadState()
            let pairing = try? await managed.server.pairingInfo()
            let allAccs = await managed.server.database.allAccessories()
            let exposedCount: Int
            switch managed.kind {
            case .mainBridge, .childBridge:
                exposedCount = max(0, allAccs.count - 1) // exclude aid=1 bridge itself
            case .standaloneCamera, .standaloneAccessory, .matterNode:
                exposedCount = allAccs.count
            }

            results.append(
                BridgeRuntimeSnapshot(
                    id: managed.id,
                    name: managed.server.configuration.displayName,
                    model: managed.server.configuration.model,
                    kind: managed.kind,
                    pluginID: managed.pluginID,
                    category: managed.server.configuration.category,
                    accessoryCount: exposedCount,
                    isRunning: managed.server.listeningPort != nil || (!managed.isListening && !managed.isPausedOffline),
                    isPaired: pairing?.isPaired ?? state?.isPaired ?? false,
                    setupURI: pairing?.setupURI,
                    setupCode: pairing?.setupCode.rawValue ?? state?.setupCode.rawValue,
                    deviceID: pairing?.deviceID ?? state?.deviceID,
                    port: managed.server.listeningPort ?? managed.preferredPort,
                    configurationNumber: state?.configurationNumber ?? 1
                )
            )
        }

        for node in matterRVCs.values {
            let info = try? await node.server.pairingInfo()
            results.append(
                BridgeRuntimeSnapshot(
                    id: node.bridgeID,
                    name: node.descriptor.name,
                    model: "\(node.descriptor.manufacturer) \(node.descriptor.model)",
                    kind: .matterNode,
                    pluginID: node.pluginID,
                    category: .other,
                    accessoryCount: 1,
                    isRunning: info?.port != nil,
                    isPaired: info?.isCommissioned ?? false,
                    setupURI: info?.qrCode,
                    setupCode: info?.formattedManualCode,
                    deviceID: info.map { "D:\($0.discriminator)" },
                    port: info?.port,
                    configurationNumber: info?.fabricCount ?? 0
                )
            )
        }

        return results.sorted { lhs, rhs in
            func rank(_ kind: BridgeRuntimeSnapshot.Kind) -> Int {
                switch kind {
                case .mainBridge: return 0
                case .childBridge: return 1
                case .matterNode: return 2
                case .standaloneCamera: return 3
                case .standaloneAccessory: return 4
                }
            }
            let r1 = rank(lhs.kind)
            let r2 = rank(rhs.kind)
            if r1 != r2 { return r1 < r2 }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func accessorySnapshots() async -> [ExposedAccessorySnapshot] {
        var results: [ExposedAccessorySnapshot] = []
        for record in accessories.values {
            guard let managed = servers[record.bridgeID] else { continue }
            let bridgeName = managed.server.configuration.displayName

            if let desc = record.descriptor {
                var svcStates: [ExposedAccessorySnapshot.ServiceState] = []
                for svc in desc.services {
                    var chStates: [ExposedAccessorySnapshot.CharacteristicState] = []
                    for ch in svc.characteristics {
                        let cid = record.characteristicMap["\(svc.id):\(ch.kind.canonicalName)"]
                        let currentVal: CharacteristicValue
                        if let cid, let hapVal = await managed.server.database.value(for: cid) {
                            currentVal = SDKToHAPMapper.sdkValue(hapVal)
                        } else {
                            currentVal = ch.initialValue ?? .null
                        }
                        chStates.append(
                            ExposedAccessorySnapshot.CharacteristicState(
                                kind: ch.kind,
                                value: currentVal,
                                isWritable: ch.permissions.contains(.write),
                                minValue: ch.minValue,
                                maxValue: ch.maxValue,
                                minStep: ch.minStep,
                                validValues: ch.validValues
                            )
                        )
                    }
                    svcStates.append(
                        ExposedAccessorySnapshot.ServiceState(
                            id: svc.id,
                            kind: svc.kind,
                            displayName: svc.displayName ?? svc.kind.canonicalName,
                            characteristics: chStates
                        )
                    )
                }

                results.append(
                    ExposedAccessorySnapshot(
                        id: record.compositeKey,
                        pluginID: record.pluginID,
                        accessoryID: record.accessoryID,
                        name: desc.name,
                        manufacturer: desc.manufacturer,
                        model: desc.model,
                        category: desc.category,
                        bridgeID: record.bridgeID,
                        bridgeName: bridgeName,
                        isCamera: false,
                        services: svcStates
                    )
                )
            } else {
                // Standalone camera accessory
                var camServices: [ExposedAccessorySnapshot.ServiceState] = []
                if let motionCID = record.characteristicMap["motion:\(CharacteristicKind.motionDetected.canonicalName)"],
                   let hapVal = await managed.server.database.value(for: motionCID)
                {
                    camServices.append(
                        ExposedAccessorySnapshot.ServiceState(
                            id: "motion",
                            kind: .motionSensor,
                            displayName: "Motion Sensor",
                            characteristics: [
                                ExposedAccessorySnapshot.CharacteristicState(
                                    kind: .motionDetected,
                                    value: SDKToHAPMapper.sdkValue(hapVal),
                                    isWritable: false
                                ),
                            ]
                        )
                    )
                }
                let smartKeys = record.characteristicMap.keys
                    .filter { $0.hasPrefix("smart-") }
                    .sorted()
                for key in smartKeys {
                    guard let cid = record.characteristicMap[key],
                          let hapVal = await managed.server.database.value(for: cid)
                    else { continue }
                    let rawType = key
                        .replacingOccurrences(of: "smart-", with: "")
                        .components(separatedBy: ":")
                        .first ?? "smart"
                    let label = rawType.prefix(1).uppercased() + rawType.dropFirst()
                    camServices.append(
                        ExposedAccessorySnapshot.ServiceState(
                            id: "smart-\(rawType)",
                            kind: .motionSensor,
                            displayName: "\(label) Detection",
                            characteristics: [
                                ExposedAccessorySnapshot.CharacteristicState(
                                    kind: .motionDetected,
                                    value: SDKToHAPMapper.sdkValue(hapVal),
                                    isWritable: false
                                ),
                            ]
                        )
                    )
                }
                results.append(
                    ExposedAccessorySnapshot(
                        id: record.compositeKey,
                        pluginID: record.pluginID,
                        accessoryID: record.accessoryID,
                        name: record.cameraDescriptorName ?? record.accessoryID,
                        manufacturer: record.cameraManufacturer ?? "Atrium",
                        model: record.cameraModel ?? "IP Camera",
                        category: record.cameraIsDoorbell ? .videoDoorbell : .ipCamera,
                        bridgeID: record.bridgeID,
                        bridgeName: bridgeName,
                        isCamera: true,
                        services: camServices
                    )
                )
            }
        }

        for node in matterRVCs.values {
            let rvc = await node.server.currentRVCState()
            let isCleaning = rvc.operationalState == .running
            results.append(
                ExposedAccessorySnapshot(
                    id: node.compositeKey,
                    pluginID: node.pluginID,
                    accessoryID: node.descriptor.id,
                    name: node.descriptor.name,
                    manufacturer: node.descriptor.manufacturer,
                    model: "\(node.descriptor.model) (Matter 1.4 RVC)",
                    category: .other,
                    bridgeID: node.bridgeID,
                    bridgeName: "Matter 1.4 Standalone",
                    isCamera: false,
                    services: [
                        ExposedAccessorySnapshot.ServiceState(
                            id: "rvc",
                            kind: .custom(uuid: "0074"),
                            displayName: "Robot Vacuum",
                            characteristics: [
                                ExposedAccessorySnapshot.CharacteristicState(
                                    kind: .active,
                                    value: .int(isCleaning ? 1 : 0),
                                    isWritable: true
                                ),
                                ExposedAccessorySnapshot.CharacteristicState(
                                    kind: .custom(uuid: "rvc.state"),
                                    value: .string(rvc.operationalState.label),
                                    isWritable: false
                                ),
                                ExposedAccessorySnapshot.CharacteristicState(
                                    kind: .batteryLevel,
                                    value: .int(Int(rvc.batteryPercent)),
                                    isWritable: false
                                ),
                                ExposedAccessorySnapshot.CharacteristicState(
                                    kind: .statusFault,
                                    value: .int(rvc.operationalError == .noError ? 0 : 1),
                                    isWritable: false
                                ),
                            ]
                        ),
                    ]
                )
            )
        }

        return results.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func toMatterRVCState(_ snap: MatterRVCStateSnapshot) -> MatterRVCState {
        let runMode: MatterRVCRunMode = switch snap.runMode {
        case "cleaning": .cleaning
        case "mapping": .mapping
        default: .idle
        }
        let cleanMode: MatterRVCCleanMode = (snap.cleanMode == "deepClean") ? .deepClean : .vacuum
        let opState: MatterRVCOperationalState = switch snap.operationalState {
        case "stopped": .stopped
        case "running": .running
        case "paused": .paused
        case "error": .error
        case "seekingCharger": .seekingCharger
        case "charging": .charging
        default: .docked
        }
        let opError: MatterRVCOperationalError = switch snap.operationalError {
        case "stuck": .stuck
        case "dustBinFull": .dustBinFull
        case "dustBinMissing": .dustBinMissing
        case "failedToFindChargingDock": .failedToFindChargingDock
        case "unableToStartOrResume": .unableToStartOrResume
        case "unableToCompleteOperation": .unableToCompleteOperation
        default: .noError
        }
        let areas = snap.supportedAreas.map {
            MatterServiceArea(id: $0.id, name: $0.name, areaTypeTag: $0.areaTypeTag)
        }
        return MatterRVCState(
            runMode: runMode,
            cleanMode: cleanMode,
            operationalState: opState,
            operationalError: opError,
            operationalErrorDetails: snap.operationalErrorDetails,
            batteryPercent: snap.batteryPercent,
            isCharging: snap.isCharging,
            supportedAreas: areas,
            selectedAreaIDs: snap.selectedAreaIDs,
            currentAreaID: snap.currentAreaID
        )
    }

    private static func toSDKCommandEvent(_ cmd: MatterRVCCommand) -> MatterRVCCommandEvent {
        switch cmd {
        case .startCleaning(let areaIDs, let cleanMode):
            return MatterRVCCommandEvent(
                kind: "startCleaning",
                areaIDs: areaIDs,
                cleanMode: cleanMode == .deepClean ? "deepClean" : "vacuum"
            )
        case .stopToIdle:
            return MatterRVCCommandEvent(kind: "stopToIdle")
        case .pause:
            return MatterRVCCommandEvent(kind: "pause")
        case .resume:
            return MatterRVCCommandEvent(kind: "resume")
        case .goHome:
            return MatterRVCCommandEvent(kind: "goHome")
        case .selectAreas(let ids):
            return MatterRVCCommandEvent(kind: "selectAreas", areaIDs: ids)
        case .setCleanMode(let mode):
            return MatterRVCCommandEvent(kind: "setCleanMode", cleanMode: mode == .deepClean ? "deepClean" : "vacuum")
        }
    }

    // MARK: - Internals

    private func ensureBridgeServer(
        bridgeID: String,
        displayName: String,
        model: String,
        kind: BridgeRuntimeSnapshot.Kind,
        pluginID: String?,
        port: UInt16?
    ) async throws -> ManagedServer {
        if let existing = servers[bridgeID] {
            return existing
        }

        let store = makePairingStore(key: bridgeID)
        let state = try await store.loadState()
        let db = HAPAccessoryDatabase.makeBridgeDatabase(
            name: displayName,
            manufacturer: "Atrium",
            model: model,
            serialNumber: state.deviceID
        )
        // For paired bridges that already have persisted accessories, defer BOTH TCP bind and
        // Bonjour advertisement until plugins populate `aid >= 2`. Otherwise Apple Home Hubs
        // immediately reconnect to the stable persisted port before plugins register, receive
        // an empty `/accessories` list (or `-70409`), and drop or mark accessories "No Response".
        let expectedCount = await idRegistry.persistedAccessoryCount(forBridgeID: bridgeID)
        let deferStartup = advertiseBonjour && state.isPaired && expectedCount > 0
        let persistedPort = await idRegistry.preferredPort(forBridgeID: bridgeID)
        let preferredPort = port ?? persistedPort

        if deferStartup {
            let placeholderServer = makeHAPServer(
                displayName: displayName,
                model: model,
                category: .bridge,
                port: preferredPort,
                deferBonjour: false,
                database: db,
                pairingStore: store,
                resourceHandler: nil
            )
            let managed = ManagedServer(
                id: bridgeID,
                kind: kind,
                pluginID: pluginID,
                server: placeholderServer,
                pairingStore: store,
                explicitPort: port,
                preferredPort: preferredPort,
                expectedStartupAccessoryCount: expectedCount,
                isListening: false
            )
            servers[bridgeID] = managed
            // For child bridges expecting persisted accessories, NEVER open with 0 accessories on a
            // blind timer — doing so lets Apple Home fetch an empty /accessories list and wipe rooms
            // & automations for every accessory on the bridge. Wait until the plugin registers at least
            // one accessory (mainBridge retains a 6s fallback in case all plugins migrated to child bridges).
            if kind != .childBridge {
                scheduleDeferredBridgeStart(bridgeID: bridgeID, delayMilliseconds: 6000)
            }
            await logHub.log(
                source: "hap",
                level: .info,
                message: "Prepared HAP Bridge '\(displayName)' (id=\(bridgeID), waiting for \(expectedCount) accessory(ies) before opening port \(preferredPort ?? 0))"
            )
            return managed
        }

        let server = try await startHAPServerWithStablePort(
            bridgeID: bridgeID,
            displayName: displayName,
            model: model,
            category: .bridge,
            explicitPort: port,
            preferredPort: preferredPort,
            deferBonjour: false,
            database: db,
            pairingStore: store,
            resourceHandler: nil
        )

        let managed = ManagedServer(
            id: bridgeID,
            kind: kind,
            pluginID: pluginID,
            server: server,
            pairingStore: store,
            explicitPort: port,
            preferredPort: preferredPort,
            expectedStartupAccessoryCount: expectedCount,
            isListening: true
        )
        servers[bridgeID] = managed
        await logHub.log(
            source: "hap",
            level: .info,
            message: "Started HAP Bridge '\(displayName)' (id=\(bridgeID), port=\(server.listeningPort ?? 0))"
        )
        return managed
    }

    private func makeHAPServer(
        displayName: String,
        model: String,
        category: HAPAccessoryCategory,
        port: UInt16?,
        deferBonjour: Bool,
        database: HAPAccessoryDatabase,
        pairingStore: any HAPPairingStore,
        resourceHandler: HAPServer.ResourceHandler?
    ) -> HAPServer {
        let hubLog = logHub
        let onPutError: @Sendable (String) -> Void = { detail in
            Task {
                await hubLog.log(
                    source: "hap",
                    level: .warning,
                    message: "HAP PUT error on '\(displayName)': \(detail)"
                )
            }
        }
        return HAPServer(
            configuration: HAPServerConfiguration(
                displayName: displayName,
                model: model,
                category: category,
                port: port,
                advertiseBonjour: advertiseBonjour,
                deferBonjourAdvertisement: deferBonjour
            ),
            database: database,
            pairingStore: pairingStore,
            resourceHandler: resourceHandler,
            onPutError: onPutError
        )
    }

    private func startHAPServerWithStablePort(
        bridgeID: String,
        displayName: String,
        model: String,
        category: HAPAccessoryCategory,
        explicitPort: UInt16?,
        preferredPort: UInt16?,
        deferBonjour: Bool,
        database: HAPAccessoryDatabase,
        pairingStore: any HAPPairingStore,
        resourceHandler: HAPServer.ResourceHandler?
    ) async throws -> HAPServer {
        if let candidate = explicitPort ?? preferredPort {
            let server = makeHAPServer(
                displayName: displayName,
                model: model,
                category: category,
                port: candidate,
                deferBonjour: deferBonjour,
                database: database,
                pairingStore: pairingStore,
                resourceHandler: resourceHandler
            )
            do {
                let bound = try await server.start()
                await idRegistry.recordPort(bound, forBridgeID: bridgeID)
                return server
            } catch {
                // If user explicitly configured a fixed port, surface the bind error;
                // if this was just a previously cached auto-port, fall back cleanly to ephemeral.
                if explicitPort != nil {
                    throw error
                }
                server.stop()
            }
        }

        let fallbackServer = makeHAPServer(
            displayName: displayName,
            model: model,
            category: category,
            port: nil,
            deferBonjour: deferBonjour,
            database: database,
            pairingStore: pairingStore,
            resourceHandler: resourceHandler
        )
        let bound = try await fallbackServer.start()
        await idRegistry.recordPort(bound, forBridgeID: bridgeID)
        return fallbackServer
    }

    private func scheduleDeferredBridgeStart(bridgeID: String, delayMilliseconds: Int) {
        deferredBonjourTasks[bridgeID]?.cancel()
        deferredBonjourTasks[bridgeID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            await self.startDeferredBridge(bridgeID: bridgeID)
        }
    }

    private func startDeferredBridge(bridgeID: String) async {
        deferredBonjourTasks.removeValue(forKey: bridgeID)
        guard var managed = servers[bridgeID], !managed.isListening else { return }

        let registeredCount = accessories.values.filter { $0.bridgeID == bridgeID }.count
        if managed.kind == .childBridge && managed.expectedStartupAccessoryCount > 0 && registeredCount == 0 {
            return
        }

        if bridgesNeedingConfigBumpBeforePublish.remove(bridgeID) != nil {
            _ = try? await managed.pairingStore.incrementConfigurationNumber()
        }

        let displayName = managed.server.configuration.displayName
        let model = managed.server.configuration.model
        let db = managed.server.database
        let store = managed.pairingStore

        do {
            let liveServer = try await startHAPServerWithStablePort(
                bridgeID: bridgeID,
                displayName: displayName,
                model: model,
                category: .bridge,
                explicitPort: managed.explicitPort,
                preferredPort: managed.preferredPort,
                deferBonjour: false,
                database: db,
                pairingStore: store,
                resourceHandler: nil
            )
            managed.server = liveServer
            managed.isListening = true
            servers[bridgeID] = managed
            let accCount = accessories.values.filter { $0.bridgeID == bridgeID }.count
            await logHub.log(
                source: "hap",
                level: .info,
                message: "Started HAP Bridge '\(displayName)' (id=\(bridgeID), port=\(liveServer.listeningPort ?? 0), accessories=\(accCount))"
            )
        } catch {
            await logHub.log(
                source: "hap",
                level: .error,
                message: "Failed to start deferred HAP Bridge '\(displayName)': \(error.localizedDescription)"
            )
        }
    }

    private func scheduleDebouncedConfigBump(bridgeID: String) {
        pendingConfigBumpTasks[bridgeID]?.cancel()
        pendingConfigBumpTasks[bridgeID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            await self.flushDebouncedConfigBump(bridgeID: bridgeID)
        }
    }

    private func flushDebouncedConfigBump(bridgeID: String) async {
        pendingConfigBumpTasks.removeValue(forKey: bridgeID)
        guard let managed = servers[bridgeID] else { return }
        _ = try? await managed.server.bumpConfigurationNumberAndRefreshBonjour()
    }

    private static func accessoryStructureSignature(_ accessory: HAPAccessory) -> String {
        var parts: [String] = ["aid=\(accessory.aid)"]
        for svc in accessory.services {
            let linked = svc.linkedServiceIIDs.map(String.init).joined(separator: ",")
            parts.append("S:\(svc.iid):\(svc.type):p=\(svc.isPrimary ? 1 : 0):h=\(svc.isHidden ? 1 : 0):l=\(linked)")
            for ch in svc.characteristics {
                let perms = ch.perms.map(\.rawValue).joined(separator: ",")
                let vals = ch.validValues?.map(String.init).joined(separator: ",") ?? ""
                parts.append(
                    "C:\(ch.iid):\(ch.type):\(ch.format.rawValue):\(perms):u=\(ch.unit?.rawValue ?? ""):ml=\(ch.maxLen.map(String.init) ?? ""):min=\(ch.minValue.map { String($0) } ?? ""):max=\(ch.maxValue.map { String($0) } ?? ""):st=\(ch.minStep.map { String($0) } ?? ""):vv=\(vals)"
                )
            }
        }
        return parts.joined(separator: "|")
    }

    private func makePairingStore(key: String) -> any HAPPairingStore {
        if useInMemoryPairingStores {
            return InMemoryHAPPairingStore()
        }
        return FileHAPPairingStore(fileURL: paths.pairingFileURL(forKey: key))
    }
}
