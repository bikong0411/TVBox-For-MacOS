import SwiftUI
import TVBoxCore

@MainActor final class AggregateSearchModel: ObservableObject {
    struct Snapshot {
        var submitted = ""
        var groups: [VODSearchResultIndex.Group] = []
        var sources: [VODSearchSource] = []
        var completed = 0
        var failed = 0
        var total = 0
        var searching = false
    }

    @Published var query = ""
    @Published private(set) var snapshot = Snapshot()
    private var task: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var generation = UUID()
    private var index = VODSearchResultIndex()
    private var pending: [String: (VODSearchSource, [VODSearchHit])] = [:]
    private var completed = 0
    private var failed = 0
    private struct CacheKey: Hashable {
        let keyword: String
        let sourceID: String
    }
    private var cache = VODRecentCache<CacheKey, [VODSearchHit]>(limit: 256, lifetime: .seconds(120))

    func submit(service: TVService, sources: [VODSearchSource], availability: VODAvailability,
                onCatalog: @escaping @MainActor (VODSearchSource, TimeInterval, Int?) -> Void) {
        cancel()
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let total = keyword.isEmpty ? 0 : sources.count
        index = VODSearchResultIndex()
        completed = 0
        failed = 0
        snapshot = Snapshot(submitted: keyword, total: total, searching: total > 0)
        guard total > 0 else { return }
        let token = generation
        let currentSources = Set(sources)
        let recent = cache.values { $0.keyword == keyword }.flatMap { $0 }.filter { currentSources.contains($0.source) }
        task = Task { [weak self] in
            let cached = recent.isEmpty ? [] : await availability.cachedSearchResults(recent)
            guard !Task.isCancelled, self?.generation == token else { return }
            let cachedBySource = Dictionary(grouping: cached, by: \.source)
            if let model = self, !cachedBySource.isEmpty {
                for (source, hits) in cachedBySource { model.index.replace(source, with: hits) }
                model.publish(searching: true)
            }
            await service.searchAcrossSources(sources, query: keyword, availability: availability, onCatalog: onCatalog, onPreview: { source, results in
                guard let self, !Task.isCancelled, self.generation == token else { return }
                self.receive(source, results: results)
            }) { source, results, success in
                guard let self, !Task.isCancelled, self.generation == token else { return }
                self.completed += 1
                if !success { self.failed += 1 }
                if success {
                    let key = CacheKey(keyword: keyword, sourceID: source.id)
                    if results.isEmpty { self.cache.removeValue(for: key) }
                    else { self.cache.store(Array(results.prefix(12)), for: key) }
                }
                if success || cachedBySource[source] == nil { self.receive(source, results: results) }
                else { self.schedulePublish() }
            }
            guard let self, !Task.isCancelled, generation == token else { return }
            publish(searching: false)
            task = nil
        }
    }

    private func receive(_ source: VODSearchSource, results: [VODSearchHit]) {
        pending[source.id] = (source, results)
        if snapshot.groups.isEmpty, !results.isEmpty {
            publish(searching: true)
        } else { schedulePublish() }
    }

    private func schedulePublish() {
        guard publishTask == nil else { return }
        publishTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.publish(searching: true)
        }
    }

    private func publish(searching: Bool) {
        publishTask?.cancel(); publishTask = nil
        for (source, results) in pending.values { index.replace(source, with: results) }
        pending.removeAll(keepingCapacity: true)
        let results = index.snapshot()
        snapshot = Snapshot(submitted: snapshot.submitted, groups: results.groups, sources: results.sources,
                            completed: completed, failed: failed, total: snapshot.total, searching: searching)
    }

    func cancel() {
        generation = UUID()
        task?.cancel(); task = nil
        publishTask?.cancel(); publishTask = nil
        pending.removeAll()
    }
    func clearCachedResults() {
        cancel()
        cache.remove { _ in true }
        index = VODSearchResultIndex()
        snapshot = Snapshot()
    }
    deinit { task?.cancel(); publishTask?.cancel() }
}

