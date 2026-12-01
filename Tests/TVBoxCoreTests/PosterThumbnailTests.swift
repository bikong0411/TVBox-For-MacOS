import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import TVBoxCore

@Suite struct PosterThumbnailTests {
    @Test func concurrentSizesShareOneDownloadAndReturningToTheGridUsesTheCache() async throws {
        let (loader, url) = try fixture()
        let small = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 80, height: 120), scale: 2))
        let large = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 160, height: 240), scale: 2))
        let resized = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 83, height: 123), scale: 2))
        #expect(small == resized)

        async let first = loader.thumbnail(for: small)
        async let second = loader.thumbnail(for: large)
        let (grid, detail) = try await (first, second)
        #expect(grid.width == 192 && grid.height == 288)
        #expect((341...342).contains(detail.width) && detail.height == 512)
        #expect(try await loader.thumbnail(for: resized) === grid)
        #expect(loader.cachedThumbnail(for: resized) === grid)
        #expect(loader.cachedThumbnail(for: large) === detail)
        #expect(PosterFixtureProtocol.counts(for: url).started == 1)
    }

    @Test func cancellingOneCardKeepsTheDownloadNeededByAnotherCard() async throws {
        let (loader, url) = try fixture()
        let request = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 80, height: 120), scale: 2))
        let second = Task { try await loader.thumbnail(for: request) }
        try await waitFor { PosterFixtureProtocol.counts(for: url).started > 0 }
        let first = Task { try await loader.thumbnail(for: request) }
        await Task.yield()
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await second.value.width == 192)
        #expect(PosterFixtureProtocol.counts(for: url).started == 1)
    }

    @Test func cancellingTheLastCardStopsTheDownloadAndAllowsALaterRetry() async throws {
        let (loader, url) = try fixture()
        let request = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 80, height: 120), scale: 2))
        let task = Task { try await loader.thumbnail(for: request) }
        try await waitFor { PosterFixtureProtocol.counts(for: url).started > 0 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await waitFor { PosterFixtureProtocol.counts(for: url).cancelled == 1 }
        #expect(try await loader.thumbnail(for: request).width == 192)
        #expect(PosterFixtureProtocol.counts(for: url).started == 2)
    }

    @Test func diskThumbnailsSurviveANewLoaderAndRefetchAfterExpiry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("poster-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (loader, url) = try fixture(cacheDirectory: directory)
        let request = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 80, height: 120), scale: 2))
        let original = try await loader.thumbnail(for: request)
        try await waitFor { (try? FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".thumbnail") }) == true }
        let reopened = makeLoader(cacheDirectory: directory)
        let cached = try await reopened.thumbnail(for: request)
        #expect(cached.width == original.width && cached.height == original.height)
        #expect(PosterFixtureProtocol.counts(for: url).started == 1)

        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -8 * 86_400)], ofItemAtPath: file.path)
        let expired = makeLoader(cacheDirectory: directory)
        #expect(try await expired.thumbnail(for: request).width == original.width)
        #expect(PosterFixtureProtocol.counts(for: url).started == 2)
    }

    @Test func aNoStoreImageIsOnlyKeptInMemory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("poster-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (loader, url) = try fixture(cacheDirectory: directory, cacheControl: "private, no-store")
        let request = try #require(PosterThumbnailRequest(url: url, size: CGSize(width: 80, height: 120), scale: 2))
        let image = try await loader.thumbnail(for: request)
        #expect(loader.cachedThumbnail(for: request) === image)
        _ = try await makeLoader(cacheDirectory: directory).thumbnail(for: request)
        #expect(PosterFixtureProtocol.counts(for: url).started == 2)
    }

    @Test func queuedDownloadsPrioritizeDetailAndSkipCancelledCards() async throws {
        let (loader, url) = try fixture(maxConcurrentDownloads: 1, delay: .milliseconds(450))
        let grid = url.appendingPathComponent("grid")
        let cancelled = url.appendingPathComponent("cancelled")
        let detail = url.appendingPathComponent("detail")
        for next in [grid, cancelled, detail] { PosterFixtureProtocol.copyFixture(from: url, to: next) }
        let size = CGSize(width: 80, height: 120)
        let initialRequest = try #require(PosterThumbnailRequest(url: url, size: size, scale: 2))
        let gridRequest = try #require(PosterThumbnailRequest(url: grid, size: size, scale: 2))
        let cancelledRequest = try #require(PosterThumbnailRequest(url: cancelled, size: size, scale: 2))
        let detailRequest = try #require(PosterThumbnailRequest(url: detail, size: size, scale: 2))
        let initial = Task { try await loader.thumbnail(for: initialRequest) }
        try await waitFor { PosterFixtureProtocol.counts(for: url).started == 1 }
        let gridLoad = Task { try await loader.thumbnail(for: gridRequest) }
        let abandoned = Task { try await loader.thumbnail(for: cancelledRequest) }
        try await Task.sleep(for: .milliseconds(25))
        let detailLoad = Task { try await loader.thumbnail(for: detailRequest, priority: .detail) }
        try await Task.sleep(for: .milliseconds(25))
        #expect([grid, cancelled, detail].allSatisfy { PosterFixtureProtocol.counts(for: $0).started == 0 })
        abandoned.cancel()
        await #expect(throws: CancellationError.self) { try await abandoned.value }
        _ = try await (initial.value, detailLoad.value, gridLoad.value)
        #expect(PosterFixtureProtocol.counts(for: detail).firstStarted < PosterFixtureProtocol.counts(for: grid).firstStarted)
        #expect(PosterFixtureProtocol.counts(for: cancelled).started == 0)
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !ready() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func makeLoader(cacheDirectory: URL? = nil, maxConcurrentDownloads: Int = 4) -> PosterThumbnailLoader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PosterFixtureProtocol.self]
        configuration.urlCache = nil
        return PosterThumbnailLoader(session: URLSession(configuration: configuration), cacheDirectory: cacheDirectory,
                                     maxConcurrentDownloads: maxConcurrentDownloads)
    }

    private func fixture(cacheDirectory: URL? = nil, cacheControl: String? = nil, maxConcurrentDownloads: Int = 4,
                         delay: DispatchTimeInterval = .milliseconds(150)) throws -> (PosterThumbnailLoader, URL) {
        let url = try #require(URL(string: "https://poster.example.invalid/\(UUID()).png"))
        let context = try #require(CGContext(data: nil, width: 1024, height: 1536, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        PosterFixtureProtocol.register(url, data: data as Data, cacheControl: cacheControl, delay: delay)
        return (makeLoader(cacheDirectory: cacheDirectory, maxConcurrentDownloads: maxConcurrentDownloads), url)
    }
}

