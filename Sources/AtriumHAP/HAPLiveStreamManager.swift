import Foundation
import Network
import OSLog
import AtriumMedia
import os

/// Destination RTP talkback endpoint returned by the camera system (e.g., UniFi Protect
/// `POST /v1/cameras/{id}/talkback-session` -> `rtp://<camera-ip>:7004`, `opus`, `24000 Hz`).
public struct HAPTalkbackTarget: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    public let codec: TalkbackAudioTranscoder.TargetCodec
    public let samplingRate: Int

    public init(
        host: String,
        port: UInt16,
        codec: TalkbackAudioTranscoder.TargetCodec = .opus,
        samplingRate: Int = 24_000
    ) {
        self.host = host
        self.port = port
        self.codec = codec
        self.samplingRate = samplingRate
    }
}

/// Manages concurrent Apple Home Live View SRTP sessions (and optional two-way talkback audio)
/// for a single camera, connecting `CameraRTPStreamManagement` TLV negotiations directly to
/// the camera's `GOPRingBuffer`.
public actor HAPLiveStreamManager {
    public typealias TalkbackProvider = @Sendable () async throws -> HAPTalkbackTarget

    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hap")

    private struct PendingSession {
        let sessionID: Data
        let slot: HAPCameraStreamSlot
        let request: HAPSetupEndpointsRequest
        let videoConnection: NWConnection
        let audioConnection: NWConnection
        let videoSSRC: UInt32
        let audioSSRC: UInt32
    }

    private struct ActiveSession {
        let sessionID: Data
        let slot: HAPCameraStreamSlot
        let videoConnection: NWConnection
        let audioConnection: NWConnection
        let streamTask: Task<Void, Never>
    }

    private let ringBuffer: GOPRingBuffer
    private let talkbackProvider: TalkbackProvider?
    private let onActiveStreamCountChanged: (@Sendable (Int) async -> Void)?
    private let queue = DispatchQueue(label: "dev.atrium.hap.srtp")
    private weak var server: HAPServer?

    private var pendingBySessionID: [Data: PendingSession] = [:]
    private var activeBySessionID: [Data: ActiveSession] = [:]
    private var isMicrophoneMuted = false
    private var isSpeakerMuted = false

    public init(
        ringBuffer: GOPRingBuffer,
        talkbackProvider: TalkbackProvider? = nil,
        onActiveStreamCountChanged: (@Sendable (Int) async -> Void)? = nil
    ) {
        self.ringBuffer = ringBuffer
        self.talkbackProvider = talkbackProvider
        self.onActiveStreamCountChanged = onActiveStreamCountChanged
    }

    /// Attaches all `CameraRTPStreamManagement` write handlers, `Microphone`, and optional `Speaker`
    /// mute handlers onto a `HAPServer`'s accessory database.
    public func attach(to server: HAPServer, handles: HAPCameraAccessoryHandles) async {
        self.server = server

        await server.database.setWriteHandler(for: handles.microphoneMuteID) { [weak self] _, value in
            if case .bool(let muted) = value {
                await self?.setMicrophoneMuted(muted)
            }
            return nil
        }

        if let speakerMuteID = handles.speakerMuteID {
            await server.database.setWriteHandler(for: speakerMuteID) { [weak self] _, value in
                if case .bool(let muted) = value {
                    await self?.setSpeakerMuted(muted)
                }
                return nil
            }
        }

        for slot in handles.streamSlots {
            await server.database.setWriteHandler(for: slot.setupEndpointsID) { [weak self] _, value in
                guard let self, case .data(let tlvData) = value else { return nil }
                return await self.handleSetupEndpoints(tlvData, slot: slot)
            }

            await server.database.setWriteHandler(for: slot.selectedRTPConfigID) { [weak self] _, value in
                guard let self, case .data(let tlvData) = value else { return nil }
                await self.handleSelectedRTPConfiguration(tlvData, slot: slot)
                return nil
            }
        }
    }

    public func setMicrophoneMuted(_ muted: Bool) {
        isMicrophoneMuted = muted
    }

    public func setSpeakerMuted(_ muted: Bool) {
        isSpeakerMuted = muted
    }

    public func stopAllStreams() async {
        for pending in pendingBySessionID.values {
            pending.videoConnection.cancel()
            pending.audioConnection.cancel()
        }
        pendingBySessionID.removeAll()

        let active = Array(activeBySessionID.values)
        activeBySessionID.removeAll()
        for session in active {
            session.streamTask.cancel()
            session.videoConnection.cancel()
            session.audioConnection.cancel()
            await updateSlotStatus(session.slot, status: .available)
        }
        if !active.isEmpty {
            await onActiveStreamCountChanged?(0)
        }
    }

    // MARK: - SetupEndpoints (UUID 118)

    private func handleSetupEndpoints(_ tlvData: Data, slot: HAPCameraStreamSlot) async -> HAPValue? {
        guard let req = try? HAPCameraTLV.decodeSetupEndpointsRequest(tlvData) else {
            Self.logger.warning("Failed to decode SetupEndpoints TLV on slot \(slot.slotIndex)")
            return nil
        }

        // Clean up any stale pending session with the same ID.
        if let existing = pendingBySessionID.removeValue(forKey: req.sessionID) {
            existing.videoConnection.cancel()
            existing.audioConnection.cancel()
        }

        do {
            let (videoConn, localVideoIP, localVideoPort) = try await openUDPConnection(
                host: req.controllerAddress.address,
                port: req.controllerAddress.videoPort
            )
            let (audioConn, _, localAudioPort) = try await openUDPConnection(
                host: req.controllerAddress.address,
                port: req.controllerAddress.audioPort
            )

            let videoSSRC = UInt32.random(in: 1...UInt32.max)
            let audioSSRC = UInt32.random(in: 1...UInt32.max)

            pendingBySessionID[req.sessionID] = PendingSession(
                sessionID: req.sessionID,
                slot: slot,
                request: req,
                videoConnection: videoConn,
                audioConnection: audioConn,
                videoSSRC: videoSSRC,
                audioSSRC: audioSSRC
            )

            let response = HAPSetupEndpointsResponse(
                sessionID: req.sessionID,
                status: 0x00,
                accessoryAddress: HAPStreamEndpointAddress(
                    ipVersion: localVideoIP.contains(":") ? 0x01 : 0x00,
                    address: localVideoIP,
                    videoPort: localVideoPort,
                    audioPort: localAudioPort
                ),
                videoSRTP: req.videoSRTP,
                audioSRTP: req.audioSRTP,
                videoSSRC: videoSSRC,
                audioSSRC: audioSSRC
            )

            Self.logger.info(
                "SetupEndpoints slot=\(slot.slotIndex) controller=\(req.controllerAddress.address, privacy: .public):\(req.controllerAddress.videoPort)/\(req.controllerAddress.audioPort) local=\(localVideoIP, privacy: .public):\(localVideoPort)/\(localAudioPort)"
            )

            return .data(HAPCameraTLV.encodeSetupEndpointsResponse(response))
        } catch {
            Self.logger.error("SetupEndpoints UDP open failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - SelectedRTPStreamConfiguration (UUID 117)

    private func handleSelectedRTPConfiguration(_ tlvData: Data, slot: HAPCameraStreamSlot) async {
        guard let selected = try? HAPCameraTLV.decodeSelectedRTPStreamConfiguration(tlvData) else {
            Self.logger.warning("Failed to decode SelectedRTPStreamConfiguration on slot \(slot.slotIndex)")
            return
        }

        switch selected.command {
        case .start:
            await startStream(selected: selected, slot: slot)
        case .end:
            await stopStream(sessionID: selected.sessionID, fallbackSlot: slot)
        case .suspend, .resume, .reconfigure:
            Self.logger.debug("Received stream command \(selected.command.rawValue) on slot \(slot.slotIndex)")
        }
    }

    private func startStream(selected: HAPSelectedRTPStreamConfiguration, slot: HAPCameraStreamSlot) async {
        guard let pending = pendingBySessionID.removeValue(forKey: selected.sessionID) else {
            Self.logger.warning("Start requested for unknown sessionID on slot \(slot.slotIndex)")
            return
        }

        // Stop any previous active session sharing the same ID.
        if let old = activeBySessionID.removeValue(forKey: selected.sessionID) {
            old.streamTask.cancel()
            old.videoConnection.cancel()
            old.audioConnection.cancel()
        }

        await updateSlotStatus(slot, status: .inUse)

        // Notify camera owner before subscribing so on-demand RTSPS ingest can connect immediately.
        await onActiveStreamCountChanged?(activeBySessionID.count + 1)

        let videoPT = selected.video?.payloadType ?? 99
        let videoMTU = Int(selected.video?.maxMTU ?? 1378)
        let audioPT = selected.audio?.payloadType ?? 110
        let audioCodecType = selected.audio?.codecType ?? 2
        let liveAudioCodec: LiveAudioOutputCodec = (audioCodecType == 3) ? .opus : .aacELD
        let targetAudioRate = selected.audio?.sampleRateHz ?? (liveAudioCodec == .opus ? 24_000 : 16_000)
        let targetAudioBitrate = UInt32(max(16, Int(selected.audio?.maxBitrateKbps ?? 24))) * 1000
        let rtcpInterval = Double(max(1.0, min(10.0, selected.video?.minRTCPInterval ?? 5.0)))

        let buffer = ringBuffer
        let tbProvider = talkbackProvider
        let udpQueue = queue
        let videoConn = pending.videoConnection
        let audioConn = pending.audioConnection
        let videoSRTPParams = pending.request.videoSRTP
        let audioSRTPParams = pending.request.audioSRTP
        let videoSSRC = pending.videoSSRC
        let audioSSRC = pending.audioSSRC
        let sessionID = pending.sessionID

        Self.logger.info(
            "Starting SRTP live stream slot=\(slot.slotIndex) videoPT=\(videoPT) mtu=\(videoMTU) audioCodec=\(liveAudioCodec == .opus ? "opus" : "aac-eld", privacy: .public) audioPT=\(audioPT) audioRate=\(Int(targetAudioRate))Hz"
        )

        let task = Task { [weak self] in
            let manager = self
            let talkbackRelay = tbProvider.map { provider in
                ReturnAudioRelay(
                    audioSRTPParams: audioSRTPParams,
                    expectedPayloadType: audioPT,
                    inputCodec: liveAudioCodec,
                    inputSampleRate: targetAudioRate,
                    queue: udpQueue,
                    provider: provider
                )
            }

            defer {
                Task {
                    await talkbackRelay?.stop()
                    await manager?.cleanupFinishedStream(sessionID: sessionID, slot: slot)
                }
            }

            guard var videoSRTP = try? SRTPContext(masterKey: videoSRTPParams.masterKey, masterSalt: videoSRTPParams.masterSalt),
                  var audioSRTP = try? SRTPContext(masterKey: audioSRTPParams.masterKey, masterSalt: audioSRTPParams.masterSalt)
            else {
                Self.logger.error("Invalid SRTP master key/salt length")
                return
            }

            var videoPacketizer = H264RTPPacketizer(payloadType: videoPT, ssrc: videoSSRC, mtu: videoMTU)
            let initialTrackConfig = await buffer.currentTrackConfig()
            let inputAudioRate = Double(initialTrackConfig?.audioSampleRate ?? 48_000)
            let inputAudioChannels = UInt32(initialTrackConfig?.audioChannels ?? 1)

            let audioTranscoder = try? AACELDTranscoder(
                outputCodec: liveAudioCodec,
                inputSampleRate: inputAudioRate,
                inputChannels: inputAudioChannels,
                outputSampleRate: targetAudioRate,
                outputBitrate: targetAudioBitrate,
                payloadType: audioPT,
                ssrc: audioSSRC
            )

            // Drain incoming controller RTCP Receiver Reports on video socket, and demux
            // SRTCP Receiver Reports + return SRTP talkback audio on the audio socket.
            let lastActivity = OSAllocatedUnfairLock(initialState: Date())
            Self.startRTCPReceiver(on: videoConn, lastActivity: lastActivity)
            Self.startAudioSocketReceiver(
                on: audioConn,
                lastActivity: lastActivity,
                expectedAudioPT: audioPT,
                onReturnSRTP: { packet in
                    guard let relay = talkbackRelay else { return }
                    Task {
                        let speakerMuted = await manager?.isSpeakerMuted ?? false
                        guard !speakerMuted else { return }
                        await relay.handleReturnSRTP(packet)
                    }
                }
            )

            let tsOffset = UInt32.random(in: 1...UInt32.max)
            var lastVideoRTPTimestamp: UInt32 = tsOffset
            var lastRTCPTime = Date.distantPast
            var sentFirstKeyframe = false
            var cachedTrackConfig = initialTrackConfig

            let (unitStream, prebufferCount) = await buffer.subscribeWithInitialCount(start: .latestKeyframe)
            var remainingPrebuffer = prebufferCount
            let pacePerCatchupVideoFrameUs: Int = prebufferCount > 90 ? 1_200 : 2_000

            for await unit in unitStream {
                if Task.isCancelled { break }
                let isCatchupUnit = remainingPrebuffer > 0
                if remainingPrebuffer > 0 {
                    remainingPrebuffer -= 1
                }

                // Tear down orphaned session if controller stops sending RTCP keepalives for > 45s.
                let idleSeconds = Date().timeIntervalSince(lastActivity.withLock { $0 })
                if idleSeconds > 45.0 {
                    Self.logger.info("Live stream idle for \(Int(idleSeconds))s (no controller RTCP); closing slot \(slot.slotIndex)")
                    break
                }

                switch unit.kind {
                case .video(let isKeyframe):
                    let isInitialKeyframe = !sentFirstKeyframe && isKeyframe
                    if !sentFirstKeyframe {
                        guard isKeyframe else { continue }
                        sentFirstKeyframe = true
                    }
                    if isKeyframe {
                        cachedTrackConfig = await buffer.currentTrackConfig() ?? cachedTrackConfig
                    }
                    let rtpPackets = videoPacketizer.packetize(
                        unit: unit,
                        sps: cachedTrackConfig?.sps,
                        pps: cachedTrackConfig?.pps,
                        timestampOffset: tsOffset
                    )
                    lastVideoRTPTimestamp = UInt32(truncatingIfNeeded: unit.pts) &+ tsOffset

                    for (pktIdx, rtp) in rtpPackets.enumerated() {
                        if let srtp = try? videoSRTP.protectRTP(rtp) {
                            videoConn.send(content: srtp, completion: .idempotent)
                        }
                        // Gently pace large initial IDR keyframe bursts so Wi-Fi/Home Hub UDP sockets
                        // don't drop packets from frame 1 and force a 5-second wait for the next IDR.
                        if isInitialKeyframe, pktIdx > 0, pktIdx % 8 == 0 {
                            try? await Task.sleep(for: .microseconds(500))
                        }
                    }

                    if isInitialKeyframe {
                        try? await Task.sleep(for: .milliseconds(4))
                    } else if isCatchupUnit {
                        try? await Task.sleep(for: .microseconds(pacePerCatchupVideoFrameUs))
                    }

                    // Periodic RTCP Sender Reports keep Apple Home's player healthy.
                    let now = Date()
                    if now.timeIntervalSince(lastRTCPTime) >= rtcpInterval {
                        lastRTCPTime = now
                        let videoSR = SRTPContext.makeRTCPSenderReport(
                            ssrc: videoSSRC,
                            rtpTimestamp: lastVideoRTPTimestamp,
                            packetCount: videoPacketizer.packetsSent,
                            octetCount: videoPacketizer.octetsSent,
                            date: now
                        )
                        if let srtcp = try? videoSRTP.protectRTCP(videoSR) {
                            videoConn.send(content: srtcp, completion: .idempotent)
                        }
                        if let transcoder = audioTranscoder {
                            let audioSR = SRTPContext.makeRTCPSenderReport(
                                ssrc: audioSSRC,
                                rtpTimestamp: transcoder.rtpTimestamp,
                                packetCount: transcoder.packetsSent,
                                octetCount: transcoder.octetsSent,
                                date: now
                            )
                            if let srtcp = try? audioSRTP.protectRTCP(audioSR) {
                                audioConn.send(content: srtcp, completion: .idempotent)
                            }
                        }
                    }

                case .audio:
                    // Skip stale catch-up audio so Apple Home's AVPlayer syncs cleanly at the live edge
                    // instead of receiving 4-5 seconds of audio packets in a single burst.
                    guard sentFirstKeyframe, !isCatchupUnit, let transcoder = audioTranscoder else { continue }
                    let muted = await self?.isMicrophoneMuted ?? false
                    guard !muted else { continue }
                    if let audioPackets = try? transcoder.transcodeToRTPPackets(aacLCFrame: unit.payload) {
                        for rtp in audioPackets {
                            if let srtp = try? audioSRTP.protectRTP(rtp) {
                                audioConn.send(content: srtp, completion: .idempotent)
                            }
                        }
                    }
                }
            }
        }

        activeBySessionID[sessionID] = ActiveSession(
            sessionID: sessionID,
            slot: slot,
            videoConnection: videoConn,
            audioConnection: audioConn,
            streamTask: task
        )
    }

    private func stopStream(sessionID: Data, fallbackSlot: HAPCameraStreamSlot) async {
        if let pending = pendingBySessionID.removeValue(forKey: sessionID) {
            pending.videoConnection.cancel()
            pending.audioConnection.cancel()
        }
        if let active = activeBySessionID.removeValue(forKey: sessionID) {
            Self.logger.info("Stopping live stream on slot \(active.slot.slotIndex)")
            active.streamTask.cancel()
            active.videoConnection.cancel()
            active.audioConnection.cancel()
            await updateSlotStatus(active.slot, status: .available)
            await onActiveStreamCountChanged?(activeBySessionID.count)
        } else {
            await updateSlotStatus(fallbackSlot, status: .available)
        }
    }

    private func cleanupFinishedStream(sessionID: Data, slot: HAPCameraStreamSlot) async {
        guard let active = activeBySessionID.removeValue(forKey: sessionID) else { return }
        active.videoConnection.cancel()
        active.audioConnection.cancel()
        await updateSlotStatus(slot, status: .available)
        await onActiveStreamCountChanged?(activeBySessionID.count)
    }

    private func updateSlotStatus(_ slot: HAPCameraStreamSlot, status: HAPStreamingStatus) async {
        let payload = HAPCameraTLV.encodeStreamingStatus(status)
        await server?.updateCharacteristic(slot.streamingStatusID, value: .data(payload))
    }

    // MARK: - UDP Helpers

    private func openUDPConnection(host: String, port: UInt16) async throws -> (NWConnection, String, UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw MediaError.invalidURL("\(host):\(port)")
        }
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finishOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                let should = done.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard should else { return }
                switch result {
                case .success: cont.resume()
                case .failure(let err): cont.resume(throwing: err)
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finishOnce(.success(()))
                case .failed(let err):
                    finishOnce(.failure(err))
                case .cancelled:
                    finishOnce(.failure(CancellationError()))
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }

        // Extract the exact local IP and ephemeral UDP port macOS routed to this controller.
        var localIP = "0.0.0.0"
        var localPort: UInt16 = 0
        if case .hostPort(let nwHost, let nwLocalPort) = conn.currentPath?.localEndpoint {
            localPort = nwLocalPort.rawValue
            localIP = Self.cleanHostString(nwHost)
        }

        return (conn, localIP, localPort)
    }

    private static func cleanHostString(_ host: NWEndpoint.Host) -> String {
        let raw = "\(host)"
        // Strip IPv6 scope ID suffix (e.g. "fe80::1%en0" -> "fe80::1")
        if let pct = raw.firstIndex(of: "%") {
            return String(raw[..<pct])
        }
        return raw
    }

    private static func startRTCPReceiver(on connection: NWConnection, lastActivity: OSAllocatedUnfairLock<Date>) {
        connection.receiveMessage { content, _, _, error in
            if let content, !content.isEmpty {
                lastActivity.withLock { $0 = Date() }
            }
            if error == nil {
                Self.startRTCPReceiver(on: connection, lastActivity: lastActivity)
            }
        }
    }

    /// Demultiplexes incoming UDP datagrams on the Audio port per RFC 5761:
    /// RTCP packets (`b1` in `200...204`) refresh keepalive liveness; SRTP return audio packets
    /// matching `expectedAudioPT` are forwarded to the talkback relay.
    private static func startAudioSocketReceiver(
        on connection: NWConnection,
        lastActivity: OSAllocatedUnfairLock<Date>,
        expectedAudioPT: UInt8,
        onReturnSRTP: @escaping @Sendable (Data) -> Void
    ) {
        connection.receiveMessage { content, _, _, error in
            if let content, content.count >= 12 {
                lastActivity.withLock { $0 = Date() }
                let b1 = content[content.startIndex + 1]
                let isRTCP = (b1 >= 200 && b1 <= 204)
                let pt = b1 & 0x7F
                if !isRTCP && pt == expectedAudioPT {
                    onReturnSRTP(content)
                }
            }
            if error == nil {
                Self.startAudioSocketReceiver(
                    on: connection,
                    lastActivity: lastActivity,
                    expectedAudioPT: expectedAudioPT,
                    onReturnSRTP: onReturnSRTP
                )
            }
        }
    }
}

/// Lazily opens a UniFi Protect talkback UDP stream when Apple Home starts sending return
/// SRTP audio (user taps Talk), decrypts + forwards Opus RTP packets to `<camera-ip>:7004`,
/// and tears down automatically after 3 seconds of silence.
private actor ReturnAudioRelay {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hap")

    private let audioSRTPParams: HAPSRTPParameters
    private let expectedPayloadType: UInt8
    private let inputCodec: LiveAudioOutputCodec
    private let inputSampleRate: Double
    private let queue: DispatchQueue
    private let provider: HAPLiveStreamManager.TalkbackProvider

    private var srtpReceiver: SRTPContext?
    private var transcoder: TalkbackAudioTranscoder?
    private var outboundUDP: NWConnection?
    private var isOpening = false
    private var lastPacketAt: Date = .distantPast
    private var idleTimerTask: Task<Void, Never>?

    init(
        audioSRTPParams: HAPSRTPParameters,
        expectedPayloadType: UInt8,
        inputCodec: LiveAudioOutputCodec,
        inputSampleRate: Double,
        queue: DispatchQueue,
        provider: @escaping HAPLiveStreamManager.TalkbackProvider
    ) {
        self.audioSRTPParams = audioSRTPParams
        self.expectedPayloadType = expectedPayloadType
        self.inputCodec = inputCodec
        self.inputSampleRate = inputSampleRate
        self.queue = queue
        self.provider = provider
    }

    func handleReturnSRTP(_ srtpPacket: Data) async {
        lastPacketAt = Date()

        if outboundUDP == nil {
            guard !isOpening else { return }
            isOpening = true
            defer { isOpening = false }
            await openTalkbackTarget()
        }

        guard let udp = outboundUDP,
              var srtp = srtpReceiver,
              let transcoder
        else {
            return
        }

        do {
            let plainRTP = try srtp.unprotectRTP(srtpPacket)
            srtpReceiver = srtp
            guard let rtp = RTPPacket(parsing: plainRTP),
                  rtp.payloadType == expectedPayloadType
            else {
                return
            }

            let outboundPackets = transcoder.processInboundRTP(rtp)
            for pkt in outboundPackets {
                udp.send(content: pkt, completion: .idempotent)
            }
        } catch {
            Self.logger.debug("Return audio SRTP unprotect failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        idleTimerTask?.cancel()
        idleTimerTask = nil
        outboundUDP?.cancel()
        outboundUDP = nil
        transcoder = nil
        srtpReceiver = nil
    }

    private func openTalkbackTarget() async {
        do {
            let target = try await provider()
            guard let nwPort = NWEndpoint.Port(rawValue: target.port) else { return }

            let receiver = try SRTPContext(
                masterKey: audioSRTPParams.masterKey,
                masterSalt: audioSRTPParams.masterSalt
            )
            let xcoder = try TalkbackAudioTranscoder(
                inputCodec: inputCodec,
                inputSampleRate: inputSampleRate,
                targetCodec: target.codec,
                targetSampleRate: Double(target.samplingRate),
                targetPayloadType: 97
            )

            let udp = NWConnection(host: NWEndpoint.Host(target.host), port: nwPort, using: .udp)
            udp.start(queue: queue)

            self.srtpReceiver = receiver
            self.transcoder = xcoder
            self.outboundUDP = udp

            Self.logger.info(
                "Opened two-way talkback -> rtp://\(target.host, privacy: .public):\(target.port) (\(target.codec.rawValue, privacy: .public) \(target.samplingRate)Hz)"
            )

            idleTimerTask?.cancel()
            idleTimerTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { break }
                    if await self.shouldCloseForSilence() {
                        Self.logger.info("Talkback silent for >3s; closing camera speaker session")
                        await self.stop()
                        break
                    }
                }
            }
        } catch {
            Self.logger.warning("Failed to open Protect talkback session: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func shouldCloseForSilence() -> Bool {
        outboundUDP != nil && Date().timeIntervalSince(lastPacketAt) > 3.0
    }
}
