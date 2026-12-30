import Darwin
import dnssd
import Foundation
import Network

// MARK: - Standalone Pure-Swift Matter Node Server (UDP IPv6/IPv4 + Bonjour DNS-SD + IM + MRP)

public struct MatterNodeServerConfiguration: Sendable, Equatable {
    public let metadata: MatterDeviceMetadata
    public let port: UInt16?
    public let advertiseBonjour: Bool

    public init(
        metadata: MatterDeviceMetadata,
        port: UInt16? = nil,
        advertiseBonjour: Bool = true
    ) {
        self.metadata = metadata
        self.port = port
        self.advertiseBonjour = advertiseBonjour
    }
}

public struct MatterPairingInfo: Sendable, Equatable {
    public let qrCode: String
    public let manualCode: String
    public let formattedManualCode: String
    public let discriminator: UInt16
    public let passcode: UInt32
    public let isCommissioned: Bool
    public let fabricCount: Int
    public let port: UInt16?
}

/// Pure-Swift Matter 1.4 standalone node server hosting a Robotic Vacuum Cleaner (`0x0074`).
///
/// Speaks Matter UDP over dual-stack IPv6/IPv4 (`NWListener` / BSD dual-stack UDP socket),
/// advertises `_matterc._udp` (when commissioning window is open) and `_matter._tcp` (for every
/// installed fabric), handles PASE, CASE, chunked Interaction Model Read/Write/Subscribe/Invoke,
/// and pushes live subscription `ReportData` updates whenever the vacuum state changes.
public actor MatterNodeServer {
    public typealias CommandHandler = @Sendable (MatterRVCCommand) async -> Void
    public typealias LogHandler = @Sendable (String) -> Void

    private struct PeerEndpoint: Hashable {
        let storage: Data // raw sockaddr_storage bytes

        init(sockaddrPtr: UnsafePointer<sockaddr>, length: socklen_t) {
            self.storage = Data(bytes: sockaddrPtr, count: Int(length))
        }

        init(rawBytes: Data) {
            self.storage = rawBytes
        }
    }

    private struct PendingChunkedReport {
        let sessionID: UInt16
        let exchangeID: UInt16
        let subscriptionID: UInt32?
        let remainingItems: [(path: MatterConcreteAttributePath, value: MatterTLVValue)]
        let maxIntervalSeconds: UInt16
        let peer: PeerEndpoint
    }

    private struct ActiveSubscription {
        let subscriptionID: UInt32
        let sessionID: UInt16
        let peer: PeerEndpoint
        let filters: [MatterAttributePathFilter]
        let maxIntervalSeconds: UInt16
        var lastSentAt: Date
    }

    public nonisolated let configuration: MatterNodeServerConfiguration

    private let fabricStore: any MatterFabricStore
    private let commandHandler: CommandHandler?
    private let logHandler: LogHandler?

    private let sessionManager = MatterSessionManager()
    private var dataModel: MatterRVCDataModel!
    private var verifier: MatterSPAKE2PVerifier?

    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "dev.atrium.matter.udp")
    private var keepAliveTask: Task<Void, Never>?

    public private(set) var listeningPort: UInt16?
    private let bonjourPublisher = MatterBonjourPublisher()

    private var pendingChunks: [UInt16: PendingChunkedReport] = [:]
    private var subscriptions: [UInt32: ActiveSubscription] = [:]
    private var nextSubscriptionID: UInt32 = UInt32.random(in: 100...0x0FFF_FFFF)
    private var nextServerExchangeID: UInt16 = UInt16.random(in: 100...30_000)

    public init(
        configuration: MatterNodeServerConfiguration,
        fabricStore: any MatterFabricStore,
        initialRVCState: MatterRVCState = MatterRVCState(),
        onCommand: CommandHandler? = nil,
        onLog: LogHandler? = nil
    ) {
        self.configuration = configuration
        self.fabricStore = fabricStore
        self.commandHandler = onCommand
        self.logHandler = onLog
        self.dataModel = MatterRVCDataModel(
            metadata: configuration.metadata,
            nodeState: MatterNodeState(),
            rvcState: initialRVCState
        )
    }

    // MARK: - Lifecycle

    @discardableResult
    public func start() async throws -> UInt16 {
        let state = try await fabricStore.load()
        dataModel.nodeState = state
        verifier = try MatterSPAKE2PVerifier(
            passcode: state.passcode,
            salt: state.pbkdfSalt,
            iterations: state.pbkdfIterations
        )

        let port = try openDualStackUDPSocket(preferredPort: configuration.port ?? 0)
        self.listeningPort = port

        await refreshBonjourAdvertisements()
        startSubscriptionKeepAlive()
        log("Started Matter RVC node '\(configuration.metadata.nodeLabel)' on UDP port \(port) (fabrics=\(state.fabrics.count))")
        return port
    }

    public func stop() async {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        await stopAllBonjour()
        if let src = readSource {
            src.cancel()
            readSource = nil
        }
        if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
        }
        listeningPort = nil
        pendingChunks.removeAll()
        subscriptions.removeAll()
    }

    public func pairingInfo() async throws -> MatterPairingInfo {
        let state = try await fabricStore.load()
        let setup = MatterSetupPayload(
            vendorID: configuration.metadata.vendorID,
            productID: configuration.metadata.productID,
            discriminator: state.discriminator,
            passcode: state.passcode,
            commissioningFlow: .standard,
            discoveryCapabilities: .onNetwork
        )
        return MatterPairingInfo(
            qrCode: setup.qrCodeString,
            manualCode: setup.manualPairingCode,
            formattedManualCode: setup.formattedManualPairingCode,
            discriminator: state.discriminator,
            passcode: state.passcode,
            isCommissioned: state.isCommissioned,
            fabricCount: state.fabrics.count,
            port: listeningPort
        )
    }

    public func resetCommissioning() async throws {
        let resetState = try await fabricStore.resetFabrics()
        dataModel.nodeState = resetState
        subscriptions.removeAll()
        pendingChunks.removeAll()
        await refreshBonjourAdvertisements()
        log("Reset Matter fabrics for '\(configuration.metadata.nodeLabel)'; ready to re-commission")
    }

    /// Updates live RVC state from the backend plugin (e.g. Roomba MQTT delta) and notifies active Matter subscribers.
    public func updateRVCState(_ newState: MatterRVCState) async {
        guard newState != dataModel.rvcState else { return }
        dataModel.rvcState = newState
        dataModel.dataVersion &+= 1
        await pushSubscriptionReports(changedEndpoints: [1])
    }

    public func currentRVCState() -> MatterRVCState {
        dataModel.rvcState
    }

    // MARK: - Direct In-Memory Packet Entry Point (Used by UDP Loop & Loopback Unit Tests)

    public func processDatagram(_ rawData: Data, fromPeerBytes peerBytes: Data) async -> [Data] {
        let peer = PeerEndpoint(rawBytes: peerBytes)
        return await handleInboundPacket(rawData, from: peer)
    }

    // MARK: - Packet Dispatch

    private func handleInboundPacket(_ rawData: Data, from peer: PeerEndpoint) async -> [Data] {
        let packet: MatterPacket
        do {
            packet = try MatterPacket.decode(rawData) { localSessID in
                guard let sess = self.sessionManager.session(forLocalID: localSessID) else { return nil }
                return (sess.decryptKey, sess.peerNodeID)
            }
        } catch {
            log("Dropped undecodable/unauthenticated Matter packet (\(rawData.count)B): \(error.localizedDescription)")
            return []
        }

        let proto = packet.protocolHeader
        let isEncrypted = packet.plainHeader.isEncrypted
        let localSessionID = packet.plainHeader.sessionID
        let incomingCounter = packet.plainHeader.messageCounter
        let unsecuredPeerNodeID = isEncrypted ? nil : packet.plainHeader.sourceNodeID

        // Standalone MRP ACK -> nothing to reply with
        if proto.protocolID == MatterProtocolID.secureChannel.rawValue,
           proto.opcode == MatterSecureChannelOpcode.mrpStandaloneAck.rawValue
        {
            return []
        }

        var responses: [Data] = []

        if proto.protocolID == MatterProtocolID.secureChannel.rawValue {
            responses = await handleSecureChannel(
                packet: packet,
                localSessionID: localSessionID,
                incomingCounter: incomingCounter,
                unsecuredPeerNodeID: unsecuredPeerNodeID,
                peer: peer
            )
        } else if proto.protocolID == MatterProtocolID.interactionModel.rawValue,
                  isEncrypted,
                  let session = sessionManager.session(forLocalID: localSessionID)
        {
            responses = await handleInteractionModel(
                packet: packet,
                session: session,
                incomingCounter: incomingCounter,
                peer: peer
            )
        } else if proto.exchangeFlags.contains(.reliable) {
            // Send standalone ACK for any unknown reliable packet so peer stops retransmitting
            if let ack = encodeReply(
                session: isEncrypted ? sessionManager.session(forLocalID: localSessionID) : nil,
                unsecuredDestNodeID: unsecuredPeerNodeID,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.secureChannel.rawValue,
                opcode: MatterSecureChannelOpcode.mrpStandaloneAck.rawValue,
                payload: Data(),
                ackCounter: incomingCounter,
                reliable: false,
                initiator: false
            ) {
                responses.append(ack)
            }
        }

        return responses
    }

    // MARK: - Secure Channel (PASE + CASE + CloseSession)

    private func handleSecureChannel(
        packet: MatterPacket,
        localSessionID: UInt16,
        incomingCounter: UInt32,
        unsecuredPeerNodeID: UInt64?,
        peer: PeerEndpoint
    ) async -> [Data] {
        let proto = packet.protocolHeader
        guard let op = MatterSecureChannelOpcode(rawValue: proto.opcode) else { return [] }

        switch op {
        case .pbkdfParamRequest:
            do {
                let state = dataModel.nodeState
                let respPayload = try sessionManager.handlePBKDFParamRequest(
                    exchangeID: proto.exchangeID,
                    rawPayload: packet.payload,
                    passcode: state.passcode,
                    salt: state.pbkdfSalt,
                    iterations: state.pbkdfIterations
                )
                if let pkt = encodeReply(
                    session: nil,
                    unsecuredDestNodeID: unsecuredPeerNodeID,
                    exchangeID: proto.exchangeID,
                    protocolID: MatterProtocolID.secureChannel.rawValue,
                    opcode: MatterSecureChannelOpcode.pbkdfParamResponse.rawValue,
                    payload: respPayload,
                    ackCounter: incomingCounter,
                    reliable: true,
                    initiator: false
                ) {
                    return [pkt]
                }
            } catch {
                log("PASE PBKDFParamRequest error: \(error.localizedDescription)")
            }

        case .pasePake1:
            guard let verifier else { return [] }
            do {
                let pake2Payload = try sessionManager.handlePASEPake1(
                    rawPayload: packet.payload,
                    verifier: verifier
                )
                if let pkt = encodeReply(
                    session: nil,
                    unsecuredDestNodeID: unsecuredPeerNodeID,
                    exchangeID: proto.exchangeID,
                    protocolID: MatterProtocolID.secureChannel.rawValue,
                    opcode: MatterSecureChannelOpcode.pasePake2.rawValue,
                    payload: pake2Payload,
                    ackCounter: incomingCounter,
                    reliable: true,
                    initiator: false
                ) {
                    return [pkt]
                }
            } catch {
                log("PASE Pake1 error: \(error.localizedDescription)")
                if let pkt = encodeReply(
                    session: nil,
                    unsecuredDestNodeID: unsecuredPeerNodeID,
                    exchangeID: proto.exchangeID,
                    protocolID: MatterProtocolID.secureChannel.rawValue,
                    opcode: MatterSecureChannelOpcode.statusReport.rawValue,
                    payload: MatterStatusReport.invalidParameter.encode(),
                    ackCounter: incomingCounter,
                    reliable: true,
                    initiator: false
                ) {
                    return [pkt]
                }
            }

        case .pasePake3:
            let (status, sess) = sessionManager.handlePASEPake3(rawPayload: packet.payload)
            if let sess {
                log("Established PASE commissioning session (localID=\(sess.localSessionID), peerID=\(sess.peerSessionID))")
            } else {
                log("PASE Pake3 confirmation failed")
            }
            if let pkt = encodeReply(
                session: nil,
                unsecuredDestNodeID: unsecuredPeerNodeID,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.secureChannel.rawValue,
                opcode: MatterSecureChannelOpcode.statusReport.rawValue,
                payload: status.encode(),
                ackCounter: incomingCounter,
                reliable: true,
                initiator: false
            ) {
                return [pkt]
            }

        case .caseSigma1:
            do {
                let (respOp, respPayload) = try sessionManager.handleCASESigma1(
                    exchangeID: proto.exchangeID,
                    rawPayload: packet.payload,
                    fabrics: dataModel.nodeState.fabrics
                )
                if let pkt = encodeReply(
                    session: nil,
                    unsecuredDestNodeID: unsecuredPeerNodeID,
                    exchangeID: proto.exchangeID,
                    protocolID: MatterProtocolID.secureChannel.rawValue,
                    opcode: respOp.rawValue,
                    payload: respPayload,
                    ackCounter: incomingCounter,
                    reliable: true,
                    initiator: false
                ) {
                    return [pkt]
                }
            } catch {
                log("CASE Sigma1 error: \(error.localizedDescription)")
                if let pkt = encodeReply(
                    session: nil,
                    unsecuredDestNodeID: unsecuredPeerNodeID,
                    exchangeID: proto.exchangeID,
                    protocolID: MatterProtocolID.secureChannel.rawValue,
                    opcode: MatterSecureChannelOpcode.statusReport.rawValue,
                    payload: MatterStatusReport.invalidParameter.encode(),
                    ackCounter: incomingCounter,
                    reliable: true,
                    initiator: false
                ) {
                    return [pkt]
                }
            }

        case .caseSigma3:
            let (status, sess) = sessionManager.handleCASESigma3(rawPayload: packet.payload)
            if let sess {
                log("Established CASE operational session (localID=\(sess.localSessionID), fabric=\(sess.fabricIndex ?? 0), peerNode=0x\(String(sess.peerNodeID, radix: 16)))")
            } else {
                log("CASE Sigma3 verification failed")
            }
            if let pkt = encodeReply(
                session: nil,
                unsecuredDestNodeID: unsecuredPeerNodeID,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.secureChannel.rawValue,
                opcode: MatterSecureChannelOpcode.statusReport.rawValue,
                payload: status.encode(),
                ackCounter: incomingCounter,
                reliable: true,
                initiator: false
            ) {
                return [pkt]
            }

        case .statusReport:
            if let report = MatterStatusReport.decode(packet.payload),
               report.protocolCode == MatterSCStatusCode.closeSession.rawValue
            {
                sessionManager.removeSession(localID: localSessionID)
                subscriptions = subscriptions.filter { $0.value.sessionID != localSessionID }
            }

        default:
            break
        }

        return []
    }

    // MARK: - Interaction Model (Read, Write, Invoke, Subscribe, Chunked ReportData, TimedRequest)

    private func handleInteractionModel(
        packet: MatterPacket,
        session: MatterSecureSession,
        incomingCounter: UInt32,
        peer: PeerEndpoint
    ) async -> [Data] {
        let proto = packet.protocolHeader
        guard let op = MatterIMOpcode(rawValue: proto.opcode) else { return [] }

        switch op {
        case .statusResponse:
            // If a chunked ReportData exchange is waiting for StatusResponse(Success), send next chunk or SubscribeResponse
            if let pending = pendingChunks.removeValue(forKey: proto.exchangeID) {
                let status = (try? MatterTLVReader.decodeValue(packet.payload))?[0]?.uint8Value ?? 0
                if status != 0 {
                    return []
                }
                if pending.remainingItems.isEmpty {
                    // Priming complete for a subscription -> emit SubscribeResponse!
                    if let subID = pending.subscriptionID {
                        let respTLV = MatterTLVWriter.encode(.structure([
                            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(subID))),
                            MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(pending.maxIntervalSeconds))),
                            MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
                        ]))
                        if let pkt = encodeReply(
                            session: session,
                            exchangeID: proto.exchangeID,
                            protocolID: MatterProtocolID.interactionModel.rawValue,
                            opcode: MatterIMOpcode.subscribeResponse.rawValue,
                            payload: respTLV,
                            ackCounter: incomingCounter,
                            reliable: true,
                            initiator: false
                        ) {
                            return [pkt]
                        }
                    }
                    return []
                } else {
                    return sendNextReportChunk(
                        items: pending.remainingItems,
                        session: session,
                        exchangeID: proto.exchangeID,
                        ackCounter: incomingCounter,
                        subscriptionID: pending.subscriptionID,
                        maxIntervalSeconds: pending.maxIntervalSeconds,
                        peer: peer,
                        initiator: false
                    )
                }
            }
            if proto.exchangeFlags.contains(.reliable),
               let ack = encodeReply(
                session: session,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.secureChannel.rawValue,
                opcode: MatterSecureChannelOpcode.mrpStandaloneAck.rawValue,
                payload: Data(),
                ackCounter: incomingCounter,
                reliable: false,
                initiator: false
               )
            {
                return [ack]
            }
            return []

        case .readRequest:
            guard let req = try? MatterTLVReader.decodeValue(packet.payload) else { return [] }
            let filters = (req[0]?.elements ?? []).map { MatterAttributePathFilter.decode(from: $0.value) }
            let items = dataModel.readAttributes(filters: filters, accessingFabricIndex: session.fabricIndex)
            return sendNextReportChunk(
                items: items,
                session: session,
                exchangeID: proto.exchangeID,
                ackCounter: incomingCounter,
                subscriptionID: nil,
                maxIntervalSeconds: 0,
                peer: peer,
                initiator: false
            )

        case .subscribeRequest:
            guard let req = try? MatterTLVReader.decodeValue(packet.payload) else { return [] }
            let keepSubs = req[0]?.boolValue ?? true
            let maxInterval = max(10, min(req[2]?.uint16Value ?? 60, 300))
            let filters = (req[3]?.elements ?? []).map { MatterAttributePathFilter.decode(from: $0.value) }

            if !keepSubs {
                subscriptions = subscriptions.filter { $0.value.sessionID != session.localSessionID }
            }
            nextSubscriptionID &+= 1
            let subID = nextSubscriptionID
            subscriptions[subID] = ActiveSubscription(
                subscriptionID: subID,
                sessionID: session.localSessionID,
                peer: peer,
                filters: filters,
                maxIntervalSeconds: maxInterval,
                lastSentAt: Date()
            )
            let items = dataModel.readAttributes(filters: filters, accessingFabricIndex: session.fabricIndex)
            return sendNextReportChunk(
                items: items,
                session: session,
                exchangeID: proto.exchangeID,
                ackCounter: incomingCounter,
                subscriptionID: subID,
                maxIntervalSeconds: maxInterval,
                peer: peer,
                initiator: false
            )

        case .writeRequest:
            guard let req = try? MatterTLVReader.decodeValue(packet.payload) else { return [] }
            let suppressResponse = req[0]?.boolValue ?? false
            let writeReqs = req[2]?.elements ?? []
            var writeStatuses: [MatterTLVElement] = []
            var persisted = false

            for item in writeReqs {
                let pathTLV = item.value[1]
                let ep = pathTLV?[2]?.uint16Value ?? 0
                let cl = pathTLV?[3]?.uint32Value ?? 0
                let at = pathTLV?[4]?.uint32Value ?? 0
                let val = item.value[2] ?? .null

                let (st, changed) = dataModel.writeAttribute(
                    endpoint: ep,
                    cluster: cl,
                    attribute: at,
                    value: val,
                    accessingFabricIndex: session.fabricIndex
                )
                if changed { persisted = true }
                writeStatuses.append(MatterTLVElement(value: .structure([
                    MatterTLVElement(tag: .context(0), value: .list([
                        MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(ep))),
                        MatterTLVElement(tag: .context(3), value: .unsignedInt(UInt64(cl))),
                        MatterTLVElement(tag: .context(4), value: .unsignedInt(UInt64(at))),
                    ])),
                    MatterTLVElement(tag: .context(1), value: .structure([
                        MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(st.rawValue))),
                    ])),
                ])))
            }

            if persisted {
                try? await fabricStore.save(dataModel.nodeState)
            }
            if suppressResponse { return [] }

            let respTLV = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(0), value: .array(writeStatuses)),
                MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
            ]))
            if let pkt = encodeReply(
                session: session,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.interactionModel.rawValue,
                opcode: MatterIMOpcode.writeResponse.rawValue,
                payload: respTLV,
                ackCounter: incomingCounter,
                reliable: true,
                initiator: false
            ) {
                return [pkt]
            }

        case .invokeRequest:
            guard let req = try? MatterTLVReader.decodeValue(packet.payload) else { return [] }
            let suppressResponse = req[0]?.boolValue ?? false
            let invokeRequests = req[2]?.elements ?? []
            var invokeResponses: [MatterTLVElement] = []
            var anyFabricsChanged = false
            var anyCommissioningDone = false
            var rvcCommands: [MatterRVCCommand] = []

            for cmdData in invokeRequests {
                let path = cmdData.value[0]
                let ep = path?[0]?.uint16Value ?? 0
                let cl = path?[1]?.uint32Value ?? 0
                let cmdID = path?[2]?.uint32Value ?? 0
                let fields = cmdData.value[1] ?? .structure([])
                let cmdRef = cmdData.value[2]?.uint16Value
                log("IM Invoke ep=\(ep) cl=0x\(String(format: "%04X", cl)) cmd=0x\(String(format: "%02X", cmdID))")

                let res = dataModel.invokeCommand(
                    endpoint: ep,
                    cluster: cl,
                    commandID: cmdID,
                    fields: fields,
                    session: session
                )
                if res.fabricsChanged { anyFabricsChanged = true }
                if res.commissioningCompleted { anyCommissioningDone = true }
                if let rvcCmd = res.rvcCommand { rvcCommands.append(rvcCmd) }

                switch res.outcome {
                case .commandResponse(let respCmdID, let respFields):
                    var cmdRespEls: [MatterTLVElement] = [
                        MatterTLVElement(tag: .context(0), value: .list([
                            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(ep))),
                            MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(cl))),
                            MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(respCmdID))),
                        ])),
                        MatterTLVElement(tag: .context(1), value: respFields),
                    ]
                    if let cmdRef {
                        cmdRespEls.append(MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(cmdRef))))
                    }
                    invokeResponses.append(MatterTLVElement(value: .structure([
                        MatterTLVElement(tag: .context(0), value: .structure(cmdRespEls)),
                    ])))

                case .status(let code):
                    var statusEls: [MatterTLVElement] = [
                        MatterTLVElement(tag: .context(0), value: .list([
                            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(ep))),
                            MatterTLVElement(tag: .context(1), value: .unsignedInt(UInt64(cl))),
                            MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(cmdID))),
                        ])),
                        MatterTLVElement(tag: .context(1), value: .structure([
                            MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(code.rawValue))),
                        ])),
                    ]
                    if let cmdRef {
                        statusEls.append(MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(cmdRef))))
                    }
                    invokeResponses.append(MatterTLVElement(value: .structure([
                        MatterTLVElement(tag: .context(1), value: .structure(statusEls)),
                    ])))
                }
            }

            if anyFabricsChanged {
                try? await fabricStore.save(dataModel.nodeState)
                await refreshBonjourAdvertisements()
            }
            if anyCommissioningDone {
                log("CommissioningComplete succeeded! Operational fabrics: \(dataModel.nodeState.fabrics.count)")
            }

            for rvcCmd in rvcCommands {
                if let handler = commandHandler {
                    Task { await handler(rvcCmd) }
                }
            }
            if !rvcCommands.isEmpty {
                Task { await self.pushSubscriptionReports(changedEndpoints: [1]) }
            }

            if suppressResponse { return [] }

            let respTLV = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(0), value: .bool(false)), // SuppressResponse
                MatterTLVElement(tag: .context(1), value: .array(invokeResponses)),
                MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
            ]))
            if let pkt = encodeReply(
                session: session,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.interactionModel.rawValue,
                opcode: MatterIMOpcode.invokeResponse.rawValue,
                payload: respTLV,
                ackCounter: incomingCounter,
                reliable: true,
                initiator: false
            ) {
                return [pkt]
            }

        case .timedRequest:
            let okTLV = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(0)),
                MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
            ]))
            if let pkt = encodeReply(
                session: session,
                exchangeID: proto.exchangeID,
                protocolID: MatterProtocolID.interactionModel.rawValue,
                opcode: MatterIMOpcode.statusResponse.rawValue,
                payload: okTLV,
                ackCounter: incomingCounter,
                reliable: true,
                initiator: false
            ) {
                return [pkt]
            }

        default:
            break
        }

        return []
    }

    // MARK: - Chunked ReportData Builder & Live Subscription Push

    private func sendNextReportChunk(
        items: [(path: MatterConcreteAttributePath, value: MatterTLVValue)],
        session: MatterSecureSession,
        exchangeID: UInt16,
        ackCounter: UInt32?,
        subscriptionID: UInt32?,
        maxIntervalSeconds: UInt16,
        peer: PeerEndpoint,
        initiator: Bool
    ) -> [Data] {
        // Keep each UDP packet safely below IPv6 minimum MTU (1280 bytes) -> max ~920 bytes of TLV attributes
        let maxChunkBytes = 900
        var chunkElements: [MatterTLVElement] = []
        var estimatedBytes = 0
        var consumed = 0

        for item in items {
            let reportIB = MatterTLVElement(value: .structure([
                MatterTLVElement(tag: .context(1), value: .structure([
                    MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(dataModel.dataVersion))),
                    MatterTLVElement(tag: .context(1), value: .list([
                        MatterTLVElement(tag: .context(2), value: .unsignedInt(UInt64(item.path.endpoint))),
                        MatterTLVElement(tag: .context(3), value: .unsignedInt(UInt64(item.path.cluster))),
                        MatterTLVElement(tag: .context(4), value: .unsignedInt(UInt64(item.path.attribute))),
                    ])),
                    MatterTLVElement(tag: .context(2), value: item.value),
                ])),
            ]))
            let size = MatterTLVWriter.encode(reportIB).count
            if !chunkElements.isEmpty && (estimatedBytes + size > maxChunkBytes) {
                break
            }
            chunkElements.append(reportIB)
            estimatedBytes += size
            consumed += 1
        }

        let remaining = Array(items.dropFirst(consumed))
        let hasMoreChunks = !remaining.isEmpty
        // For Subscribe priming, we expect StatusResponse even on the final chunk so we can reply with SubscribeResponse
        let suppressResponse = !hasMoreChunks && (subscriptionID == nil)

        var reportFields: [MatterTLVElement] = []
        if let subID = subscriptionID {
            reportFields.append(MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(subID))))
        }
        reportFields.append(MatterTLVElement(tag: .context(1), value: .array(chunkElements)))
        if hasMoreChunks {
            reportFields.append(MatterTLVElement(tag: .context(3), value: .bool(true)))
        }
        if suppressResponse {
            reportFields.append(MatterTLVElement(tag: .context(4), value: .bool(true)))
        }
        reportFields.append(MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)))

        if hasMoreChunks || subscriptionID != nil {
            pendingChunks[exchangeID] = PendingChunkedReport(
                sessionID: session.localSessionID,
                exchangeID: exchangeID,
                subscriptionID: subscriptionID,
                remainingItems: remaining,
                maxIntervalSeconds: maxIntervalSeconds,
                peer: peer
            )
        }

        let payload = MatterTLVWriter.encode(.structure(reportFields))
        guard let pkt = encodeReply(
            session: session,
            exchangeID: exchangeID,
            protocolID: MatterProtocolID.interactionModel.rawValue,
            opcode: MatterIMOpcode.reportData.rawValue,
            payload: payload,
            ackCounter: ackCounter,
            reliable: true,
            initiator: initiator
        ) else {
            return []
        }
        return [pkt]
    }

    private func pushSubscriptionReports(changedEndpoints: Set<UInt16>) async {
        guard socketFD >= 0 else { return }
        let now = Date()
        for (subID, sub) in subscriptions {
            guard let session = sessionManager.session(forLocalID: sub.sessionID) else {
                subscriptions.removeValue(forKey: subID)
                continue
            }
            let items = dataModel
                .readAttributes(filters: sub.filters, accessingFabricIndex: session.fabricIndex)
                .filter { changedEndpoints.contains($0.path.endpoint) }
            guard !items.isEmpty else { continue }

            nextServerExchangeID &+= 1
            let packets = sendNextReportChunk(
                items: items,
                session: session,
                exchangeID: nextServerExchangeID,
                ackCounter: nil,
                subscriptionID: subID,
                maxIntervalSeconds: sub.maxIntervalSeconds,
                peer: sub.peer,
                initiator: true
            )
            for pkt in packets {
                sendDatagram(pkt, to: sub.peer)
            }
            subscriptions[subID]?.lastSentAt = now
        }
    }

    private func startSubscriptionKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { break }
                await self.sendKeepAliveReportsIfDue()
            }
        }
    }

    private func sendKeepAliveReportsIfDue() {
        guard socketFD >= 0 else { return }
        let now = Date()
        for (subID, sub) in subscriptions {
            let elapsed = now.timeIntervalSince(sub.lastSentAt)
            guard elapsed >= Double(max(10, sub.maxIntervalSeconds - 5)) else { continue }
            guard let session = sessionManager.session(forLocalID: sub.sessionID) else {
                subscriptions.removeValue(forKey: subID)
                continue
            }
            nextServerExchangeID &+= 1
            let keepAliveTLV = MatterTLVWriter.encode(.structure([
                MatterTLVElement(tag: .context(0), value: .unsignedInt(UInt64(subID))),
                MatterTLVElement(tag: .context(0xFF), value: .unsignedInt(12)),
            ]))
            if let pkt = encodeReply(
                session: session,
                exchangeID: nextServerExchangeID,
                protocolID: MatterProtocolID.interactionModel.rawValue,
                opcode: MatterIMOpcode.reportData.rawValue,
                payload: keepAliveTLV,
                ackCounter: nil,
                reliable: true,
                initiator: true
            ) {
                sendDatagram(pkt, to: sub.peer)
                subscriptions[subID]?.lastSentAt = now
            }
        }
    }

    private func encodeReply(
        session: MatterSecureSession?,
        unsecuredDestNodeID: UInt64? = nil,
        exchangeID: UInt16,
        protocolID: UInt16,
        opcode: UInt8,
        payload: Data,
        ackCounter: UInt32?,
        reliable: Bool,
        initiator: Bool
    ) -> Data? {
        let plainHeader: MatterPlainHeader
        let encKey: Data?
        let localNodeID: UInt64

        if let session {
            let ctr = sessionManager.nextTXCounter(forLocalSessionID: session.localSessionID)
            plainHeader = MatterPlainHeader(
                sessionID: session.peerSessionID,
                securityFlags: [],
                messageCounter: ctr
            )
            encKey = session.encryptKey
            localNodeID = session.localNodeID
        } else {
            let ctr = sessionManager.nextUnsecuredCounter()
            plainHeader = MatterPlainHeader(
                sessionID: 0,
                securityFlags: [],
                messageCounter: ctr,
                destNodeID: unsecuredDestNodeID
            )
            encKey = nil
            localNodeID = 0
        }

        var exchFlags: MatterExchangeFlags = []
        if initiator { exchFlags.insert(.initiator) }
        if reliable { exchFlags.insert(.reliable) }
        if ackCounter != nil { exchFlags.insert(.acknowledgement) }

        let protoHeader = MatterProtocolHeader(
            exchangeFlags: exchFlags,
            opcode: opcode,
            exchangeID: exchangeID,
            protocolID: protocolID,
            ackMessageCounter: ackCounter
        )

        return try? MatterPacket(
            plainHeader: plainHeader,
            protocolHeader: protoHeader,
            payload: payload
        ).encode(encryptionKey: encKey, localNodeID: localNodeID)
    }

    // MARK: - Dual-Stack IPv6/IPv4 UDP Socket

    private func openDualStackUDPSocket(preferredPort: UInt16) throws -> UInt16 {
        let fd = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var one: Int32 = 1
        var zero: Int32 = 0
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = preferredPort.bigEndian
        addr.sin6_addr = in6addr_any

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in6()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &boundLen)
            }
        }
        let actualPort = UInt16(bigEndian: boundAddr.sin6_port)

        self.socketFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainIncomingDatagrams(fd: fd)
        }
        source.resume()
        self.readSource = source
        return actualPort
    }

    private nonisolated func drainIncomingDatagrams(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var storage = sockaddr_storage()
            var storageLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &storageLen)
                }
            }
            if n <= 0 { break }
            let datagram = Data(buffer[0..<n])
            let peer = withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    PeerEndpoint(sockaddrPtr: saPtr, length: storageLen)
                }
            }
            Task { [weak self] in
                guard let self else { return }
                let replies = await self.handleInboundPacket(datagram, from: peer)
                for reply in replies {
                    await self.sendDatagram(reply, to: peer)
                }
            }
        }
    }

    private func sendDatagram(_ data: Data, to peer: PeerEndpoint) {
        guard socketFD >= 0, !peer.storage.isEmpty else { return }
        _ = data.withUnsafeBytes { dataPtr in
            peer.storage.withUnsafeBytes { addrPtr in
                guard let saPtr = addrPtr.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return -1 }
                return Darwin.sendto(
                    socketFD,
                    dataPtr.baseAddress,
                    data.count,
                    0,
                    saPtr,
                    socklen_t(peer.storage.count)
                )
            }
        }
    }

    // MARK: - Bonjour DNS-SD (`_matterc._udp` with subtypes + `_matter._tcp` with `_I` subtype)

    private func refreshBonjourAdvertisements() async {
        guard configuration.advertiseBonjour, let port = listeningPort else { return }
        let state = dataModel.nodeState
        let meta = configuration.metadata
        let operationalEntries = state.fabrics.map { fab in
            (
                instanceName: fab.operationalInstanceName,
                compressedFabricIDHex: fab.compressedFabricID.map { String(format: "%02X", $0) }.joined()
            )
        }

        await bonjourPublisher.publish(
            port: port,
            isCommissioned: state.isCommissioned,
            uniqueID: state.uniqueID,
            discriminator: state.discriminator,
            vendorID: meta.vendorID,
            productID: meta.productID,
            nodeLabel: meta.nodeLabel,
            operationalEntries: operationalEntries
        )
    }

    private func stopAllBonjour() async {
        await bonjourPublisher.stopAll()
    }

    private func log(_ msg: String) {
        logHandler?(msg)
    }
}

