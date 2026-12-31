import Foundation

/// Pure-Swift decoders translating UniFi Protect Integration API v1 REST and WebSocket JSON
/// into AtriumProtectPlugin domain models (`ProtectCamera`, `ProtectEvent`, `ProtectRTSPSStreams`).
public enum ProtectPayloadParser {
    private static let decoder = JSONDecoder()

    // MARK: - REST Models

    public static func decodeMetaInfo(from data: Data) throws -> ProtectMetaInfo {
        do {
            return try decoder.decode(ProtectMetaInfo.self, from: data)
        } catch {
            throw ProtectError.decodingFailed("meta/info: \(error.localizedDescription)")
        }
    }

    public static func decodeCameras(from data: Data) throws -> [ProtectCamera] {
        do {
            let dtos = try decoder.decode([IntegrationCameraDTO].self, from: data)
            return dtos.map { $0.toDomain() }
        } catch {
            throw ProtectError.decodingFailed("cameras: \(error.localizedDescription)")
        }
    }

    public static func decodeCamera(from data: Data) throws -> ProtectCamera {
        do {
            let dto = try decoder.decode(IntegrationCameraDTO.self, from: data)
            return dto.toDomain()
        } catch {
            throw ProtectError.decodingFailed("camera: \(error.localizedDescription)")
        }
    }

    public static func decodeRTSPSStreams(from data: Data) throws -> ProtectRTSPSStreams {
        do {
            return try decoder.decode(ProtectRTSPSStreams.self, from: data)
        } catch {
            throw ProtectError.decodingFailed("rtsps-stream: \(error.localizedDescription)")
        }
    }

    // MARK: - WebSocket Event & Device Parsing

    /// Parses a single JSON text message from `/v1/subscribe/events`.
    public static func parseEventMessage(_ data: Data) throws -> [ProtectEvent] {
        let envelope: IntegrationEventEnvelopeDTO
        do {
            envelope = try decoder.decode(IntegrationEventEnvelopeDTO.self, from: data)
        } catch {
            throw ProtectError.decodingFailed("subscribe/events: \(error.localizedDescription)")
        }

        let item = envelope.item
        let action = envelope.type.lowercased()
        let eventType = (item.type ?? "unknown").lowercased()
        let cameraID = item.device ?? item.camera
        let timestampMs = item.end ?? item.start ?? item.timestamp
        let timestamp = timestampMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? Date()

        switch eventType {
        case "motion":
            guard let cameraID else { return [] }
            let isActive = (action == "add" && item.end == nil) || (action == "update" && item.end == nil)
            return [.motionChanged(cameraID: cameraID, isActive: isActive, timestamp: timestamp)]

        case "ring":
            guard let cameraID else { return [] }
            // Only emit doorbell ring on initial trigger (`add`), not on end-time `update`.
            guard action == "add" else { return [] }
            return [.doorbellRing(cameraID: cameraID, timestamp: timestamp)]

        case "smartdetectzone", "smartdetectline", "smartdetectloiterzone", "smartaudiodetect":
            guard let cameraID else { return [] }
            var events: [ProtectEvent] = []
            let types = item.smartDetectTypes ?? []
            if !types.isEmpty && (action == "add" || (action == "update" && item.end == nil)) {
                events.append(.smartDetection(cameraID: cameraID, types: types, timestamp: timestamp))
            }
            // Treat ongoing smart detections as motion activity so HKSV triggers promptly even if
            // motion events arrive slightly later or are filtered.
            if action == "add" && item.end == nil {
                events.append(.motionChanged(cameraID: cameraID, isActive: true, timestamp: timestamp))
            } else if action == "update" && item.end != nil {
                events.append(.motionChanged(cameraID: cameraID, isActive: false, timestamp: timestamp))
            }
            return events

        default:
            return [.other(eventType: item.type ?? "unknown", deviceID: cameraID, action: envelope.type, timestamp: timestamp)]
        }
    }

    /// Parses a single JSON text message from `/v1/subscribe/devices`.
    public static func parseDeviceMessage(_ data: Data) throws -> [ProtectEvent] {
        let envelope: IntegrationDeviceEnvelopeDTO
        do {
            envelope = try decoder.decode(IntegrationDeviceEnvelopeDTO.self, from: data)
        } catch {
            throw ProtectError.decodingFailed("subscribe/devices: \(error.localizedDescription)")
        }

        let item = envelope.item
        guard (item.modelKey?.lowercased() ?? "camera") == "camera" else {
            return []
        }

        var events: [ProtectEvent] = []
        let now = Date()

        if let state = item.state {
            let isConnected = state.uppercased() == "CONNECTED"
            events.append(.cameraConnectivityChanged(cameraID: item.id, isConnected: isConnected, timestamp: now))
        } else if let isOnline = item.isOnline {
            events.append(.cameraConnectivityChanged(cameraID: item.id, isConnected: isOnline, timestamp: now))
        }

        if let isMotionDetected = item.isMotionDetected {
            events.append(.motionChanged(cameraID: item.id, isActive: isMotionDetected, timestamp: now))
        }

        if let ledEnabled = item.ledSettings?.isEnabled {
            events.append(.statusLightChanged(cameraID: item.id, isEnabled: ledEnabled, timestamp: now))
        }

        return events
    }

