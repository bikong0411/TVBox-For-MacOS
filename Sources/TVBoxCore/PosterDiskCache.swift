import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class PosterDiskCache: @unchecked Sendable {
    private struct Entry {
        let size: Int
        let date: Date
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "local.tvboxmac.poster-cache", qos: .utility)
    private var entries: [URL: Entry]?
    private var bytesUsed = 0
    private let byteLimit = 128 * 1024 * 1024
    private let entryLimit = 1200
    private let maximumFileSize = 2 * 1024 * 1024
    private let lifetime: TimeInterval = 7 * 24 * 60 * 60

    init(directory: URL) { self.directory = directory }

    func load(_ request: PosterThumbnailRequest) async -> CGImage? {
        guard let url = location(for: request) else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.read(url)) }
        }
    }

    func store(_ image: CGImage, for request: PosterThumbnailRequest) {
        guard let url = location(for: request) else { return }
        queue.async { self.write(image, to: url) }
    }

    private func location(for request: PosterThumbnailRequest) -> URL? {
        guard let scheme = request.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let hash = SHA256.hash(data: Data(request.cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash).appendingPathExtension("thumbnail")
    }

    private func metadata(for url: URL) -> Entry? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maximumFileSize,
              let date = values.contentModificationDate, Date().timeIntervalSince(date) < lifetime else { return nil }
        return Entry(size: size, date: date)
    }

    private func read(_ url: URL) -> CGImage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard metadata(for: url) != nil, let data = try? Data(contentsOf: url), data.count <= maximumFileSize,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, (1...1536).contains(width),
              let height = info[kCGImagePropertyPixelHeight] as? Int, (1...1536).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            remove(url)
            return nil
        }
        return image
    }

    private func write(_ image: CGImage, to url: URL) {
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let format = opaque ? UTType.jpeg : UTType.png
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, format.identifier as CFString, 1, nil) else { return }
        let options = opaque ? [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary : nil
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination), bytes.length <= maximumFileSize else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            loadInventory()
            try (bytes as Data).write(to: url, options: .atomic)
            bytesUsed += bytes.length - (entries?[url]?.size ?? 0)
            entries?[url] = Entry(size: bytes.length, date: .now)
            trim()
        } catch {
            // A thumbnail remains usable in memory when the cache directory is unavailable.
        }
    }

    private func loadInventory() {
        guard entries == nil else { return }
        entries = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        for url in files where url.pathExtension == "thumbnail" && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            if let entry = metadata(for: url) {
                entries?[url] = entry
                bytesUsed += entry.size
            } else { remove(url) }
        }
    }

    private func trim() {
        guard let entries, bytesUsed > byteLimit || entries.count > entryLimit else { return }
        for (url, _) in entries.sorted(by: { $0.value.date < $1.value.date }) {
            guard bytesUsed > byteLimit || (self.entries?.count ?? 0) > entryLimit else { break }
            remove(url)
        }
    }

    private func remove(_ url: URL) {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { return }
        try? FileManager.default.removeItem(at: url)
        bytesUsed -= entries?.removeValue(forKey: url)?.size ?? 0
    }
}
