import Foundation

/// Live health and buffering metrics for a camera's compressed in-memory GOP ring buffer.
public struct GOPRingBufferStats: Sendable, Equatable {
    public let gopCount: Int
    public let bufferedDurationSeconds: Double
    public let bufferedBytes: Int
    public let totalVideoFrames: UInt64
    public let totalKeyframes: UInt64
    public let totalAudioFrames: UInt64
    public let measuredFPS: Double
    public let keyframeIntervalSeconds: Double
    public let measuredBitrateKbps: Double

    public init(
        gopCount: Int,
        bufferedDurationSeconds: Double,
        bufferedBytes: Int,
        totalVideoFrames: UInt64,
        totalKeyframes: UInt64,
        totalAudioFrames: UInt64,
        measuredFPS: Double,
        keyframeIntervalSeconds: Double,
        measuredBitrateKbps: Double
    ) {
        self.gopCount = gopCount
        self.bufferedDurationSeconds = bufferedDurationSeconds
        self.bufferedBytes = bufferedBytes
        self.totalVideoFrames = totalVideoFrames
        self.totalKeyframes = totalKeyframes
        self.totalAudioFrames = totalAudioFrames
        self.measuredFPS = measuredFPS
        self.keyframeIntervalSeconds = keyframeIntervalSeconds
        self.measuredBitrateKbps = measuredBitrateKbps
    }
}

/// Start policy when attaching a new reader (e.g., Live View vs. HKSV) to a `GOPRingBuffer`.
public enum GOPSubscriptionStart: Sendable, Equatable {
    /// Deliver the full retained GOP prebuffer (4–8s) before live frames — ideal for HKSV recording.
    case fullPrebuffer
    /// Deliver only the most recent GOP (starting on the latest IDR keyframe) — ideal for fast Live View.
    case latestKeyframe
    /// Deliver only future frames arriving after subscription.
    case liveOnly
}

