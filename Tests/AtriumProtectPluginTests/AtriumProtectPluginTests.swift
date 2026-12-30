import AtriumCore
import AtriumSDK
import Foundation
import Testing
@testable import AtriumProtectPlugin

@Suite("AtriumProtectPlugin Lifecycle & Schema")
struct AtriumProtectPluginTests {
    @Test("Registers cleanly in AtriumEngine and reports unconfigured degraded status when fresh")
    func freshPluginState() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-protect-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )

        let plugin = AtriumProtectPlugin()
        await engine.registerPlugin(plugin)
        await engine.start()

        let snap = await engine.snapshot()
        #expect(snap.plugins.count == 1)
        let protectSnap = try #require(snap.plugins.first)
        #expect(protectSnap.manifest.id == AtriumProtectPlugin.pluginID)
        #expect(protectSnap.manifest.configSchema.fields.map(\.key) == ["host", "port", "apiKey", "pinnedSHA256"])
        #expect(protectSnap.manifest.actions.map(\.id) == ["testConnection", "refreshCameras", "reconnectStreams"])
        if case .degraded = protectSnap.health {
            // Expected when host + API key are not yet configured
        } else {
            Issue.record("Expected degraded unconfigured health state, got \(protectSnap.health)")
        }

        let testResult = try await engine.performPluginAction(
            pluginID: AtriumProtectPlugin.pluginID,
            actionID: "testConnection"
        )
        #expect(testResult.ok == false)

        await engine.stop()
    }

    @Test("ProtectCameraPreference round-trips cleanly through JSONValue")
    func cameraPreferenceRoundTrip() {
        let pref = ProtectCameraPreference(displayName: "Atrium Front Door", isEnabled: true, channel: .medium)
        let decoded = ProtectCameraPreference.fromJSONValue(pref.toJSONValue(), fallbackName: "Fallback")
        #expect(decoded == pref)
    }
}
