import CryptoKit
import Foundation

/// Shares downloaded JAR bytes while each Android worker keeps its own sessions.
public actor CSPComponentCache {
    struct Component: Sendable {
        let bytes: Data
        let hash: String
    }

    private struct Entry {
        let component: Component
        let expires: ContinuousClock.Instant?
    }

    private struct Waiter {
        let continuation: CheckedContinuation<Component, Error>
        let deadline: Task<Void, Never>
    }

    private struct Download {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
    }

    private let session: URLSession
    private let byteLimit: Int
    private var entries: [CSPComponent: Entry] = [:]
    private var order: [CSPComponent] = []
    private var bytesUsed = 0
    private var downloads: [CSPComponent: Download] = [:]

    public init(session: URLSession = .shared, byteLimit: Int = 64 * 1024 * 1024) {
        self.session = session
        self.byteLimit = byteLimit
    }

    func component(_ key: CSPComponent, timeout: TimeInterval = 30) async throws -> Component {
        try Task.checkCancellation()
        if let entry = entries[key] {
            if let expires = entry.expires, expires <= .now { remove(key) }
            else {
                order.removeAll { $0 == key }
                order.append(key)
                return entry.component
            }
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    await self?.detach(waiterID, from: key, error: URLError(.timedOut))
                }
                let waiter = Waiter(continuation: continuation, deadline: deadline)
                if downloads[key] != nil {
                    downloads[key]?.waiters[waiterID] = waiter
                    return
                }
                let id = UUID()
                let task = Task {
                    do {
                        let verified = try await Self.download(key, session: session)
                        finish(.success(verified), key: key, id: id)
                    } catch { finish(.failure(error), key: key, id: id) }
                }
                downloads[key] = Download(id: id, task: task, waiters: [waiterID: waiter])
            }
        } onCancel: {
            Task { await self.detach(waiterID, from: key, error: CancellationError()) }
        }
    }

    private func detach(_ id: UUID, from key: CSPComponent, error: Error) {
        guard let waiter = downloads[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.deadline.cancel()
        if downloads[key]?.waiters.isEmpty == true { downloads.removeValue(forKey: key)?.task.cancel() }
        waiter.continuation.resume(throwing: error)
    }

    private func finish(_ result: Result<Component, Error>, key: CSPComponent, id: UUID) {
        guard downloads[key]?.id == id, let download = downloads.removeValue(forKey: key) else { return }
        if case .success(let component) = result, component.bytes.count <= byteLimit {
            while entries.count >= 32 || bytesUsed + component.bytes.count > byteLimit, let oldest = order.first { remove(oldest) }
            let expires = key.algorithm == nil || key.digest == nil ? ContinuousClock.now + .seconds(60) : nil
            entries[key] = Entry(component: component, expires: expires)
            bytesUsed += component.bytes.count
            order.append(key)
        }
        for waiter in download.waiters.values {
            waiter.deadline.cancel()
            waiter.continuation.resume(with: result)
        }
    }

    private func remove(_ key: CSPComponent) {
        bytesUsed -= entries.removeValue(forKey: key)?.component.bytes.count ?? 0
        order.removeAll { $0 == key }
    }

    private static func download(_ definition: CSPComponent, session: URLSession) async throws -> Component {
        let limit = 16 * 1024 * 1024
        let data: Data
        if definition.url.isFileURL {
            let size = try definition.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= limit else { throw TVError.message("爬虫组件超过 16 MB。") }
            data = try Data(contentsOf: definition.url)
        } else {
            var request = URLRequest(url: definition.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            request.setValue("TVBoxMac/1.0", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
                throw TVError.message("无法下载爬虫组件，请刷新源配置后重试。")
            }
            var result = Data()
            for try await byte in bytes {
                guard result.count < limit else { throw TVError.message("爬虫组件超过 16 MB。") }
                result.append(byte)
            }
            data = result
        }
        try Task.checkCancellation()
        guard data.starts(with: [0x50, 0x4b]) else { throw TVError.message("下载内容不是有效的 JAR 组件，请刷新源配置。") }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let algorithm = definition.algorithm, let expected = definition.digest {
            let digest = algorithm == .sha256 ? hash : Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == expected else { throw CSPFailure.componentChecksumMismatch }
        }
        return Component(bytes: data, hash: hash)
    }
}
