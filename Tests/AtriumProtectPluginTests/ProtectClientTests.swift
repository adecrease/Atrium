import Foundation
import Testing
import os
@testable import AtriumProtectPlugin

/// Minimal `URLProtocol` mock for deterministic offline `ProtectClient` REST tests.
private final class MockProtectURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        _ = lock.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.lock.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("ProtectClient REST Transport")
struct ProtectClientTests {
    private func makeMockClient(
        host: String,
        apiKey: String = "test-api-key",
        handler: @escaping MockProtectURLProtocol.Handler
    ) -> ProtectClient {
        MockProtectURLProtocol.register(host: host, handler: handler)
        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.protocolClasses = [MockProtectURLProtocol.self]
        return ProtectClient(
            configuration: ProtectClientConfiguration(
                host: host,
                port: 443,
                apiKey: apiKey,
                tlsPolicy: .system
            ),
            sessionConfiguration: urlConfig
        )
    }

    private func httpResponse(url: URL, statusCode: Int, contentType: String = "application/json") -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
    }

    @Test("Sends X-API-Key header and decodes cameras and RTSPS streams")
    func fetchesCamerasAndStreams() async throws {
        let host = "protect-\(UUID().uuidString.lowercased()).local"
        defer { MockProtectURLProtocol.unregister(host: host) }

        let client = makeMockClient(host: host, apiKey: "secret-key-123") { request in
            #expect(request.value(forHTTPHeaderField: "X-API-Key") == "secret-key-123")
            let url = request.url!

            if url.path == "/proxy/protect/integration/v1/meta/info" {
                let data = Data(#"{"applicationVersion":"5.2.42"}"#.utf8)
                return (self.httpResponse(url: url, statusCode: 200), data)
            }

            if url.path == "/proxy/protect/integration/v1/cameras" {
                let data = Data(#"[{"id":"cam1","name":"Porch","type":"UVC G3 Instant","state":"CONNECTED"}]"#.utf8)
                return (self.httpResponse(url: url, statusCode: 200), data)
            }

            if url.path == "/proxy/protect/integration/v1/cameras/cam1/rtsps-stream" {
                let data = Data(
                    #"{"high":"rtsps://192.168.1.1:7441/tokHigh?enableSrtp","medium":"rtsps://192.168.1.1:7441/tokMed?enableSrtp","low":null,"package":null}"#
                        .utf8
                )
                return (self.httpResponse(url: url, statusCode: 200), data)
            }

            return (self.httpResponse(url: url, statusCode: 404), Data())
        }
        defer { client.close() }

        let meta = try await client.fetchMetaInfo()
        #expect(meta.applicationVersion == "5.2.42")

        let cameras = try await client.fetchCameras()
        #expect(cameras.count == 1)
        #expect(cameras[0].name == "Porch")

        let streams = try await client.fetchRTSPSStreams(cameraID: "cam1")
        #expect(streams.high == "rtsps://192.168.1.1:7441/tokHigh?enableSrtp")
        #expect(streams.medium == "rtsps://192.168.1.1:7441/tokMed?enableSrtp")
        #expect(streams.low == nil)
    }

    @Test("Validates JPEG snapshot bytes and rejects non-JPEG payloads")
    func validatesSnapshotData() async throws {
        let host = "snap-\(UUID().uuidString.lowercased()).local"
        defer { MockProtectURLProtocol.unregister(host: host) }

        let client = makeMockClient(host: host) { request in
            let url = request.url!
            if url.path.contains("/good/snapshot") {
                let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])
                return (self.httpResponse(url: url, statusCode: 200, contentType: "image/jpeg"), jpeg)
            }
            return (self.httpResponse(url: url, statusCode: 200, contentType: "text/plain"), Data("not-a-jpeg".utf8))
        }
        defer { client.close() }

        let jpeg = try await client.fetchSnapshot(cameraID: "good", highQuality: true)
        #expect(jpeg.count == 8)

        await #expect(throws: ProtectError.invalidSnapshotData) {
            _ = try await client.fetchSnapshot(cameraID: "bad")
        }
    }

    @Test("Maps HTTP 401 and 404 responses to typed ProtectError values")
    func mapsHTTPErrors() async throws {
        let host = "err-\(UUID().uuidString.lowercased()).local"
        defer { MockProtectURLProtocol.unregister(host: host) }

        let client = makeMockClient(host: host) { request in
            let url = request.url!
            if url.path.hasSuffix("/cameras") {
                return (self.httpResponse(url: url, statusCode: 401), Data(#"{"error":"Unauthorized"}"#.utf8))
            }
            return (self.httpResponse(url: url, statusCode: 404), Data())
        }
        defer { client.close() }

        await #expect(throws: ProtectError.unauthorized) {
            _ = try await client.fetchCameras()
        }

        await #expect(throws: ProtectError.notFound("/cameras/missing")) {
            _ = try await client.fetchCamera(id: "missing")
        }
    }
}
