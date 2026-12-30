import AtriumSDK
import Foundation

// MARK: - Dyson Cloud One-Time Credential Importer (Email OTP)

public enum DysonCloudError: Error, LocalizedError, Sendable, Equatable {
    case provisionFailed(Int)
    case accountNotActive(String)
    case otpRateLimited
    case invalidCredentialsOrOTP
    case httpError(Int, String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .provisionFailed(let code): return "Dyson API provision handshake failed (HTTP \(code))."
        case .accountNotActive(let status): return "MyDyson account status is '\(status)' (expected ACTIVE)."
        case .otpRateLimited: return "Dyson OTP rate limited (HTTP 429). Wait a few minutes before requesting another code."
        case .invalidCredentialsOrOTP: return "Dyson rejected the email OTP code or MyDyson password."
        case .httpError(let code, let msg): return "Dyson cloud error (HTTP \(code)): \(msg)"
        case .invalidResponse(let msg): return "Unexpected Dyson cloud response: \(msg)"
        }
    }
}

public protocol DysonHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionDysonHTTPTransport: DysonHTTPTransport {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 45
            self.session = URLSession(configuration: cfg)
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, resp) = try await session.data(for: request)
        guard let http = resp as? HTTPURLResponse else {
            throw DysonCloudError.invalidResponse("Non-HTTP response")
        }
        return (data, http)
    }
}

public struct DysonImportedDevice: Sendable, Equatable {
    public let device: DysonStoredDevice
    public let localMQTTPassword: String

    public init(device: DysonStoredDevice, localMQTTPassword: String) {
        self.device = device
        self.localMQTTPassword = localMQTTPassword
    }
}

/// One-time MyDyson cloud client (`appapi.cp.dyson.com`) used solely to retrieve and decrypt
/// permanent local MQTT credentials for Dyson fans via email OTP. Never used at runtime.
public struct DysonCloudClient: Sendable {
    private let host: String
    private let transport: any DysonHTTPTransport

    public init(
        countryCode: String = "US",
        transport: any DysonHTTPTransport = URLSessionDysonHTTPTransport()
    ) {
        self.host = countryCode.uppercased() == "CN"
            ? "https://appapi.cp.dyson.cn"
            : "https://appapi.cp.dyson.com"
        self.transport = transport
    }

    /// Step 1: Provisions the client IP, verifies the account is ACTIVE, and emails a 6-digit OTP code.
    /// Returns the `challengeId` needed for Step 2.
    public func requestEmailOTP(email: String, countryCode: String) async throws -> String {
        try await provisionAPI()

        let region = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let effectiveRegion = region.isEmpty ? "US" : region

        // Check account status
        let statusURL = try makeURL(
            path: "/v3/userregistration/email/userstatus",
            query: [URLQueryItem(name: "country", value: effectiveRegion)]
        )
        let (statusData, statusHTTP) = try await sendJSON(
            method: "POST",
            url: statusURL,
            body: ["email": .string(email)],
            bearerToken: nil
        )
        guard (200..<300).contains(statusHTTP.statusCode) else {
            throw DysonCloudError.httpError(statusHTTP.statusCode, "Account status check failed")
        }
        struct StatusResp: Decodable { let accountStatus: String? }
        let accountStatus = (try? JSONDecoder().decode(StatusResp.self, from: statusData))?.accountStatus ?? "UNKNOWN"
        guard accountStatus.uppercased() == "ACTIVE" else {
            throw DysonCloudError.accountNotActive(accountStatus)
        }

        // Request email OTP challenge
        let authURL = try makeURL(
            path: "/v3/userregistration/email/auth",
            query: [
                URLQueryItem(name: "country", value: effectiveRegion),
                URLQueryItem(name: "culture", value: "en-US"),
            ]
        )
        let (authData, authHTTP) = try await sendJSON(
            method: "POST",
            url: authURL,
            body: ["email": .string(email)],
            bearerToken: nil
        )
        if authHTTP.statusCode == 429 {
            throw DysonCloudError.otpRateLimited
        }
        guard (200..<300).contains(authHTTP.statusCode) else {
            throw DysonCloudError.httpError(authHTTP.statusCode, "Email OTP request failed")
        }
        struct AuthResp: Decodable { let challengeId: String? }
        guard let challengeID = (try? JSONDecoder().decode(AuthResp.self, from: authData))?.challengeId,
              !challengeID.isEmpty
        else {
            throw DysonCloudError.invalidResponse("Missing challengeId in Dyson OTP response")
        }
        return challengeID
    }

