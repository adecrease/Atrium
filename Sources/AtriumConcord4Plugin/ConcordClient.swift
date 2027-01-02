import Foundation

public struct ConcordPartitionState: Sendable, Equatable {
    public var partitionNumber: Int
    public var areaNumber: Int
    public var name: String
    public var armingLevel: ConcordArmingLevel
    public var inAlarm: Bool
    public var inTrouble: Bool
    public var noDelay: Bool
    public var silentArming: Bool
    public var chime: Bool
    public var entryExitDelayActive: Bool
    public var lastDisplayText: String

    public init(
        partitionNumber: Int,
        areaNumber: Int = 0,
        name: String? = nil,
        armingLevel: ConcordArmingLevel = .off,
        inAlarm: Bool = false,
        inTrouble: Bool = false,
        noDelay: Bool = false,
        silentArming: Bool = false,
        chime: Bool = false,
        entryExitDelayActive: Bool = false,
        lastDisplayText: String = ""
    ) {
        self.partitionNumber = partitionNumber
        self.areaNumber = areaNumber
        self.name = name ?? "Partition \(partitionNumber)"
        self.armingLevel = armingLevel
        self.inAlarm = inAlarm
        self.inTrouble = inTrouble
        self.noDelay = noDelay
        self.silentArming = silentArming
        self.chime = chime
        self.entryExitDelayActive = entryExitDelayActive
        self.lastDisplayText = lastDisplayText
    }

    public var statusLabel: String {
        if inAlarm { return "Alarm Triggered" }
        if armingLevel == .stay && noDelay { return "Armed Night" }
        return armingLevel.label
    }
}

public struct ConcordZoneState: Sendable, Equatable {
    public var zoneNumber: Int
    public var partitionNumber: Int
    public var areaNumber: Int
    public var groupNumber: Int
    public var zoneType: ConcordZoneType
    public var name: String
    public var inferredSensorType: ConcordResolvedSensorType
    public var tripped: Bool
    public var faulted: Bool
    public var alarm: Bool
    public var trouble: Bool
    public var bypassed: Bool

    public init(
        zoneNumber: Int,
        partitionNumber: Int,
        areaNumber: Int = 0,
        groupNumber: Int = 10,
        zoneType: ConcordZoneType = .hardwired,
        name: String,
        inferredSensorType: ConcordResolvedSensorType,
        tripped: Bool = false,
        faulted: Bool = false,
        alarm: Bool = false,
        trouble: Bool = false,
        bypassed: Bool = false
    ) {
        self.zoneNumber = zoneNumber
        self.partitionNumber = partitionNumber
        self.areaNumber = areaNumber
        self.groupNumber = groupNumber
        self.zoneType = zoneType
        self.name = name
        self.inferredSensorType = inferredSensorType
        self.tripped = tripped
        self.faulted = faulted
        self.alarm = alarm
        self.trouble = trouble
        self.bypassed = bypassed
    }
}

public enum ConcordClientEvent: Sendable {
    case connected
    case disconnected(String?)
    case equipmentListComplete
    case partitionUpdated(ConcordPartitionState)
    case zoneUpdated(ConcordZoneState, isNew: Bool)
    case log(level: String, message: String)
}

public enum ConcordClientError: Error, Sendable, LocalizedError {
    case stopped
    case commandFailed(attempts: Int, reason: String)

    public var errorDescription: String? {
        switch self {
        case .stopped:
            return "ConcordClient stopped"
        case .commandFailed(let attempts, let reason):
            return "Concord command failed after \(attempts) attempt(s): \(reason)"
        }
    }
}

