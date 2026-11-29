import Foundation

public struct VODSearchSource: Identifiable, Hashable, Sendable {
    private struct RequestIdentity: Hashable {
        let type: Int
        let request: ProbeRequestKey
        let crawler: CSPDefinition?

        init(_ site: Site) {
            type = site.type
            request = ProbeRequestKey(kind: .vod, url: site.api, headers: site.headers)
            crawler = site.csp
        }
    }

    public let subscription: String
    public let site: Site
    public var id: String { site.id }
    public var name: String { subscription + " · " + site.name }

    public init(subscription: String, site: Site) {
        self.subscription = subscription
        self.site = site
    }

    public static func playbackAlternatives(in sources: [Self], excluding current: Site?) -> [Self] {
        var seen = Set<RequestIdentity>()
        if let current { seen.insert(RequestIdentity(current)) }
        return sources.filter { $0.id != current?.id && seen.insert(RequestIdentity($0.site)).inserted }
    }

    public static func groupingCrawlers(in sources: [Self]) -> [Self] {
        var keys: [CSPComponent] = []
        var groups: [CSPComponent: [Self]] = [:]
        for source in sources {
            guard source.site.requiresCSP, let component = source.site.csp?.component else { continue }
            if groups[component] == nil { keys.append(component) }
            groups[component, default: []].append(source)
        }
        return keys.flatMap { groups[$0, default: []] }
    }

    public static func prioritized(_ sources: [Self], preferred site: Site?) -> [Self] {
        guard let site else { return sources }
        let component = site.csp?.component
        func preferred(_ source: Self) -> Bool {
            source.id == site.id || (component != nil && source.site.csp?.component == component)
        }
        return sources.filter(preferred) + sources.filter { !preferred($0) }
    }
}

public struct VODSearchHit: Identifiable, Hashable, Sendable {
    public let video: Video
    public let source: VODSearchSource
    public let playbackCheckedAt: Date?
    public var id: String { source.id + "|" + video.id }

    public init(video: Video, source: VODSearchSource, playbackCheckedAt: Date? = nil) {
        self.video = video
        self.source = source
        self.playbackCheckedAt = playbackCheckedAt
    }

    public func hasRecentPlaybackCheck(for site: Site, now: Date = Date()) -> Bool {
        guard source.site == site, let playbackCheckedAt else { return false }
        return playbackCheckedAt.addingTimeInterval(120) > now
    }
}

public struct VODSearchResultIndex {
    public struct Group: Identifiable, Equatable, Sendable {
        public let id: String
        public let alternatives: [VODSearchHit]
    }

    private var groups: [String: Group] = [:]
    private var titlesBySource: [String: Set<String>] = [:]
    private var sources: [String: VODSearchSource] = [:]
    private var orderedTitles: [String] = []
    private var orderedGroups: [Group] = []
    private var orderedSources: [VODSearchSource] = []
    private var titlesChanged = false
    private var groupsChanged = false
    private var sourcesChanged = false

    public init() {}

    public mutating func replace(_ source: VODSearchSource, with hits: [VODSearchHit]) {
        var seen = Set<String>()
        let incoming = Dictionary(grouping: hits.filter { seen.insert($0.id).inserted }) { VODMatch.titleKey($0.video) }
        let newTitles = Set(incoming.keys)
        let previous = titlesBySource[source.id] ?? []
        titlesBySource[source.id] = newTitles.isEmpty ? nil : newTitles
        let visibleSource = newTitles.isEmpty ? nil : source
        if sources[source.id] != visibleSource {
            sources[source.id] = visibleSource
            sourcesChanged = true
        }
        for title in previous.union(newTitles) {
            let old = groups[title]?.alternatives ?? []
            let added = incoming[title] ?? []
            guard added != old.filter({ $0.source.id == source.id }) else { continue }
            let alternatives = (old.filter { $0.source.id != source.id } + added).sorted {
                ($0.source.name, $0.id) < ($1.source.name, $1.id)
            }
            if old.isEmpty != alternatives.isEmpty { titlesChanged = true }
            groups[title] = alternatives.isEmpty ? nil : Group(id: title, alternatives: alternatives)
            groupsChanged = true
        }
    }

    public mutating func snapshot() -> (groups: [Group], sources: [VODSearchSource]) {
        if titlesChanged { orderedTitles = groups.keys.sorted(); titlesChanged = false }
        if groupsChanged { orderedGroups = orderedTitles.compactMap { groups[$0] }; groupsChanged = false }
        if sourcesChanged { orderedSources = sources.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }; sourcesChanged = false }
        return (orderedGroups, orderedSources)
    }
}

public struct VODSearchHistory {
    private struct Entry {
        let score: TimeInterval
        let expires: ContinuousClock.Instant
    }

