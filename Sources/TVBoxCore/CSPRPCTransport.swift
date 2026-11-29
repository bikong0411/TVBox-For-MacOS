import Foundation
import CryptoKit

public struct CSPWorkerConnection: Sendable {
    public let endpoint: URL
    public let token: String
    public let instanceID: UUID?
    public init(endpoint: URL, token: String, instanceID: UUID? = nil) throws {
        guard endpoint.scheme == "http", endpoint.host == "127.0.0.1", endpoint.port != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              endpoint.path.isEmpty || endpoint.path == "/",
              token.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            throw TVError.message("爬虫运行组件连接信息无效。")
        }
        self.endpoint = endpoint; self.token = token; self.instanceID = instanceID
    }
}

public protocol CSPRuntimeProvider: Sendable {
    func prepare() async
    func prewarm() async -> Bool
    func suspend() async
    func connection(componentHash: String) async throws -> CSPWorkerConnection
    func renewConnection(componentHash: String, replacing previous: CSPWorkerConnection) async throws -> CSPWorkerConnection
    func recoverAfterSearchTimeout(_ previous: CSPWorkerConnection) async
}

public extension CSPRuntimeProvider {
    func prepare() async {}
    func prewarm() async -> Bool { false }
    func suspend() async {}
    func renewConnection(componentHash: String, replacing previous: CSPWorkerConnection) async throws -> CSPWorkerConnection {
        try await connection(componentHash: componentHash)
    }
    func recoverAfterSearchTimeout(_ previous: CSPWorkerConnection) async {}
}

final class CSPNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum CSPWorkerFailure: LocalizedError {
    case sessionMissing, sessionLimit, timedOut
    var errorDescription: String? {
        switch self {
        case .sessionMissing: return "爬虫运行组件已重启，请重试当前接口。"
        case .sessionLimit: return "爬虫已达到可同时加载的接口数量，请重试当前接口。"
        case .timedOut: return "爬虫接口响应超时，请稍后重试。"
        }
    }
}

