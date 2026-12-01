import Foundation
import CryptoKit
import Testing
@testable import TVBoxCore

private struct RecoveryRuntime: CSPRuntimeProvider {
    let worker: CSPWorkerConnection
    var replacement: CSPWorkerConnection?
    func connection(componentHash: String) async throws -> CSPWorkerConnection { worker }
    func renewConnection(componentHash: String, replacing previous: CSPWorkerConnection) async throws -> CSPWorkerConnection {
        #expect(previous.token == worker.token)
        return replacement ?? worker
    }
}

private actor WarmingRuntime: CSPRuntimeProvider {
    private var startup: CheckedContinuation<Void, Never>?
    private var startupFinished = false
    private(set) var warmups = 0
    private(set) var suspensions = 0

    func prewarm() async -> Bool {
        warmups += 1
        if !startupFinished { await withCheckedContinuation { startup = $0 } }
        return true
    }

    func finishStartup() {
        startupFinished = true
        startup?.resume()
        startup = nil
    }
    func suspend() async { suspensions += 1 }
    func connection(componentHash: String) async throws -> CSPWorkerConnection {
        throw TVError.message("Unexpected search request")
    }
}

@Suite struct CSPRPCRecoveryTests {
    @Test func prewarmedSearchRuntimeIsReclaimedAfterItBecomesIdle() async throws {
        let runtime = WarmingRuntime()
        let idle: Duration = .milliseconds(40)
        let transport = CSPRPCTransport(runtime: runtime, session: .shared, localOverride: nil,
                                        transientSessions: true, backgroundIdle: idle)
        let launch = Task { await transport.prepareForSearch() }
        let clock = ContinuousClock()
        let startDeadline = clock.now + .seconds(2)
        while await runtime.warmups == 0, clock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: idle * 2)
        #expect(await runtime.warmups == 1)
        #expect(await runtime.suspensions == 0)
        await runtime.finishStartup()
        await launch.value
        let idleDeadline = clock.now + .seconds(2)
        while await runtime.suspensions == 0, clock.now < idleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await runtime.warmups == 1)
        #expect(await runtime.suspensions == 1)
    }

    @Test func componentCacheEvictsTheLeastRecentlyUsedJarAtItsByteBudget() async throws {
        let prefix = UUID().uuidString
        let token = SHA256.hash(data: Data(prefix.utf8)).map { String(format: "%02x", $0) }.joined()
        RecoveryProtocol.register(token, persistent: false)
        defer { _ = RecoveryProtocol.counts(token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try #require(URL(string: "http://127.0.0.1:18793"))
        let runtime = RecoveryRuntime(worker: try CSPWorkerConnection(endpoint: endpoint, token: token))
        let transport = CSPRPCTransport(runtime: runtime, session: session, localOverride: session, componentCacheBytes: 8)
        for id in ["a", "b", "a", "c", "a", "b"] {
            let component = try CSPComponent("https://jar.fixture.invalid/\(prefix)/\(id)")
            let definition = try CSPDefinition(component: component, api: "csp_Fixture")
            let site = Site(key: id, name: id, type: 3, api: "csp_Fixture", csp: definition)
            _ = try await transport.invoke(site: site, command: .home, arguments: [:])
        }
        #expect(RecoveryProtocol.downloads(prefix) == ["a", "b", "c", "b"])
    }

    @Test func searchAndPlaybackShareAVerifiedJarButLoadTheirOwnWorkers() async throws {
        let prefix = UUID().uuidString
        let options = URLSessionConfiguration.ephemeral
        options.protocolClasses = [RecoveryProtocol.self]
        let session = URLSession(configuration: options)
        defer { session.invalidateAndCancel() }
        let endpoint = try #require(URL(string: "http://127.0.0.1:18793"))
        let tokens = ["search", "play"].map { name in
            SHA256.hash(data: Data((prefix + name).utf8)).map { String(format: "%02x", $0) }.joined()
        }
        for token in tokens { RecoveryProtocol.register(token, persistent: false) }
        let cache = CSPComponentCache(session: session)
        let search = CSPRPCTransport(runtime: RecoveryRuntime(worker: try CSPWorkerConnection(endpoint: endpoint, token: tokens[0])),
                                     session: session, localOverride: session, transientSessions: true, componentCache: cache)
        let foreground = CSPRPCTransport(runtime: RecoveryRuntime(worker: try CSPWorkerConnection(endpoint: endpoint, token: tokens[1])),
                                         session: session, localOverride: session, componentCache: cache)
        let bytes = Data([0x50, 0x4b, 1, 2])
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let address = "https://jar.fixture.invalid/\(prefix)/shared"
        let component = try CSPComponent("\(address);sha256;\(hash)")
        let definition = try CSPDefinition(component: component, api: "csp_Fixture")
        let site = Site(key: "fixture", name: "Fixture", type: 3, api: "csp_Fixture", csp: definition)

        async let result = search.invokeForSearch(site: site, command: .detail, arguments: ["id": "1"])
        async let play = foreground.playback(site: site, arguments: ["id": "direct"])
        let (_, playback) = try await (result, play)
        #expect(playback.url.absoluteString == "https://media.fixture.invalid/episode.mp4")
        #expect(RecoveryProtocol.downloads(prefix) == ["shared"])
        for token in tokens { #expect(RecoveryProtocol.counts(token).loads == 1) }

        let changed = try CSPComponent("\(address);sha256;\(String(repeating: "0", count: 64))")
        await #expect(throws: CSPFailure.componentChecksumMismatch) { try await cache.component(changed) }
        #expect(RecoveryProtocol.downloads(prefix) == ["shared"])
    }

    @Test func prefetchReturnsDirectMediaAndLeavesRuntimeLocalOrLoginResultsForForeground() async throws {
        let jar = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jar")
        try Data([0x50, 0x4b, 1, 2]).write(to: jar)
        defer { try? FileManager.default.removeItem(at: jar) }
        let token = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        RecoveryProtocol.register(token, persistent: false)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try #require(URL(string: "http://127.0.0.1:18793"))
        let runtime = RecoveryRuntime(worker: try CSPWorkerConnection(endpoint: endpoint, token: token))
        let background = TVService(csp: CSPRPCTransport(runtime: runtime, session: session, localOverride: session, transientSessions: true))
        let foreground = TVService(csp: CSPRPCTransport(runtime: runtime, session: session, localOverride: session))
        let definition = try CSPDefinition(component: CSPComponent(jar.absoluteString), api: "csp_Fixture")
        let site = Site(key: "fixture", name: "Fixture", type: 3, api: "csp_Fixture", csp: definition)
        let line = PlayLine(name: "Fixture", episodes: [])
        let direct = Episode(name: "Direct", url: "direct")
        let result = try await background.prefetchPlayback(site: site, line: line, episode: direct)
        #expect(result?.url.absoluteString == "https://media.fixture.invalid/episode.mp4")
        #expect(result?.headers["Referer"] == "https://media.fixture.invalid/")
        #expect(result?.lease == nil)
        #expect(try await foreground.prefetchPlayback(site: site, line: line, episode: direct) == nil)
        let local = Episode(name: "Proxy", url: "local")
        await #expect(throws: (any Error).self) { try await background.prefetchPlayback(site: site, line: line, episode: local) }
        let login = Episode(name: "Login", url: "login")
        await #expect(throws: CSPPlaybackAuthorization.self) { try await background.prefetchPlayback(site: site, line: line, episode: login) }
        let limits = RecoveryProtocol.timeouts(token)
        #expect(limits["player"]?.count == 3)
        #expect(limits["player"]?.allSatisfy { $0 <= 15 } == true)
    }

    @Test func backgroundSearchAndMatchingDetailHaveShorterWorkerTimeouts() async throws {
        let jar = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jar")
        try Data([0x50, 0x4b, 1, 2]).write(to: jar)
        defer { try? FileManager.default.removeItem(at: jar) }
        let token = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        RecoveryProtocol.register(token, persistent: false)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try #require(URL(string: "http://127.0.0.1:18793"))
        let runtime = RecoveryRuntime(worker: try CSPWorkerConnection(endpoint: endpoint, token: token))
        let isolated = TVService(csp: CSPRPCTransport(runtime: runtime, session: session, localOverride: session, transientSessions: true))
        let foreground = TVService(csp: CSPRPCTransport(runtime: runtime, session: session, localOverride: session))
        let definition = try CSPDefinition(component: CSPComponent(jar.absoluteString), api: "csp_Fixture")
        let site = Site(key: "fixture", name: "Fixture", type: 3, api: "csp_Fixture", csp: definition)
        do {
            _ = try await isolated.catalog(site: site, search: "slow", backgroundSearch: true)
            Issue.record("The slow source should time out")
        } catch {
            #expect(error.localizedDescription.contains("超时"))
        }
        _ = try await isolated.catalog(site: site, search: "fast", backgroundSearch: true)
        let title = Video(id: "1", title: "Fixture")
        _ = try await isolated.detail(video: title, site: site, backgroundSearch: true)
        _ = try await isolated.detail(video: title, site: site)
        _ = try await foreground.catalog(site: site, search: "fast", backgroundSearch: true)
        let limits = RecoveryProtocol.timeouts(token)
        #if arch(x86_64)
        let (short, normal) = (15, 180)
        #else
        let (short, normal) = (8, 40)
        #endif
        #expect(limits["search"]?.first == short && limits["search"]?.last == normal)
        #expect(limits["detail"] == [short, normal])
        #expect(limits["load"]?.first == short && limits["load"]?.last == normal)
    }

    @Test func searchCanContinueWhenTheWorkerHitsItsSessionLimit() async throws {
        let jar = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jar")
        try Data([0x50, 0x4b, 1, 2]).write(to: jar)
        defer { try? FileManager.default.removeItem(at: jar) }
        let endpoint = try #require(URL(string: "http://127.0.0.1:18793"))
        let firstToken = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        let secondToken = SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format: "%02x", $0) }.joined()
        RecoveryProtocol.register(firstToken, persistent: false, loadError: ["error": "SESSION_LIMIT"])
        RecoveryProtocol.register(secondToken, persistent: false)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let runtime = RecoveryRuntime(worker: try CSPWorkerConnection(endpoint: endpoint, token: firstToken),
                                      replacement: try CSPWorkerConnection(endpoint: endpoint, token: secondToken))
        let transport = CSPRPCTransport(runtime: runtime, session: session, localOverride: session)
        let definition = try CSPDefinition(component: CSPComponent(jar.absoluteString), api: "csp_Fixture")
        let site = Site(key: "fixture", name: "Fixture", type: 3, api: "csp_Fixture", csp: definition)
        let data = try await transport.invoke(site: site, command: .search, arguments: ["query": "fixture"])
        #expect((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["list"] != nil)
        let full = RecoveryProtocol.counts(firstToken)
        let renewed = RecoveryProtocol.counts(secondToken)
        #expect(full.loads == 1 && full.calls == 0)
        #expect(renewed.loads == 2 && renewed.calls == 2)
    }

    @Test func entryMismatchAndMissingLibrariesHaveDifferentMessagesWithoutRetry() async throws {
        for code in ["ENTRY_CLASS_MISSING", "CLASS_DEPENDENCY_MISSING", "SDK_ABI_MISMATCH"] {
            let jar=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jar")
            try Data([0x50,0x4b,1,2]).write(to:jar);defer{try? FileManager.default.removeItem(at:jar)}
            let token=SHA256.hash(data:Data(UUID().uuidString.utf8)).map{String(format:"%02x",$0)}.joined()
            RecoveryProtocol.register(token,persistent:false,loadError:["error":code])
            let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[RecoveryProtocol.self]
            let session=URLSession(configuration:config);defer{session.invalidateAndCancel()}
            let transport=CSPRPCTransport(runtime:RecoveryRuntime(worker:try CSPWorkerConnection(endpoint:URL(string:"http://127.0.0.1:18793")!,token:token)),session:session,localOverride:session)
            let site=Site(key:"fixture",name:"Fixture",type:3,api:"csp_Fixture",csp:try CSPDefinition(component:CSPComponent(jar.absoluteString),api:"csp_Fixture"))
            do {_ = try await transport.invoke(site:site,command:.home,arguments:[:]);Issue.record("Expected component error")}
            catch {
                #expect(error.localizedDescription.contains(code == "ENTRY_CLASS_MISSING" ? "入口不存在" : code == "SDK_ABI_MISMATCH" ? "版本不兼容" : "缺少所需的运行库"))
            }
            let counts=RecoveryProtocol.counts(token);#expect(counts.loads==1 && counts.calls==0)
        }
    }
    @Test func restartedWorkerReloadsOnceAndDoesNotLoopOnPersistentSessionLoss() async throws {
        for persistent in [false,true] {
            let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let jar=root.appendingPathComponent("fixture.jar");try Data([0x50,0x4b,1,2]).write(to: jar)
            let token=SHA256.hash(data: Data(UUID().uuidString.utf8)).map { String(format:"%02x",$0) }.joined()
            RecoveryProtocol.register(token,persistent:persistent)
            let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[RecoveryProtocol.self]
            let session=URLSession(configuration:config)
            defer { session.invalidateAndCancel() }
            let transport=CSPRPCTransport(runtime: RecoveryRuntime(worker:try CSPWorkerConnection(endpoint:URL(string:"http://127.0.0.1:18793")!,token:token)),session:session,localOverride:session)
            let site=Site(key:"fixture",name:"Recovery",type:3,api:"csp_Fixture",csp:try CSPDefinition(component:CSPComponent(jar.absoluteString),api:"csp_Fixture"))
            do {
                let data=try await transport.invoke(site:site,command:.home,arguments:[:])
                #expect(!persistent)
                #expect((try JSONSerialization.jsonObject(with:data) as? [String:Any])?["list"] != nil)
            } catch {
                #expect(persistent)
                #expect(error.localizedDescription.contains("重启"))
            }
            let counts=RecoveryProtocol.counts(token)
            #expect(counts.loads==2 && counts.calls==2)
        }
    }
}
private final class RecoveryProtocol: URLProtocol {
    private struct State {var loads=0;var calls=0;let persistent:Bool;var loadError:[String:Any]?;var timeouts: [String: [Int]] = [:]}
    private static let lock=NSLock()
    private static var states:[String:State]=[:]
    private static var jarRequests: [String: [String]] = [:]
    static func register(_ token:String,persistent:Bool,loadError:[String:Any]?=nil) {lock.lock();defer{lock.unlock()};states[token]=State(persistent:persistent,loadError:loadError)}
    static func counts(_ token:String)->(loads:Int,calls:Int) {lock.lock();defer{lock.unlock()};let state=states.removeValue(forKey:token)!;return(state.loads,state.calls)}
    static func timeouts(_ token: String) -> [String: [Int]] {
        lock.lock(); defer { lock.unlock() }
        return states.removeValue(forKey: token)?.timeouts ?? [:]
    }
    static func downloads(_ key: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return jarRequests.removeValue(forKey: key) ?? []
    }
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        do {
            if let url = request.url, url.host == "jar.fixture.invalid" {
                let key = url.deletingLastPathComponent().lastPathComponent
                Self.lock.lock()
                Self.jarRequests[key, default: []].append(url.lastPathComponent)
                Self.lock.unlock()
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data([0x50, 0x4b, 1, 2]))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            var body=request.httpBody ?? Data()
            if body.isEmpty,let stream=request.httpBodyStream {
                stream.open();defer{stream.close()};var bytes=[UInt8](repeating:0,count:4096)
                while stream.hasBytesAvailable {let count=stream.read(&bytes,maxLength:bytes.count);if count<=0{break};body.append(contentsOf:bytes.prefix(count))}
            }
            let payload = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let command = payload["command"] as! String
            let token=request.value(forHTTPHeaderField:"Authorization")!.replacingOccurrences(of:"Bearer ",with:"")
            Self.lock.lock();var state=Self.states[token]!
            state.timeouts[command, default: []].append(payload["timeout"] as! Int)
            let response:[String:Any]
            if command=="load" {state.loads+=1;response=state.loadError ?? ["loaded":true]}
            else if (payload["args"] as? [String: String])?["query"] == "slow" { state.calls += 1; response = ["error": "SPIDER_TIMEOUT"] }
            else if command == "detail" { state.calls += 1; response = ["result": ["list": [["vod_id": "1", "vod_name": "Fixture"]]]] }
            else if command == "player" {
                state.calls += 1
                let result: [String: Any]
                switch (payload["args"] as? [String: String])?["id"] {
                case "local": result = ["url": "http://127.0.0.1:20001/episode.mp4", "parse": 0]
                case "login": result = ["qr": "https://login.fixture.invalid/scan", "url": ""]
                default: result = ["url": "https://media.fixture.invalid/episode.mp4", "header": ["Referer": "https://media.fixture.invalid/"]]
                }
                response = ["result": result]
            }
            else {state.calls+=1;response=state.persistent || state.calls==1 ? ["error":"SESSION_MISSING"] : ["result":["list":[]]]}
            Self.states[token]=state;Self.lock.unlock()
            let status = response["error"] as? String == "SPIDER_TIMEOUT" ? 504 : 200
            client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:nil)!,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:try JSONSerialization.data(withJSONObject:response));client?.urlProtocolDidFinishLoading(self)
        } catch {client?.urlProtocol(self,didFailWithError:error)}
    }
    override func stopLoading() {}
}