    private let clock = ContinuousClock()
    private var entries: [Site: Entry] = [:]

    public init() {}

    public mutating func record(_ source: VODSearchSource, elapsed: TimeInterval, resultCount: Int?) {
        let now = clock.now
        let old = entries[source.site].flatMap { $0.expires > now ? $0.score : nil }
        // Leave untried sources in the middle. An empty response is still a successful search.
        let score = resultCount.map { min(elapsed, 18) + ($0 == 0 ? 2 : 0) } ?? 25
        if entries.count >= 2048 {
            entries = entries.filter { $0.value.expires > now }
            if entries.count >= 2048, let oldest = entries.min(by: { $0.value.expires < $1.value.expires }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
        entries[source.site] = Entry(score: old.map { 0.6 * $0 + 0.4 * score } ?? score, expires: now + .seconds(600))
    }

    public func ranked(_ sources: [VODSearchSource]) -> [VODSearchSource] {
        let now = clock.now
        return sources.map { source in
            let entry = entries[source.site]
            let score = entry.flatMap { $0.expires > now ? $0.score : nil } ?? 5
            return (source, score)
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

public struct VODPlaybackSearch: Sendable {
    public let video: Video
    public let episode: Episode
    public let singleEpisode: Bool

    public init(video: Video, episode: Episode, singleEpisode: Bool) {
        self.video = video
        self.episode = episode
        self.singleEpisode = singleEpisode
    }
}

public struct VODPlaybackSearchCache {
    public struct Key: Hashable {
        private let siteID: String
        private let videoID: String
        private let title: String
        private let episode: String
        private let singleEpisode: Bool

        public init(siteID: String, search: VODPlaybackSearch) {
            self.siteID = siteID
            videoID = search.video.id
            title = VODMatch.titleKey(search.video)
            episode = search.episode.name
            singleEpisode = search.singleEpisode
        }
    }

    public struct Results {
        public var checked: [String: Site] = [:]
        public var pages: [[VODSearchHit]] = []
        public var rejected: Set<String> = []

        public init() {}

        public func retaining(_ sources: [VODSearchSource]) -> Results {
            let sites = Dictionary(sources.map { ($0.id, $0.site) }, uniquingKeysWith: { first, _ in first })
            var result = self
            result.checked = checked.filter { sites[$0.key] == $0.value }
            result.pages = pages.map { page in page.filter { result.checked[$0.source.id] == $0.source.site } }
                .filter { !$0.isEmpty }
            result.rejected.formIntersection(result.pages.flatMap { $0.map(\.id) })
            return result
        }
    }

    private var entries: [Key: (results: Results, expires: Date)] = [:]

    public init() {}

    public func results(for key: Key, now: Date = Date()) -> Results? {
        guard let entry = entries[key], entry.expires > now else { return nil }
        return entry.results
    }

    public mutating func save(_ results: Results, for key: Key, now: Date = Date()) {
        entries = entries.filter { $0.value.expires > now }
        if entries[key] == nil, entries.count >= 16,
           let oldest = entries.min(by: { $0.value.expires < $1.value.expires }) {
            entries.removeValue(forKey: oldest.key)
        }
        entries[key] = (results, now.addingTimeInterval(120))
    }
}

public enum VODMatch {
    public static func titleKey(_ video: Video) -> String { normalized(video.title) + "|" + year(video) }

    public static func sameTitle(_ lhs: Video, _ rhs: Video) -> Bool {
        let title = normalized(lhs.title)
        guard !title.isEmpty, title == normalized(rhs.title) else { return false }
        let left = year(lhs), right = year(rhs)
        return left.isEmpty || right.isEmpty || left == right
    }

    public static func topPlaybackSources(for video: Video, episode: Episode, singleEpisode: Bool,
                                          from hits: [VODSearchHit]) -> [VODSearchHit] {
        let currentYear = year(video)
        let ranked = hits.compactMap { hit -> (hit: VODSearchHit, priority: Int)? in
            guard sameTitle(video, hit.video) else { return nil }
            let hasEpisode = matchingEpisode(episode, in: hit.video, singleEpisode: singleEpisode) != nil
            guard hasEpisode || hit.video.lines.isEmpty else { return nil }
            let sameYear = !currentYear.isEmpty && currentYear == year(hit.video)
            return (hit, (sameYear ? 2 : 0) + (hasEpisode ? 1 : 0))
        }.sorted {
            (-$0.priority, $0.hit.source.site.name, $0.hit.id) < (-$1.priority, $1.hit.source.site.name, $1.hit.id)
        }
        var shown = Set<String>()
        return Array(ranked.map(\.hit).filter { shown.insert($0.source.id).inserted }.prefix(10))
    }

    public static func matchingEpisode(_ episode: Episode, in video: Video, singleEpisode: Bool) -> (PlayLine, Int)? {
        let name = normalized(episode.name)
        let number = episodeNumber(episode.name)
        for line in video.lines {
            let exact = line.episodes.indices.filter { !name.isEmpty && normalized(line.episodes[$0].name) == name }
            if exact.count == 1 { return (line, exact[0]) }
            if let number {
                let numbered = line.episodes.indices.filter { episodeNumber(line.episodes[$0].name) == number }
                if numbered.count == 1 { return (line, numbered[0]) }
            }
        }
        let movieLabels: Set<String> = ["正片", "完整版", "播放", "movie", "full", "main", "高清", "hd", normalized(video.title)]
        if singleEpisode, movieLabels.contains(name), video.lines.allSatisfy({ $0.episodes.count == 1 }),
           let line = video.lines.first, let target = line.episodes.first, movieLabels.contains(normalized(target.name)) {
            return (line, 0)
        }
        return nil
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }
    private static func year(_ video: Video) -> String {
        let value = video.year.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.count == 4 && Int(value) != nil ? value : ""
    }
    private static func episodeNumber(_ value: String) -> Int? {
        let value = normalized(value)
        let trimmed = value.replacingOccurrences(of: #"^(?:第|episode|ep|e)|[集话話期]$"#, with: "", options: .regularExpression)
        return Int(trimmed)
    }
}

private enum VODSearchEvent: Sendable {
    case catalog(VODSearchSource, [Video])
    case completed(VODSearchSource, [VODSearchHit], success: Bool, verification: Bool)
}

public extension TVService {
    /// Look for alternatives in batches of ten. A match stops adding sources
    /// to the current batch while calls already in progress can finish.
    @MainActor func searchPlaybackSources(_ sources: [VODSearchSource], for playback: VODPlaybackSearch,
                                          availability: VODAvailability, hasResults: @escaping @MainActor () -> Bool,
                                          onCatalog: (@MainActor (VODSearchSource, TimeInterval, Int?) -> Void)? = nil,
                                          onSource: @MainActor (VODSearchSource, [VODSearchHit]) -> Void) async {
        var remaining = sources.filter { $0.site.searchable && supports($0.site) }[...]
        while !remaining.isEmpty && !Task.isCancelled {
            let batch = remaining.prefix(10)
            remaining.removeFirst(batch.count)
            var checked = Set<VODSearchSource.ID>()
            await runSearchAcrossSources(Array(batch), query: playback.video.title, availability: availability,
                                         matching: playback, pauseAfterMatch: hasResults, onCatalog: onCatalog, onPreview: nil) { source, hits, _ in
                checked.insert(source.id)
                onSource(source, hits)
            }
            if hasResults() || Task.isCancelled || checked.isEmpty { return }
            // A candidate can be rejected while the already-started calls finish.
            // In that case finish searching the current batch before continuing.
            let unchecked = batch.filter { !checked.contains($0.id) }
            if !unchecked.isEmpty { remaining = (unchecked + remaining)[...] }
        }
    }

    /// Search the first result page of each interface, publishing as it finishes.
    func searchAcrossSources(_ sources: [VODSearchSource], query: String, availability: VODAvailability,
                              matching playback: VODPlaybackSearch? = nil,
                              onCatalog: (@MainActor (VODSearchSource, TimeInterval, Int?) -> Void)? = nil,
                              onPreview: (@MainActor (VODSearchSource, [VODSearchHit]) -> Void)? = nil,
                              onSource: @MainActor (VODSearchSource, [VODSearchHit], Bool) -> Void) async {
        await runSearchAcrossSources(sources, query: query, availability: availability, matching: playback,
                                     pauseAfterMatch: nil, onCatalog: onCatalog, onPreview: onPreview, onSource: onSource)
    }

    private func runSearchAcrossSources(_ sources: [VODSearchSource], query: String, availability: VODAvailability,
                                        matching playback: VODPlaybackSearch?, pauseAfterMatch: (@MainActor () -> Bool)?,
                                        onCatalog: (@MainActor (VODSearchSource, TimeInterval, Int?) -> Void)?,
                                        onPreview: (@MainActor (VODSearchSource, [VODSearchHit]) -> Void)?,
                                        onSource: @MainActor (VODSearchSource, [VODSearchHit], Bool) -> Void) async {
        let candidates = sources.filter { $0.site.searchable && supports($0.site) }
        let maxConcurrentSources = pauseAfterMatch == nil ? 8 : 4
        let crawlers = VODSearchSource.groupingCrawlers(in: candidates)
        await withTaskGroup(of: VODSearchEvent.self) { group in
            var direct = candidates.lazy.filter { !$0.site.requiresCSP }.makeIterator()
            var crawler = crawlers.makeIterator()
            var toVerify: ArraySlice<(VODSearchSource, [Video])> = []
            var verifying = 0
            func enqueueVerification() {
                guard verifying < 4, let (source, videos) = toVerify.popFirst() else { return }
                verifying += 1
                group.addTask {
                    let checked = await self.checkedCatalogVideos(videos, site: source.site, availability: availability, probeLimit: 4)
                    return .completed(source, checked.map { VODSearchHit(video: $0, source: source) }, success: true, verification: true)
                }
            }
            func enqueue(_ source: VODSearchSource) {
                group.addTask {
                    let began = ProcessInfo.processInfo.systemUptime
                    let catalog: Catalog
                    do {
                        catalog = try await self.catalog(site: source.site, search: query, timeout: playback == nil ? 8 : 5, backgroundSearch: true)
                    } catch {
                        if !Task.isCancelled { await onCatalog?(source, ProcessInfo.processInfo.systemUptime - began, nil) }
                        return .completed(source, [], success: false, verification: false)
                    }
                    guard !Task.isCancelled else { return .completed(source, [], success: false, verification: false) }
                    await onCatalog?(source, ProcessInfo.processInfo.systemUptime - began, catalog.videos.count)
                    if let playback {
                        let checked = await self.playbackCandidate(in: catalog.videos, site: source.site, matching: playback, availability: availability)
                        let hits = checked.map { [VODSearchHit(video: $0, source: source, playbackCheckedAt: Date())] } ?? []
                        return .completed(source, hits, success: true, verification: false)
                    }
                    if source.site.supported {
                        if let onPreview {
                            let preview = await self.catalogPreview(catalog.videos, site: source.site, availability: availability)
                            if !Task.isCancelled, !preview.isEmpty {
                                await onPreview(source, preview.map { VODSearchHit(video: $0, source: source) })
                            }
                        }
                        return .catalog(source, catalog.videos)
                    }
                    let checked = await availability.filter(catalog.videos, site: source.site, probeLimit: 0)
                    return .completed(source, checked.map { VODSearchHit(video: $0, source: source) }, success: true, verification: false)
                }
            }
            // The current Android worker is shared by every JAR. Keep one
            // crawler in flight, including its detail lookup for source switching.
            let directSlots = crawlers.isEmpty ? maxConcurrentSources : maxConcurrentSources - 1
            for _ in 0..<directSlots {
                guard let source = direct.next() else { break }
                enqueue(source)
            }
            if let source = crawler.next() { enqueue(source) }
            var schedulingPaused = false
            while let event = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); break }
                switch event {
                case .catalog(let source, let videos):
                    if let next = direct.next() { enqueue(next) }
                    toVerify.append((source, videos))
                    enqueueVerification()
                case .completed(let source, let hits, let success, let verification):
                    await onSource(source, hits, success)
                    guard !Task.isCancelled else { group.cancelAll(); return }
                    if !schedulingPaused, let pauseAfterMatch { schedulingPaused = await pauseAfterMatch() }
                    if verification {
                        verifying -= 1
                        enqueueVerification()
                    } else if !schedulingPaused, let next = source.site.requiresCSP ? crawler.next() : direct.next() { enqueue(next) }
                }
            }
        }
    }

    private func playbackCandidate(in videos: [Video], site: Site, matching playback: VODPlaybackSearch,
                                   availability: VODAvailability) async -> Video? {
        let matchingTitle = videos.filter { VODMatch.sameTitle(playback.video, $0) }
        let titleKey = VODMatch.titleKey(playback.video)
        let exactYear = matchingTitle.filter { VODMatch.titleKey($0) == titleKey }
        let otherYear = matchingTitle.filter { VODMatch.titleKey($0) != titleKey }
        for video in exactYear + otherYear {
            guard !Task.isCancelled else { return nil }
            let loaded = video.lines.isEmpty ? (try? await detail(video: video, site: site, timeout: 5, backgroundSearch: true)) : video
            guard let loaded, VODMatch.sameTitle(playback.video, loaded),
                  var candidate = await availability.filter([loaded], site: site, probeLimit: 0).first else { continue }
            while !Task.isCancelled,
                  let (line, index) = VODMatch.matchingEpisode(playback.episode, in: candidate, singleEpisode: playback.singleEpisode),
                  let lineIndex = candidate.lines.firstIndex(of: line) {
                var sample = candidate
                sample.lines = [PlayLine(name: line.name, episodes: [line.episodes[index]])]
                if !(await availability.filter([sample], site: site, probeLimit: 1)).isEmpty { return candidate }
                candidate.lines[lineIndex].episodes.remove(at: index)
                if candidate.lines[lineIndex].episodes.isEmpty { candidate.lines.remove(at: lineIndex) }
            }
        }
        return nil
    }
}
