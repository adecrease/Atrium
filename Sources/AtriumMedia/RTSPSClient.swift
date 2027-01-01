import CryptoKit
import Foundation
import Network
import OSLog
import Security
import os

/// Pure-Swift RFC 2326 RTSP / RTSPS (TLS) client built on `Network.framework`.
///
/// Connects over TCP or TLS (`NWProtocolTLS` with SHA-256 pinning or TOFU), negotiates
/// TCP-interleaved RTP for H.264 video and AAC/Opus audio, depacketizes incoming frames,
/// and feeds them directly into a `GOPRingBuffer`.
public final class RTSPSClient: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.atrium.Atrium", category: "rtsp")

    public let url: RTSPURL
    public let tlsPolicy: RTSPTLSPolicy
    public let ringBuffer: GOPRingBuffer

    private let queue: DispatchQueue
    private let stateLock = OSAllocatedUnfairLock(initialState: MutableState())

    private struct MutableState {
        var connection: NWConnection?
        var framer = RTSPStreamFramer()
        var nextCSeq: Int = 1
        var sessionID: String?
        var sessionTimeoutSeconds: Int = 60
        var pendingResponses: [Int: CheckedContinuation<RTSPResponse, Error>] = [:]
        var isStopped = false

        var observedFingerprint: String?
        var tlsError: MediaError?

        var videoChannel: UInt8?
        var audioChannel: UInt8?
        var videoDepacketizer: H264RTPDepacketizer?
        var audioDepacketizer: AudioRTPDepacketizer?
        var audioTrack: SDPMediaTrack?
        var trackConfig: MediaTrackConfig?
        var keepaliveTask: Task<Void, Never>?
    }

    public init(
        url: RTSPURL,
        tlsPolicy: RTSPTLSPolicy = .trustOnFirstUse,
        ringBuffer: GOPRingBuffer = GOPRingBuffer()
    ) {
        self.url = url
        self.tlsPolicy = tlsPolicy
        self.ringBuffer = ringBuffer
        self.queue = DispatchQueue(label: "dev.atrium.rtsp.\(UUID().uuidString.prefix(8))")
    }

    deinit {
        stop()
    }

    /// Leaf TLS certificate SHA-256 fingerprint observed during `rtsps://` handshake (lowercase hex).
    public var observedServerFingerprint: String? {
        stateLock.withLock { $0.observedFingerprint }
    }

    /// Current parsed track configuration (resolution, H.264 profile/level, SPS/PPS, audio codec).
    public var trackConfig: MediaTrackConfig? {
        stateLock.withLock { $0.trackConfig }
    }

    /// Connects to the RTSP/RTSPS server, completes `OPTIONS` -> `DESCRIBE` -> `SETUP` -> `PLAY`,
    /// starts the background keepalive loop, and returns the discovered `MediaTrackConfig`.
    @discardableResult
    public func start(timeoutSeconds: Double = 10.0) async throws -> MediaTrackConfig {
        try await establishConnection(timeoutSeconds: timeoutSeconds)

        // 1. OPTIONS (optional handshake warmup; some servers advertise supported methods here)
        _ = try? await sendRequest(method: "OPTIONS", uri: url.requestURI, timeoutSeconds: timeoutSeconds)

        // 2. DESCRIBE
        let describeResp = try await sendRequest(
            method: "DESCRIBE",
            uri: url.requestURI,
            extraHeaders: ["Accept": "application/sdp"],
            timeoutSeconds: timeoutSeconds
        )
        try validateOK(describeResp)

        guard let sdpText = describeResp.bodyString, !sdpText.isEmpty else {
            throw MediaError.rtspProtocolError("DESCRIBE response contained empty SDP body")
        }

        let sdp = SDPParser.parse(sdpText)
        guard let videoTrack = sdp.h264VideoTrack else {
            let found = sdp.tracks.map { "\($0.kind.rawValue):\($0.encodingName)" }.joined(separator: ", ")
            throw MediaError.unsupportedCodec("No H.264 track in SDP (found: \(found))")
        }

        let contentBase = describeResp.header("content-base") ?? describeResp.header("content-location")

        // 3. SETUP video track on interleaved channels 0-1
        let videoControl = videoTrack.control.map { url.resolveControl($0, contentBase: contentBase) } ?? url.requestURI
        let videoSetup = try await sendRequest(
            method: "SETUP",
            uri: videoControl,
            extraHeaders: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"],
            timeoutSeconds: timeoutSeconds
        )
        try validateOK(videoSetup)

        let videoInterleavedChannel = parseInterleavedRTPChannel(videoSetup.header("transport")) ?? 0
        if let sid = videoSetup.sessionID {
            stateLock.withLock {
                $0.sessionID = sid
                if let timeout = videoSetup.sessionTimeoutSeconds {
                    $0.sessionTimeoutSeconds = max(15, timeout)
                }
            }
        }

        let videoDepacketizer = H264RTPDepacketizer(
            timescale: UInt32(videoTrack.clockRate),
            initialSPS: videoTrack.sps,
            initialPPS: videoTrack.pps
        )

        // 4. Optional SETUP audio track on interleaved channels 2-3
        var audioInterleavedChannel: UInt8?
        var audioDepacketizer: AudioRTPDepacketizer?
        var configuredAudioTrack: SDPMediaTrack?

        if let audioTrack = sdp.audioTrack,
           let depack = AudioRTPDepacketizer(track: audioTrack)
        {
            let audioControl = audioTrack.control.map { url.resolveControl($0, contentBase: contentBase) } ?? url.requestURI
            if let audioSetup = try? await sendRequest(
                method: "SETUP",
                uri: audioControl,
                extraHeaders: ["Transport": "RTP/AVP/TCP;unicast;interleaved=2-3"],
                timeoutSeconds: timeoutSeconds
            ), audioSetup.statusCode == 200 {
                audioInterleavedChannel = parseInterleavedRTPChannel(audioSetup.header("transport")) ?? 2
                audioDepacketizer = depack
                configuredAudioTrack = audioTrack
                if let sid = audioSetup.sessionID {
                    stateLock.withLock {
                        if $0.sessionID == nil { $0.sessionID = sid }
                    }
                }
            }
        }

        let initialConfig = buildTrackConfig(
            sps: videoDepacketizer.latestSPS,
            pps: videoDepacketizer.latestPPS,
            spsInfo: videoDepacketizer.spsInfo,
            audioTrack: configuredAudioTrack,
            audioCodec: audioDepacketizer?.codec
        )

        let finalAudioChannel = audioInterleavedChannel
        let finalAudioDepacketizer = audioDepacketizer
        let finalAudioTrack = configuredAudioTrack

        stateLock.withLock {
            $0.videoChannel = videoInterleavedChannel
            $0.audioChannel = finalAudioChannel
            $0.videoDepacketizer = videoDepacketizer
            $0.audioDepacketizer = finalAudioDepacketizer
            $0.audioTrack = finalAudioTrack
            $0.trackConfig = initialConfig
        }

        await ringBuffer.updateTrackConfig(initialConfig)

        // 5. PLAY
        let playURI = sdp.sessionControl.map { url.resolveControl($0, contentBase: contentBase) } ?? (contentBase ?? url.requestURI)
        let playResp = try await sendRequest(
            method: "PLAY",
            uri: playURI,
            extraHeaders: ["Range": "npt=0.000-"],
            timeoutSeconds: timeoutSeconds
        )
        try validateOK(playResp)

        // 6. Start periodic GET_PARAMETER keepalive (half of session timeout)
        let keepaliveInterval = max(10, stateLock.withLock { $0.sessionTimeoutSeconds } / 2)
        let keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(keepaliveInterval))
                guard !Task.isCancelled, let self else { break }
                _ = try? await self.sendRequest(
                    method: "GET_PARAMETER",
                    uri: self.url.requestURI,
                    timeoutSeconds: 8
                )
            }
        }
        stateLock.withLock { $0.keepaliveTask = keepaliveTask }

        return initialConfig
    }

    /// Sends a graceful `TEARDOWN` (best-effort) and closes the underlying TCP/TLS connection.
    public func stopGracefully() async {
        let hasSession = stateLock.withLock { $0.sessionID != nil && !$0.isStopped }
        if hasSession {
            _ = try? await sendRequest(method: "TEARDOWN", uri: url.requestURI, timeoutSeconds: 2.0)
        }
        stop()
    }

    /// Immediately cancels the connection, keepalive task, and pending requests.
    public func stop() {
        let (conn, keepalive, pending) = stateLock.withLock { state -> (NWConnection?, Task<Void, Never>?, [CheckedContinuation<RTSPResponse, Error>]) in
            state.isStopped = true
            let conn = state.connection
            state.connection = nil
            let keepalive = state.keepaliveTask
            state.keepaliveTask = nil
            let pending = Array(state.pendingResponses.values)
            state.pendingResponses.removeAll()
            return (conn, keepalive, pending)
        }

        keepalive?.cancel()
        conn?.stateUpdateHandler = nil
        conn?.cancel()

        for cont in pending {
            cont.resume(throwing: MediaError.disconnected)
        }
    }

    // MARK: - Connection & TLS Setup

    private func establishConnection(timeoutSeconds: Double) async throws {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = Int(ceil(timeoutSeconds))

        let parameters: NWParameters
        if url.isTLS {
            let tlsOptions = NWProtocolTLS.Options()
            configureTLS(tlsOptions)
            parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcpOptions)
        }

        guard let nwPort = NWEndpoint.Port(rawValue: url.port) else {
            throw MediaError.invalidURL(url.requestURI)
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(url.host), port: nwPort)
        let connection = NWConnection(to: endpoint, using: parameters)

        stateLock.withLock {
            $0.isStopped = false
            $0.connection = connection
            $0.tlsError = nil
            $0.framer = RTSPStreamFramer()
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard shouldResume else { return }
                switch result {
                case .success: continuation.resume()
                case .failure(let error): continuation.resume(throwing: error)
                }
            }

            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    resumeOnce(.success(()))
                case .failed(let error):
                    let finalError: Error = self?.stateLock.withLock { $0.tlsError }
                        ?? MediaError.connectionFailed(error.localizedDescription)
                    resumeOnce(.failure(finalError))
                    self?.handleDisconnect(finalError)
                case .cancelled:
                    let finalError: Error = self?.stateLock.withLock { $0.tlsError } ?? MediaError.disconnected
                    resumeOnce(.failure(finalError))
                    self?.handleDisconnect(finalError)
                case .waiting(let error):
                    Self.logger.debug("RTSP connection waiting: \(error.localizedDescription, privacy: .public)")
                default:
                    break
                }
            }

            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                let alreadyDone = resumed.withLock { $0 }
                if !alreadyDone {
                    connection.cancel()
                    resumeOnce(.failure(MediaError.timeout("TLS/TCP connect")))
                }
            }
        }

        // Start continuous receive loop for RTSP responses + interleaved RTP packets.
        scheduleReceive(on: connection)
    }

    private func configureTLS(_ tlsOptions: NWProtocolTLS.Options) {
        let secOptions = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)

        switch tlsPolicy {
        case .system:
            return

        case .trustOnFirstUse, .pinnedSHA256:
            let policy = tlsPolicy
            sec_protocol_options_set_verify_block(
                secOptions,
                { [weak self] _, secTrust, completion in
                    let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                    guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                          let leaf = chain.first
                    else {
                        completion(false)
                        return
                    }
                    let derData = SecCertificateCopyData(leaf) as Data
                    let digest = SHA256.hash(data: derData)
                    let actualHex = digest.map { String(format: "%02x", $0) }.joined()

                    self?.stateLock.withLock { $0.observedFingerprint = actualHex }

                    switch policy {
                    case .trustOnFirstUse:
                        completion(true)
                    case .pinnedSHA256(let expected):
                        let normalizedExpected = expected
                            .replacingOccurrences(of: ":", with: "")
                            .replacingOccurrences(of: " ", with: "")
                            .lowercased()
                        if normalizedExpected == actualHex {
                            completion(true)
                        } else {
                            self?.stateLock.withLock {
                                $0.tlsError = .tlsPinMismatch(expected: normalizedExpected, actual: actualHex)
                            }
                            completion(false)
                        }
                    case .system:
                        completion(true)
                    }
                },
                queue
            )
        }
    }

    // MARK: - RTSP Request / Response Exchange

    private func sendRequest(
        method: String,
        uri: String,
        extraHeaders: [String: String] = [:],
        timeoutSeconds: Double
    ) async throws -> RTSPResponse {
        let (connection, cseq, sessionID) = stateLock.withLock { state -> (NWConnection?, Int, String?) in
            let seq = state.nextCSeq
            state.nextCSeq += 1
            return (state.connection, seq, state.sessionID)
        }

        guard let connection else {
            throw MediaError.disconnected
        }

        var lines = [
            "\(method) \(uri) RTSP/1.0",
            "CSeq: \(cseq)",
            "User-Agent: Atrium/0.1",
        ]
        if let sessionID {
            lines.append("Session: \(sessionID)")
        }
        if let user = url.username, let pass = url.password {
            let credentials = Data("\(user):\(pass)".utf8).base64EncodedString()
            lines.append("Authorization: Basic \(credentials)")
        }
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        lines.append("")
        lines.append("")

        let requestData = Data(lines.joined(separator: "\r\n").utf8)

        return try await withCheckedThrowingContinuation { continuation in
            stateLock.withLock { $0.pendingResponses[cseq] = continuation }

            connection.send(content: requestData, completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.completePending(cseq: cseq, result: .failure(MediaError.connectionFailed(error.localizedDescription)))
                }
            })

            queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.completePending(cseq: cseq, result: .failure(MediaError.timeout(method)))
            }
        }
    }

    private func completePending(cseq: Int, result: Result<RTSPResponse, Error>) {
        let continuation = stateLock.withLock { $0.pendingResponses.removeValue(forKey: cseq) }
        guard let continuation else { return }
        switch result {
        case .success(let response):
            continuation.resume(returning: response)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Receive Loop & RTP Routing

    private func scheduleReceive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let data = content, !data.isEmpty {
                self.processIncomingData(data)
            }

            if let error {
                self.handleDisconnect(MediaError.connectionFailed(error.localizedDescription))
                return
            }

            if isComplete {
                self.handleDisconnect(MediaError.disconnected)
                return
            }

            let shouldContinue = self.stateLock.withLock { !$0.isStopped && $0.connection === connection }
            if shouldContinue {
                self.scheduleReceive(on: connection)
            }
        }
    }

    private func processIncomingData(_ data: Data) {
        let events: [RTSPStreamEvent]
        do {
            events = try stateLock.withLock { try $0.framer.append(data) }
        } catch {
            Self.logger.warning("RTSP framer error: \(error.localizedDescription, privacy: .public)")
            handleDisconnect(error)
            stop()
            return
        }

        var producedUnits: [EncodedAccessUnit] = []
        var updatedConfig: MediaTrackConfig?

        for event in events {
            switch event {
            case .response(let response):
                if let cseq = response.cseq {
                    completePending(cseq: cseq, result: .success(response))
                } else {
                    // Fallback: complete lowest pending CSeq if server omitted CSeq header.
                    let lowest = stateLock.withLock { $0.pendingResponses.keys.min() }
                    if let lowest {
                        completePending(cseq: lowest, result: .success(response))
                    }
                }

            case .interleaved(let channel, let payload):
                guard let rtp = RTPPacket(parsing: payload) else { continue }
                let (units, cfg) = stateLock.withLock { state -> ([EncodedAccessUnit], MediaTrackConfig?) in
                    if channel == state.videoChannel, var depack = state.videoDepacketizer {
                        let previousSPS = depack.latestSPS
                        let previousPPS = depack.latestPPS
                        let units = depack.push(rtp)
                        state.videoDepacketizer = depack

                        var newConfig: MediaTrackConfig?
                        if depack.latestSPS != previousSPS || depack.latestPPS != previousPPS {
                            let cfg = Self.makeTrackConfig(
                                sps: depack.latestSPS,
                                pps: depack.latestPPS,
                                spsInfo: depack.spsInfo,
                                audioTrack: state.audioTrack,
                                audioCodec: state.audioDepacketizer?.codec
                            )
                            state.trackConfig = cfg
                            newConfig = cfg
                        }
                        return (units, newConfig)
                    } else if channel == state.audioChannel, var depack = state.audioDepacketizer {
                        let units = depack.push(rtp)
                        state.audioDepacketizer = depack
                        return (units, nil)
                    }
                    return ([], nil)
                }
                producedUnits.append(contentsOf: units)
                if let cfg {
                    updatedConfig = cfg
                }
            }
        }

        if !producedUnits.isEmpty || updatedConfig != nil {
            let unitsToPush = producedUnits
            let configToPush = updatedConfig
            let buffer = ringBuffer
            Task {
                if let configToPush {
                    await buffer.updateTrackConfig(configToPush)
                }
                for unit in unitsToPush {
                    await buffer.append(unit)
                }
            }
        }
    }

    private func handleDisconnect(_ error: Error) {
        let pending = stateLock.withLock { state -> [CheckedContinuation<RTSPResponse, Error>] in
            let list = Array(state.pendingResponses.values)
            state.pendingResponses.removeAll()
            return list
        }
        for cont in pending {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Helpers

    private func validateOK(_ response: RTSPResponse) throws {
        if response.statusCode == 401 {
            throw MediaError.authenticationRequired
        }
        guard (200..<300).contains(response.statusCode) else {
            throw MediaError.rtspStatusError(code: response.statusCode, reason: response.reasonPhrase)
        }
    }

    private func parseInterleavedRTPChannel(_ transportHeader: String?) -> UInt8? {
        guard let header = transportHeader else { return nil }
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed.hasPrefix("interleaved=") {
                let rangePart = trimmed.dropFirst("interleaved=".count)
                if let first = rangePart.split(separator: "-").first, let ch = UInt8(first) {
                    return ch
                }
            }
        }
        return nil
    }

    private func buildTrackConfig(
        sps: Data?,
        pps: Data?,
        spsInfo: H264SPSInfo?,
        audioTrack: SDPMediaTrack?,
        audioCodec: AudioCodec?
    ) -> MediaTrackConfig {
        Self.makeTrackConfig(
            sps: sps,
            pps: pps,
            spsInfo: spsInfo,
            audioTrack: audioTrack,
            audioCodec: audioCodec
        )
    }

    private static func makeTrackConfig(
        sps: Data?,
        pps: Data?,
        spsInfo: H264SPSInfo?,
        audioTrack: SDPMediaTrack?,
        audioCodec: AudioCodec?
    ) -> MediaTrackConfig {
        MediaTrackConfig(
            videoCodec: .h264,
            width: spsInfo?.width ?? 0,
            height: spsInfo?.height ?? 0,
            sps: sps,
            pps: pps,
            profileName: spsInfo?.profileName,
            levelString: spsInfo?.levelString,
            audioCodec: audioCodec,
            audioSampleRate: audioTrack?.clockRate,
            audioChannels: audioTrack?.channels,
            audioSpecificConfig: audioTrack?.audioSpecificConfig
        )
    }
}
