import AtriumCore
import AtriumHAP
import AtriumSDK
import AtriumWeb
import Foundation
import Testing

@Suite("AtriumWeb HTTP/SSE Server & Dashboard API")
struct AtriumWebServerTests {
    @Test("HTTP request parser handles split chunks, query parameters, and POST JSON bodies")
    func requestParserSplitChunks() throws {
        var parser = WebHTTPRequestParser()
        let raw = Data(
            "POST /api/settings?foo=bar&num=42 HTTP/1.1\r\nHost: 127.0.0.1:8581\r\nContent-Type: application/json\r\nContent-Length: 21\r\n\r\n{\"hubName\":\"TestHub\"}".utf8
        )
        let part1 = raw.prefix(38)
        let part2 = raw.dropFirst(38)

        let r1 = try parser.append(Data(part1))
        #expect(r1.isEmpty)

        let r2 = try parser.append(Data(part2))
        #expect(r2.count == 1)
        let req = try #require(r2.first)
        #expect(req.method == "POST")
        #expect(req.path == "/api/settings")
        #expect(req.queryItems["foo"] == "bar")
        #expect(req.queryItems["num"] == "42")
        #expect(String(data: req.body, encoding: .utf8) == #"{"hubName":"TestHub"}"#)
    }

    @Test("End-to-end AtriumWebServer serves HTML with CSP nonce, JSON snapshot, QR PNG, settings mutation, backup ZIP, and blocks cross-site POST")
    func webServerEndToEnd() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atrium-web-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let engine = AtriumEngine(
            paths: AtriumPaths(baseDirectory: tmpDir),
            secretStore: InMemorySecretStore(),
            advertiseBonjour: false,
            useInMemoryPairingStores: true
        )
        await engine.start()
        defer {
            Task { await engine.stop() }
        }

        let server = AtriumWebServer(engine: engine)
        let port = try await server.start(configuration: .init(port: 0, bindAllInterfaces: false))
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let session = URLSession(configuration: .ephemeral)

        // 1. GET / returns HTML with per-request CSP nonce and security headers
        let (htmlData, htmlRespRaw) = try await session.data(from: baseURL)
        let htmlResp = try #require(htmlRespRaw as? HTTPURLResponse)
        #expect(htmlResp.statusCode == 200)
        #expect(htmlResp.value(forHTTPHeaderField: "X-Frame-Options") == "DENY")
        #expect(htmlResp.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
        let csp = try #require(htmlResp.value(forHTTPHeaderField: "Content-Security-Policy"))
        #expect(csp.contains("script-src 'nonce-"))
        #expect(csp.contains("frame-ancestors 'none'"))
        let htmlText = String(decoding: htmlData, as: UTF8.self)
        #expect(htmlText.contains("<!DOCTYPE html>"))
        #expect(!htmlText.contains("__CSP_NONCE__"))

        // 2. GET /assets/app.css and /assets/app.js
        let (_, cssRespRaw) = try await session.data(from: baseURL.appendingPathComponent("assets/app.css"))
        #expect((cssRespRaw as? HTTPURLResponse)?.statusCode == 200)
        let (_, jsRespRaw) = try await session.data(from: baseURL.appendingPathComponent("assets/app.js"))
        #expect((jsRespRaw as? HTTPURLResponse)?.statusCode == 200)

        // 3. GET /api/snapshot returns valid JSON with main-bridge
        let (snapData, snapRespRaw) = try await session.data(from: baseURL.appendingPathComponent("api/snapshot"))
        #expect((snapRespRaw as? HTTPURLResponse)?.statusCode == 200)
        let snapObj = try #require(try JSONSerialization.jsonObject(with: snapData) as? [String: Any])
        #expect(snapObj["hubName"] as? String == "Atrium Hub")
        let bridges = try #require(snapObj["bridges"] as? [[String: Any]])
        #expect(bridges.contains(where: { ($0["id"] as? String) == "main-bridge" }))

        // 4. GET /api/qr?bridgeId=main-bridge returns a valid PNG QR code
        let (qrData, qrRespRaw) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/api/qr?bridgeId=main-bridge")!)
        let qrResp = try #require(qrRespRaw as? HTTPURLResponse)
        #expect(qrResp.statusCode == 200)
        #expect(qrResp.value(forHTTPHeaderField: "Content-Type") == "image/png")
        #expect(qrData.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])) // PNG magic bytes

        // 5. POST /api/settings updates temperatureUnit & preventSystemSleep
        var settingsReq = URLRequest(url: baseURL.appendingPathComponent("api/settings"))
        settingsReq.httpMethod = "POST"
        settingsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        settingsReq.httpBody = Data(#"{"temperatureUnit":"celsius","preventSystemSleep":false}"#.utf8)
        let (_, setRespRaw) = try await session.data(for: settingsReq)
        #expect((setRespRaw as? HTTPURLResponse)?.statusCode == 200)

        let updatedSnap = await engine.snapshot(logLimit: 10)
        #expect(updatedSnap.temperatureUnit == .celsius)
        #expect(updatedSnap.preventSystemSleep == false)

        // 6. Cross-site Fetch Metadata POST is rejected with 403 Forbidden
        var csrfReq = URLRequest(url: baseURL.appendingPathComponent("api/logs/clear"))
        csrfReq.httpMethod = "POST"
        csrfReq.setValue("cross-site", forHTTPHeaderField: "Sec-Fetch-Site")
        let (_, csrfRespRaw) = try await session.data(for: csrfReq)
        #expect((csrfRespRaw as? HTTPURLResponse)?.statusCode == 403)

        // 7. GET /api/backup/export returns a valid ZIP archive
        let (zipData, zipRespRaw) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/api/backup/export?includeSecrets=0")!)
        let zipResp = try #require(zipRespRaw as? HTTPURLResponse)
        #expect(zipResp.statusCode == 200)
        #expect(zipResp.value(forHTTPHeaderField: "Content-Type") == "application/zip")
        #expect(zipData.prefix(2) == Data([0x50, 0x4B])) // PK zip magic bytes

        await engine.stop()
    }
}
