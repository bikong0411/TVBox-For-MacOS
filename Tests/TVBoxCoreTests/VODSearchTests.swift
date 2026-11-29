import Foundation
import Testing
@testable import TVBoxCore

@Suite struct VODSearchTests {
    private let fixture = "https://media.example.invalid"

    private func video(_ title: String = "Example Show", year: String = "2024", urls: [String] = []) -> Video {
        Video(id: title, title: title, year: year, lines: urls.isEmpty ? [] : [PlayLine(name: "HD", episodes:
            urls.enumerated().map { Episode(name: "第\($0.offset + 1)集", url: $0.element) })])
    }

    private func availability() -> VODAvailability {
        VODAvailability(prober: NetworkProber(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [VODSearchProtocol.self]
            return configuration
        }))
    }

    @Test func hidesOnlyDefiniteFailuresAndUnsupportedProtocols() async {
        let checker = availability()
        let unavailable = video("Gone", urls: [fixture + "/gone", fixture + "/missing", "ftp://invalid.example/video"])
        let mixed = video("Mixed", urls: [fixture + "/missing", fixture + "/denied", fixture + "/timeout", fixture + "/temporary", fixture + "/ready"])
        let unspecified = video("Metadata only")
        let visible = await checker.filter([unavailable, mixed, unspecified], site: nil)
        #expect(visible.map(\.title) == ["Mixed", "Metadata only"])
        #expect(visible.first?.lines.first?.episodes.map(\.url) ==
                [fixture + "/denied", fixture + "/timeout", fixture + "/temporary", fixture + "/ready"])
        #expect(await checker.filter([unavailable], site: nil, probeLimit: 0).isEmpty)
    }

    @Test func detailPreviewFiltersKnownFailuresWhileNewChecksCanRemoveMoreEpisodes() async throws {
        let checker = availability()
        let previouslyChecked = video(urls: [fixture + "/missing"])
        #expect(await checker.filter([previouslyChecked], site: nil).isEmpty)
        let detail = video(urls: [fixture + "/missing", fixture + "/gone", fixture + "/ready"])
        let previewResult = await checker.filter([detail], site: nil, probeLimit: 0)
        let preview = try #require(previewResult.first)
        #expect(preview.lines.first?.episodes.map(\.url) == [fixture + "/gone", fixture + "/ready"])
        let updated = await checker.filter([preview], site: nil)
        #expect(updated.first?.lines.first?.episodes.map(\.url) == [fixture + "/ready"])
    }

    @Test func reusedSearchHitsHideNewlyConfirmedFailures() async {
        let checker = availability()
        let site = Site(key: "cached", name: "Fixture", type: 1, api: fixture)
        let source = VODSearchSource(subscription: "Fixture", site: site)
        let gone = video("Expired", urls: [fixture + "/gone"])
        let available = video("Available", urls: [fixture + "/missing", fixture + "/ready"])
        let knownMissingSummary = video("Bad summary")
        _ = await checker.filter([gone, available], site: site)
        await checker.rememberCatalogChecks(site: site, resolved: [knownMissingSummary.id], visible: [])
        let hits = [gone, available, knownMissingSummary].map { VODSearchHit(video: $0, source: source) }
        let visible = await checker.cachedSearchResults(hits)
        #expect(visible.map(\.video.id) == [available.id])
        #expect(visible.first?.video.lines.first?.episodes.map(\.url) == [fixture + "/ready"])
    }

    @Test func recentCacheExpiresAndRemovesOnlyMatchingEntries() {
        let start = ContinuousClock.now
        var cache = VODRecentCache<String, String>(limit: 2, lifetime: .seconds(10))
        cache.store("a", for: "source-a", now: start)
        cache.store("b", for: "source-b", now: start + .seconds(1))
        #expect(cache.value(for: "source-a", now: start + .seconds(2)) == "a")
        cache.store("c", for: "other", now: start + .seconds(3))
        #expect(cache.value(for: "source-b", now: start + .seconds(3)) == nil)
        #expect(cache.values(where: { $0.hasPrefix("source") }, now: start + .seconds(3)) == ["a"])
        cache.remove { $0.hasPrefix("source") }
        #expect(cache.value(for: "source-a", now: start + .seconds(4)) == nil)
        #expect(cache.value(for: "other", now: start + .seconds(10)) == "c")
        #expect(cache.value(for: "other", now: start + .seconds(13)) == nil)
    }

    @Test func searchRankingPreservesUntriedOrderAndFavorsFastSourcesWithResults() {
        func source(_ id: String) -> VODSearchSource {
            VODSearchSource(subscription: "Fixture", site: Site(key: id, name: id, type: 1, api: fixture + "/" + id))
        }
        let fast = source("fast"), empty = source("empty"), slow = source("slow"), unavailable = source("failed")
        let newSource = source("new"), anotherNewSource = source("another")
        let sources = [newSource, unavailable, empty, slow, anotherNewSource, fast]
        var history = VODSearchHistory()
        #expect(history.ranked(sources) == sources)
        history.record(fast, elapsed: 0.8, resultCount: 2)
        history.record(empty, elapsed: 0.3, resultCount: 0)
        history.record(slow, elapsed: 7, resultCount: 1)
        history.record(unavailable, elapsed: 1, resultCount: nil)
        #expect(history.ranked(sources) == [fast, empty, newSource, anotherNewSource, slow, unavailable])
    }

    @Test func resultIndexReplacesPreviewsAndKeepsOtherSourcesInTheSameTitleGroup() {
        let first = VODSearchSource(subscription: "B", site: Site(key: "a", name: "A", type: 1, api: fixture))
        let second = VODSearchSource(subscription: "A", site: Site(key: "b", name: "B", type: 1, api: fixture))
        let original = VODSearchHit(video: video(), source: first)
        let extra = VODSearchHit(video: video("Another Show"), source: first)
        let alternative = VODSearchHit(video: video(), source: second)
        let checked = VODSearchHit(video: video(urls: [fixture + "/ready"]), source: first)
        var index = VODSearchResultIndex()
        index.replace(first, with: [original, extra, original])
        index.replace(second, with: [alternative])
        let preview = index.snapshot()
        #expect(preview.groups.count == 2)
        #expect(preview.groups.last?.alternatives == [alternative, original])
        #expect(preview.sources == [second, first])
        index.replace(first, with: [checked])
        let verified = index.snapshot()
        #expect(verified.groups.count == 1)
        #expect(verified.groups.first?.alternatives == [alternative, checked])
        index.replace(first, with: [])
        #expect(index.snapshot().sources == [second])
        #expect(index.snapshot().groups.first?.alternatives == [alternative])
    }

    @Test func crawlerFailuresAreScopedToAnInterfaceAndLine() async throws {
        let checker = availability()
        let definition = try CSPDefinition(component: CSPComponent("https://fixture.invalid/f.jar"), api: "csp_Test")
        let first = Site(key: "one::test", name: "Source A", type: 3, api: "csp_Test", csp: definition)
        let second = Site(key: "two::test", name: "Source B", type: 3, api: "csp_Test", csp: definition)
        let movie = video(urls: ["opaque-id"])
        let line = try #require(movie.lines.first)
        let episode = try #require(line.episodes.first)
        #expect(await checker.filter([movie], site: first).count == 1)
        await checker.markCrawlerUnavailable(site: first, line: line, episode: episode)
        #expect(await checker.filter([movie], site: first).isEmpty)
        #expect(await checker.filter([movie], site: second).count == 1)
    }

    @Test func enrichesCatalogSummariesWithoutDiscardingUnknownDetails() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let service = TVService(session: URLSession(configuration: configuration))
        let site = Site(key: "cms", name: "CMS", type: 1, api: fixture + "/batch")
        let items = [video("Bad"), video("Good"), video("Unknown")]
        let checker = availability()
        let preview = await service.catalogPreview(items, site: site, availability: checker)
        #expect(preview.map(\.title) == ["Bad", "Good", "Unknown"])
        let checked = await service.checkedCatalogVideos(items, site: site, availability: checker)
        #expect(checked.map(\.title) == ["Good", "Unknown"])
        #expect(checked.first?.lines.isEmpty == true)
        let repeated = await service.catalogPreview(items, site: site, availability: checker)
        #expect(repeated == checked)
    }

    @MainActor @Test func aggregateSearchPublishesPreviewThenRemoveUnavailableResults() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let service = TVService(session: URLSession(configuration: configuration))
        let source = VODSearchSource(subscription: "Test",
            site: Site(key: "mixed", name: "Mixed", type: 1, api: fixture + "/search-mixed"))
        var results: [[String]] = []
        await service.searchAcrossSources([source], query: "Example", availability: availability(),
            onPreview: { _, hits in results.append(hits.map(\.video.id)) }) { _, hits, success in
            #expect(success)
            results.append(hits.map(\.video.id))
        }
        #expect(results == [["unrelated", "remake", "expired", "ready"], ["unrelated", "remake", "ready"]])
    }

    @Test func switchingMatchesEpisodeLabelsRatherThanArrayOffsets() throws {
        var candidate = video("Example　Show", urls: [fixture + "/ready", fixture + "/other"])
        candidate.lines[0].episodes[0].name = "EP02"
        candidate.lines[0].episodes[1].name = "EP01"
        #expect(VODMatch.titleKey(candidate) == VODMatch.titleKey(video()))
        #expect(!VODMatch.sameTitle(candidate, video(year: "2020")))
        let match = try #require(VODMatch.matchingEpisode(Episode(name: "第01集", url: "opaque"), in: candidate, singleEpisode: false))
        #expect(match.1 == 1)
        var otherSeason = video(urls: [fixture + "/ready"])
        otherSeason.lines[0].episodes[0].name = "S02E03"
        #expect(VODMatch.matchingEpisode(Episode(name: "S01E03", url: "opaque"), in: otherSeason, singleEpisode: true) == nil)
    }

    @Test func playbackSearchShowsOnlyTheTenBestDistinctSources() {
        let reference = video()
        let episode = Episode(name: "第02集", url: "opaque")
        func hit(_ key: String, id: String, year: String = "2024", episodeName: String? = nil) -> VODSearchHit {
            var item = video(year: year, urls: episodeName == nil ? [] : [fixture + "/ready"])
            item.id = id
            if let episodeName { item.lines[0].episodes[0].name = episodeName }
            return VODSearchHit(video: item, source: VODSearchSource(subscription: "Demo",
                site: Site(key: key, name: key, type: 1, api: fixture)))
        }
        let wrong = [hit("1", id: "wrong-year", year: "2020", episodeName: "EP02"),
                     hit("2", id: "wrong-episode", episodeName: "EP03")]
        let best = hit("z", id: "matching-episode", episodeName: "EP02")
        let duplicate = hit("z", id: "summary")
        let unknownYear = hit("a", id: "unknown-year", year: "", episodeName: "EP02")
        let summaries = (0..<12).map { hit("source-\($0)", id: "summary") }
        let results = VODMatch.topPlaybackSources(for: reference, episode: episode, singleEpisode: false,
                                                  from: wrong + [duplicate, unknownYear] + summaries + [best])
        #expect(results.count == 10)
        #expect(results.first == best)
        #expect(Set(results.map(\.source.id)).count == 10)
        #expect(results.allSatisfy { $0.video.id != "wrong-year" && $0.video.id != "wrong-episode" })
    }

    @MainActor @Test func aggregateSearchKeepsSuccessfulSitesWhenAnotherFails() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let service = TVService(session: URLSession(configuration: configuration))
        let sources = ["first", "second", "failed", "disabled"].map { key in
            VODSearchSource(subscription: key, site: Site(key: key, name: key, type: 1,
                api: fixture + "/search-" + key, searchable: key != "disabled"))
        }
        var hits: [VODSearchHit] = [], failures = 0
        await service.searchAcrossSources(sources, query: "Example", availability: availability()) { _, results, success in
            hits += results
            if !success { failures += 1 }
        }
        #expect(Set(hits.map(\.source.id)) == ["first", "second"])
        #expect(Set(hits.map(\.id)).count == 2)
        #expect(failures == 1)
    }

    @MainActor @Test func aggregateSearchGroupsCrawlerComponentsAndChecksEverySource() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let crawler = SearchCrawlerFixture()
        let service = TVService(session: URLSession(configuration: configuration), csp: crawler)
        func source(_ id: String, component: String, searchable: Bool = true) throws -> VODSearchSource {
            let definition = try CSPDefinition(component: CSPComponent(fixture + "/" + component), api: "csp_Test")
            return VODSearchSource(subscription: id, site: Site(key: id, name: id, type: 3,
                api: "csp_Test", searchable: searchable, csp: definition))
        }
        let direct = VODSearchSource(subscription: "Direct", site: Site(key: "direct", name: "Direct", type: 1,
            api: fixture + "/search-first"))
        let sources = try [source("a1", component: "a.jar"), source("b1", component: "b.jar"), direct,
                           source("a2", component: "a.jar"), source("a3", component: "a.jar", searchable: false)]
        var checked: [String] = []
        await service.searchAcrossSources(sources, query: "Example", availability: availability()) { source, _, success in
            #expect(success)
            checked.append(source.id)
        }
        #expect(await crawler.requested == ["a1", "a2", "b1"])
        #expect(Set(checked) == ["a1", "a2", "b1", "direct"])
        #expect(checked.count == 4)
    }

    @MainActor @Test func slowAvailabilityChecksDoNotBlockLaterCatalogs() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = TVService(session: session)
        let sources = (0..<12).map { index in
            VODSearchSource(subscription: "Fixture", site: Site(key: String(index), name: "Fixture", type: 1,
                            api: fixture + "/queue-catalog/\(index)"))
        }
        var previews = Set<String>(), finished = 0
        await service.searchAcrossSources(sources, query: "Example", availability: availability(), onPreview: { source, _ in
            previews.insert(source.id)
        }) { _, _, success in
            #expect(success)
            if finished == 0 { #expect(previews.count == sources.count) }
            finished += 1
        }
        #expect(finished == sources.count)
    }

    @MainActor @Test func playbackSearchIgnoresUnrelatedAndExpiredCatalogResults() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let service = TVService(session: URLSession(configuration: configuration))
        let site = Site(key: "mixed", name: "Mixed", type: 1, api: fixture + "/search-mixed")
        let source = VODSearchSource(subscription: "Test", site: site)
        let target = VODPlaybackSearch(video: video(), episode: Episode(name: "第01集", url: "opaque"), singleEpisode: false)
        var ids: [String] = []
        await service.searchAcrossSources([source], query: "Example", availability: availability(), matching: target) { checked, hits, success in
            #expect(checked == source)
            #expect(success)
            ids += hits.map(\.video.id)
        }
        #expect(ids == ["ready"])
    }

    @MainActor @Test func playbackSearchPausesAtAMatchAndCanResumeUncheckedSources() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VODSearchProtocol.self]
        let service = TVService(session: URLSession(configuration: configuration))
        let target = VODPlaybackSearch(video: video(), episode: Episode(name: "第01集", url: "opaque"), singleEpisode: false)
        for firstMatch in [1, 13] {
            let sources = (0..<30).map { index in
                VODSearchSource(subscription: "Test", site: Site(key: "source-\(index)", name: "Source \(index)", type: 1,
                    api: fixture + "/batch-playback/\(firstMatch)/\(index)"))
            }
            var checked = [String]()
            var matches: [VODSearchHit] = []
            await service.searchPlaybackSources(sources, for: target, availability: availability(),
                                                hasResults: { !matches.isEmpty }) { source, hits in
                checked.append(source.id)
                matches += hits
            }
            let checkedCount = firstMatch < 10 ? 4 : 14
            #expect(Set(checked) == Set(sources.prefix(checkedCount).map(\.id)))
            #expect(checked.count == checkedCount)
            #expect(matches.map(\.source.id) == ["source-\(firstMatch)"])
            #expect(matches.first?.video.lines.first?.name == "Working")

            let remaining = sources.filter { !checked.contains($0.id) }
            var resumed = [String]()
            await service.searchPlaybackSources(remaining, for: target, availability: availability(), hasResults: { false }) { source, _ in
                resumed.append(source.id)
            }
            #expect(Set(resumed) == Set(remaining.map(\.id)))
            #expect(resumed.count == remaining.count)
        }
    }

    @Test func playbackCacheExpiresAndDiscardsChangedSourceConfigurations() throws {
        let reference = video()
        let episode = Episode(name: "第01集", url: "opaque")
        let target = VODPlaybackSearch(video: reference, episode: episode, singleEpisode: false)
        let key = VODPlaybackSearchCache.Key(siteID: "current", search: target)
        let anotherEpisode = VODPlaybackSearch(video: reference, episode: Episode(name: "第02集", url: "opaque"), singleEpisode: false)
        let site = Site(key: "other", name: "Other", type: 1, api: fixture + "/old")
        let source = VODSearchSource(subscription: "Test", site: site)
        let hit = VODSearchHit(video: reference, source: source)
        var progress = VODPlaybackSearchCache.Results()
        progress.checked[site.id] = site
        progress.pages = [[hit]]
        var cache = VODPlaybackSearchCache()
        let start = Date(timeIntervalSince1970: 1000)
        cache.save(progress, for: key, now: start)
        let cached = try #require(cache.results(for: key, now: start.addingTimeInterval(119)))
        #expect(cached.retaining([source]).pages == [[hit]])
        var changed = site
        changed.api = fixture + "/new"
        let pruned = cached.retaining([VODSearchSource(subscription: "Test", site: changed)])
        #expect(pruned.checked.isEmpty && pruned.pages.isEmpty)
        #expect(cache.results(for: VODPlaybackSearchCache.Key(siteID: "current", search: anotherEpisode), now: start) == nil)
        #expect(cache.results(for: key, now: start.addingTimeInterval(120)) == nil)
    }

    @Test func playbackSearchSkipsDuplicateEndpointsAndKeepsDistinctHeaders() {
        let current = Site(key: "current", name: "Current", type: 1, api: fixture, headers: ["User-Agent": "A"])
        let sites = [
            Site(key: "duplicate-current", name: "Duplicate", type: 1, api: fixture, headers: ["user-agent": "A"]),
            Site(key: "distinct", name: "Distinct", type: 1, api: fixture, headers: ["user-agent": "B"]),
            Site(key: "duplicate-distinct", name: "Duplicate", type: 1, api: fixture, headers: ["User-Agent": "B"])
        ]
        let alternatives = VODSearchSource.playbackAlternatives(
            in: sites.map { VODSearchSource(subscription: "Test", site: $0) }, excluding: current)
        #expect(alternatives.map(\.id) == ["distinct"])
    }

    @Test func playbackCheckKeepsItsOwnAgeAndSourceIdentity() {
        let start = Date(timeIntervalSince1970: 1000)
        let source = Site(key: "checked", name: "Checked", type: 1, api: fixture)
        let hit = VODSearchHit(video: video(), source: VODSearchSource(subscription: "Test", site: source), playbackCheckedAt: start)
        var updated = source
        updated.headers = ["Referer": "https://changed.invalid/"]
        #expect(hit.hasRecentPlaybackCheck(for: source, now: start.addingTimeInterval(119)))
        #expect(!hit.hasRecentPlaybackCheck(for: source, now: start.addingTimeInterval(120)))
        #expect(!hit.hasRecentPlaybackCheck(for: updated, now: start))
    }
}

