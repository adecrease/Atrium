import Foundation
import Testing
@testable import AtriumHAP

@Suite("HAP Camera TLV8, Profile & Snapshot Provider")
struct HAPCameraProfileTests {
    @Test("Builds aspect-matched resolution ladders for 4:3 G4 Doorbell and 16:9 cameras")
    func buildsAspectMatchedProfiles() {
        let doorbell = HAPCameraStreamingProfile.forNativeResolution(width: 1600, height: 1200, maxFPS: 30)
        #expect(doorbell.resolutions.first == HAPVideoResolution(width: 1600, height: 1200, frameRate: 30))
        #expect(doorbell.resolutions.contains(HAPVideoResolution(width: 640, height: 480, frameRate: 30)))

        let g3 = HAPCameraStreamingProfile.forNativeResolution(width: 1920, height: 1080, maxFPS: 30)
        #expect(g3.resolutions.first == HAPVideoResolution(width: 1920, height: 1080, frameRate: 30))
        #expect(g3.resolutions.contains(HAPVideoResolution(width: 1280, height: 720, frameRate: 30)))
    }

    @Test("Encodes camera capabilities and decodes SetupEndpoints & SelectedRTPStreamConfiguration")
    func encodesAndDecodesCameraTLVs() throws {
        let profile = HAPCameraStreamingProfile.forNativeResolution(width: 1600, height: 1200)
        let videoTLV = HAPCameraTLV.encodeSupportedVideoStreamConfiguration(profile)
        let audioTLV = HAPCameraTLV.encodeSupportedAudioStreamConfiguration(profile)
        let rtpTLV = HAPCameraTLV.encodeSupportedRTPConfiguration()

        #expect(!videoTLV.isEmpty)
        #expect(!audioTLV.isEmpty)
        #expect(rtpTLV == Data([0x02, 0x01, 0x00]))

        // Build a controller SetupEndpoints request TLV
        let sessionID = Data((0..<16).map { UInt8($0) })
        let videoKey = Data(repeating: 0xAA, count: 16)
        let videoSalt = Data(repeating: 0xBB, count: 14)
        let audioKey = Data(repeating: 0xCC, count: 16)
        let audioSalt = Data(repeating: 0xDD, count: 14)

        let addrTLV = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])),
            HAPTLVItem(tag: 0x02, value: Data("192.168.0.50".utf8)),
            HAPTLVItem(tag: 0x03, value: Data([0x88, 0x13])), // 5000 LE
            HAPTLVItem(tag: 0x04, value: Data([0x8A, 0x13])), // 5002 LE
        ])
        let vSRTP = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])),
            HAPTLVItem(tag: 0x02, value: videoKey),
            HAPTLVItem(tag: 0x03, value: videoSalt),
        ])
        let aSRTP = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: Data([0x00])),
            HAPTLVItem(tag: 0x02, value: audioKey),
            HAPTLVItem(tag: 0x03, value: audioSalt),
        ])
        let setupReqBytes = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: sessionID),
            HAPTLVItem(tag: 0x03, value: addrTLV),
            HAPTLVItem(tag: 0x04, value: vSRTP),
            HAPTLVItem(tag: 0x05, value: aSRTP),
        ])

        let decodedReq = try #require(try HAPCameraTLV.decodeSetupEndpointsRequest(setupReqBytes))
        #expect(decodedReq.sessionID == sessionID)
        #expect(decodedReq.controllerAddress.address == "192.168.0.50")
        #expect(decodedReq.controllerAddress.videoPort == 5000)
        #expect(decodedReq.controllerAddress.audioPort == 5002)
        #expect(decodedReq.videoSRTP.masterKey == videoKey)
        #expect(decodedReq.audioSRTP.masterSalt == audioSalt)

        // Decode a SelectedRTPStreamConfiguration Start command
        let ctrlTLV = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: sessionID),
            HAPTLVItem(tag: 0x02, value: Data([HAPStreamCommand.start.rawValue])),
        ])
        let selectedBytes = HAPTLV8.encode([
            HAPTLVItem(tag: 0x01, value: ctrlTLV),
        ])
        let selected = try #require(try HAPCameraTLV.decodeSelectedRTPStreamConfiguration(selectedBytes))
        #expect(selected.sessionID == sessionID)
        #expect(selected.command == .start)
    }

    @Test("Builds standalone camera accessory with multiple RTP slots and persists SetupEndpoints write-response")
    func buildsCameraAccessoryAndHandlesWriteResponse() async throws {
        let profile = HAPCameraStreamingProfile.forNativeResolution(width: 1600, height: 1200)
        let handles = HAPAccessoryDatabase.makeStandaloneCameraAccessory(
            name: "Atrium Front Door",
            model: "UVC G4 Doorbell",
            serialNumber: "SN-123",
            streamingProfile: profile,
            streamCount: 4,
            includeDoorbell: true,
            includeSpeaker: true
        )

        #expect(handles.streamSlots.count == 4)
        #expect(handles.doorbellID != nil)
        #expect(handles.speakerMuteID != nil)
        #expect(handles.speakerVolumeID != nil)

        let slot0 = handles.streamSlots[0]
        let fakeResponseTLV = Data([0x01, 0x02, 0x03, 0x04])
        await handles.database.setWriteHandler(for: slot0.setupEndpointsID) { _, _ in
            .data(fakeResponseTLV)
        }

        let putBody = try JSONSerialization.data(withJSONObject: [
            "characteristics": [
                [
                    "aid": slot0.setupEndpointsID.aid,
                    "iid": slot0.setupEndpointsID.iid,
                    "value": Data([0xAA, 0xBB]).base64EncodedString(),
                    "r": true,
                ],
            ],
        ])

        let outcome = await handles.database.handlePutCharacteristics(body: putBody)
        #expect(outcome.response.statusCode == 200)
        // Verify subsequent GET returns the computed response TLV, not the controller request
        #expect(await handles.database.value(for: slot0.setupEndpointsID) == .data(fakeResponseTLV))
    }

    @Test("HAPSnapshotProvider caches snapshots within TTL and rejects non-image requests")
    func snapshotProviderCachesAndValidates() async throws {
        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let counter = Counter()
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let provider = HAPSnapshotProvider(cacheTTLSeconds: 5.0) {
            counter.count += 1
            return fakeJPEG
        }

        let badResp = await provider.handleResourceRequest(Data(#"{"resource-type":"video"}"#.utf8))
        #expect(badResp.statusCode == 400)

        let req = Data(#"{"resource-type":"image","image-width":640,"image-height":480}"#.utf8)
        let resp1 = await provider.handleResourceRequest(req)
        let resp2 = await provider.handleResourceRequest(req)
        #expect(resp1.statusCode == 200)
        #expect(resp1.contentType == "image/jpeg")
        #expect(resp2.statusCode == 200)
        #expect(counter.count == 1)
    }

    @Test("HAPSnapshotProvider coalesces concurrent fetches and falls back to stale cache on error")
    func snapshotProviderCoalescesAndFallsBackOnError() async throws {
        actor FetchState {
            var count = 0
            var shouldFail = false
            func next() async throws -> Data {
                count += 1
                try await Task.sleep(for: .milliseconds(40))
                if shouldFail {
                    throw NSError(domain: "test", code: 503)
                }
                return Data([0xFF, 0xD8, 0xFF, 0xE0, UInt8(count & 0xFF), 0xFF, 0xD9])
            }
            func setFail(_ fail: Bool) { shouldFail = fail }
        }
        let state = FetchState()
        let provider = HAPSnapshotProvider(
            cacheTTLSeconds: 0.05,
            staleWhileRevalidateSeconds: 0.0,
            staleFallbackSeconds: 30.0
        ) {
            try await state.next()
        }

        // Fire 4 concurrent fetches on an empty cache -> must coalesce into 1 upstream call
        async let a = provider.fetchJPEG()
        async let b = provider.fetchJPEG()
        async let c = provider.fetchJPEG()
        async let d = provider.fetchJPEG()
        let results = try await [a, b, c, d]
        #expect(Set(results).count == 1)
        #expect(await state.count == 1)

        // Expire fresh TTL and force upstream error -> must serve stale cached JPEG instead of failing
        try await Task.sleep(for: .milliseconds(80))
        await state.setFail(true)
        let fallback = try await provider.fetchJPEG()
        #expect(fallback == results[0])
        #expect(await state.count == 2)
    }

    @Test("Smart detection motion sensors append cleanly without shifting existing camera IIDs")
    func smartDetectionSensorsPreserveExistingIIDs() {
        let profile = HAPCameraStreamingProfile.forNativeResolution(width: 1920, height: 1080)
        let base = HAPAccessoryDatabase.makeStandaloneCameraAccessory(
            name: "Front Door",
            model: "UVC G4 Doorbell",
            serialNumber: "SN-1",
            streamingProfile: profile,
            includeDoorbell: true,
            includeSpeaker: true,
            enableHKSV: true
        )
        let withSmart = HAPAccessoryDatabase.makeStandaloneCameraAccessory(
            name: "Front Door",
            model: "UVC G4 Doorbell",
            serialNumber: "SN-1",
            streamingProfile: profile,
            includeDoorbell: true,
            includeSpeaker: true,
            enableHKSV: true,
            smartDetectSensorTypes: ["person", "package", "vehicle"]
        )

        #expect(withSmart.motionID == base.motionID)
        #expect(withSmart.doorbellID == base.doorbellID)
        #expect(withSmart.microphoneMuteID == base.microphoneMuteID)
        #expect(withSmart.speakerMuteID == base.speakerMuteID)
        #expect(withSmart.streamSlots == base.streamSlots)
        #expect(withSmart.smartDetectMotionIDs.keys.sorted() == ["package", "person", "vehicle"])
    }
}