/// Publishes Matter DNS-SD services via macOS native `dnssd.DNSServiceRegister` so required
/// Matter subtypes (`_L<disc>`, `_S<short>`, `_CM`, `_V<vid>`, `_T<dt>`, and `_I<cfid>`) are advertised.
@MainActor
private final class MatterBonjourPublisher: Sendable {
    private var serviceRefs: [DNSServiceRef] = []

    nonisolated init() {}

    func publish(
        port: UInt16,
        isCommissioned: Bool,
        uniqueID: String,
        discriminator: UInt16,
        vendorID: UInt16,
        productID: UInt16,
        nodeLabel: String,
        operationalEntries: [(instanceName: String, compressedFabricIDHex: String)]
    ) {
        stopAll()

        if !isCommissioned {
            let instanceName = String(uniqueID.prefix(16)).uppercased()
            let shortDisc = (discriminator >> 8) & 0x0F
            let regType = "_matterc._udp,_L\(discriminator),_S\(shortDisc),_CM,_V\(vendorID),_T\(0x0074)"
            let txt: [(String, String)] = [
                ("VP", "\(vendorID)+\(productID)"),
                ("D", "\(discriminator)"),
                ("CM", "1"),
                ("DT", "\(0x0074)"),
                ("DN", nodeLabel),
                ("PH", "33"),
                ("PI", ""),
                ("SII", "500"),
                ("SAI", "300"),
                ("T", "0"),
            ]
            if let ref = registerService(name: instanceName, regType: regType, port: port, txtEntries: txt) {
                serviceRefs.append(ref)
            }
        }

        for entry in operationalEntries {
            let regType = "_matter._tcp,_I\(entry.compressedFabricIDHex)"
            let txt: [(String, String)] = [
                ("SII", "500"),
                ("SAI", "300"),
                ("T", "0"),
            ]
            if let ref = registerService(name: entry.instanceName, regType: regType, port: port, txtEntries: txt) {
                serviceRefs.append(ref)
            }
        }
    }

    func stopAll() {
        for ref in serviceRefs {
            DNSServiceRefDeallocate(ref)
        }
        serviceRefs.removeAll()
    }

    private func registerService(
        name: String,
        regType: String,
        port: UInt16,
        txtEntries: [(String, String)]
    ) -> DNSServiceRef? {
        var txtRecord = TXTRecordRef()
        TXTRecordCreate(&txtRecord, 0, nil)
        defer { TXTRecordDeallocate(&txtRecord) }

        for (key, value) in txtEntries {
            let valBytes = Array(value.utf8)
            _ = valBytes.withUnsafeBytes { rawBuf in
                TXTRecordSetValue(&txtRecord, key, UInt8(min(255, valBytes.count)), rawBuf.baseAddress)
            }
        }

        var sdRef: DNSServiceRef?
        let err = DNSServiceRegister(
            &sdRef,
            0,
            0, // all interfaces
            name,
            regType,
            "local.",
            nil,
            port.bigEndian,
            TXTRecordGetLength(&txtRecord),
            TXTRecordGetBytesPtr(&txtRecord),
            nil,
            nil
        )
        guard err == kDNSServiceErr_NoError, let sdRef else { return nil }
        return sdRef
    }
}
