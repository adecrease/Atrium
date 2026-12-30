import Foundation
import OSLog
import AtriumMedia

/// Orchestrates HomeKit Secure Video (HKSV) recording sessions over HomeKit Data Stream (HDS),
/// muxing compressed H.264 + AAC-LC GOPs directly from `GOPRingBuffer` into Fragmented MP4
/// (`mediaInitialization` + `mediaFragment` packets) with zero transcoding.
public actor HKSVRecordingController: HDSDataSendDelegate {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "hksv")

    private struct ActiveRecording {
        let streamID: Int64
        let connection: HDSConnection
        let task: Task<Void, Never>
    }

    private let ringBuffer: GOPRingBuffer
    private let hdsServer: HDSServer

    private var recordingActive = false
    private var recordingAudioActive = true
    private var selectedConfig: HKSVSelectedRecordingConfiguration?
    private var activeStreams: [Int64: ActiveRecording] = [:]

    public init(ringBuffer: GOPRingBuffer) {
        self.ringBuffer = ringBuffer
        self.hdsServer = HDSServer()
    }

    /// Attaches HKSV characteristic write handlers (`SetupDataStreamTransport`,
    /// `SelectedCameraRecordingConfiguration`, `Active`, `RecordingAudioActive`) onto a `HAPServer`.
    public func attach(to server: HAPServer, handles: HAPCameraAccessoryHandles) async {
        hdsServer.delegate = self

        guard let hksv = handles.hksv else { return }

        await server.database.setSessionWriteHandler(for: hksv.setupDataStreamTransportID) { [weak self] _, value, session in
            guard let self,
                  case .data(let tlvData) = value,
                  let session
            else {
                return nil
            }
            return await self.handleSetupDataStreamTransport(tlvData, session: session)
        }

        await server.database.setWriteHandler(for: hksv.selectedRecordingConfigID) { [weak self] _, value in
            guard let self, case .data(let tlvData) = value else { return nil }
            await self.handleSelectedRecordingConfiguration(tlvData)
            return nil
        }

        await server.database.setWriteHandler(for: hksv.recordingActiveID) { [weak self] _, value in
            if case .int(let flag) = value {
                await self?.setRecordingActive(flag != 0)
            }
            return nil
        }

        await server.database.setWriteHandler(for: hksv.recordingAudioActiveID) { [weak self] _, value in
            if case .int(let flag) = value {
                await self?.setRecordingAudioActive(flag != 0)
            }
            return nil
        }
    }

    public func stop() async {
        let streams = Array(activeStreams.values)
        activeStreams.removeAll()
        for s in streams {
            s.task.cancel()
        }
        hdsServer.stop()
    }

    private func setRecordingActive(_ active: Bool) {
        recordingActive = active
        Self.logger.info("HKSV CameraRecordingManagement.Active -> \(active)")
    }

    private func setRecordingAudioActive(_ active: Bool) {
        recordingAudioActive = active
        Self.logger.info("HKSV RecordingAudioActive -> \(active)")
    }

    private func handleSelectedRecordingConfiguration(_ data: Data) {
        if let parsed = try? HKSVRecordingTLV.decodeSelectedCameraRecordingConfiguration(data) {
            selectedConfig = parsed
            Self.logger.info(
                "HKSV SelectedCameraRecordingConfiguration: \(parsed.videoWidth)x\(parsed.videoHeight)@\(parsed.videoFrameRate)fps prebuffer=\(parsed.prebufferLengthMs)ms fragment=\(parsed.fragmentLengthMs)ms audio=\(parsed.audioEnabled)"
            )
        }
    }

    private func handleSetupDataStreamTransport(_ tlvData: Data, session: HAPVerifiedSession) async -> HAPValue? {
        guard let req = try? HKSVRecordingTLV.decodeSetupDataStreamRequest(tlvData),
              req.sessionCommand == 0x00,
              req.transportType == 0x00
        else {
            Self.logger.warning("Invalid SetupDataStreamTransport request")
            return nil
        }

        do {
            let (port, accessorySalt) = try await hdsServer.prepareSession(
                hapSharedSecret: session.sharedSecret,
                controllerKeySalt: req.controllerKeySalt
            )
            Self.logger.info("Prepared HDS session for controller \(session.controllerID, privacy: .public) on TCP port \(port)")
            let resp = HAPSetupDataStreamResponse(status: 0x00, tcpPort: port, accessoryKeySalt: accessorySalt)
            return .data(HKSVRecordingTLV.encodeSetupDataStreamResponse(resp))
        } catch {
            Self.logger.error("Failed to prepare HDS session: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - HDSDataSendDelegate

    public func hdsDidOpenDataSend(streamID: Int64, reason: String, on connection: HDSConnection) async -> Bool {
        guard let trackConfig = await ringBuffer.currentTrackConfig(),
              trackConfig.sps != nil,
              trackConfig.pps != nil
        else {
            Self.logger.warning("Rejecting HKSV dataSend.open (streamId=\(streamID)): track SPS/PPS not ready")
            return false
        }

        // Cancel any duplicate stream with the same ID.
        if let existing = activeStreams.removeValue(forKey: streamID) {
            existing.task.cancel()
        }

        let includeAudio = recordingAudioActive && (selectedConfig?.audioEnabled ?? true)
        let buffer = ringBuffer
        let fps = Int(selectedConfig?.videoFrameRate ?? 30)

        Self.logger.info("Opening HKSV recording streamId=\(streamID) reason=\(reason, privacy: .public) audio=\(includeAudio)")

        let task = Task { [weak self] in
            let controller = self
            defer {
                Task { await controller?.removeActiveStream(streamID: streamID) }
            }

            var muxer = FMP4Muxer(
                trackConfig: trackConfig,
                videoTimescale: 90_000,
                defaultFPS: fps,
                includeAudio: includeAudio
            )

            do {
                // 1. Send mediaInitialization segment (ftyp + moov) as dataSequenceNumber = 1
                let initSegment = try muxer.makeInitSegment()
                try await connection.sendDataSendSegment(
                    streamID: streamID,
                    dataSequenceNumber: 1,
                    packetType: .mediaInitialization,
                    payload: initSegment
                )
                Self.logger.debug("Sent HKSV init segment (\(initSegment.count) bytes) on streamId=\(streamID)")

                // 2. Stream GOP-aligned fMP4 media fragments starting from the full prebuffer!
                var nextDataSeq: Int64 = 2
                var pendingVideo: [EncodedAccessUnit] = []
                var pendingAudio: [EncodedAccessUnit] = []
                let maxFragments = 20 // ~80s safety cap per single clip

                let unitStream = await buffer.subscribe(start: .fullPrebuffer)
                for await unit in unitStream {
                    if Task.isCancelled { break }

                    switch unit.kind {
                    case .video(let isKeyframe):
                        if isKeyframe && !pendingVideo.isEmpty {
                            let fragment = try muxer.makeMediaFragment(
                                videoUnits: pendingVideo,
                                audioUnits: pendingAudio
                            )
                            try await connection.sendDataSendSegment(
                                streamID: streamID,
                                dataSequenceNumber: nextDataSeq,
                                packetType: .mediaFragment,
                                payload: fragment
                            )
                            Self.logger.debug(
                                "Sent HKSV fragment #\(nextDataSeq - 1) (\(fragment.count) bytes, \(pendingVideo.count)v/\(pendingAudio.count)a) on streamId=\(streamID)"
                            )
                            nextDataSeq += 1
                            pendingVideo.removeAll(keepingCapacity: true)
                            pendingAudio.removeAll(keepingCapacity: true)

                            if nextDataSeq - 2 >= maxFragments {
                                break
                            }
                        }
                        if isKeyframe || !pendingVideo.isEmpty {
                            pendingVideo.append(unit)
                        }

                    case .audio:
                        if includeAudio && !pendingVideo.isEmpty {
                            pendingAudio.append(unit)
                        }
                    }

                    if nextDataSeq - 2 >= maxFragments {
                        await connection.sendDataSendClose(streamID: streamID, reason: 0)
                        break
                    }
                }
            } catch {
                if !Task.isCancelled {
                    Self.logger.warning("HKSV recording streamId=\(streamID) stopped: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        activeStreams[streamID] = ActiveRecording(streamID: streamID, connection: connection, task: task)
        return true
    }

    public func hdsDidReceiveAck(streamID: Int64, endOfStream: Bool, on connection: HDSConnection) async {
        Self.logger.debug("HKSV dataSend.ack streamId=\(streamID) endOfStream=\(endOfStream)")
        if endOfStream {
            if let active = activeStreams.removeValue(forKey: streamID) {
                active.task.cancel()
            }
            await connection.sendDataSendClose(streamID: streamID, reason: 0)
        }
    }

    public func hdsDidCloseDataSend(streamID: Int64, reason: Int64, on connection: HDSConnection) async {
        Self.logger.info("HKSV dataSend.close streamId=\(streamID) reason=\(reason)")
        if let active = activeStreams.removeValue(forKey: streamID) {
            active.task.cancel()
        }
    }

    private func removeActiveStream(streamID: Int64) {
        activeStreams.removeValue(forKey: streamID)
    }
}
