import CoreGraphics
import Foundation
import ImageIO

public struct PosterThumbnailRequest: Hashable, Sendable {
    public let url: URL
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init?(url: URL, size: CGSize, scale: CGFloat) {
        let width = size.width * scale
        let height = size.height * scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        self.url = url
        // Nearby window sizes share a cache entry when the grid resizes.
        pixelWidth = Self.bucket(width)
        pixelHeight = Self.bucket(height)
    }

    private static func bucket(_ pixels: CGFloat) -> Int {
        Int((min(pixels, 1_536) / 64).rounded(.up)) * 64
    }

    fileprivate var cacheKey: NSString { "\(pixelWidth)x\(pixelHeight) \(url.absoluteString)" as NSString }
}

public actor PosterThumbnailLoader {
    public static let shared = PosterThumbnailLoader()
    private final class ThumbnailCache: @unchecked Sendable {
        private final class Entry {
            let image: CGImage
            let expires = ContinuousClock.now.advanced(by: .seconds(300))
            init(_ image: CGImage) { self.image = image }
        }

        // NSCache synchronizes concurrent lookups and inserts.
        private let entries = NSCache<NSString, Entry>()
        init() {
            entries.totalCostLimit = 64 * 1024 * 1024
            entries.countLimit = 200
        }

        func image(for request: PosterThumbnailRequest) -> CGImage? {
            guard let entry = entries.object(forKey: request.cacheKey), entry.expires > ContinuousClock.now else { return nil }
            return entry.image
        }

        func store(_ image: CGImage, for request: PosterThumbnailRequest) {
            entries.setObject(Entry(image), forKey: request.cacheKey, cost: image.bytesPerRow * image.height)
        }
    }

    private struct Waiter {
        let request: PosterThumbnailRequest
        let continuation: CheckedContinuation<CGImage, Error>
    }

    private struct Download {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }

    private let session: URLSession
    private nonisolated let thumbnails = ThumbnailCache()
    private var downloads: [URL: Download] = [:]
    private static let decodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        return queue
    }()

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public nonisolated func cachedThumbnail(for request: PosterThumbnailRequest) -> CGImage? {
        thumbnails.image(for: request)
    }

    public func thumbnail(for request: PosterThumbnailRequest) async throws -> CGImage {
        try Task.checkCancellation()
        if let cached = cachedThumbnail(for: request) { return cached }

        let waiterID = UUID()
        let image: CGImage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(request: request, continuation: continuation)
                if downloads[request.url] != nil {
                    downloads[request.url]?.waiters[waiterID] = waiter
                    return
                }
                let id = UUID()
                let task = Task {
                    do {
                        let data = try await imageData(at: request.url)
                        try Task.checkCancellation()
                        await finishDecoding(data, url: request.url, id: id)
                    } catch {
                        fail(error, url: request.url, id: id)
                    }
                }
                downloads[request.url] = Download(id: id, task: task, waiters: [waiterID: waiter])
            }
        } onCancel: {
            Task { await self.cancel(waiterID, url: request.url) }
        }
        try Task.checkCancellation()
        return image
    }

    private func imageData(at url: URL) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url, options: .mappedIfSafe) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func cancel(_ waiterID: UUID, url: URL) {
        guard let waiter = downloads[url]?.waiters.removeValue(forKey: waiterID) else { return }
        if downloads[url]?.waiters.isEmpty == true { downloads.removeValue(forKey: url)?.task.cancel() }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func fail(_ error: Error, url: URL, id: UUID) {
        guard downloads[url]?.id == id, let download = downloads.removeValue(forKey: url) else { return }
        for waiter in download.waiters.values { waiter.continuation.resume(throwing: error) }
    }

    private func finishDecoding(_ data: Data, url: URL, id: UUID) async {
        while let download = downloads[url], download.id == id,
              let request = download.waiters.values.map(\.request).min(by: { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }) {
            let image: CGImage? = await withCheckedContinuation { continuation in
                Self.decodeQueue.addOperation { continuation.resume(returning: Self.decode(data, for: request)) }
            }
            // Keep the download registered while pixels are decoded. Views joining
            // during the decode can use these bytes, even at another size.
            guard var current = downloads[url], current.id == id else { return }
            let waiters = current.waiters.filter { $0.value.request == request }
            if !waiters.isEmpty, let image { thumbnails.store(image, for: request) }
            for (waiterID, waiter) in waiters {
                current.waiters.removeValue(forKey: waiterID)
                if let image { waiter.continuation.resume(returning: image) }
                else { waiter.continuation.resume(throwing: URLError(.cannotDecodeContentData)) }
            }
            downloads[url] = current.waiters.isEmpty ? nil : current
        }
    }

    private static func decode(_ data: Data, for request: PosterThumbnailRequest) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Double, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let scale = max(Double(request.pixelWidth) / (rotated ? height : width),
                        Double(request.pixelHeight) / (rotated ? width : height))
        let longestEdge = max(width, height)
        let maxPixels = min(1_536, min(1, scale) * longestEdge).rounded(.up)
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}