    /// Step 2: Verifies the email OTP + MyDyson password, fetches `/v2/provisioningservice/manifest`,
    /// and AES-decrypts every fan's permanent local MQTT password.
    public func verifyOTPAndFetchDevices(
        email: String,
        password: String,
        challengeID: String,
        otpCode: String
    ) async throws -> [DysonImportedDevice] {
        let verifyURL = try makeURL(path: "/v3/userregistration/email/verify", query: [])
        let (verifyData, verifyHTTP) = try await sendJSON(
            method: "POST",
            url: verifyURL,
            body: [
                "email": .string(email),
                "password": .string(password),
                "challengeId": .string(challengeID),
                "otpCode": .string(otpCode.trimmingCharacters(in: .whitespacesAndNewlines)),
            ],
            bearerToken: nil
        )
        if verifyHTTP.statusCode == 400 || verifyHTTP.statusCode == 401 || verifyHTTP.statusCode == 403 {
            throw DysonCloudError.invalidCredentialsOrOTP
        }
        guard (200..<300).contains(verifyHTTP.statusCode) else {
            throw DysonCloudError.httpError(verifyHTTP.statusCode, "OTP verification failed")
        }

        struct VerifyResp: Decodable {
            let token: String?
            let tokenType: String?
        }
        guard let verifyResp = try? JSONDecoder().decode(VerifyResp.self, from: verifyData),
              let token = verifyResp.token, !token.isEmpty
        else {
            throw DysonCloudError.invalidResponse("Missing bearer token in Dyson verify response")
        }

        // Fetch device manifest and decrypt local MQTT credentials
        try await provisionAPI()
        let manifestURL = try makeURL(path: "/v2/provisioningservice/manifest", query: [])
        let (manifestData, manifestHTTP) = try await sendJSON(
            method: "GET",
            url: manifestURL,
            body: nil,
            bearerToken: token
        )
        guard (200..<300).contains(manifestHTTP.statusCode) else {
            throw DysonCloudError.httpError(manifestHTTP.statusCode, "Device manifest request failed")
        }

        return try Self.parseManifest(manifestData)
    }

    /// Parses Dyson `/v2/provisioningservice/manifest` JSON array into `DysonImportedDevice` values,
    /// extracting firmware-encoded variants (`438E`/`438K`/`438M`, `527E`/`527K`/`527M`, `358E`/`358K`/`358M`).
    public static func parseManifest(_ data: Data) throws -> [DysonImportedDevice] {
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DysonCloudError.invalidResponse("Manifest response was not a JSON array")
        }

        var imported: [DysonImportedDevice] = []
        for raw in array {
            guard let serial = raw["Serial"] as? String, !serial.isEmpty,
                  let encryptedCreds = raw["LocalCredentials"] as? String, !encryptedCreds.isEmpty
            else {
                continue // Skip lights / unsupported accessories without local MQTT credentials
            }

            let rawProductType = (raw["ProductType"] as? String) ?? (raw["type"] as? String) ?? ""
            // Skip robot vacuums (N223, 276, 277)
            if ["N223", "276", "277"].contains(rawProductType.uppercased()) {
                continue
            }

            let name = ((raw["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "Dyson \(serial)"
            let version = (raw["Version"] as? String) ?? ""
            let variant = (raw["variant"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let effectiveTopicType = resolveMQTTProductType(
                productType: rawProductType,
                variant: variant,
                firmwareVersion: version
            )

            let localPassword = try DysonCredentialCrypto.decryptLocalCredentials(encryptedCreds)
            let stored = DysonStoredDevice(
                serial: serial,
                name: name,
                productType: effectiveTopicType,
                host: nil,
                firmwareVersion: version.isEmpty ? nil : version,
                isEnabled: true
            )
            imported.append(DysonImportedDevice(device: stored, localMQTTPassword: localPassword))
        }
        return imported
    }

    public static func resolveMQTTProductType(
        productType: String,
        variant: String?,
        firmwareVersion: String
    ) -> String {
        let base = productType.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let variant, !variant.isEmpty, ["438", "527", "358"].contains(base) {
            return "\(base)\(variant)"
        }
        if ["438", "527", "358"].contains(base), firmwareVersion.count >= 4 {
            let prefix = String(firmwareVersion.prefix(4)).uppercased()
            if prefix.hasPrefix(base) {
                let fourth = prefix.last!
                if fourth == "E" || fourth == "K" || fourth == "M" {
                    return "\(base)\(fourth)"
                }
            } else if prefix == "ECG2" && base == "358" {
                return "358E"
            }
        }
        return base.isEmpty ? "438" : base
    }

    private func provisionAPI() async throws {
        let url = try makeURL(path: "/v1/provisioningservice/application/Android/version", query: [])
        let (_, http) = try await sendJSON(method: "GET", url: url, body: nil, bearerToken: nil)
        guard (200..<300).contains(http.statusCode) else {
            throw DysonCloudError.provisionFailed(http.statusCode)
        }
    }

    private func makeURL(path: String, query: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(string: host + path) else {
            throw DysonCloudError.invalidResponse("Malformed Dyson cloud URL for \(path)")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw DysonCloudError.invalidResponse("Could not assemble URL for \(path)")
        }
        return url
    }

    private func sendJSON(
        method: String,
        url: URL,
        body: [String: JSONValue]?,
        bearerToken: String?
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.setValue("android client", forHTTPHeaderField: "User-Agent")
        if let bearerToken {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return try await transport.send(req)
    }
}
