import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Handles HAP-IP `POST /resource` image snapshot requests with short-lived caching and
/// native macOS `ImageIO` JPEG resizing.
public actor HAPSnapshotProvider {
    public typealias Fetcher = @Sendable () async throws -> Data

    private let fetcher: Fetcher
    private let cacheTTLSeconds: TimeInterval

    private var cachedJPEG: Data?
    private var cachedAt: Date?

    public init(cacheTTLSeconds: TimeInterval = 2.0, fetcher: @escaping Fetcher) {
        self.cacheTTLSeconds = cacheTTLSeconds
        self.fetcher = fetcher
    }

    /// Processes a `POST /resource` JSON body from Apple Home and returns a JPEG HTTP response.
    public func handleResourceRequest(_ requestBody: Data) async -> HAPHTTPResponse {
        guard let json = try? JSONSerialization.jsonObject(with: requestBody) as? [String: Any],
              let resourceType = json["resource-type"] as? String,
              resourceType == "image"
        else {
            return .badRequest
        }

        let targetWidth = json["image-width"] as? Int
        let targetHeight = json["image-height"] as? Int

        do {
            let maxDim = requestedMaxPixelDimension(width: targetWidth, height: targetHeight)
            let outputJPEG = try await fetchJPEG(maxPixelSize: maxDim)
            return .jpeg(outputJPEG)
        } catch {
            return .internalError
        }
    }

    /// Returns the latest cached or freshly fetched JPEG snapshot, optionally resized to `maxPixelSize`.
    public func fetchJPEG(maxPixelSize: Int? = nil) async throws -> Data {
        let sourceJPEG = try await latestJPEG()
        if let maxPixelSize, maxPixelSize > 0 {
            return Self.resizeJPEG(sourceJPEG, maxPixelSize: maxPixelSize) ?? sourceJPEG
        }
        return sourceJPEG
    }

    private func latestJPEG() async throws -> Data {
        if let cachedJPEG, let cachedAt, Date().timeIntervalSince(cachedAt) < cacheTTLSeconds {
            return cachedJPEG
        }
        let fresh = try await fetcher()
        self.cachedJPEG = fresh
        self.cachedAt = Date()
        return fresh
    }

    private func requestedMaxPixelDimension(width: Int?, height: Int?) -> Int? {
        let dims = [width, height].compactMap { $0 }.filter { $0 > 0 }
        guard let maxDim = dims.max() else { return nil }
        return max(160, min(maxDim, 1920))
    }

    /// Fast native `ImageIO` thumbnail resize preserving aspect ratio (no AppKit/UIKit needed).
    public static func resizeJPEG(_ jpegData: Data, maxPixelSize: Int, quality: Double = 0.82) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let destData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            destData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let destProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, thumbnail, destProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return destData as Data
    }
}