    /// Validates that raw snapshot bytes start with a JPEG SOI marker (`0xFF 0xD8`).
    public static func isValidJPEG(_ data: Data) -> Bool {
        data.count >= 3 && data[data.startIndex] == 0xFF && data[data.index(after: data.startIndex)] == 0xD8
    }
}

// MARK: - Wire DTOs (Integration API v1)

private struct IntegrationCameraDTO: Decodable {
    let id: String
    let name: String?
    let type: String?
    let model: String?
    let marketName: String?
    let mac: String?
    let state: String?
    let isConnected: Bool?
    let isOnline: Bool?
    let hasPackageCamera: Bool?
    let videoCodec: String?
    let ledSettings: IntegrationLEDSettingsDTO?
    let featureFlags: IntegrationFeatureFlagsDTO?
    let channels: [IntegrationChannelDTO]?

    func toDomain() -> ProtectCamera {
        let resolvedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (resolvedName?.isEmpty == false ? resolvedName! : id)
        let resolvedModel = marketName ?? model ?? type ?? "UniFi Camera"
        let connected = isConnected ?? isOnline ?? (state?.uppercased() == "CONNECTED")

        let domainFlags = featureFlags.map {
            ProtectCameraFeatureFlags(
                isDoorbell: $0.isDoorbell ?? false,
                hasPackageCamera: hasPackageCamera ?? $0.hasPackageCamera ?? false,
                hasMic: $0.hasMic ?? false,
                hasSpeaker: $0.hasSpeaker ?? false,
                smartDetectTypes: $0.smartDetectTypes ?? [],
                audio: $0.audio ?? []
            )
        }

        let looksLikeDoorbell =
            (domainFlags?.isDoorbell == true)
            || resolvedModel.localizedCaseInsensitiveContains("doorbell")
            || (type?.localizedCaseInsensitiveContains("doorbell") == true)

        let domainChannels = (channels ?? []).map { $0.toDomain() }

        return ProtectCamera(
            id: id,
            name: finalName,
            model: resolvedModel,
            macAddress: mac,
            state: state,
            isConnected: connected,
            isDoorbell: looksLikeDoorbell,
            videoCodec: videoCodec,
            statusLightEnabled: ledSettings?.isEnabled,
            featureFlags: domainFlags,
            channels: domainChannels
        )
    }
}

private struct IntegrationLEDSettingsDTO: Decodable {
    let isEnabled: Bool?
}

private struct IntegrationFeatureFlagsDTO: Decodable {
    let isDoorbell: Bool?
    let hasPackageCamera: Bool?
    let hasMic: Bool?
    let hasSpeaker: Bool?
    let smartDetectTypes: [String]?
    let audio: [String]?
}

private struct IntegrationChannelDTO: Decodable {
    let id: Int?
    let name: String?
    let width: Int?
    let height: Int?
    let fps: Int?
    let bitrate: Int?
    let isRtspEnabled: Bool?
    let rtspAlias: String?

    func toDomain() -> ProtectStreamChannel {
        ProtectStreamChannel(
            id: id ?? 0,
            name: name ?? "Channel \(id ?? 0)",
            width: width ?? 0,
            height: height ?? 0,
            fps: fps ?? 0,
            bitrate: bitrate ?? 0,
            isRTSPEnabled: isRtspEnabled ?? (rtspAlias != nil),
            rtspAlias: rtspAlias
        )
    }
}

private struct IntegrationEventEnvelopeDTO: Decodable {
    let type: String
    let item: IntegrationEventItemDTO
}

private struct IntegrationEventItemDTO: Decodable {
    let id: String?
    let modelKey: String?
    let type: String?
    let start: Int64?
    let end: Int64?
    let timestamp: Int64?
    let device: String?
    let camera: String?
    let smartDetectTypes: [String]?
}

private struct IntegrationDeviceEnvelopeDTO: Decodable {
    let type: String
    let item: IntegrationDeviceItemDTO
}

private struct IntegrationDeviceItemDTO: Decodable {
    let id: String
    let modelKey: String?
    let name: String?
    let state: String?
    let isOnline: Bool?
    let isMotionDetected: Bool?
    let ledSettings: IntegrationLEDSettingsDTO?
}