struct AggregateSearchView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var model: AggregateSearchModel
    @State private var sourceID = ""
    @State private var chosen = [String: String]()
    private let columns = [GridItem(.adaptive(minimum: 165, maximum: 225), spacing: 20)]

    var body: some View {
        let snapshot = model.snapshot
        let unavailable = store.unavailableSearchKeys
        let choices = availableSources(in: snapshot, excluding: unavailable)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text(L10n.text("聚合搜索")).font(.system(size: 23, weight: .semibold))
                HStack {
                    TextField(L10n.text("搜索已导入的点播源"), text: $model.query)
                        .textFieldStyle(.roundedBorder).onSubmit(submit)
                    Button(L10n.text("搜索"), action: submit).buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    if !choices.isEmpty {
                        Picker(L10n.text("结果来源"), selection: $sourceID) {
                            Text(L10n.text("全部片源")).tag("")
                            ForEach(choices) { Text($0.name).tag($0.id) }
                        }.labelsHidden().frame(maxWidth: 230)
                    }
                }
                if snapshot.searching {
                    ProgressView(value: Double(snapshot.completed), total: Double(snapshot.total)) {
                        Text(L10n.text("正在搜索片源 · \(snapshot.completed) / \(snapshot.total)"))
                    }
                }
                if snapshot.failed > 0 {
                    Text(L10n.text("\(snapshot.failed) 个接口未能返回结果，可重试搜索。")).font(.caption).foregroundStyle(Theme.muted)
                }
                if snapshot.submitted.isEmpty {
                    Text(L10n.text("输入片名，可同时搜索已导入的点播源。")).foregroundStyle(Theme.muted)
                } else if snapshot.total == 0 {
                    EmptyViewCard(icon: "externaldrive", title: L10n.text("没有可搜索的点播源"),
                                  message: L10n.text("请先导入包含可搜索接口的点播配置。"),
                                  action: L10n.text("添加点播源")) { store.showImport(.vod) }
                } else if !snapshot.searching && choices.isEmpty {
                    EmptyViewCard(icon: "magnifyingglass", title: L10n.text("没有找到影片"),
                                  message: L10n.text("试试其他关键词、分类或影视源。"))
                } else {
                    results(snapshot.groups, excluding: unavailable)
                }
            }.padding(32)
        }
        .task(priority: .utility) { await store.prewarmSearchRuntime(waitingForCatalog: false) }
        .onChange(of: snapshot.submitted) { _ in sourceID = ""; chosen = [:] }
        .onChange(of: choices.map(\.id)) { ids in
            if !sourceID.isEmpty && !ids.contains(sourceID) { sourceID = "" }
        }
    }

    private func availableSources(in snapshot: AggregateSearchModel.Snapshot, excluding unavailable: Set<String>) -> [VODSearchSource] {
        guard !unavailable.isEmpty else { return snapshot.sources }
        var remaining = Set(snapshot.sources.map(\.id))
        for group in snapshot.groups {
            for hit in group.alternatives where !unavailable.contains(hit.id) { remaining.remove(hit.source.id) }
            if remaining.isEmpty { return snapshot.sources }
        }
        return snapshot.sources.filter { !remaining.contains($0.id) }
    }

    private func results(_ groups: [VODSearchResultIndex.Group], excluding unavailable: Set<String>) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 25) {
            ForEach(groups) { group in
                let key = group.id
                let alternatives = unavailable.isEmpty ? group.alternatives : group.alternatives.filter { !unavailable.contains($0.id) }
                let visible = alternatives.filter { sourceID.isEmpty || $0.source.id == sourceID }
                if let hit = visible.first(where: { $0.id == chosen[key] }) ?? visible.first {
                    VStack(alignment: .leading, spacing: 7) {
                        VideoCard(video: hit.video, index: 0, onHover: { store.hoverDetail($0, video: hit.video, site: hit.source.site) }) { open(hit) }
                        HStack(spacing: 5) {
                            Text(hit.source.name).lineLimit(1).help(hit.source.name)
                            Spacer(minLength: 0)
                            if alternatives.count > 1 {
                                Menu(L10n.text("换源")) {
                                    ForEach(alternatives) { option in
                                        Button(option.source.name) {
                                            if !sourceID.isEmpty && sourceID != option.source.id { sourceID = option.source.id }
                                            chosen[key] = option.id
                                        }
                                    }
                                }.fixedSize()
                            }
                        }.font(.caption).foregroundStyle(Theme.muted)
                    }
                }
            }
        }
    }

    private func submit() {
        sourceID = ""; chosen = [:]
        store.searchAll(model.query)
    }

    private func open(_ hit: VODSearchHit) {
        guard let source = store.searchSource(id: hit.source.id) else {
            store.alert = L10n.text("片源已更改，请重新搜索。")
            return
        }
        store.show(hit.video, site: source.site)
    }
}

struct PlaybackSourceSwitchButton: View {
    @EnvironmentObject var store: AppStore
    let current: Playback
    @State private var presented = false
    var body: some View {
        if current.site != nil && !current.isLive {
            Button { presented.toggle() } label: {
                Label(L10n.text("播放页换源"), systemImage: "arrow.left.arrow.right").playbackActionLabel()
            }
            .popover(isPresented: $presented) {
                PlaybackSourcePicker(current: current, presented: $presented)
                    .environmentObject(store)
            }
            .onChange(of: current.sessionID) { _ in presented = false }
        }
    }
}

private struct PlaybackSourcePicker: View {
    @EnvironmentObject var store: AppStore
    let current: Playback
    @Binding var presented: Bool
    @State private var loading = true
    @State private var results = VODPlaybackSearchCache.Results()
    @State private var sources: [VODSearchSource] = []
    @State private var initialized = false
    @State private var lastListFrame: CGRect?
    @State private var selected: VODSearchHit?
    @State private var error: String?

    private var target: VODPlaybackSearch {
        VODPlaybackSearch(video: current.video, episode: current.episode, singleEpisode: current.line.episodes.count == 1)
    }

    private var cacheKey: VODPlaybackSearchCache.Key {
        VODPlaybackSearchCache.Key(siteID: current.site?.id ?? "", search: target)
    }

    private var canLoadMore: Bool { results.checked.count < sources.count && selected == nil }

