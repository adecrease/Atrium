import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Handles HAP-IP `POST /resource` image snapshot requests with:
/// - In-flight fetch coalescing (concurrent Apple Home / Dashboard polls share one upstream fetch)
/// - Fresh TTL + optional stale-while-revalidate background refresh for instant grid loads
/// - Stale-on-error fallback so temporary NVR hiccups don't blank out HomeKit tiles
/// - Per-dimension `ImageIO` resized-JPEG cache
public actor HAPSnapshotProvider {
    public typealias Fetcher = @Sendable () async throws -> Data

    private let fetcher: Fetcher
    private let cacheTTLSeconds: TimeInterval
    private let staleWhileRevalidateSeconds: TimeInterval
    private let staleFallbackSeconds: TimeInterval

    private var cachedJPEG: Data?
    private var cachedAt: Date?
    private var resizedCache: [Int: Data] = [:]
    private var inFlightFetch: Task<Data, Error>?

    public init(
        cacheTTLSeconds: TimeInterval = 2.0,
        staleWhileRevalidateSeconds: TimeInterval = 0.0,
        staleFallbackSeconds: TimeInterval = 60.0,
        fetcher: @escaping Fetcher
    ) {
        self.cacheTTLSeconds = cacheTTLSeconds
        self.staleWhileRevalidateSeconds = staleWhileRevalidateSeconds
        self.staleFallbackSeconds = staleFallbackSeconds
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
        guard let maxPixelSize, maxPixelSize > 0 else {
            return sourceJPEG
        }
        if let cachedResized = resizedCache[maxPixelSize] {
            return cachedResized
        }
        let resized = Self.resizeJPEG(sourceJPEG, maxPixelSize: maxPixelSize) ?? sourceJPEG
        // Cap resized variants per camera to avoid unbounded dictionary growth
        if resizedCache.count >= 6 {
            resizedCache.removeAll(keepingCapacity: true)
        }
        resizedCache[maxPixelSize] = resized
        return resized
    }

    private func latestJPEG() async throws -> Data {
        let now = Date()
        if let cachedJPEG, let cachedAt {
            let age = now.timeIntervalSince(cachedAt)
            if age < cacheTTLSeconds {
                return cachedJPEG
            }
            if staleWhileRevalidateSeconds > 0, age < staleWhileRevalidateSeconds {
                startBackgroundRefreshIfNeeded()
                return cachedJPEG
            }
        }

        do {
            return try await fetchCoalesced()
        } catch {
            if let cachedJPEG,
               let cachedAt,
               Date().timeIntervalSince(cachedAt) < staleFallbackSeconds
            {
                return cachedJPEG
            }
            throw error
        }
    }

    private func startBackgroundRefreshIfNeeded() {
        guard inFlightFetch == nil else { return }
        let task = makeFetchTask()
        inFlightFetch = task
        Task { [weak self] in
            _ = try? await task.value
            await self?.clearInFlightIfMatching(task)
        }
    }

    private func fetchCoalesced() async throws -> Data {
        if let existing = inFlightFetch {
            return try await existing.value
        }
        let task = makeFetchTask()
        inFlightFetch = task
        defer {
            clearInFlightIfMatching(task)
        }
        return try await task.value
    }

    private func makeFetchTask() -> Task<Data, Error> {
        let fetch = fetcher
        return Task {
            let fresh = try await fetch()
            self.storeFreshSnapshot(fresh)
            return fresh
        }
    }

    private func storeFreshSnapshot(_ jpeg: Data) {
        self.cachedJPEG = jpeg
        self.cachedAt = Date()
        self.resizedCache.removeAll(keepingCapacity: true)
    }

    private func clearInFlightIfMatching(_ task: Task<Data, Error>) {
        if inFlightFetch == task {
            inFlightFetch = nil
        }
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
