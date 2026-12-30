import Foundation
import Testing
@testable import AtriumProtectPlugin

@Suite("ProtectPayloadParser & TLS Pinning")
struct ProtectPayloadParserTests {
    @Test("Computes SHA-256 fingerprint and formats colon-separated pairs")
    func computesAndFormatsFingerprint() {
        // SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
        let digest = TLSCertificateFingerprint.sha256Hex(derData: Data("abc".utf8))
        #expect(digest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(TLSPinPolicy.formatFingerprint("aabbcc01") == "AA:BB:CC:01")
    }

    @Test("Evaluates TLSPinPolicy decisions accurately")
    func evaluatesTLSPinPolicy() {
        let actual = "aabbccdd00112233"

        #expect(
            TLSPinEvaluator.evaluate(policy: .system, actualFingerprint: actual)
                == .useSystemTrust
        )
        #expect(
            TLSPinEvaluator.evaluate(policy: .trustOnFirstUse, actualFingerprint: actual)
                == .trust(fingerprint: actual)
        )
        #expect(
            TLSPinEvaluator.evaluate(policy: .pinnedSHA256("AA:BB:CC:DD:00:11:22:33"), actualFingerprint: actual)
                == .trust(fingerprint: actual)
        )
        #expect(
            TLSPinEvaluator.evaluate(policy: .pinnedSHA256("deadbeef"), actualFingerprint: actual)
                == .rejectMismatch(expected: "deadbeef", actual: actual)
        )
    }

    @Test("Decodes Integration API camera list including G4 Doorbell and G4 Pro channels")
    func decodesCameraList() throws {
        let json = """
        [
          {
            "id": "cam-doorbell-1",
            "name": "Front Door",
            "type": "UVC G4 Doorbell",
            "state": "CONNECTED",
            "mac": "AA:BB:CC:DD:EE:01",
            "videoCodec": "h264",
            "featureFlags": {
              "isDoorbell": true,
              "hasPackageCamera": false,
              "smartDetectTypes": ["person", "vehicle"],
              "audio": ["aac", "opus"]
            },
            "channels": [
              {
                "id": 0,
                "name": "High",
                "width": 1600,
                "height": 1200,
                "fps": 30,
                "bitrate": 6000000,
                "isRtspEnabled": true,
                "rtspAlias": "abc123token"
              }
            ]
          },
          {
            "id": "cam-g4-pro",
            "name": "Driveway",
            "marketName": "G4 Pro",
            "state": "DISCONNECTED",
            "channels": [
              {
                "id": 0,
                "name": "High",
                "width": 3840,
                "height": 2160,
                "fps": 24,
                "bitrate": 16000000,
                "isRtspEnabled": true
              },
              {
                "id": 1,
                "name": "Medium",
                "width": 1280,
                "height": 720,
                "fps": 24,
                "bitrate": 2000000,
                "isRtspEnabled": true
              }
            ]
          }
        ]
        """

        let cameras = try ProtectPayloadParser.decodeCameras(from: Data(json.utf8))
        #expect(cameras.count == 2)

        let doorbell = cameras[0]
        #expect(doorbell.id == "cam-doorbell-1")
        #expect(doorbell.name == "Front Door")
        #expect(doorbell.isDoorbell)
        #expect(doorbell.isConnected)
        #expect(doorbell.featureFlags?.smartDetectTypes == ["person", "vehicle"])
        #expect(doorbell.channels.count == 1)
        #expect(doorbell.channels[0].fitsHKSVResolutionLimit)

        let g4Pro = cameras[1]
        #expect(g4Pro.model == "G4 Pro")
        #expect(!g4Pro.isConnected)
        #expect(!g4Pro.isDoorbell)
        #expect(g4Pro.channels.count == 2)
        #expect(!g4Pro.channels[0].fitsHKSVResolutionLimit)
        #expect(g4Pro.channels[1].fitsHKSVResolutionLimit)
    }

    @Test("Parses WebSocket motion start, motion end, doorbell ring, and smart detection events")
    func parsesWebSocketEvents() throws {
        let motionStart = """
        {
          "type": "add",
          "item": {
            "id": "evt-1",
            "modelKey": "event",
            "type": "motion",
            "start": 1774867200000,
            "end": null,
            "device": "cam-1"
          }
        }
        """
        let startEvents = try ProtectPayloadParser.parseEventMessage(Data(motionStart.utf8))
        #expect(startEvents == [
            .motionChanged(
                cameraID: "cam-1",
                isActive: true,
                timestamp: Date(timeIntervalSince1970: 1_774_867_200)
            ),
        ])

        let motionEnd = """
        {
          "type": "update",
          "item": {
            "id": "evt-1",
            "modelKey": "event",
            "type": "motion",
            "start": 1774867200000,
            "end": 1774867215000,
            "device": "cam-1"
          }
        }
        """
        let endEvents = try ProtectPayloadParser.parseEventMessage(Data(motionEnd.utf8))
        #expect(endEvents == [
            .motionChanged(
                cameraID: "cam-1",
                isActive: false,
                timestamp: Date(timeIntervalSince1970: 1_774_867_215)
            ),
        ])

        let ringAdd = """
        {
          "type": "add",
          "item": {
            "id": "evt-2",
            "modelKey": "event",
            "type": "ring",
            "start": 1774867500000,
            "end": null,
            "device": "cam-doorbell"
          }
        }
        """
        let ringEvents = try ProtectPayloadParser.parseEventMessage(Data(ringAdd.utf8))
        #expect(ringEvents == [
            .doorbellRing(
                cameraID: "cam-doorbell",
                timestamp: Date(timeIntervalSince1970: 1_774_867_500)
            ),
        ])

        let ringUpdate = """
        {
          "type": "update",
          "item": {
            "id": "evt-2",
            "modelKey": "event",
            "type": "ring",
            "start": 1774867500000,
            "end": 1774867505000,
            "device": "cam-doorbell"
          }
        }
        """
        #expect(try ProtectPayloadParser.parseEventMessage(Data(ringUpdate.utf8)).isEmpty)

        let smartZone = """
        {
          "type": "add",
          "item": {
            "id": "evt-3",
            "modelKey": "event",
            "type": "smartDetectZone",
            "start": 1774867600000,
            "end": null,
            "device": "cam-g4",
            "smartDetectTypes": ["person", "package"]
          }
        }
        """
        let smartEvents = try ProtectPayloadParser.parseEventMessage(Data(smartZone.utf8))
        #expect(smartEvents.count == 2)
        #expect(smartEvents[0] == .smartDetection(
            cameraID: "cam-g4",
            types: ["person", "package"],
            timestamp: Date(timeIntervalSince1970: 1_774_867_600)
        ))
        #expect(smartEvents[1] == .motionChanged(
            cameraID: "cam-g4",
            isActive: true,
            timestamp: Date(timeIntervalSince1970: 1_774_867_600)
        ))
    }

    @Test("Parses WebSocket device connectivity updates")
    func parsesDeviceUpdates() throws {
        let payload = """
        {
          "type": "update",
          "item": {
            "id": "cam-g3-1",
            "modelKey": "camera",
            "name": "Garage",
            "state": "CONNECTED",
            "isMotionDetected": true
          }
        }
        """
        let events = try ProtectPayloadParser.parseDeviceMessage(Data(payload.utf8))
        #expect(events.count == 2)
        if case .cameraConnectivityChanged(let id, let connected, _) = events[0] {
            #expect(id == "cam-g3-1")
            #expect(connected)
        } else {
            Issue.record("Expected cameraConnectivityChanged event")
        }
        if case .motionChanged(let id, let active, _) = events[1] {
            #expect(id == "cam-g3-1")
            #expect(active)
        } else {
            Issue.record("Expected motionChanged event")
        }
    }

    @Test("Redacts RTSPS stream token for safe display")
    func redactsRTSPSToken() {
        let raw = "rtsps://192.168.1.1:7441/AbCdEfGhIjKlMnOp?enableSrtp"
        let redacted = ProtectRTSPSStreams.redactToken(in: raw)
        #expect(redacted == "rtsps://192.168.1.1:7441/AbCd...Op?enableSrtp")
        #expect(!redacted.contains("EfGhIjKlMn"))
    }
}