private final class PosterFixtureProtocol: URLProtocol {
    private struct Fixture {
        let data: Data
        var cacheControl: String? = nil
        var delay: DispatchTimeInterval = .milliseconds(150)
        var started = 0
        var cancelled = 0
        var firstStarted: UInt64 = 0
    }

    private static let lock = NSLock()
    private static var fixtures: [URL: Fixture] = [:]
    private var response: DispatchWorkItem?

    static func register(_ url: URL, data: Data, cacheControl: String?, delay: DispatchTimeInterval) {
        lock.lock(); defer { lock.unlock() }
        fixtures[url] = Fixture(data: data, cacheControl: cacheControl, delay: delay)
    }

    static func copyFixture(from source: URL, to destination: URL) {
        lock.lock(); defer { lock.unlock() }
        if let fixture = fixtures[source] { fixtures[destination] = Fixture(data: fixture.data) }
    }

    static func counts(for url: URL) -> (started: Int, cancelled: Int, firstStarted: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (fixtures[url]?.started ?? 0, fixtures[url]?.cancelled ?? 0, fixtures[url]?.firstStarted ?? 0)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "poster.example.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        if Self.fixtures[url]?.started == 0 { Self.fixtures[url]?.firstStarted = DispatchTime.now().uptimeNanoseconds }
        Self.fixtures[url]?.started += 1
        let fixture = Self.fixtures[url]
        Self.lock.unlock()
        guard let fixture else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        var headers = ["Content-Type": "image/png"]
        headers["Cache-Control"] = fixture.cacheControl
        let reply = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: fixture.data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        response = work
        DispatchQueue.global().asyncAfter(deadline: .now() + fixture.delay, execute: work)
    }

    override func stopLoading() {
        response?.cancel()
        guard let url = request.url else { return }
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.fixtures[url]?.cancelled += 1
    }
}
