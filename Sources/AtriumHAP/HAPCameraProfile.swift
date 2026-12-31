import Foundation

/// Characteristic IDs for one `CameraRTPStreamManagement` service slot.
public struct HAPCameraStreamSlot: Sendable, Equatable {
    public let slotIndex: Int
    public let streamingStatusID: HAPCharacteristicID
    public let selectedRTPConfigID: HAPCharacteristicID
    public let setupEndpointsID: HAPCharacteristicID

    public init(
        slotIndex: Int,
        streamingStatusID: HAPCharacteristicID,
        selectedRTPConfigID: HAPCharacteristicID,
        setupEndpointsID: HAPCharacteristicID
    ) {
        self.slotIndex = slotIndex
        self.streamingStatusID = streamingStatusID
        self.selectedRTPConfigID = selectedRTPConfigID
        self.setupEndpointsID = setupEndpointsID
    }
}

/// Characteristic handles for HomeKit Secure Video (`CameraOperatingMode`,
/// `CameraRecordingManagement`, and `DataStreamTransportManagement`).
public struct HAPCameraHKSVHandles: Sendable, Equatable {
    public let homeKitCameraActiveID: HAPCharacteristicID
    public let eventSnapshotsActiveID: HAPCharacteristicID
    public let periodicSnapshotsActiveID: HAPCharacteristicID
    public let recordingActiveID: HAPCharacteristicID
    public let recordingAudioActiveID: HAPCharacteristicID
    public let selectedRecordingConfigID: HAPCharacteristicID
    public let setupDataStreamTransportID: HAPCharacteristicID
}

/// Characteristic handles created for a standalone HomeKit IP Camera or Video Doorbell.
public struct HAPCameraAccessoryHandles: Sendable {
    public let database: HAPAccessoryDatabase
    public let streamSlots: [HAPCameraStreamSlot]
    public let microphoneMuteID: HAPCharacteristicID
    public let speakerMuteID: HAPCharacteristicID?
    public let speakerVolumeID: HAPCharacteristicID?
    public let motionID: HAPCharacteristicID
    public let doorbellID: HAPCharacteristicID?
    public let hksv: HAPCameraHKSVHandles?
    public let smartDetectMotionIDs: [String: HAPCharacteristicID]
    public let statusLightID: HAPCharacteristicID?
}