/// The Mac downloads a component as data; only the Android worker loads it.
public actor CSPRPCTransport: CSPTransport {
    private struct VerifiedComponent: Sendable {
        let bytes: Data
        let hash: String
    }

    private let runtime: any CSPRuntimeProvider
    private let upstream: URLSession
    private let local: URLSession
    private let callTimeout: TimeInterval
    private let searchTimeout: TimeInterval
    private let transientSessions: Bool
    private let backgroundIdle: Duration
    private var components: [CSPComponent: VerifiedComponent] = [:]
    private var componentOrder: [CSPComponent] = []
    private var componentBytes = 0
    private let componentCacheBytes: Int
    private var downloading: [CSPComponent: Task<VerifiedComponent, Error>] = [:]
    private var loads: [String: Task<Void, Error>] = [:]
    private var calls: [String: Task<Data, Error>] = [:]
    private var busy = false
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    private var idleTask: Task<Void, Never>?
    private var preparingForSearch = false
    public init(runtime: any CSPRuntimeProvider, session: URLSession = .shared, transientSessions: Bool = false) {
        self.init(runtime: runtime, session: session, localOverride: nil, transientSessions: transientSessions)
    }
    init(runtime: any CSPRuntimeProvider, session: URLSession, localOverride: URLSession?, transientSessions: Bool = false,
         componentCacheBytes: Int = 64 * 1024 * 1024, backgroundIdle: Duration = .seconds(60)) {
        self.runtime = runtime; upstream = session; self.transientSessions = transientSessions
        self.componentCacheBytes = componentCacheBytes
        self.backgroundIdle = backgroundIdle
        #if arch(x86_64)
        callTimeout = 180
        searchTimeout = 15
        #else
        callTimeout = 40
        searchTimeout = 8
        #endif
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]; configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = callTimeout + 10; configuration.timeoutIntervalForResource = callTimeout + 15
        local = localOverride ?? URLSession(configuration: configuration, delegate: CSPNoRedirect(), delegateQueue: nil)
    }
    private func component(_ definition: CSPComponent, timeout: TimeInterval = 30) async throws -> VerifiedComponent {
        if let cached = components[definition] {
            componentOrder.removeAll { $0 == definition }
            componentOrder.append(definition)
            return cached
        }
        if let task = downloading[definition] { return try await task.value }
        let session = upstream
        let task = Task<VerifiedComponent, Error> {
            let data: Data
            if definition.url.isFileURL {
                let size = try definition.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                guard size <= 16 * 1024 * 1024 else { throw TVError.message("爬虫组件超过 16 MB。") }
                data = try Data(contentsOf: definition.url)
            } else {
                var request = URLRequest(url: definition.url, timeoutInterval: timeout)
                // The same unversioned URL often serves a new JAR. Only our
                // already-verified in-memory task may be reused across calls.
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("no-cache", forHTTPHeaderField: "Pragma")
                request.setValue("TVBoxMac/1.0", forHTTPHeaderField: "User-Agent")
                let (bytes, response) = try await session.bytes(for: request)
                guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw TVError.message("无法下载爬虫组件，请刷新源配置后重试。") }
                var result = Data()
                for try await byte in bytes {
                    if result.count >= 16 * 1024 * 1024 { throw TVError.message("爬虫组件超过 16 MB。") }
                    result.append(byte)
                }
                data = result
            }
            guard data.starts(with: [0x50, 0x4b]) else { throw TVError.message("下载内容不是有效的 JAR 组件，请刷新源配置。") }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let algorithm = definition.algorithm, let expected = definition.digest {
                let digest = algorithm == .sha256 ? hash : Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard digest == expected else { throw CSPFailure.componentChecksumMismatch }
            }
            return VerifiedComponent(bytes: data, hash: hash)
        }
        downloading[definition] = task
        defer { downloading.removeValue(forKey: definition) }
        let verified = try await task.value
        if verified.bytes.count <= componentCacheBytes {
            while components.count >= 32 || componentBytes + verified.bytes.count > componentCacheBytes {
                let oldest = componentOrder.removeFirst()
                componentBytes -= components.removeValue(forKey: oldest)?.bytes.count ?? 0
            }
            components[definition] = verified
            componentBytes += verified.bytes.count
            componentOrder.append(definition)
        }
        return verified
    }
    public func invoke(site: Site, command: CSPCommand, arguments: [String: String]) async throws -> Data {
        try await perform(site: site, command: command, arguments: arguments).data
    }

    public func invokeForSearch(site: Site, command: CSPCommand, arguments: [String: String]) async throws -> Data {
        // A timed-out Android call restarts its Worker. Use shorter limits only
        // in the isolated search runtime, where a restart cannot interrupt playback.
        let timeout = transientSessions && (command == .search || command == .detail) ? searchTimeout : nil
        return try await perform(site: site, command: command, arguments: arguments, timeout: timeout).data
    }
    public func playback(site: Site, arguments: [String: String]) async throws -> CSPPlayback {
        let response = try await perform(site: site, command: .player, arguments: arguments)
        guard var object = try JSONSerialization.jsonObject(with: response.data) as? [String: Any], let raw = object["url"] as? String else {
            return try CSPPlayback(data: response.data, headers: site.headers)
        }
        let guestTarget = Self.guestMediaTarget(raw: raw, ticket: object["_tvboxGuestMedia"] as? String, connection: response.connection)
        guard let target = guestTarget ?? Self.proxyTarget(raw, connection: response.connection, session: response.session) else {
            return try CSPPlayback(data: response.data, headers: site.headers)
        }
        // Validate ordinary playback flags and headers before trusting any
        // runtime-local URL. No plugin-controlled flag can authorize loopback.
        object["url"] = "https://fixture.invalid/runtime-proxy-validation"
        let checked = try CSPPlayback(data: JSONSerialization.data(withJSONObject: object), headers: site.headers)
        let relay = CastMediaRelay(source: target, headers: ["Authorization": "Bearer " + response.connection.token], peer: "127.0.0.1")
        let lease = CSPPlaybackLease(relay)
        do {
            let url = try await relay.start()
            try Task.checkCancellation()
            return CSPPlayback(url: url, headers: guestTarget == nil ? checked.headers : [:], lease: lease)
        } catch { lease.stop(); throw error }
    }

    func prefetchPlayback(site: Site, arguments: [String: String]) async throws -> CSPPlayback? {
        guard transientSessions, !busy else { return nil }
        let response = try await perform(site: site, command: .player, arguments: arguments, timeout: searchTimeout)
        // A runtime-local address is tied to its worker. Resolve it again in the playback runtime.
        let result = try CSPPlayback(data: response.data, headers: site.headers)
        guard ["https", "http"].contains(result.url.scheme?.lowercased() ?? "") else { return nil }
        return result
    }
    static func guestMediaTarget(raw: String, ticket: String?, connection: CSPWorkerConnection) -> URL? {
        guard let ticket, ticket.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil,
              let url = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "http", url.user == nil, url.password == nil, url.fragment == nil,
              let host = url.host?.lowercased(), ["127.0.0.1", "localhost", "[::1]", "::1", "0.0.0.0", "192.168.127.2"].contains(host),
              let port = url.port, (1024...65535).contains(port), ![18793, 9978, 19988].contains(port) else { return nil }
        return connection.endpoint.appendingPathComponent("guest-media").appendingPathComponent(ticket)
    }

    public func beginDriveAuthorization(provider: CSPDriveProvider, playbackSite: Site, configurationSite: Site) async throws -> CSPDriveAuthorization {
        guard let playbackComponent = playbackSite.csp?.component, let configComponent = configurationSite.csp?.component else {
            throw CSPDriveAuthorization.Error.unavailable
        }
        let identity = try await component(playbackComponent).hash
        guard try await component(configComponent).hash == identity else { throw CSPDriveAuthorization.Error.unavailable }
        let home = try await invoke(site: configurationSite, command: .home, arguments: [:])
        guard let category = try Parser.catalog(home, resolveEpisodeURLs: false).categories.first(where: { provider.matches($0.name) }) else {
            throw CSPDriveAuthorization.Error.unavailable
        }
        let listing = try await invoke(site: configurationSite, command: .category, arguments: ["category": category.id, "page": "1"])
        let videos = try Parser.catalog(listing, resolveEpisodeURLs: false).videos
        guard let video = videos.first(where: { $0.title.contains("扫码") && $0.title.contains("登录") }) ??
                videos.first(where: { provider.matches($0.title) && $0.title.contains("扫码") && !$0.title.contains("注册") }) else {
            throw CSPDriveAuthorization.Error.unavailable
        }
        let response = try await perform(site: configurationSite, command: .detail, arguments: ["id": video.id])
        guard let proxy = URL(string: Self.responseMediaPath(response.connection.endpoint, session: response.session)) else {
            throw CSPDriveAuthorization.Error.unavailable
        }
        return try await CSPDriveAuthorization.begin(provider: provider, proxy: proxy, token: response.connection.token, client: local)
    }
    static func proxyTarget(_ raw: String, connection: CSPWorkerConnection, session: String) -> URL? {
        guard session.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil, raw.utf8.count <= 16_384,
              !raw.contains("\r"), !raw.contains("\n"), !raw.contains("#"),
              let expression = try? NSRegularExpression(pattern: #"^http://(?:127\.0\.0\.1|localhost|\[::1\]|192\.168\.127\.2)(?::(?:-1|[0-9]{1,5}))?/proxy\?(.+)$"#, options: [.caseInsensitive]),
              let match = expression.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let range = Range(match.range(at: 1), in: raw) else { return nil }
        return URL(string: responseMediaPath(connection.endpoint, session: session) + "?" + raw[range])
    }
    private static func responseMediaPath(_ endpoint: URL, session: String) -> String {
        endpoint.appendingPathComponent("media").appendingPathComponent(session).appendingPathComponent("proxy").absoluteString
    }

    public func prepareForSearch() async {
        guard transientSessions, !busy, idleTask == nil, !preparingForSearch, !Task.isCancelled else { return }
        preparingForSearch = true
        let ready = await runtime.prewarm()
        preparingForSearch = false
        if ready && !busy { scheduleBackgroundIdle() }
    }

    private func enterBackgroundQueue() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if busy { waiters.append((id, continuation)) }
                else {
                    idleTask?.cancel(); idleTask = nil; busy = true
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { await self.removeWaitingRequest(id) }
        }
    }

    private func removeWaitingRequest(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(throwing: CancellationError())
    }

    private func leaveBackgroundQueue() {
        if !waiters.isEmpty { waiters.removeFirst().1.resume(); return }
        busy = false
        if !preparingForSearch { scheduleBackgroundIdle() }
    }

    private func scheduleBackgroundIdle() {
        idleTask = Task { [weak self, backgroundIdle] in
            do { try await Task.sleep(for: backgroundIdle) } catch { return }
            await self?.suspendBackgroundWhenIdle()
        }
    }

    private func suspendBackgroundWhenIdle() async {
        guard !Task.isCancelled, !busy else { return }
        await runtime.suspend()
        if !Task.isCancelled { idleTask = nil }
    }

    private func perform(site: Site, command: CSPCommand, arguments: [String: String], timeout: TimeInterval? = nil) async throws -> (data: Data, connection: CSPWorkerConnection, session: String) {
        guard let definition = site.csp else { throw TVError.message("CSP 接口缺少爬虫组件信息，请刷新配置。") }
        if transientSessions { try await enterBackgroundQueue() }
        defer { if transientSessions { leaveBackgroundQueue() } }
        try Task.checkCancellation()
        await runtime.prepare()
        let verified = try await component(definition.component, timeout: timeout ?? 30)
        try Task.checkCancellation()
        var connection = try await runtime.connection(componentHash: verified.hash)
        do {
            do {
                return try await perform(verified, site: site, definition: definition, command: command, arguments: arguments, connection: connection, timeout: timeout ?? callTimeout)
            } catch CSPWorkerFailure.sessionLimit {
                try Task.checkCancellation()
                connection = try await runtime.renewConnection(componentHash: verified.hash, replacing: connection)
                return try await perform(verified, site: site, definition: definition, command: command, arguments: arguments, connection: connection, timeout: timeout ?? callTimeout)
            }
        } catch CSPWorkerFailure.timedOut where timeout != nil {
            await runtime.recoverAfterSearchTimeout(connection)
            throw CSPWorkerFailure.timedOut
        }
    }

    private func perform(_ verified: VerifiedComponent, site: Site, definition: CSPDefinition, command: CSPCommand,
                         arguments: [String: String], connection: CSPWorkerConnection, timeout: TimeInterval) async throws
        -> (data: Data, connection: CSPWorkerConnection, session: String) {
        try Task.checkCancellation()
        let identity = try JSONSerialization.data(withJSONObject: ["key": site.key, "class": definition.className, "component": verified.hash, "extend": definition.extend, "headers": site.headers], options: [.sortedKeys])
        let session = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let loadKey = connection.token + (connection.instanceID?.uuidString ?? "") + session
        try await ensureLoaded(verified, definition: definition, session: session, key: loadKey, connection: connection, timeout: timeout)
        try Task.checkCancellation()
        let encoded = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        let callKey = loadKey + command.rawValue + SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        // Discovery loads categories and recommendations together. Share only
        // concurrent identical calls; subsequent refreshes still reach the source.
        if let pending = calls[callKey] { return (try await pending.value, connection, session) }
        let task = Task<Data, Error> {
            var payload: [String: Any] = ["protocol": 1, "command": command.rawValue, "session": session, "args": arguments]
            if command == .player { payload["mediaHeaders"] = site.headers }
            let response: [String: Any]
            do { response = try await self.request(payload, connection: connection, timeout: timeout) }
            catch CSPWorkerFailure.sessionMissing {
                // Android can restart a killed Worker without rebooting the VM.
                // Reinitialize this source once; never retain a stale load cache.
                self.loads.removeValue(forKey: loadKey)
                try await self.ensureLoaded(verified, definition: definition, session: session, key: loadKey, connection: connection, timeout: timeout)
                response = try await self.request(payload, connection: connection, timeout: timeout)
            }
            guard let value = response["result"], JSONSerialization.isValidJSONObject(value) else { throw TVError.message("爬虫运行组件未返回有效的数据。") }
            return try JSONSerialization.data(withJSONObject: value)
        }
        calls[callKey] = task
        defer { calls.removeValue(forKey: callKey) }
        return (try await task.value, connection, session)
    }
    private func ensureLoaded(_ component: VerifiedComponent, definition: CSPDefinition, session: String, key: String, connection: CSPWorkerConnection, timeout: TimeInterval) async throws {
        if loads[key] == nil {
            if loads.count >= 32 { loads.removeAll() }
            loads[key] = Task {
                let module: [String: Any] = ["protocol": 1, "command": "load", "session": session, "class": definition.className,
                                             "extend": definition.extend, "sha256": component.hash, "module": component.bytes.base64EncodedString(),
                                             "transient": transientSessions]
                let response = try await self.request(module, connection: connection, timeout: timeout)
                guard response["loaded"] as? Bool == true else { throw TVError.message("爬虫组件未能完成初始化，请重试。") }
            }
        }
        do { try await loads[key]?.value }
        catch { loads.removeValue(forKey: key); throw error }
    }
    private func request(_ payload: [String: Any], connection: CSPWorkerConnection, timeout: TimeInterval) async throws -> [String: Any] {
        var request = URLRequest(url: connection.endpoint.appendingPathComponent("rpc"), timeoutInterval: timeout + 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + connection.token, forHTTPHeaderField: "Authorization")
        var timed = payload; timed["timeout"] = Int(timeout)
        request.httpBody = try JSONSerialization.data(withJSONObject: timed)
        let (bytes, response) = try await local.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < 8 * 1024 * 1024 else { throw TVError.message("爬虫返回的数据过大。") }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, [200, 504].contains(http.statusCode),
              data.count <= 8 * 1024 * 1024,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TVError.message("爬虫运行组件连接中断，请重试。")
        }
        if let error = object["error"] as? String {
            if error == "SESSION_MISSING" { throw CSPWorkerFailure.sessionMissing }
            if error == "SESSION_LIMIT" { throw CSPWorkerFailure.sessionLimit }
            let message: String
            switch error {
            case "ENTRY_CLASS_MISSING": throw CSPFailure.entryClassMissing
            case "SDK_ABI_MISMATCH": message = "此爬虫与当前运行时的接口版本不兼容，请更新对应组件或软件。"
            case "NATIVE_DEPENDENCY_MISSING": message = "此爬虫依赖的安卓原生组件未能加载。"
            case "CLASS_DEPENDENCY_MISSING": message = "此爬虫缺少所需的运行库，暂不能调用。"
            case "SPIDER_RESULT_EMPTY": message = "此接口没有返回播放或内容数据，请切换其他条目或线路，或更新源配置。"
            case "SPIDER_TIMEOUT": throw CSPWorkerFailure.timedOut
            case "WORKER_RESTART_REQUIRED", "SESSION_MISSING": message = "爬虫运行组件已重启，请重试当前接口。"
            case "MODULE_HASH_MISMATCH", "BAD_MODULE": message = "爬虫组件无效，请刷新配置后重试。"
            default: message = "爬虫接口调用失败，请重试或切换接口。"
            }
            throw TVError.message(message)
        }
        guard http.statusCode == 200 else { throw TVError.message("爬虫运行组件连接中断，请重试。") }
        return object
    }
}