    private func options(startingAt pageIndex: Int = 0) -> [VODSearchHit] {
        results.pages.dropFirst(pageIndex).flatMap { page in
            let visible = page.filter { !results.rejected.contains($0.id) && store.isVisible($0.video, site: $0.source.site) }
            return VODMatch.topPlaybackSources(for: current.video, episode: current.episode,
                                               singleEpisode: target.singleEpisode, from: visible)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("切换播放片源")).font(.headline)
                Text("\(current.video.title) · \(current.episode.name)")
                    .lineLimit(2).foregroundStyle(Theme.muted)
            }
            if loading {
                ProgressView(value: Double(results.checked.count), total: Double(max(1, sources.count))) {
                    Text(L10n.text("正在搜索片源 · \(results.checked.count) / \(sources.count)"))
                }
            }
            if let selected { ProgressView(L10n.text("正在检查同一集…")).help(selected.source.site.name) }
            if let error { Text(error).foregroundStyle(Theme.accent) }
            let options = self.options()
            if options.isEmpty && !loading {
                Text(L10n.text("没有找到其他可用片源。")).foregroundStyle(Theme.muted)
            } else if !options.isEmpty {
                let showMore = results.checked.count < sources.count
                let listHeight = min(356, CGFloat((options.count + (showMore ? 1 : 0)) * 36 - 4))
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(options) { hit in
                            Button {
                                error = nil; selected = hit
                            } label: {
                                HStack {
                                    Text(hit.source.site.name).lineLimit(1).help(hit.source.site.name)
                                    Spacer()
                                    if !hit.video.year.isEmpty { Text(hit.video.year).foregroundStyle(Theme.muted) }
                                    Image(systemName: "chevron.right").foregroundStyle(Theme.accent)
                                }
                                .padding(.horizontal, 10).frame(minHeight: 32)
                                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(selected != nil)
                        }
                        if showMore {
                            Button(L10n.text("查看更多片源"), action: loadMore)
                                .frame(maxWidth: .infinity, minHeight: 32)
                                .disabled(loading || !canLoadMore)
                        }
                    }
                    // Keep a short list scrollable so it also supports pulling for more.
                    .padding(.bottom, showMore ? 12 : 0)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: PlaybackSourceListFrame.self,
                                                   value: geometry.frame(in: .named("playbackSourceList")))
                        }
                    }
                }
                .coordinateSpace(name: "playbackSourceList")
                .frame(height: listHeight)
                .onPreferenceChange(PlaybackSourceListFrame.self) { frame in
                    let previous = lastListFrame
                    lastListFrame = frame
                    guard let frame, let previous, abs(previous.height - frame.height) < 1,
                          frame.minY < previous.minY - 0.5, frame.maxY <= listHeight + 4 else { return }
                    loadMore()
                }
            }
        }
        .padding(18).frame(width: 380).background(Theme.background)
        .task(id: loading) {
            guard loading else { return }
            if !initialized {
                let ranked = store.prioritizedSearchSources(preferring: current.site)
                let candidates = VODSearchSource.playbackAlternatives(in: ranked, excluding: current.site)
                let direct = candidates.filter { $0.site.supported }
                let crawlers = VODSearchSource.groupingCrawlers(in: candidates)
                sources = Array(direct.prefix(6)) + Array(crawlers.prefix(2)) + direct.dropFirst(6) + crawlers.dropFirst(2)
                if let cached = store.playbackSearchCache.results(for: cacheKey) { results = cached.retaining(sources) }
                initialized = true
                if !options().isEmpty {
                    loading = false
                    return
                }
            }
            let remaining = sources.filter { results.checked[$0.id] == nil }
            let pageIndex = results.pages.count
            await store.searchService.searchPlaybackSources(remaining, for: target, availability: store.availability,
                                                       hasResults: { !options(startingAt: pageIndex).isEmpty },
                                                       onCatalog: { store.recordSearch($0, elapsed: $1, resultCount: $2) }) { source, hits in
                results.checked[source.id] = source.site
                if !hits.isEmpty {
                    if results.pages.count == pageIndex { results.pages.append(hits) }
                    else { results.pages[pageIndex] += hits }
                }
                store.playbackSearchCache.save(results, for: cacheKey)
            }
            if !Task.isCancelled { loading = false }
        }
        .task(id: selected?.id) {
            guard let selected else { return }
            do {
                try await store.switchPlaybackSource(to: selected, current: current)
                if !Task.isCancelled { presented = false }
            } catch {
                guard !Task.isCancelled else { return }
                if error is VODSwitchFailure {
                    results.rejected.insert(selected.id)
                    store.playbackSearchCache.save(results, for: cacheKey)
                }
                self.error = L10n.string(error.localizedDescription)
                self.selected = nil
                if options().isEmpty && canLoadMore { loading = true }
            }
        }
    }

    private func loadMore() {
        guard !loading, canLoadMore else { return }
        error = nil
        loading = true
    }
}

private struct PlaybackSourceListFrame: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

enum VODSwitchFailure: LocalizedError {
    case noEpisode
    var errorDescription: String? { "这个片源没有找到同一集的可播放线路。" }
}