public extension HAPAccessoryDatabase {
    /// Builds a full standalone HAP-IP Camera (or Video Doorbell) accessory database:
    /// - `AccessoryInformation` (`3E`)
    /// - `HAPProtocolInformation` (`A2`)
    /// - `streamCount` concurrent `CameraRTPStreamManagement` (`110`) services (default 4)
    /// - `Microphone` (`112`) with `Mute` (`11A`)
    /// - `MotionSensor` (`85`) with `MotionDetected` (`22`)
    /// - Optional `Doorbell` (`121`) with `ProgrammableSwitchEvent` (`73`) when `includeDoorbell` is true
    static func makeStandaloneCameraAccessory(
        name: String,
        manufacturer: String = "Ubiquiti",
        model: String,
        serialNumber: String,
        firmwareRevision: String = "0.1.0",
        streamingProfile: HAPCameraStreamingProfile,
        streamCount: Int = 4,
        includeDoorbell: Bool = false,
        includeSpeaker: Bool = false,
        enableHKSV: Bool = true,
        audioSampleRateHz: Int? = nil,
        smartDetectSensorTypes: [String] = [],
        includeStatusLight: Bool = false,
        initialStatusLightOn: Bool = true
    ) -> HAPCameraAccessoryHandles {
        var nextIID = 1
        func allocIID() -> Int {
            defer { nextIID += 1 }
            return nextIID
        }

        let infoService = HAPService(
            iid: allocIID(),
            type: HAPUUID.accessoryInformation,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.identify, perms: [.pairedWrite], format: .bool),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.manufacturer, perms: [.pairedRead], format: .string, value: .string(manufacturer), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.model, perms: [.pairedRead], format: .string, value: .string(model), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string(name), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.serialNumber, perms: [.pairedRead], format: .string, value: .string(serialNumber), maxLen: 64),
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.firmwareRevision, perms: [.pairedRead], format: .string, value: .string(firmwareRevision), maxLen: 64),
            ]
        )

        let protocolService = HAPService(
            iid: allocIID(),
            type: HAPUUID.hapProtocolInformation,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.version, perms: [.pairedRead], format: .string, value: .string("1.1.0"), maxLen: 64),
            ]
        )

        let supportedVideo = HAPCameraTLV.encodeSupportedVideoStreamConfiguration(streamingProfile)
        let supportedAudio = HAPCameraTLV.encodeSupportedAudioStreamConfiguration(streamingProfile)
        let supportedRTP = HAPCameraTLV.encodeSupportedRTPConfiguration()
        let initialStatus = HAPCameraTLV.encodeStreamingStatus(.available)

        var services: [HAPService] = [infoService, protocolService]
        var slots: [HAPCameraStreamSlot] = []

        func makeStreamSlotService(index: Int) -> HAPService {
            let serviceIID = allocIID()
            let activeIID = allocIID()
            let statusIID = allocIID()
            let videoCfgIID = allocIID()
            let audioCfgIID = allocIID()
            let rtpCfgIID = allocIID()
            let selectedIID = allocIID()
            let setupIID = allocIID()

            slots.append(
                HAPCameraStreamSlot(
                    slotIndex: index,
                    streamingStatusID: HAPCharacteristicID(aid: 1, iid: statusIID),
                    selectedRTPConfigID: HAPCharacteristicID(aid: 1, iid: selectedIID),
                    setupEndpointsID: HAPCharacteristicID(aid: 1, iid: setupIID)
                )
            )

            return HAPService(
                iid: serviceIID,
                type: HAPUUID.cameraRTPStreamManagement,
                characteristics: [
                    HAPCharacteristic(iid: activeIID, type: HAPUUID.active, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                    HAPCharacteristic(iid: statusIID, type: HAPUUID.streamingStatus, perms: [.pairedRead, .events], format: .tlv8, value: .data(initialStatus)),
                    HAPCharacteristic(iid: videoCfgIID, type: HAPUUID.supportedVideoStreamConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(supportedVideo)),
                    HAPCharacteristic(iid: audioCfgIID, type: HAPUUID.supportedAudioStreamConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(supportedAudio)),
                    HAPCharacteristic(iid: rtpCfgIID, type: HAPUUID.supportedRTPConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(supportedRTP)),
                    HAPCharacteristic(iid: selectedIID, type: HAPUUID.selectedRTPStreamConfiguration, perms: [.pairedRead, .pairedWrite], format: .tlv8, value: .data(Data())),
                    HAPCharacteristic(iid: setupIID, type: HAPUUID.setupEndpoints, perms: [.pairedRead, .pairedWrite, .writeResponse], format: .tlv8, value: .data(Data())),
                ]
            )
        }

        // First stream slot before Microphone/Motion/Doorbell (standard HomeKit ordering)
        services.append(makeStreamSlotService(index: 0))

        // Microphone (required by Apple Home for Live View audio)
        let micServiceIID = allocIID()
        let micMuteIID = allocIID()
        let micService = HAPService(
            iid: micServiceIID,
            type: HAPUUID.microphone,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) Microphone"), maxLen: 64),
                HAPCharacteristic(iid: micMuteIID, type: HAPUUID.mute, perms: [.pairedRead, .pairedWrite, .events], format: .bool, value: .bool(false)),
            ]
        )
        services.append(micService)

        // Optional Speaker service (enables the Talk / Two-Way Audio button in Apple Home)
        var speakerMuteCharID: HAPCharacteristicID?
        var speakerVolumeCharID: HAPCharacteristicID?
        if includeSpeaker {
            let spkServiceIID = allocIID()
            let spkMuteIID = allocIID()
            let spkVolIID = allocIID()
            let spkService = HAPService(
                iid: spkServiceIID,
                type: HAPUUID.speaker,
                characteristics: [
                    HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) Speaker"), maxLen: 64),
                    HAPCharacteristic(iid: spkMuteIID, type: HAPUUID.mute, perms: [.pairedRead, .pairedWrite, .events], format: .bool, value: .bool(false)),
                    HAPCharacteristic(iid: spkVolIID, type: HAPUUID.volume, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(100), minValue: 0, maxValue: 100, minStep: 1),
                ]
            )
            services.append(spkService)
            speakerMuteCharID = HAPCharacteristicID(aid: 1, iid: spkMuteIID)
            speakerVolumeCharID = HAPCharacteristicID(aid: 1, iid: spkVolIID)
        }

        // Motion Sensor (drives HKSV triggers and motion notifications)
        let motionServiceIID = allocIID()
        let motionCharIID = allocIID()
        let motionService = HAPService(
            iid: motionServiceIID,
            type: HAPUUID.motionSensor,
            characteristics: [
                HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) Motion"), maxLen: 64),
                HAPCharacteristic(iid: motionCharIID, type: HAPUUID.motionDetected, perms: [.pairedRead, .events], format: .bool, value: .bool(false)),
            ]
        )
        services.append(motionService)

        // Optional Doorbell (primary service for G4 Doorbell -> HomePod chimes & Apple TV PiP)
        var doorbellCharID: HAPCharacteristicID?
        if includeDoorbell {
            let dbServiceIID = allocIID()
            let switchEventIID = allocIID()
            let doorbellService = HAPService(
                iid: dbServiceIID,
                type: HAPUUID.doorbell,
                isPrimary: true,
                characteristics: [
                    HAPCharacteristic(iid: allocIID(), type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) Doorbell"), maxLen: 64),
                    HAPCharacteristic(
                        iid: switchEventIID,
                        type: HAPUUID.programmableSwitchEvent,
                        perms: [.pairedRead, .events],
                        format: .uint8,
                        value: .null,
                        minValue: 0,
                        maxValue: 0,
                        minStep: 1,
                        validValues: [0]
                    ),
                ]
            )
            services.append(doorbellService)
            doorbellCharID = HAPCharacteristicID(aid: 1, iid: switchEventIID)
        }

        // Optional HomeKit Secure Video services (CameraOperatingMode, CameraRecordingManagement,
        // and DataStreamTransportManagement).
        var hksvHandles: HAPCameraHKSVHandles?
        var opModeServiceIndex: Int?
        if enableHKSV {
            let opModeIID = allocIID()
            let hkCameraActiveIID = allocIID()
            let eventSnapsIID = allocIID()
            let periodicSnapsIID = allocIID()
            let opModeService = HAPService(
                iid: opModeIID,
                type: HAPUUID.cameraOperatingMode,
                characteristics: [
                    HAPCharacteristic(iid: eventSnapsIID, type: HAPUUID.eventSnapshotsActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                    HAPCharacteristic(iid: hkCameraActiveIID, type: HAPUUID.homeKitCameraActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                    HAPCharacteristic(iid: periodicSnapsIID, type: HAPUUID.periodicSnapshotsActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                ]
            )
            opModeServiceIndex = services.count
            services.append(opModeService)

            let recServiceIID = allocIID()
            let recActiveIID = allocIID()
            let recAudioActiveIID = allocIID()
            let supRecCfgIID = allocIID()
            let supVidRecIID = allocIID()
            let supAudRecIID = allocIID()
            let selRecCfgIID = allocIID()
            let recordingService = HAPService(
                iid: recServiceIID,
                type: HAPUUID.cameraRecordingManagement,
                characteristics: [
                    HAPCharacteristic(iid: recActiveIID, type: HAPUUID.active, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                    HAPCharacteristic(iid: recAudioActiveIID, type: HAPUUID.recordingAudioActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                    HAPCharacteristic(iid: supRecCfgIID, type: HAPUUID.supportedCameraRecordingConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(HKSVRecordingTLV.encodeSupportedCameraRecordingConfiguration())),
                    HAPCharacteristic(iid: supVidRecIID, type: HAPUUID.supportedVideoRecordingConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(HKSVRecordingTLV.encodeSupportedVideoRecordingConfiguration(streamingProfile))),
                    HAPCharacteristic(iid: supAudRecIID, type: HAPUUID.supportedAudioRecordingConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(HKSVRecordingTLV.encodeSupportedAudioRecordingConfiguration(sampleRateHz: audioSampleRateHz))),
                    HAPCharacteristic(iid: selRecCfgIID, type: HAPUUID.selectedCameraRecordingConfiguration, perms: [.pairedRead, .pairedWrite], format: .tlv8, value: .data(Data())),
                ]
            )
            services.append(recordingService)

            let hdsServiceIID = allocIID()
            let hdsSupCfgIID = allocIID()
            let hdsSetupIID = allocIID()
            let hdsVersionIID = allocIID()
            let hdsService = HAPService(
                iid: hdsServiceIID,
                type: HAPUUID.dataStreamTransportManagement,
                characteristics: [
                    HAPCharacteristic(iid: hdsSupCfgIID, type: HAPUUID.supportedDataStreamTransportConfiguration, perms: [.pairedRead], format: .tlv8, value: .data(HKSVRecordingTLV.encodeSupportedDataStreamTransport())),
                    HAPCharacteristic(iid: hdsSetupIID, type: HAPUUID.setupDataStreamTransport, perms: [.pairedRead, .pairedWrite, .writeResponse], format: .tlv8, value: .data(Data())),
                    HAPCharacteristic(iid: hdsVersionIID, type: HAPUUID.version, perms: [.pairedRead], format: .string, value: .string("1.0"), maxLen: 64),
                ]
            )
            services.append(hdsService)

            hksvHandles = HAPCameraHKSVHandles(
                homeKitCameraActiveID: HAPCharacteristicID(aid: 1, iid: hkCameraActiveIID),
                eventSnapshotsActiveID: HAPCharacteristicID(aid: 1, iid: eventSnapsIID),
                periodicSnapshotsActiveID: HAPCharacteristicID(aid: 1, iid: periodicSnapsIID),
                recordingActiveID: HAPCharacteristicID(aid: 1, iid: recActiveIID),
                recordingAudioActiveID: HAPCharacteristicID(aid: 1, iid: recAudioActiveIID),
                selectedRecordingConfigID: HAPCharacteristicID(aid: 1, iid: selRecCfgIID),
                setupDataStreamTransportID: HAPCharacteristicID(aid: 1, iid: hdsSetupIID)
            )
        }

        // Additional concurrent CameraRTPStreamManagement slots so iPhone, Mac, iPad, and Apple TV
        // can watch live video simultaneously without colliding.
        let clampedCount = max(1, min(streamCount, 8))
        if clampedCount > 1 {
            for idx in 1..<clampedCount {
                services.append(makeStreamSlotService(index: idx))
            }
        }

        // Optional AI Smart Detection MotionSensor services (appended last so existing IIDs never shift).
        var smartDetectIDs: [String: HAPCharacteristicID] = [:]
        var seenTypes: Set<String> = []
        for rawType in smartDetectSensorTypes {
            let key = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, seenTypes.insert(key).inserted else { continue }
            let svcIID = allocIID()
            let nameIID = allocIID()
            let detIID = allocIID()
            let label = key.prefix(1).uppercased() + key.dropFirst()
            services.append(
                HAPService(
                    iid: svcIID,
                    type: HAPUUID.motionSensor,
                    characteristics: [
                        HAPCharacteristic(iid: nameIID, type: HAPUUID.name, perms: [.pairedRead], format: .string, value: .string("\(name) \(label)"), maxLen: 64),
                        HAPCharacteristic(iid: detIID, type: HAPUUID.motionDetected, perms: [.pairedRead, .events], format: .bool, value: .bool(false)),
                    ]
                )
            )
            smartDetectIDs[key] = HAPCharacteristicID(aid: 1, iid: detIID)
        }

        // Optional Camera Status Light (CameraOperatingModeIndicator `21D`) allocated AFTER all
        // prior services so existing paired camera IIDs never shift.
        var statusLightCharID: HAPCharacteristicID?
        if includeStatusLight {
            let indicatorIID = allocIID()
            let indicatorChar = HAPCharacteristic(
                iid: indicatorIID,
                type: HAPUUID.cameraOperatingModeIndicator,
                perms: [.pairedRead, .pairedWrite, .events],
                format: .uint8,
                value: .int(initialStatusLightOn ? 1 : 0),
                minValue: 0,
                maxValue: 1,
                minStep: 1
            )
            if let opIdx = opModeServiceIndex {
                services[opIdx].characteristics.append(indicatorChar)
            } else {
                // On-demand (non-HKSV) camera: add CameraOperatingMode at the end to host the status light toggle.
                let opModeIID = allocIID()
                let eventSnapsIID = allocIID()
                let hkActiveIID = allocIID()
                let periodicSnapsIID = allocIID()
                services.append(
                    HAPService(
                        iid: opModeIID,
                        type: HAPUUID.cameraOperatingMode,
                        characteristics: [
                            HAPCharacteristic(iid: eventSnapsIID, type: HAPUUID.eventSnapshotsActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                            HAPCharacteristic(iid: hkActiveIID, type: HAPUUID.homeKitCameraActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                            HAPCharacteristic(iid: periodicSnapsIID, type: HAPUUID.periodicSnapshotsActive, perms: [.pairedRead, .pairedWrite, .events], format: .uint8, value: .int(1), minValue: 0, maxValue: 1, minStep: 1),
                            indicatorChar,
                        ]
                    )
                )
            }
            statusLightCharID = HAPCharacteristicID(aid: 1, iid: indicatorIID)
        }

        let accessory = HAPAccessory(aid: 1, services: services)
        return HAPCameraAccessoryHandles(
            database: HAPAccessoryDatabase(accessories: [accessory]),
            streamSlots: slots,
            microphoneMuteID: HAPCharacteristicID(aid: 1, iid: micMuteIID),
            speakerMuteID: speakerMuteCharID,
            speakerVolumeID: speakerVolumeCharID,
            motionID: HAPCharacteristicID(aid: 1, iid: motionCharIID),
            doorbellID: doorbellCharID,
            hksv: hksvHandles,
            smartDetectMotionIDs: smartDetectIDs,
            statusLightID: statusLightCharID
        )
    }
}