/// Actor-isolated compressed GOP ring buffer that retains ~4–8 seconds of raw H.264 + audio
/// access units in RAM with zero video decoding and multi-subscriber fan-out.
public actor GOPRingBuffer {
    private struct GOP {
        let startPTSSeconds: Double
        var endPTSSeconds: Double
        var units: [EncodedAccessUnit]
        var byteCount: Int

        var durationSeconds: Double {
            max(0, endPTSSeconds - startPTSSeconds)
        }
    }

    public let maxDurationSeconds: Double
    public let maxBytes: Int

    private var gops: [GOP] = []
    private var totalBufferedBytes: Int = 0
    private var trackConfig: MediaTrackConfig?

    // Lifetime telemetry counters
    private var totalVideoFrames: UInt64 = 0
    private var totalKeyframes: UInt64 = 0
    private var totalAudioFrames: UInt64 = 0
    private var totalMediaBytes: UInt64 = 0
    private var firstVideoPTS: Double?
    private var lastVideoPTS: Double?
    private var lastKeyframeReceivedAt: Date?
    private var keyframeTimestamps: [Double] = []

    // Active live subscribers
    private var subscribers: [UUID: AsyncStream<EncodedAccessUnit>.Continuation] = [:]

    public init(maxDurationSeconds: Double = 8.0, maxBytes: Int = 24 * 1024 * 1024) {
        self.maxDurationSeconds = max(1.0, maxDurationSeconds)
        self.maxBytes = max(1 * 1024 * 1024, maxBytes)
    }

    /// Updates the current track configuration (SPS/PPS, dimensions, audio codec).
    public func updateTrackConfig(_ config: MediaTrackConfig) {
        self.trackConfig = config
    }

    public func currentTrackConfig() -> MediaTrackConfig? {
        trackConfig
    }

    /// Appends one compressed video or audio access unit into the ring buffer and fans it out
    /// to all active subscribers.
    public func append(_ unit: EncodedAccessUnit) {
        let byteSize = unit.payload.count
        totalMediaBytes += UInt64(byteSize)

        switch unit.kind {
        case .video(let isKeyframe):
            totalVideoFrames += 1
            let ptsSec = unit.ptsSeconds
            if firstVideoPTS == nil {
                firstVideoPTS = ptsSec
            }
            lastVideoPTS = ptsSec

            if isKeyframe {
                totalKeyframes += 1
                lastKeyframeReceivedAt = Date()
                keyframeTimestamps.append(ptsSec)
                if keyframeTimestamps.count > 16 {
                    keyframeTimestamps.removeFirst()
                }
                gops.append(
                    GOP(
                        startPTSSeconds: ptsSec,
                        endPTSSeconds: ptsSec,
                        units: [unit],
                        byteCount: byteSize
                    )
                )
                totalBufferedBytes += byteSize
                evictIfNeeded()
            } else if !gops.isEmpty {
                let lastIdx = gops.count - 1
                gops[lastIdx].units.append(unit)
                gops[lastIdx].endPTSSeconds = max(gops[lastIdx].endPTSSeconds, ptsSec)
                gops[lastIdx].byteCount += byteSize
                totalBufferedBytes += byteSize
                evictIfNeeded()
            } else {
                // Drop leading P-frames before the very first IDR keyframe so every buffered GOP is decodable.
                return
            }

        case .audio:
            totalAudioFrames += 1
            if !gops.isEmpty {
                let lastIdx = gops.count - 1
                gops[lastIdx].units.append(unit)
                gops[lastIdx].byteCount += byteSize
                totalBufferedBytes += byteSize
                evictIfNeeded()
            }
        }

        for continuation in subscribers.values {
            continuation.yield(unit)
        }
    }

    /// Returns the most recent IDR keyframe together with the active track config (SPS/PPS) and arrival timestamp.
    public func latestKeyframe() -> (track: MediaTrackConfig, keyframe: EncodedAccessUnit, receivedAt: Date)? {
        guard let track = trackConfig,
              let receivedAt = lastKeyframeReceivedAt,
              let latestUnit = gops.last?.units.first,
              latestUnit.isVideoKeyframe
        else {
            return nil
        }
        return (track, latestUnit, receivedAt)
    }

    /// Returns a snapshot of currently buffered access units starting from a keyframe boundary.
    public func snapshot(start: GOPSubscriptionStart = .fullPrebuffer) -> [EncodedAccessUnit] {
        switch start {
        case .liveOnly:
            return []
        case .latestKeyframe:
            return gops.last?.units ?? []
        case .fullPrebuffer:
            return gops.flatMap(\.units)
        }
    }

    /// Subscribes to buffered + live access units with automatic cleanup on cancellation.
    public func subscribe(start: GOPSubscriptionStart = .latestKeyframe) -> AsyncStream<EncodedAccessUnit> {
        subscribeWithInitialCount(start: start).stream
    }

    /// Atomically snapshots the initial prebuffer and attaches a live subscriber, returning both
    /// the stream and the exact number of initial prebuffered units (so Live View can pace catch-up
    /// without bursting hundreds of UDP packets instantaneously over Wi-Fi/cellular).
    public func subscribeWithInitialCount(
        start: GOPSubscriptionStart = .latestKeyframe
    ) -> (stream: AsyncStream<EncodedAccessUnit>, prebufferCount: Int) {
        let id = UUID()
        let prebuffer = snapshot(start: start)

        let stream = AsyncStream<EncodedAccessUnit>(bufferingPolicy: .bufferingNewest(512)) { continuation in
            for unit in prebuffer {
                continuation.yield(unit)
            }
            self.subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
        return (stream, prebuffer.count)
    }

    /// Finishes all active subscriber streams (called on RTSP disconnect/shutdown).
    public func finishAllSubscribers() {
        let active = subscribers.values
        subscribers.removeAll()
        for continuation in active {
            continuation.finish()
        }
    }

    /// Returns live buffer telemetry (FPS, keyframe interval, bitrate, buffered depth).
    public func stats() -> GOPRingBufferStats {
        let bufferedDuration: Double
        if let first = gops.first, let last = gops.last {
            bufferedDuration = max(0, last.endPTSSeconds - first.startPTSSeconds)
        } else {
            bufferedDuration = 0
        }

        let elapsedVideo: Double
        if let first = firstVideoPTS, let last = lastVideoPTS, last > first {
            elapsedVideo = last - first
        } else {
            elapsedVideo = 0
        }

        let fps = (elapsedVideo > 0 && totalVideoFrames > 1)
            ? Double(totalVideoFrames - 1) / elapsedVideo
            : 0

        let bitrateKbps = elapsedVideo > 0
            ? (Double(totalMediaBytes) * 8.0 / 1000.0) / elapsedVideo
            : 0

        let keyframeInterval: Double
        if keyframeTimestamps.count >= 2 {
            var intervals: [Double] = []
            for i in 1..<keyframeTimestamps.count {
                let delta = keyframeTimestamps[i] - keyframeTimestamps[i - 1]
                if delta > 0 { intervals.append(delta) }
            }
            keyframeInterval = intervals.isEmpty ? 0 : intervals.reduce(0, +) / Double(intervals.count)
        } else {
            keyframeInterval = 0
        }

        return GOPRingBufferStats(
            gopCount: gops.count,
            bufferedDurationSeconds: bufferedDuration,
            bufferedBytes: totalBufferedBytes,
            totalVideoFrames: totalVideoFrames,
            totalKeyframes: totalKeyframes,
            totalAudioFrames: totalAudioFrames,
            measuredFPS: fps,
            keyframeIntervalSeconds: keyframeInterval,
            measuredBitrateKbps: bitrateKbps
        )
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func evictIfNeeded() {
        // Always retain at least the active (latest) GOP so prebuffer never empties mid-GOP.
        while gops.count > 1 {
            let span = max(0, (gops.last?.endPTSSeconds ?? 0) - (gops.first?.startPTSSeconds ?? 0))
            let exceedsDuration = gops.count > 2 && span > maxDurationSeconds
            let exceedsBytes = totalBufferedBytes > maxBytes
            guard exceedsDuration || exceedsBytes else { break }

            let removed = gops.removeFirst()
            totalBufferedBytes = max(0, totalBufferedBytes - removed.byteCount)
        }
    }
}