private actor SearchCrawlerFixture: CSPTransport {
    private(set) var requested: [String] = []
    func invoke(site: Site, command: CSPCommand, arguments: [String: String]) async throws -> Data {
        requested.append(site.id)
        return Data(#"{"list":[]}"#.utf8)
    }
}

private final class VODSearchProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/timeout" {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        var status = 200
        switch url.path {
        case "/gone": status = 410
        case "/missing": status = 404
        case "/denied": status = 403
        case "/temporary", "/search-failed": status = 503
        default: break
        }
        let queries = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let json: String
        var delayed = false
        if url.path.hasPrefix("/queue-probe/") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        } else if url.path.hasPrefix("/queue-catalog/") {
            let index = url.lastPathComponent
            json = #"{"list":[{"vod_id":"\#(index)","vod_name":"Example Show","vod_play_from":"HD","vod_play_url":"EP1$https://media.example.invalid/queue-probe/\#(index)"}]}"#
        } else if url.path == "/batch", queries?.contains(URLQueryItem(name: "ids", value: "Bad,Good,Unknown")) == true {
            json = #"{"list":[{"vod_id":"Bad","vod_name":"Bad","vod_play_from":"HD","vod_play_url":"正片$https://media.example.invalid/gone"},{"vod_id":"Good","vod_name":"Good","vod_play_from":"HD","vod_play_url":"正片$https://media.example.invalid/ready"}]}"#
        } else if url.path == "/search-mixed" {
            json = #"{"list":[{"vod_id":"unrelated","vod_name":"Other Show"},{"vod_id":"remake","vod_name":"Example Show","vod_year":"2025"},{"vod_id":"expired","vod_name":"Example Show","vod_year":"2024","vod_play_from":"HD","vod_play_url":"EP1$https://media.example.invalid/gone"},{"vod_id":"ready","vod_name":"Example Show","vod_year":"2024","vod_play_from":"HD","vod_play_url":"EP1$https://media.example.invalid/ready"}]}"#
        } else if url.path.hasPrefix("/batch-playback/") {
            let components = url.path.split(separator: "/")
            let found = (components.last == components.dropLast().last)
            let isDetail = queries?.contains(where: { $0.name == "ids" }) == true
            if let match = components.dropLast().last.flatMap({ Int($0) }), let index = components.last.flatMap({ Int($0) }) {
                delayed = !found && match / 10 == index / 10
            }
            if found && isDetail {
                json = #"{"list":[{"vod_id":"shared","vod_name":"Example Show","vod_year":"2024","vod_play_from":"Expired$$$Working","vod_play_url":"EP1$https://media.example.invalid/gone$$$第01集$https://media.example.invalid/ready"}]}"#
            } else if found {
                json = #"{"list":[{"vod_id":"shared","vod_name":"Example Show","vod_year":"2024"}]}"#
            } else {
                json = #"{"list":[{"vod_id":"wrong-episode","vod_name":"Example Show","vod_year":"2024","vod_play_from":"HD","vod_play_url":"EP2$https://media.example.invalid/ready"}]}"#
            }
        } else {
            json = #"{"list":[{"vod_id":"shared","vod_name":"Example Show","vod_year":"2024"}]}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        let send = { [weak self] in
            guard let self else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(json.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if delayed { DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { send() } }
        else { send() }
    }
    override func stopLoading() {}
}