/// Actor-isolated high-level client for the GE / Interlogix Concord 4 RS-232 Automation Module.
/// Handles ACK/NAK sequential command queueing, automatic Equipment List (0x02) -> Dynamic Data
/// Refresh (0x20) syncing, arming/disarming keypress sequences, and real-time partition/zone state.
public actor ConcordClient {
    private struct QueuedCommand {
        let id: UUID
        let payload: [UInt8]
        let wireData: Data
        var attempts: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    public nonisolated let transport: any ConcordTransport
    private let pinCode: String?
    private let usePinForArming: Bool
    private let debugProtocol: Bool
    private let ackTimeoutSeconds: Double
    private let maxRetries: Int
    private let onEvent: (@Sendable (ConcordClientEvent) async -> Void)?

    private var parser = ConcordFrameParser()
    private var partitions: [Int: ConcordPartitionState] = [:]
    private var zones: [Int: ConcordZoneState] = [:]
    private var commandQueue: [QueuedCommand] = []
    private var activeCommand: QueuedCommand?
    private var ackTimeoutTask: Task<Void, Never>?
    private var emptyEquipmentRetries = 0
    private var lastUnknownZoneSyncAt: ContinuousClock.Instant?

    public init(
        transport: any ConcordTransport,
        pinCode: String? = nil,
        usePinForArming: Bool = false,
        debugProtocol: Bool = false,
        ackTimeoutSeconds: Double = 1.5,
        maxRetries: Int = 3,
        onEvent: (@Sendable (ConcordClientEvent) async -> Void)? = nil
    ) {
        self.transport = transport
        self.pinCode = pinCode
        self.usePinForArming = usePinForArming
        self.debugProtocol = debugProtocol
        self.ackTimeoutSeconds = ackTimeoutSeconds
        self.maxRetries = maxRetries
        self.onEvent = onEvent
    }

    public func allPartitions() -> [ConcordPartitionState] {
        partitions.values.sorted { $0.partitionNumber < $1.partitionNumber }
    }

    public func partition(_ number: Int) -> ConcordPartitionState? {
        partitions[number]
    }

    public func allZones() -> [ConcordZoneState] {
        zones.values.sorted { $0.zoneNumber < $1.zoneNumber }
    }

    public func zone(_ number: Int) -> ConcordZoneState? {
        zones[number]
    }

    public func start() async throws {
        transport.setEventHandler { [weak self] event in
            Task { await self?.handleTransportEvent(event) }
        }
        try await transport.connect()
    }

    public func stop() async {
        ackTimeoutTask?.cancel()
        ackTimeoutTask = nil

        if let active = activeCommand {
            activeCommand = nil
            active.continuation.resume(throwing: ConcordClientError.stopped)
        }
        while !commandQueue.isEmpty {
            let cmd = commandQueue.removeFirst()
            cmd.continuation.resume(throwing: ConcordClientError.stopped)
        }

        await transport.disconnect()
    }

    /// Requests the full equipment list (zones & partitions) from the panel (`0x02`).
    public func requestEquipmentList() async throws {
        try await sendCommand([ConcordCommand.equipmentListRequest.rawValue])
    }

    /// Requests a dynamic state refresh from the panel (`0x20`).
    public func requestDynamicDataRefresh() async throws {
        try await sendCommand([ConcordCommand.clearAutomationImage.rawValue])
    }

    /// Arms the specified partition to Stay (Level 2) with standard entry/exit delay.
    public func armStay(partitionNumber: Int = 1) async throws {
        ensurePartition(partitionNumber)
        partitions[partitionNumber]?.noDelay = false

        let keys: [UInt8] = shouldUsePin()
            ? [ConcordKeypressCode.digit2.rawValue] + ConcordTextDecoder.pinToKeypressCodes(pinCode ?? "")
            : [ConcordKeypressCode.keyfobDirectArmStay.rawValue]
        try await sendKeypress(partitionNumber: partitionNumber, keys: keys)
    }

    /// Arms the specified partition to Night mode (Stay Level 2 + No Entry Delay `0x04`).
    public func armNight(partitionNumber: Int = 1) async throws {
        ensurePartition(partitionNumber)
        partitions[partitionNumber]?.noDelay = true

        let keys: [UInt8] = shouldUsePin()
            ? [ConcordKeypressCode.digit2.rawValue]
                + ConcordTextDecoder.pinToKeypressCodes(pinCode ?? "")
                + [ConcordKeypressCode.digit4NoDelay.rawValue]
            : [ConcordKeypressCode.keyfobDirectArmStay.rawValue, ConcordKeypressCode.digit4NoDelay.rawValue]
        try await sendKeypress(partitionNumber: partitionNumber, keys: keys)
    }

    /// Arms the specified partition to Away (Level 3).
    public func armAway(partitionNumber: Int = 1) async throws {
        ensurePartition(partitionNumber)
        partitions[partitionNumber]?.noDelay = false

        let keys: [UInt8] = shouldUsePin()
            ? [ConcordKeypressCode.digit3.rawValue] + ConcordTextDecoder.pinToKeypressCodes(pinCode ?? "")
            : [ConcordKeypressCode.keyfobDirectArmAway.rawValue]
        try await sendKeypress(partitionNumber: partitionNumber, keys: keys)
    }

    /// Disarms the specified partition (Level 1 / Off).
    public func disarm(partitionNumber: Int = 1) async throws {
        ensurePartition(partitionNumber)
        partitions[partitionNumber]?.noDelay = false

        let keys: [UInt8] = shouldUsePin()
            ? [ConcordKeypressCode.digit1.rawValue] + ConcordTextDecoder.pinToKeypressCodes(pinCode ?? "")
            : [ConcordKeypressCode.keyfobDisarm.rawValue]
        try await sendKeypress(partitionNumber: partitionNumber, keys: keys)
    }

    /// Sends simulated touchpad keypresses (`0x40`) to a partition.
    public func sendKeypress(partitionNumber: Int, keys: [UInt8], areaNumber: Int = 0) async throws {
        guard !keys.isEmpty else { return }
        var payload: [UInt8] = [
            ConcordCommand.keypress.rawValue,
            UInt8(partitionNumber & 0xFF),
            UInt8(areaNumber & 0xFF),
        ]
        payload.append(contentsOf: keys)
        try await sendCommand(payload)
    }

    /// Queues a binary command `[CMD, ...DATA]` and resolves once ACKed by the panel.
    public func sendCommand(_ payload: [UInt8]) async throws {
        let wire = ConcordFraming.encodeCommandFrame(payload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let item = QueuedCommand(
                id: UUID(),
                payload: payload,
                wireData: wire,
                attempts: 0,
                continuation: cont
            )
            commandQueue.append(item)
            processQueue()
        }
    }

    // MARK: - Transport Handling

    private func handleTransportEvent(_ event: ConcordTransportEvent) async {
        switch event {
        case .connected:
            parser.resetFrame()
            emptyEquipmentRetries = 0
            await emit(.log(level: "info", message: "Connected to Concord 4 (\(transport.descriptionLabel)). Syncing equipment & state..."))
            await emit(.connected)
            Task { [weak self] in
                do {
                    try await self?.requestEquipmentList()
                } catch {
                    await self?.emit(.log(level: "warning", message: "Initial Equipment List request failed: \(error.localizedDescription)"))
                }
            }

        case .disconnected(let reason):
            let suffix = reason.map { ": \($0)" } ?? ""
            await emit(.log(level: "warning", message: "Concord 4 interface disconnected\(suffix)"))
            await emit(.disconnected(reason))

        case .error(let msg):
            await emit(.log(level: "error", message: "Concord 4 transport error: \(msg)"))

        case .data(let chunk):
            let tokens = parser.push(chunk)
            for token in tokens {
                switch token {
                case .ack:
                    if debugProtocol {
                        await emit(.log(level: "debug", message: "[RS-232 RX] <ACK 0x06>"))
                    }
                    handleAck()

                case .nak:
                    if debugProtocol {
                        await emit(.log(level: "debug", message: "[RS-232 RX] <NAK 0x15>"))
                    }
                    await handleNak()

                case .frame(let frame):
                    if !frame.valid {
                        await emit(.log(level: "warning", message: "[RS-232 RX] Invalid frame (\(frame.reason ?? "unknown")): \(frame.rawHex) -> sending NAK"))
                        await sendControlByte(ConcordControlByte.nak)
                        continue
                    }

                    if debugProtocol {
                        await emit(.log(level: "debug", message: "[RS-232 RX] \(frame.rawHex)"))
                    }

                    await sendControlByte(ConcordControlByte.ack)
                    let parsed = ConcordParser.parseFrame(frame.bytes)
                    await handleParsedMessage(parsed)
                }
            }
        }
    }

    private func sendControlByte(_ byte: UInt8) async {
        guard transport.isConnected else { return }
        do {
            try await transport.write(Data([byte]))
        } catch {
            await emit(.log(level: "error", message: "Failed to write control byte 0x\(ConcordFraming.byteToHex(byte)): \(error.localizedDescription)"))
        }
    }

    private func handleAck() {
        guard let active = activeCommand else { return }
        ackTimeoutTask?.cancel()
        ackTimeoutTask = nil
        activeCommand = nil
        active.continuation.resume(returning: ())
        processQueue()
    }

    private func handleNak() async {
        guard activeCommand != nil else { return }
        ackTimeoutTask?.cancel()
        ackTimeoutTask = nil
        await retryOrFailActiveCommand(reason: "Received NAK (0x15) from panel")
    }

    private func processQueue() {
        guard activeCommand == nil, !commandQueue.isEmpty, transport.isConnected else { return }
        activeCommand = commandQueue.removeFirst()
        transmitActiveCommand()
    }

    private func transmitActiveCommand() {
        guard var cmd = activeCommand else { return }
        cmd.attempts += 1
        activeCommand = cmd

        let cmdID = cmd.id
        let wireData = cmd.wireData
        let attemptNum = cmd.attempts
        let timeoutNs = UInt64(ackTimeoutSeconds * 1_000_000_000)

        if debugProtocol {
            let ascii = String(data: wireData.dropFirst(), encoding: .ascii) ?? ""
            Task { await emit(.log(level: "debug", message: "[RS-232 TX] (attempt \(attemptNum)) \(ascii)")) }
        }

        ackTimeoutTask?.cancel()
        ackTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled, let self else { return }
            await self.handleAckTimeout(commandID: cmdID)
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.transport.write(wireData)
            } catch {
                await self.handleWriteFailure(commandID: cmdID, message: error.localizedDescription)
            }
        }
    }

    private func handleAckTimeout(commandID: UUID) async {
        guard activeCommand?.id == commandID else { return }
        await retryOrFailActiveCommand(reason: "ACK timeout after \(Int(ackTimeoutSeconds * 1000))ms")
    }

    private func handleWriteFailure(commandID: UUID, message: String) async {
        guard activeCommand?.id == commandID else { return }
        ackTimeoutTask?.cancel()
        ackTimeoutTask = nil
        await retryOrFailActiveCommand(reason: "Write error: \(message)")
    }

    private func retryOrFailActiveCommand(reason: String) async {
        guard let cmd = activeCommand else { return }
        if cmd.attempts < maxRetries && transport.isConnected {
            await emit(.log(level: "warning", message: "\(reason); retrying command (\(cmd.attempts)/\(maxRetries))..."))
            transmitActiveCommand()
            return
        }

        activeCommand = nil
        cmd.continuation.resume(throwing: ConcordClientError.commandFailed(attempts: cmd.attempts, reason: reason))
        processQueue()
    }

    private func shouldUsePin() -> Bool {
        guard usePinForArming, let pinCode else { return false }
        return ConcordTextDecoder.pinToKeypressCodes(pinCode).count >= 4
    }

    @discardableResult
    private func ensurePartition(_ partitionNumber: Int, areaNumber: Int = 0) -> ConcordPartitionState {
        if let existing = partitions[partitionNumber] {
            return existing
        }
        let created = ConcordPartitionState(partitionNumber: partitionNumber, areaNumber: areaNumber)
        partitions[partitionNumber] = created
        return created
    }

    private func handleParsedMessage(_ msg: ConcordParsedMessage) async {
        switch msg {
        case .automationEventLost, .clearAutomationImage:
            await emit(.log(level: "info", message: "Panel requested state sync; sending Dynamic Data Refresh (0x20)..."))
            Task { [weak self] in
                try? await self?.requestDynamicDataRefresh()
            }

        case .equipmentListComplete:
            if zones.isEmpty && emptyEquipmentRetries < 3 {
                emptyEquipmentRetries += 1
                let attempt = emptyEquipmentRetries
                await emit(.log(level: "warning", message: "Equipment list sync returned 0 zone(s); retrying Equipment List Request (0x02) (\(attempt)/3)..."))
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    try? await self?.requestEquipmentList()
                }
                return
            }
            if partitions.isEmpty {
                ensurePartition(1)
            }
            await emit(.log(level: "info", message: "Equipment list sync complete: \(partitions.count) partition(s), \(zones.count) zone(s). Requesting Dynamic Data Refresh (0x20)..."))
            await emit(.equipmentListComplete)
            Task { [weak self] in
                try? await self?.requestDynamicDataRefresh()
            }

        case .partitionData(let pNum, let area, let level, let name):
            var part = ensurePartition(pNum, areaNumber: area)
            if !name.isEmpty && name != "Partition \(pNum)" {
                part.name = name
            }
            part.armingLevel = level
            if level == .off {
                part.inAlarm = false
                part.noDelay = false
            } else if level == .night {
                part.noDelay = true
            }
            partitions[pNum] = part
            await emit(.partitionUpdated(part))

        case .zoneData(let pNum, let area, let group, let zNum, let zType, let state, let name):
            emptyEquipmentRetries = 0
            let isNew = zones[zNum] == nil
            let resolvedName = name.isEmpty ? (zones[zNum]?.name ?? "Zone \(zNum)") : name
            let inferred = ConcordTextDecoder.inferSensorType(groupNumber: group, zoneName: resolvedName)
            let zone = ConcordZoneState(
                zoneNumber: zNum,
                partitionNumber: pNum,
                areaNumber: area,
                groupNumber: group,
                zoneType: zType,
                name: resolvedName,
                inferredSensorType: inferred,
                tripped: state.tripped,
                faulted: state.faulted,
                alarm: state.alarm,
                trouble: state.trouble,
                bypassed: state.bypassed
            )
            zones[zNum] = zone
            ensurePartition(pNum, areaNumber: area)
            await emit(.zoneUpdated(zone, isNew: isNew))

        case .zoneStatus(let pNum, let area, let zNum, let state):
            // Never synthesize a fake ContactSensor for an unknown zone from a raw 0x21 status frame:
            // without 0x04 Zone Equipment Data we don't know the real zone name or groupNumber
            // (e.g. Motion vs Smoke vs Contact), and emitting a guessed ContactSensor would corrupt
            // HomeKit's cached service type for that AID. Trigger an Equipment List resync instead.
            guard let existing = zones[zNum] else {
                if state.alarm {
                    var part = ensurePartition(pNum, areaNumber: area)
                    if !part.inAlarm {
                        part.inAlarm = true
                        partitions[pNum] = part
                        await emit(.partitionUpdated(part))
                    }
                }
                let now = ContinuousClock.now
                let shouldResync = lastUnknownZoneSyncAt.map { now - $0 >= .seconds(10) } ?? true
                if shouldResync {
                    lastUnknownZoneSyncAt = now
                    await emit(.log(level: "warning", message: "Received status for unsynced Zone \(zNum); requesting Equipment List (0x02) before registering."))
                    Task { [weak self] in
                        try? await self?.requestEquipmentList()
                    }
                }
                return
            }

            let zone = ConcordZoneState(
                zoneNumber: zNum,
                partitionNumber: pNum,
                areaNumber: area,
                groupNumber: existing.groupNumber,
                zoneType: existing.zoneType,
                name: existing.name,
                inferredSensorType: existing.inferredSensorType,
                tripped: state.tripped,
                faulted: state.faulted,
                alarm: state.alarm,
                trouble: state.trouble,
                bypassed: state.bypassed
            )
            zones[zNum] = zone

            if zone.alarm {
                var part = ensurePartition(pNum, areaNumber: area)
                if !part.inAlarm {
                    part.inAlarm = true
                    partitions[pNum] = part
                    await emit(.partitionUpdated(part))
                }
            }
            await emit(.zoneUpdated(zone, isNew: false))

        case .armingLevel(let pNum, let area, _, let level):
            var part = ensurePartition(pNum, areaNumber: area)
            part.armingLevel = level
            if level == .off {
                part.inAlarm = false
                part.noDelay = false
                part.entryExitDelayActive = false
            } else if level == .night {
                part.noDelay = true
            }
            partitions[pNum] = part
            await emit(.partitionUpdated(part))

        case .featureState(let pNum, let area, let features):
            var part = ensurePartition(pNum, areaNumber: area)
            part.chime = features.chime
            part.noDelay = features.noDelay
            part.silentArming = features.silentArming
            partitions[pNum] = part
            await emit(.partitionUpdated(part))

        case .alarmTrouble(let pNum, let area, _, _, let general, _, _):
            guard let general else { break }
            var part = ensurePartition(pNum, areaNumber: area)
            switch general {
            case .alarm:
                part.inAlarm = true
            case .alarmCancel, .alarmRestoral, .opening:
                part.inAlarm = false
            case .fireTrouble, .nonFireTrouble, .systemNonFireTrouble:
                part.inTrouble = true
            case .fireTroubleRestoral, .nonFireTroubleRestoral, .systemNonFireTroubleRestoral:
                part.inTrouble = false
            default:
                return
            }
            partitions[pNum] = part
            await emit(.partitionUpdated(part))

        case .entryExitDelay(let pNum, let area, _, _, let isEnd, _):
            var part = ensurePartition(pNum, areaNumber: area)
            part.entryExitDelayActive = !isEnd
            partitions[pNum] = part
            await emit(.partitionUpdated(part))

        case .touchpadDisplay(let pNum, let area, _, let text):
            var part = ensurePartition(pNum, areaNumber: area)
            part.lastDisplayText = text
            if part.armingLevel == .stay && text.localizedCaseInsensitiveContains("NO DELAY") && !part.noDelay {
                part.noDelay = true
            }
            partitions[pNum] = part
            await emit(.partitionUpdated(part))

        case .unknown:
            break
        }
    }

    private func emit(_ event: ConcordClientEvent) async {
        await onEvent?(event)
    }
}
