import SwiftUI
import AppKit
import AVKit
import VLCKit
import TVBoxCore
import UniformTypeIdentifiers

enum Section: String, CaseIterable, Identifiable {
    case discover = "发现", search = "聚合搜索", live = "电视直播", favorites = "我的收藏", history = "播放记录", sources = "配置管理", network = "网络探测"
    var id: String { rawValue }
    var title: String { L10n.string(rawValue) }
    var icon: String {
        switch self { case .discover: return "square.grid.2x2"; case .search: return "magnifyingglass"; case .live: return "tv"; case .favorites: return "heart"; case .history: return "clock.arrow.circlepath"; case .sources: return "slider.horizontal.3"; case .network: return "network" }
    }
}

struct DetailSelection: Identifiable {
    let presentationID = UUID()
    var video: Video
    var site: Site?
    var resume: LibraryEntry?
    var id: String { (site?.key ?? "demo") + video.id }
}

struct Playback {
    let sessionID = UUID()
    var video: Video
    var site: Site?
    var line: PlayLine
    var index: Int
    var headers: [String: String]
    var isLive: Bool = false
    var catchupProgramme: Programme?
    var resolvedEpisode: Episode? = nil
    var resolvedHeaders: [String: String]? = nil
    var webPageURL: URL? = nil
    var cspLease: CSPPlaybackLease? = nil
    var episode: Episode { line.episodes[index] }
}

private struct PreparedEpisode {
    let session: UUID
    let index: Int
    let url: URL
    let headers: [String: String]
    let webPage: URL?
    let expires: ContinuousClock.Instant
}

enum LiveSourceSort: String, CaseIterable, Identifiable {
    case latency, original
    var id: String { rawValue }
    var title: String { L10n.string(self == .latency ? "时延从低到高" : "原始顺序") }
}

enum LiveLayout: String, CaseIterable, Identifiable {
    case list, grid
    var id: String { rawValue }
    var title: String { L10n.string(self == .list ? "列表" : "平铺") }
    var icon: String { self == .list ? "list.bullet" : "square.grid.2x2" }
}

@MainActor final class LiveBrowserState: ObservableObject {
    @Published var group = "全部"
    @Published var query = ""
    @Published var grouping: ChannelGrouping {
        didSet {
            if oldValue != grouping { group = "全部"; defaults.set(grouping.rawValue, forKey: "live.channel-grouping.v1") }
        }
    }
    @Published var layout: LiveLayout {
        didSet { if oldValue != layout { defaults.set(layout.rawValue, forKey: "live.layout.v1") } }
    }
    @Published var sourceSort: LiveSourceSort {
        didSet { if oldValue != sourceSort { defaults.set(sourceSort.rawValue, forKey: "live.source-sort.v1") } }
    }
    private let defaults: UserDefaults
    var lastChannelID: String?
    init(defaults: UserDefaults) {
        self.defaults = defaults
        grouping = ChannelGrouping(rawValue: defaults.string(forKey: "live.channel-grouping.v1") ?? "") ?? .automatic
        layout = LiveLayout(rawValue: defaults.string(forKey: "live.layout.v1") ?? "") ?? .grid
        sourceSort = LiveSourceSort(rawValue: defaults.string(forKey: "live.source-sort.v1") ?? "") ?? .latency
    }
    func reset() { group = "全部"; query = ""; lastChannelID = nil }
}

@MainActor final class PlayerController: ObservableObject {
    // The system player is reserved for AirPlay / PiP and custom HTTP headers.
    // Ordinary playback uses the independent VLC framework bundled in the app.
    let player = AVPlayer()
    let dlna = DLNACastingController()
    private(set) var nativeSession: VLCPlaybackSession?
    private(set) var mpvSession: MPVPlaybackSession?
    var preferMPV = false
    @Published private(set) var componentNotice: String?
    var playbackEngine: String { L10n.string(systemPlayback ? "系统播放" : mpvSession != nil ? "IINA 组件 · mpv" : "内置 VLC") }
    private var castTask: Task<Void, Never>?
    private var pendingCast: (device: DLNADevice, direct: Bool)?
    @Published private(set) var systemPlayback = false
    private var nativeVolume: Double = 1
    private var nativeMuted = false
    private var clockTask: Task<Void, Never>?
    private var nativeSeekTask: Task<Void, Never>?
    private var pendingPiP = false
    @Published private(set) var airPlayPreparing = false
    @Published private(set) var airPlayConnected = false {
        didSet {
            guard oldValue != airPlayConnected else { return }
            if airPlayConnected {
                airPlayActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "AirPlay 视频投屏")
            } else if let airPlayActivity {
                ProcessInfo.processInfo.endActivity(airPlayActivity)
                self.airPlayActivity = nil
            }
        }
    }
    private var airPlayActivity: NSObjectProtocol?
    @Published private(set) var airPlayMessage: String?
    @Published private(set) var airPlayDiagnostic: String?
    private var airPlayToken = UUID()
    private var airPlayItemObservation: NSKeyValueObservation?
    private var airPlayTimeout: Task<Void, Never>?
    private var airPlayCandidate: AVPlayerItem?
    private var airPlayRouteSelected = false
    private var airPlayStarting = false
    private var airPlaySeekStarted = false
    private var airPlaySeekCompleted = false
    private var airPlayResumePosition: Double = 0
    private var airPlayResumePaused = false
    private var airPlaySeekTimeout: Task<Void, Never>?
    private var airPlayFailureObserver: NSObjectProtocol?
    private let airPlayStartTimeout: TimeInterval
    private var routeObservation: NSKeyValueObservation?
    var position: Double { if dlna.connected { return dlna.state.position }; return systemPlayback ? max(0, player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0) : (mpvSession?.position ?? nativeSession?.position ?? 0) }
    var duration: Double { if dlna.connected { return dlna.state.duration }; let value = systemPlayback ? (player.currentItem?.duration.seconds ?? 0) : (mpvSession?.duration ?? nativeSession?.duration ?? 0); return value.isFinite && value > 0 ? value : 0 }
    var playing: Bool { dlna.connected ? dlna.state.playing : systemPlayback ? player.rate != 0 : (mpvSession?.playing ?? nativeSession?.playing ?? false) }
    var volume: Double { dlna.connected ? (dlna.state.volume ?? 0) : systemPlayback ? Double(player.volume) : nativeVolume }
    var muted: Bool { dlna.connected ? (dlna.state.muted ?? false) : systemPlayback ? player.isMuted : nativeMuted }
    var effectiveRate: Float { dlna.connected ? 1 : (systemPlayback ? rate : mpvSession?.effectiveRate ?? nativeSession?.effectiveRate ?? rate) }
    var canSeek: Bool {
        guard ready, !dlna.connecting, currentRequest?.isLive != true, duration > 0 else { return false }
        return dlna.connected ? dlna.state.canSeek : systemPlayback ? true : (mpvSession?.seekable ?? nativeSession?.seekable ?? false)
    }
    var canPause: Bool { !dlna.connected || !dlna.state.playing || dlna.state.canPause }
    var canVolume: Bool { !dlna.connected || dlna.state.canVolume }
    var canMute: Bool { !dlna.connected || dlna.state.canMute }
    var canUseVLCPlayback: Bool {
        if preferMPV { return true }
        return currentRequest?.headers.keys.allSatisfy { ["user-agent", "referer", "referrer"].contains($0.lowercased()) } ?? true
    }
    func setVolume(_ value: Double) { guard value.isFinite else { return }; if dlna.connected { dlna.setVolume(value); return }; nativeVolume = min(1, max(0, value)); player.volume = Float(nativeVolume); nativeSession?.setVolume(nativeVolume); mpvSession?.setVolume(nativeVolume) }
    func toggleMute() { if dlna.connected { dlna.toggleMute(); return }; nativeMuted = !muted; player.isMuted = nativeMuted; nativeSession?.setMuted(nativeMuted); mpvSession?.setMuted(nativeMuted) }
    func pause() { buffering = false; if dlna.connected { dlna.pause() } else if systemPlayback { airPlayResumePaused = true; player.pause() } else { nativeSession?.pause(); mpvSession?.pause() } }
    func togglePlayback() {
        guard !dlna.connecting else { return }
        if dlna.connected { dlna.togglePlayback(); return }
        if playing { pause() }
        else if systemPlayback { airPlayResumePaused = false; if duration > 0 && position >= duration - 0.1 { seek(to: 0) }; player.playImmediately(atRate: rate) }
        else { if mpvSession?.reachedEnd == true || (duration > 0 && position >= duration - 0.1) { seek(to: 0) }; nativeSession?.play(); mpvSession?.play() }
    }
    func seek(to seconds: Double) {
        guard canSeek, seconds.isFinite else { return }
        nativeSeekTask?.cancel(); pendingKeyboardSeek = nil
        let target = min(max(0, seconds), duration)
        if dlna.connected { dlna.seek(to: target) }
        else if systemPlayback { player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        else { nativeSession?.seek(to: target); mpvSession?.seek(to: target) }
    }
    func useSystemPlayback() {
        if dlna.selectedDevice != nil { returnToLocal(); }
        guard !systemPlayback, let request = currentRequest else { return }
        let resume = position, paused = ready && !playing
        nativeVolume = volume; nativeMuted = muted
        clearAttempt(); systemPlayback = true
        videoSurface.setSystemPlayback(true)
        begin(request.episode, headers: request.headers, position: request.isLive ? 0 : resume, isLive: request.isLive, resumePaused: paused)
    }
    /// Opening the cast popover or changing tabs never calls this method.
    /// Preparing the system route leaves the current decoder and line intact.
    func prepareAirPlayRoute() {
        guard !systemPlayback, ready, let request = currentRequest, airPlayCandidate == nil else { return }
        cancelAirPlayPreparation(); let token = UUID(); airPlayToken = token
        player.allowsExternalPlayback = true
        airPlayPreparing = true; airPlayMessage = "正在准备 AirPlay，当前视频继续播放…"
        guard let url = URL(string: request.episode.url), ["http", "https", "file"].contains(url.scheme ?? "") else {
            airPlayPreparing = false; airPlayMessage = "此片源不支持 AirPlay 直投，可使用 DLNA。"; return
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: request.headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": request.headers]))
        airPlayCandidate = item; player.pause(); player.volume = Float(nativeVolume); player.isMuted = nativeMuted
        airPlayItemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.airPlayToken == token, self.player.currentItem === item else { return }
                if item.status == .readyToPlay {
                    if !self.airPlayStarting { self.airPlayMessage = "请选择 AirPlay 设备；取消选择不会打断当前播放。" }
                    self.commitAirPlayRouteIfNeeded()
                } else if item.status == .failed {
                    self.failAirPlay("系统播放器无法加载此片源，未完成 AirPlay 投屏。本机继续播放，可尝试“安卓电视 · DLNA”。", error: item.error)
                }
            }
        }
        player.replaceCurrentItem(with: item)
        airPlayFailureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, self.airPlayToken == token else { return }
                self.failAirPlay("AirPlay 播放中断，已返回本机。可尝试“安卓电视 · DLNA”。", error: error)
            }
        }
        airPlayTimeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            guard let self, self.airPlayToken == token, !self.systemPlayback else { return }
            self.failAirPlay("AirPlay 视频加载超时，未完成投屏。本机继续播放，可尝试“安卓电视 · DLNA”。")
        }
    }
    func cancelAirPlayPreparation() {
        let hadAirPlay = airPlayCandidate != nil || airPlayStarting || airPlayConnected || airPlayRouteSelected
        airPlayToken = UUID(); airPlayTimeout?.cancel(); airPlayTimeout = nil
        airPlaySeekTimeout?.cancel(); airPlaySeekTimeout = nil
        if let observer = airPlayFailureObserver { NotificationCenter.default.removeObserver(observer) }; airPlayFailureObserver = nil
        airPlayItemObservation = nil; airPlayCandidate = nil; airPlayPreparing = false; airPlayMessage = nil; airPlayDiagnostic = nil
        airPlayConnected = false; airPlayStarting = false; airPlayRouteSelected = false
        airPlaySeekStarted = false; airPlaySeekCompleted = false
        if !systemPlayback { player.pause(); if hadAirPlay { player.allowsExternalPlayback = false }; player.replaceCurrentItem(with: nil) }
    }
    /// The system route flag is selection/transport information, not a successful
    /// handoff. Keep the native decoder until the candidate clock really runs.
    func airPlayRouteChanged(_ active: Bool) {
        airPlayRouteSelected = active
        if active {
            if systemPlayback { confirmSystemAirPlayRoute() } else { commitAirPlayRouteIfNeeded() }
        }
        else if airPlayConnected && systemPlayback && (nativeSession != nil || mpvSession != nil) { useVLCPlayback() }
        else if airPlayStarting { failAirPlay("AirPlay 连接已断开，本机继续播放。") }
        else { airPlayConnected = false; if systemPlayback { airPlayPreparing = false; airPlayTimeout?.cancel() } }
    }
    private func confirmSystemAirPlayRoute() {
        guard !airPlayConnected, !airPlayPreparing, let item = player.currentItem else { return }
        airPlayPreparing = true; airPlayMessage = "正在确认 AirPlay 视频输出…"
        airPlayResumePaused = player.rate == 0
        if airPlayResumePaused { player.isMuted = true; player.playImmediately(atRate: rate) }
        let token = airPlayToken, requestToken = generation
        airPlayTimeout?.cancel()
        airPlayTimeout = Task { @MainActor [weak self, weak item] in
            let deadline = Date().addingTimeInterval(self?.airPlayStartTimeout ?? 25)
            var previous: Double?
            while Date() < deadline {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, let item, self.airPlayToken == token, self.generation == requestToken,
                      self.airPlayRouteSelected, self.player.currentItem === item else { return }
                let clock = self.player.currentTime().seconds
                if item.status == .readyToPlay, let previous, clock.isFinite, clock > previous + 0.15, self.player.timeControlStatus == .playing {
                    self.airPlayConnected = true; self.airPlayPreparing = false; self.airPlayMessage = nil
                    self.player.isMuted = self.nativeMuted
                    if self.airPlayResumePaused { self.player.pause() }; return
                }
                if previous == nil, clock.isFinite { previous = clock }
            }
            guard let self, self.airPlayToken == token else { return }
            self.failAirPlay("AirPlay 未开始播放，已保留本机播放。可尝试 DLNA。")
        }
    }
    private func commitAirPlayRouteIfNeeded() {
        guard !systemPlayback, airPlayRouteSelected, let item = airPlayCandidate else { return }
        let token = airPlayToken, requestToken = generation
        if !airPlayStarting {
            airPlayStarting = true; airPlayPreparing = true
            airPlayResumePosition = currentRequest?.isLive == true ? 0 : position; airPlayResumePaused = !playing
            airPlayMessage = "已选择 AirPlay 设备，正在等待视频开始播放…"
            // Starting the external transport must not depend on a seek callback
            // from a paused remote player. Mute the candidate during handoff so
            // the current decoder is the only audible local playback.
            player.isMuted = true; player.playImmediately(atRate: rate)
            airPlayTimeout?.cancel()
            airPlayTimeout = Task { @MainActor [weak self, weak item] in
                let deadline = Date().addingTimeInterval(self?.airPlayStartTimeout ?? 25)
                var previous: Double?
                while Date() < deadline {
                    do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                    guard let self, let item, self.airPlayToken == token, self.generation == requestToken, self.player.currentItem === item else { return }
                    if item.status == .failed { self.failAirPlay("AirPlay 无法读取这段视频，本机继续播放。可尝试 DLNA。", error: item.error); return }
                    self.commitAirPlayRouteIfNeeded()
                    guard self.airPlaySeekCompleted, item.status == .readyToPlay else { continue }
                    let clock = self.player.currentTime().seconds
                    if clock.isFinite, let previous, clock > previous + 0.15, self.player.timeControlStatus == .playing {
                        self.airPlayResumePaused = !self.playing
                        self.nativeSession?.pause(); self.mpvSession?.pause()
                        self.systemPlayback = true; self.videoSurface.setSystemPlayback(true)
                        self.airPlayConnected = true; self.airPlayPreparing = false; self.airPlayMessage = nil
                        self.airPlayCandidate = nil; self.airPlayStarting = false
                        self.player.isMuted = self.nativeMuted
                        if self.airPlayResumePaused { self.player.pause() }
                        self.endToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                            Task { @MainActor in if self?.generation == requestToken { self?.onEnd?() } }
                        }
                        return
                    }
                    if previous == nil, clock.isFinite { previous = clock }
                }
                guard let self, self.airPlayToken == token else { return }
                self.failAirPlay("电视未开始播放，AirPlay 连接超时。本机继续播放，可尝试“安卓电视 · DLNA”。")
            }
        }
        guard item.status == .readyToPlay, !airPlaySeekStarted else { return }
        airPlaySeekStarted = true
        airPlayResumePosition = currentRequest?.isLive == true ? 0 : position
        guard airPlayResumePosition > 0 else { airPlaySeekCompleted = true; return }
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: airPlayResumePosition, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] success in
            Task { @MainActor in
                guard let self, self.airPlayToken == token else { return }
                self.airPlaySeekTimeout?.cancel(); self.airPlaySeekTimeout = nil
                guard success else { self.failAirPlay("电视未能恢复播放进度，本机继续播放。可尝试 DLNA。"); return }
                self.airPlaySeekCompleted = true; self.player.playImmediately(atRate: self.rate)
            }
        }
        airPlaySeekTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, self.airPlayToken == token, !self.airPlaySeekCompleted else { return }
            self.failAirPlay("电视没有响应播放进度定位，本机继续播放。可尝试 DLNA。")
        }
    }
    private func failAirPlay(_ message: String, error: Error? = nil) {
        let diagnostic = PlaybackFailure(error: error, mediaStatusCodes: player.currentItem?.errorLog()?.events.map(\.errorStatusCode) ?? []).diagnostic
        let restore = systemPlayback && (nativeSession != nil || mpvSession != nil)
        let clock = player.currentTime().seconds, paused = airPlayResumePaused
        if restore { systemPlayback = false; videoSurface.setSystemPlayback(false) }
        cancelAirPlayPreparation()
        if systemPlayback {
            player.allowsExternalPlayback = false; player.isMuted = nativeMuted
            if paused { player.pause() } else { player.playImmediately(atRate: rate) }
        }
        if restore {
            if clock.isFinite { seek(to: clock) }
            if !paused { nativeSession?.play(); mpvSession?.play() }
        }
        airPlayMessage = message; airPlayDiagnostic = diagnostic.isEmpty ? nil : diagnostic
    }
    func useVLCPlayback() {
        guard systemPlayback, let request = currentRequest else { return }
        let resume = position, paused = ready && !playing
        nativeVolume = volume; nativeMuted = muted
        if nativeSession != nil || mpvSession != nil {
            stopPresentation(); player.pause(); clearAsset(); player.replaceCurrentItem(with: nil)
            systemPlayback = false; videoSurface.setSystemPlayback(false); cancelAirPlayPreparation()
            seek(to: request.isLive ? 0 : resume)
            if !paused { nativeSession?.play(); mpvSession?.play() }
            return
        }
        stopPresentation(); clearAttempt(); systemPlayback = false
        videoSurface.setSystemPlayback(false)
        begin(request.episode, headers: request.headers, position: request.isLive ? 0 : resume, isLive: request.isLive, resumePaused: paused)
    }
    func togglePictureInPicture() {
        guard dlna.selectedDevice == nil else { return }
        guard videoSurface.pictureInPictureSupported else { videoSurface.pictureInPictureError = "此设备暂不支持系统画中画。"; return }
        if !systemPlayback { pendingPiP = true; useSystemPlayback() }
        else { videoSurface.togglePictureInPicture() }
    }
    private var storedVideoSurface: PersistentVideoSurface?
    var videoSurface: PersistentVideoSurface {
        if let storedVideoSurface { return storedVideoSurface }
        let surface = PersistentVideoSurface(player: player); storedVideoSurface = surface; return surface
    }
    func stopPresentation() { storedVideoSurface?.stopPictureInPicture() }
    func preparePlaybackResolution(_ message: String) {
        stopPresentation(); stop(); error = nil; failure = nil
        connectionStartedAt = Date(); connectingMessage = L10n.string(message)
    }
    @Published var error: String?
    @Published var playbackAuthorization: CSPPlaybackAuthorization? {
        didSet { showsPlaybackAuthorization = playbackAuthorization != nil }
    }
    @Published var showsPlaybackAuthorization = false
    @Published private(set) var playbackLoginMessage: String?
    @Published private(set) var playbackRequiresLogin = false

    func showPlaybackResolutionError(_ failure: Error) {
        error = L10n.string(failure.localizedDescription)
        playbackAuthorization = failure as? CSPPlaybackAuthorization
        playbackLoginMessage = (failure as? CSPPlaybackLoginRequired)?.sourceMessage
        playbackRequiresLogin = failure is CSPPlaybackLoginRequired
    }
    @Published var failure: PlaybackFailure?
    @Published var ready = false
    @Published var rate: Float = 1
    @Published var usingCompatibility = false
    @Published var connectingMessage = "正在连接视频…"
    @Published private(set) var connectionStartedAt = Date()
    @Published private(set) var buffering = false
    var onProgress: ((Double) -> Void)?
    var onEnd: (() -> Void)?
    var onReady: (() -> Void)?
    var onInitialFailure: (() -> Bool)?
    private var status: NSKeyValueObservation?
    private var timeToken: Any?
    private var endToken: NSObjectProtocol?
    private var failToken: NSObjectProtocol?
    private var generation = UUID()
    private var compatibilityTask: Task<Void, Never>?
    private var compatibilityMonitor: Task<Void, Never>?
    private var remuxSession: LiveRemuxSession?
    private var compatibilityAttempted = false
    private var connectionTimeout: Task<Void, Never>?
    private var mpvLoadTask: Task<Void, Never>?
    private var mpvNetworkTask: Task<Void, Never>?
    private var mpvNetworkRelay: CastMediaRelay?
    private var mpvConnectionMemory = PlaybackConnectionMemory()
    private var mpvPreferredNetworkAttempt = false
    private var livePlan: LiveRoutePlan?
    private var liveHeaders: [String: String] = [:]
    private var onLiveRoute: ((Int) -> Void)?
    private var liveBackupTask: Task<Void, Never>?
    private var liveBackupSession: VLCPlaybackSession?
    private struct PlaybackRequest {
        let episode: Episode
        let headers: [String: String]
        let position: Double
        let isLive: Bool
        let resumePaused: Bool
    }
    private var currentRequest: PlaybackRequest?
    private var tlsRetryAttempted = false
    private var tlsRetryTask: Task<Void, Never>?
    private var pendingKeyboardSeek: Double?
    private var keyboardSeekGeneration = UUID()
    init(airPlayStartTimeout: TimeInterval = 25) {
        self.airPlayStartTimeout = airPlayStartTimeout.isFinite ? max(1, airPlayStartTimeout) : 25
        player.allowsExternalPlayback = true
        routeObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }; self.airPlayRouteChanged(self.player.isExternalPlaybackActive)
            }
        }
        dlna.onEnd = { [weak self] in self?.onEnd?() }
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                guard let self else { return }; if self.ready { self.onProgress?(self.position) }
            }
        }
    }
    func play(_ episode: Episode, headers: [String: String], position: Double = 0, isLive: Bool = false) {
        let cast = dlna.selectedDevice.map { (device: $0, direct: dlna.directPlayback) }
        let keepSystemOutput = systemPlayback && (videoSurface.externalPlaybackActive || videoSurface.pictureInPictureActive)
        stop(); systemPlayback = keepSystemOutput; error = nil; failure = nil; ready = false
        pendingCast = cast
        begin(episode, headers: headers, position: position, isLive: isLive)
    }
    func playLive(_ episodes: [Episode], index: Int, headers: [String: String], onRoute: @escaping (Int) -> Void) {
        let cast = dlna.selectedDevice.map { (device: $0, direct: dlna.directPlayback) }
        let keepSystemOutput = systemPlayback && (videoSurface.externalPlaybackActive || videoSurface.pictureInPictureActive)
        stop(); systemPlayback = keepSystemOutput; error = nil; failure = nil
        pendingCast = cast
        livePlan = LiveRoutePlan(episodes: episodes, startingAt: index)
        liveHeaders = headers; onLiveRoute = onRoute
        if let next = livePlan?.next() { startLiveRoute(next) }
        else { finishFailure(PlaybackFailure(error: URLError(.badURL))) }
    }
    private func startLiveRoute(_ index: Int) {
        guard let plan = livePlan else { return }
        clearAttempt(); error = nil; failure = nil
        onLiveRoute?(index)
        begin(plan.episodes[index], headers: liveHeaders, isLive: true)
        if plan.attemptedCount == 1 { prepareLiveBackup() }
    }

    private var canPrepareLiveBackup: Bool {
        !ready && !systemPlayback && !airPlayPreparing && !airPlayRouteSelected &&
            !pendingPiP && pendingCast == nil && dlna.selectedDevice == nil &&
            liveHeaders.keys.allSatisfy { ["user-agent", "referer", "referrer"].contains($0.lowercased()) }
    }

    private func prepareLiveBackup() {
        guard canPrepareLiveBackup, currentRequest != nil, let plan = livePlan, let index = plan.nextIndex,
              let url = URL(string: plan.episodes[index].url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let token = generation
        liveBackupTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            guard let self, self.generation == token, self.canPrepareLiveBackup else { return }
            let surface = self.videoSurface.view
            let view = VLCVideoView(frame: surface.bounds)
            view.backColor = .black; view.fillScreen = false
            view.autoresizingMask = [.width, .height]
            view.alphaValue = 0
            surface.addSubview(view, positioned: .below, relativeTo: nil)
            defer { if surface.vlcView !== view { view.removeFromSuperview() } }
            let session = VLCPlaybackSession(url: url, headers: self.liveHeaders, drawable: view, position: 0, paused: false,
                                             rate: self.rate, volume: 0, muted: true)
            self.liveBackupSession = session
            session.start()
            for _ in 0..<60 {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard self.generation == token, self.canPrepareLiveBackup, self.liveBackupSession === session else { break }
                if session.playing && session.position > 0.1 &&
                    (session.player.hasVideoOut || session.player.numberOfAudioTracks > 0) {
                    guard self.livePlan?.next() == index else { break }
                    self.liveBackupSession = nil
                    self.liveBackupTask = nil
                    self.clearAttempt()
                    self.currentRequest = PlaybackRequest(episode: plan.episodes[index], headers: self.liveHeaders,
                                                          position: 0, isLive: true, resumePaused: false)
                    self.onLiveRoute?(index)
                    self.videoSurface.setSystemPlayback(false)
                    view.alphaValue = 1
                    surface.useVLCView(view)
                    self.installVLCSession(session, token: self.generation)
                    session.setRate(self.rate); session.setVolume(self.nativeVolume); session.setMuted(self.nativeMuted)
                    self.ready = true; self.becameReady()
                    return
                }
                if [.error, .ended].contains(session.player.state) { break }
            }
            if self.liveBackupSession === session { self.cancelLiveBackup() }
        }
    }

    private func cancelLiveBackup() {
        liveBackupTask?.cancel(); liveBackupTask = nil
        liveBackupSession?.stop(); liveBackupSession = nil
    }
    private func connectionText(_ text: String) -> String {
        guard let plan = livePlan, let index = plan.currentIndex else { return text }
        return "线路 \(index + 1)/\(plan.episodes.count) · " + text
    }
    private func begin(_ episode: Episode, headers: [String: String], position: Double = 0, isLive: Bool, retryingTLS: Bool = false, resumePaused: Bool = false, retryWithSystemNetwork: Bool = false) {
        currentRequest = PlaybackRequest(episode: episode, headers: headers, position: position, isLive: isLive, resumePaused: resumePaused)
        tlsRetryAttempted = retryingTLS
        guard let url = URL(string: episode.url), ["http", "https", "file", "rtsp", "rtmp"].contains(url.scheme?.lowercased() ?? "") else {
            finishFailure(PlaybackFailure(error: URLError(.unsupportedURL))); return
        }
        if livePlan != nil, !url.isFileURL, url.host?.isEmpty != false {
            finishFailure(PlaybackFailure(error: URLError(.badURL))); return
        }
        let token = UUID(); generation = token
        connectionStartedAt = Date()
        connectingMessage = connectionText(retryingTLS ? "正在重新连接片源…" : "正在连接片源…")
        componentNotice = nil
        if !systemPlayback && preferMPV {
            let canRelay = !isLive && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            let remembered = canRelay && !retryingTLS && mpvConnectionMemory.prefersCompatibility(for: url, headers: headers)
            if canRelay && (retryWithSystemNetwork || remembered) {
                mpvPreferredNetworkAttempt = remembered
                loadMPVWithSystemNetwork(url, headers: headers, position: position, token: token, resumePaused: resumePaused)
                return
            }
            mpvLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do { try await self.loadMPV(url, headers: headers, position: position, token: token, resumePaused: resumePaused) }
                catch {
                    guard !Task.isCancelled, self.generation == token else { return }
                    self.componentNotice = "IINA 播放组件不可用，已回退内置 VLC。"
                    self.loadDefaultPlayer(url, episode: episode, headers: headers, position: position, isLive: isLive, token: token, resumePaused: resumePaused)
                }
            }
            return
        }
        loadDefaultPlayer(url, episode: episode, headers: headers, position: position, isLive: isLive, token: token, resumePaused: resumePaused)
    }
    private func loadDefaultPlayer(_ url: URL, episode: Episode, headers: [String: String], position: Double, isLive: Bool, token: UUID, resumePaused: Bool) {
        if !systemPlayback {
            let supported = Set(["user-agent", "referer", "referrer"])
            if headers.keys.contains(where: { !supported.contains($0.lowercased()) }) { systemPlayback = true }
        }
        videoSurface.setSystemPlayback(systemPlayback)
        if !systemPlayback {
            loadVLC(url, headers: headers, position: position, token: token, resumePaused: resumePaused); return
        }
        if isLive && url.pathExtension.lowercased() == "flv" {
            startCompatibility(episode, headers: headers, token: token); return
        }
        loadAsset(url, headers: headers, position: position, token: token, fallback: isLive ? episode : nil, resumePaused: resumePaused)
    }
    private func loadVLC(_ url: URL, headers: [String: String], position: Double, token: UUID, resumePaused: Bool) {
        connectingMessage = connectionText(tlsRetryAttempted ? "正在重新连接片源…" : "正在连接片源…")
        let session = VLCPlaybackSession(url: url, headers: headers, drawable: videoSurface.view.prepareVLCView(), position: position, paused: resumePaused, rate: rate, volume: nativeVolume, muted: nativeMuted)
        installVLCSession(session, token: token)
        connectionTimeout = Task { @MainActor [weak self] in
            for _ in 0..<150 {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, self.generation == token, self.nativeSession === session, !self.ready else { return }
                self.markNativeReady(session)
                if self.ready { return }
            }
            guard let self, self.generation == token, !self.ready else { return }
            self.handleNativeFailure(token: token, error: session.player.state == .opening ? URLError(.timedOut) : nil)
        }
        session.start()
    }

    private func installVLCSession(_ session: VLCPlaybackSession, token: UUID) {
        nativeSession = session
        session.onState = { [weak self, weak session] state in
            guard let self, let session, self.generation == token, self.nativeSession === session else { return }
            switch state {
            case .opening:
                if !self.ready { self.connectingMessage = self.connectionText("正在等待片源响应…") }
            case .buffering:
                self.buffering = self.ready && session.playing
                if !self.ready { self.connectingMessage = self.connectionText("正在准备视频画面…") }
            case .playing, .esAdded:
                self.buffering = false
                self.markNativeReady(session)
            case .paused:
                self.buffering = false
            case .error:
                self.handleNativeFailure(token: token)
            case .ended:
                if self.currentRequest?.isLive == true || !self.ready || (session.duration <= 0 && session.position < 0.2) {
                    self.handleNativeFailure(token: token)
                } else { self.onEnd?() }
            default: break
            }
        }
    }
    private func loadMPV(_ url: URL, headers: [String: String], position: Double, token: UUID, resumePaused: Bool) async throws {
        let session = try await MPVPlaybackSession.make(url: url, headers: headers, position: position, paused: resumePaused, rate: rate, volume: nativeVolume, muted: nativeMuted)
        guard !Task.isCancelled, generation == token else { session.stop(); throw CancellationError() }
        session.setRate(rate); session.setVolume(nativeVolume); session.setMuted(nativeMuted)
        mpvSession = session; videoSurface.view.setMPVView(session.renderingView)
        var deliveredEnd = false
        session.onUpdate = { [weak self, weak session] state in
            guard let self, let session, self.generation == token, self.mpvSession === session else { return }
            if state.failure < 0 {
                self.handleNativeFailure(token: token, error: NSError(domain: "mpv", code: Int(state.failure)))
                return
            }
            let buffering = self.ready && state.buffering && !state.paused
            if self.buffering != buffering { self.buffering = buffering }
            if state.ready && !self.ready {
                if self.mpvNetworkRelay != nil, let request = self.currentRequest, !request.isLive, let source = URL(string: request.episode.url) {
                    self.mpvConnectionMemory.rememberCompatibility(for: source, headers: request.headers)
                }
                self.ready = true; self.connectionTimeout?.cancel(); self.connectionTimeout = nil; self.becameReady()
            }
            if !state.ended { deliveredEnd = false }
            if state.ended && self.ready && !deliveredEnd {
                deliveredEnd = true
                if self.currentRequest?.isLive == true { self.handleNativeFailure(token: token) } else { self.onEnd?() }
            }
        }
        connectionTimeout = Task { [weak self] in
            // The compatibility attempt may need to fetch both a master and
            // media playlist before it can deliver the first decoded frame.
            let seconds: UInt64 = self?.mpvNetworkRelay == nil ? 12 : 25
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard let self, self.generation == token, !self.ready else { return }
            self.handleNativeFailure(token: token, error: URLError(.timedOut))
        }
        session.start()
    }
    private func loadMPVWithSystemNetwork(_ url: URL, headers: [String: String], position: Double, token: UUID, resumePaused: Bool) {
        connectingMessage = mpvPreferredNetworkAttempt ? "正在使用上次成功的兼容连接…" : "正在尝试兼容连接（1/1）…"
        // URLSession handles HTTPS, system proxies and redirects; libmpv keeps
        // decoding/rendering inside TVBox. The endpoint is loopback-only and
        // is torn down with this playback attempt, never shared with a TV.
        let relay = CastMediaRelay(source: url, headers: headers, peer: "127.0.0.1")
        mpvNetworkRelay = relay
        mpvNetworkTask = Task { @MainActor [weak self] in
            do {
                let input = try await relay.start()
                try Task.checkCancellation()
                guard let self, self.generation == token else { relay.stop(); return }
                try await self.loadMPV(input, headers: [:], position: position, token: token, resumePaused: resumePaused)
                guard !Task.isCancelled, self.generation == token else { relay.stop(); return }
                self.componentNotice = self.mpvPreferredNetworkAttempt ? "已复用成功连接 · IINA 播放组件" : "已启用兼容连接 · IINA 播放组件"
            } catch {
                relay.stop()
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.handleNativeFailure(token: token, error: error)
            }
        }
    }
    private func markNativeReady(_ session: VLCPlaybackSession) {
        // VLC can enter Playing for an HTML/playlist response without opening
        // a decoder. A real audio or video track is required before hiding the
        // connection state and cancelling its timeout.
        guard !ready, nativeSession === session,
              session.player.hasVideoOut || session.player.numberOfAudioTracks > 0 else { return }
        ready = true; connectionTimeout?.cancel(); connectionTimeout = nil; becameReady()
    }
    private func handleNativeFailure(token: UUID, error: Error? = nil) {
        guard generation == token, let request = currentRequest else { return }
        if !ready, onInitialFailure?() == true { return }
        let failure = PlaybackFailure(error: error)
        if livePlan != nil, failure.kind == .unavailable {
            finishFailure(failure)
            return
        }
        if mpvNetworkRelay != nil, let url = URL(string: request.episode.url) {
            mpvConnectionMemory.forget(url, headers: request.headers)
        }
        // Retry once, preserving the route, headers and user state. Only an
        // actual mpv failure uses the system-network compatibility attempt;
        // absent/incompatible IINA components must keep retrying with VLC.
        if !tlsRetryAttempted {
            let resume = ready ? position : request.position, paused = ready ? !playing : request.resumePaused
            let failedPreferred = mpvPreferredNetworkAttempt
            let url = URL(string: request.episode.url)
            let isHTTP = ["http", "https"].contains(url?.scheme?.lowercased() ?? "")
            let retryWithSystemNetwork = !failedPreferred && mpvSession != nil && !request.isLive && isHTTP
            // VLC and mpv can report a generic open failure. Check response
            // headers during the existing retry delay before restarting a decoder.
            let checkRoute = !ready && livePlan?.nextIndex != nil && failure.kind == .playback && isHTTP &&
                url?.user == nil && url?.password == nil &&
                request.headers.keys.allSatisfy { ["user-agent", "referer", "referrer"].contains($0.lowercased()) }
            clearAttempt(); tlsRetryAttempted = true
            let retryDeadline = ContinuousClock.now + .milliseconds(700)
            connectionStartedAt = Date()
            if checkRoute { connectingMessage = connectionText("正在等待片源响应…") }
            else if failedPreferred { connectingMessage = connectionText("兼容连接暂不可用，正在尝试直接连接…") }
            else { connectingMessage = connectionText("连接暂未成功，正在自动重试（1/1）…") }
            let retryToken = generation
            tlsRetryTask = Task { @MainActor [weak self] in
                if checkRoute, let url {
                    let status = await NetworkProber().mediaStatus(url: url, headers: request.headers, timeout: 0.6)
                    guard let self, !Task.isCancelled, self.generation == retryToken else { return }
                    if let status, [404, 410].contains(status) {
                        self.tlsRetryTask = nil
                        self.finishFailure(PlaybackFailure(error: error, mediaStatusCodes: [status]))
                        return
                    }
                }
                // A different network path needs no same-endpoint backoff.
                if !retryWithSystemNetwork && !failedPreferred {
                    do { try await Task.sleep(until: retryDeadline, clock: .continuous) } catch { return }
                }
                guard let self, self.generation == retryToken else { return }
                self.begin(request.episode, headers: request.headers, position: request.isLive ? 0 : resume, isLive: request.isLive, retryingTLS: true, resumePaused: paused, retryWithSystemNetwork: retryWithSystemNetwork)
            }
        } else { finishFailure(failure) }
    }
    private func loadAsset(_ url: URL, headers: [String: String], position: Double, token: UUID, fallback: Episode?, resumePaused: Bool = false) {
        player.allowsExternalPlayback = true
        connectionTimeout?.cancel()
        if livePlan != nil {
            connectionTimeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                guard let self, self.generation == token, !self.ready else { return }
                self.finishFailure(PlaybackFailure(error: URLError(.timedOut)))
            }
        }
        player.volume = Float(nativeVolume); player.isMuted = nativeMuted
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        if usingCompatibility { item.preferredForwardBufferDuration = 3 }
        status = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                if item.status == .failed { self.handleFailure(item.error, item: item, fallback: fallback, headers: headers) }
                if item.status == .readyToPlay {
                    self.connectionTimeout?.cancel(); self.connectionTimeout = nil
                    let finish: () -> Void = { [weak self, weak item] in
                        guard let self, self.generation == token, self.player.currentItem === item else { return }
                        self.ready = true
                        if resumePaused { self.player.pause() } else { self.player.playImmediately(atRate: self.rate) }
                        self.becameReady()
                        if self.pendingPiP { self.pendingPiP = false; self.videoSurface.requestPictureInPicture() }
                    }
                    if position.isFinite && position > 0 {
                        self.player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                            Task { @MainActor in finish() }
                        }
                    } else { finish() }
                }
            }
        }
        endToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in Task { @MainActor in guard let self, self.generation == token else { return }; self.onEnd?() } }
        failToken = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.handleFailure(error, item: item, fallback: fallback, headers: headers)
            }
        }
        player.replaceCurrentItem(with: item)
        if resumePaused { player.pause() } else { player.play() }
    }
    func handleFailure(_ error: Error?, item: AVPlayerItem, fallback: Episode?, headers: [String: String]) {
        // Both status KVO and end-failure notifications can report the same
        // failure. Detached items must never schedule another retry or route.
        guard player.currentItem === item else { return }
        let failure = PlaybackFailure(error: error, mediaStatusCodes: item.errorLog()?.events.map(\.errorStatusCode) ?? [])
        if livePlan != nil, failure.kind == .unavailable {
            finishFailure(failure)
            return
        }
        if failure.kind == .tls, !tlsRetryAttempted, !usingCompatibility, let request = currentRequest {
            let position = livePlan != nil ? 0 : (ready && player.currentTime().seconds.isFinite ? max(0, player.currentTime().seconds) : request.position)
            let paused = ready && player.rate == 0
            clearAttempt()
            tlsRetryAttempted = true
            connectingMessage = connectionText("连接未成功，正在自动重试（1/1）…")
            let token = generation
            tlsRetryTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 700_000_000) } catch { return }
                guard let self, self.generation == token else { return }
                self.tlsRetryTask = nil
                self.begin(request.episode, headers: request.headers, position: position, isLive: request.isLive, retryingTLS: true, resumePaused: paused)
            }
            return
        }
        let nsError = error as NSError?
        let canRemux = nsError?.domain == AVFoundationErrorDomain && [AVError.serverIncorrectlyConfigured.rawValue, AVError.fileFormatNotRecognized.rawValue].contains(nsError?.code ?? 0)
        if let fallback, !compatibilityAttempted, canRemux {
            startCompatibility(fallback, headers: headers, token: generation)
        } else { finishFailure(failure) }
    }
    private func startCompatibility(_ episode: Episode, headers: [String: String], token: UUID) {
        guard generation == token, !compatibilityAttempted, let input = URL(string: episode.url) else { return }
        compatibilityAttempted = true; usingCompatibility = true; ready = false; error = nil; failure = nil
        connectingMessage = connectionText("正在启动直播兼容播放，请稍候…")
        let compatibilityToken = UUID(); generation = compatibilityToken
        connectionTimeout?.cancel(); connectionTimeout = nil
        if livePlan != nil {
            connectionTimeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
                guard let self, self.generation == compatibilityToken, !self.ready else { return }
                self.finishFailure(PlaybackFailure(error: LiveRemuxFailure(timeout: true)))
            }
        }
        clearAsset(); player.pause(); player.replaceCurrentItem(with: nil)
        compatibilityTask = Task {
            do {
                let session = try LiveRemuxSession(helperURL: LiveRemuxSession.bundledHelperURL)
                remuxSession = session
                let url = try await session.start(input: input, headers: headers)
                guard !Task.isCancelled, generation == compatibilityToken else { session.stop(); return }
                connectingMessage = connectionText("正在缓冲直播…")
                loadAsset(url, headers: [:], position: 0, token: compatibilityToken, fallback: nil)
                compatibilityMonitor = Task {
                    while !Task.isCancelled && generation == compatibilityToken {
                        if let helperError = session.exitErrorIfFailed() {
                            self.finishFailure(PlaybackFailure(error: helperError)); break
                        }
                        do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { break }
                    }
                }
            } catch {
                guard !Task.isCancelled, generation == compatibilityToken else { return }
                finishFailure(PlaybackFailure(error: error))
            }
        }
    }
    private func finishFailure(_ failure: PlaybackFailure) {
        if !ready, onInitialFailure?() == true { return }
        if let next = livePlan?.next() {
            clearAttempt(); let token = generation
            Task { [weak self] in
                guard let self, self.generation == token else { return }
                self.startLiveRoute(next)
            }
            return
        }
        let count = livePlan?.attemptedCount ?? 0
        let retryMessage = tlsRetryAttempted ? L10n.string("已自动重试 1 次，仍未能播放。") + "\n" : ""
        clearAttempt()
        self.failure = failure
        self.error = (count > 1 ? "已尝试 \(count) 条线路，均未成功。\n" : "") + retryMessage + L10n.string(failure.message)
    }
    private func clearAsset() {
        status = nil
        if let endToken { NotificationCenter.default.removeObserver(endToken) }; endToken = nil
        if let failToken { NotificationCenter.default.removeObserver(failToken) }; failToken = nil
    }
    private func becameReady() {
        cancelLiveBackup()
        onReady?()
        if let pendingCast {
            self.pendingCast = nil
            cast(to: pendingCast.device, direct: pendingCast.direct)
        }
    }
    func cast(to device: DLNADevice, direct: Bool = false) {
        guard ready, let request = currentRequest, let url = URL(string: request.episode.url), !videoSurface.externalPlaybackActive else { return }
        cancelAirPlayPreparation()
        let previous = castTask; previous?.cancel()
        let resume = position, paused = !playing, token = generation
        castTask = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == token, !Task.isCancelled else { return }
            do {
                try await self.dlna.connect(to: device, source: url, headers: request.headers, title: request.episode.name,
                                            position: request.isLive ? 0 : resume, paused: paused, isLive: request.isLive, direct: direct)
                guard self.generation == token, !Task.isCancelled else { return }
                // Only mute the local decoder after the television confirms playback.
                self.player.pause(); self.nativeSession?.pause(); self.mpvSession?.pause()
            } catch {}
        }
    }
    func returnToLocal() {
        guard dlna.selectedDevice != nil else { return }
        let remote = dlna.hasPlayed ? dlna.state : nil
        castTask?.cancel(); castTask = nil; pendingCast = nil; dlna.disconnect()
        guard let request = currentRequest else { return }
        if request.isLive, remote != nil {
            clearAttempt(); begin(request.episode, headers: request.headers, isLive: true)
        } else if let remote {
            seek(to: remote.position)
            if remote.playing { if systemPlayback { player.playImmediately(atRate: rate) } else { nativeSession?.play(); mpvSession?.play() } }
            else { if systemPlayback { player.pause() } else { nativeSession?.pause(); mpvSession?.pause() } }
        }
    }
    func stop() {
        dlna.stopSearch()
        castTask?.cancel(); castTask = nil; pendingCast = nil; dlna.disconnect()
        livePlan = nil; liveHeaders = [:]; onLiveRoute = nil
        pendingPiP = false
        clearAttempt()
        systemPlayback = false; storedVideoSurface?.setSystemPlayback(false)
    }
    private func clearAttempt() {
        cancelLiveBackup()
        playbackAuthorization = nil
        playbackLoginMessage = nil
        playbackRequiresLogin = false
        cancelAirPlayPreparation()
        mpvLoadTask?.cancel(); mpvLoadTask = nil
        mpvNetworkTask?.cancel(); mpvNetworkTask = nil
        mpvNetworkRelay?.stop(); mpvNetworkRelay = nil
        mpvPreferredNetworkAttempt = false
        buffering = false
        nativeSeekTask?.cancel(); nativeSeekTask = nil
        nativeSession?.stop(); nativeSession = nil; mpvSession?.stop(); mpvSession = nil; storedVideoSurface?.view.setMPVView(nil)
        pendingKeyboardSeek = nil; keyboardSeekGeneration = UUID()
        generation = UUID(); compatibilityTask?.cancel(); compatibilityTask = nil
        tlsRetryTask?.cancel(); tlsRetryTask = nil; currentRequest = nil; tlsRetryAttempted = false
        compatibilityMonitor?.cancel(); compatibilityMonitor = nil
        connectionTimeout?.cancel(); connectionTimeout = nil
        remuxSession?.stop(); remuxSession = nil
        compatibilityAttempted = false; usingCompatibility = false
        player.pause(); clearAsset()
        player.replaceCurrentItem(with: nil); ready = false
    }
    func setRate(_ value: Float) { guard value.isFinite, value > 0, value <= 4, !dlna.connected else { return }; rate = value; if systemPlayback { if player.rate != 0 { player.rate = value } } else { nativeSession?.setRate(value); mpvSession?.setRate(value) } }
    @discardableResult func seekRelative(by seconds: Double) -> Bool {
        guard canSeek, livePlan == nil, seconds.isFinite else { return false }
        let target = min(max(0, (pendingKeyboardSeek ?? position) + seconds), duration)
        pendingKeyboardSeek = target
        nativeSeekTask?.cancel()
        let token = generation
        nativeSeekTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
            guard let self, self.generation == token else { return }
            self.seek(to: target)
        }
        return true
    }
    deinit {
        airPlayTimeout?.cancel(); airPlaySeekTimeout?.cancel()
        if let airPlayActivity { ProcessInfo.processInfo.endActivity(airPlayActivity) }
        if let observer = airPlayFailureObserver { NotificationCenter.default.removeObserver(observer) }
        castTask?.cancel()
        clockTask?.cancel(); nativeSeekTask?.cancel()
        if let timeToken { player.removeTimeObserver(timeToken) }
        if let endToken { NotificationCenter.default.removeObserver(endToken) }
        if let failToken { NotificationCenter.default.removeObserver(failToken) }
    }
}

@MainActor final class AppStore: ObservableObject {
    enum DriveAuthorizationState {
        case preparing
        case waiting(CSPDriveProvider, CSPPlaybackAuthorization, reconnecting: Bool)
        case failed(CSPPlaybackAuthorization?, String)
    }
    @Published private(set) var driveAuthorization: DriveAuthorizationState?
    @Published var section: Section = .discover
    @Published private(set) var sourceLibrary = SourceLibrary() {
        didSet { invalidateChangedVODSources(previous: oldValue.vodSources) }
    }
    @Published var siteID = ""
    @Published var category = ""
    @Published var categories: [TVBoxCore.Category] = []
    @Published var videos: [Video] = []
    @Published var query = ""
    @Published var submittedQuery = ""
    @Published var page = 1
    @Published var pageCount = 1
    @Published var loading = false
    @Published var catalogError: String?
    @Published var alert: String?
    @Published var importSheet = false
    @Published var directSheet = false
    @Published var importing = false
    @Published var importError: String?
    @Published var importNotice: String?
    @Published var importTarget: SourceImportTarget = .automatic
    @Published var refreshingSources = Set<String>()
    @Published var detail: DetailSelection?
    @Published var favorites: [LibraryEntry] = []
    @Published var history: [LibraryEntry] = []
    @Published private(set) var channelIndex = ChannelIndex(channels: [])
    @Published private(set) var channelRevision = 0
    @Published var liveLoading = false
    @Published var liveError: String?
    @Published var playback: Playback?
    @Published var playbackPreference: PlaybackPreference {
        didSet { defaults.set(playbackPreference.rawValue, forKey: "playback.preference.v1") }
    }
    private var storedPlayer: PlayerController?
    var player: PlayerController {
        if let storedPlayer { return storedPlayer }
        let controller = PlayerController()
        controller.onProgress = { [weak self] position in
            self?.saveProgress(position)
            self?.prepareNextEpisode(at: position)
        }
        controller.onEnd = { [weak self] in self?.nextEpisode() }
        controller.onReady = { [weak self] in
            guard let self, let current = self.playback else { return }
            self.clearPreparedPlaybackAttempt()
            if current.isLive, current.catchupProgramme == nil {
                self.workingLiveRoutes[current.video.id] = current.episode.url
            }
        }
        controller.onInitialFailure = { [weak self] in self?.retryPreparedEpisode() ?? false }
        storedPlayer = controller
        return controller
    }
    let fullscreen: PlaybackFullscreenPresenter
    let service: TVService
    let searchService: TVService
    let availability = VODAvailability()
    let aggregateSearch = AggregateSearchModel()
    var playbackSearchCache = VODPlaybackSearchCache()
    private struct CatalogScope: Hashable {
        let sourceID: String
        let site: Site
        let isolated: Bool
    }
    private struct CatalogRequest: Hashable {
        let scope: CatalogScope
        let category: String
        let search: String
        let page: Int
    }
    private struct CatalogPage {
        let videos: [Video]
        let pageCount: Int
    }
    private var catalogPages = VODRecentCache<CatalogRequest, CatalogPage>(limit: 16, lifetime: .seconds(90))
    private var catalogCategories = VODRecentCache<CatalogScope, [TVBoxCore.Category]>(limit: 24, lifetime: .seconds(180))
    private var showingSavedCatalogPage = false
    private struct DetailKey: Hashable {
        let site: Site
        let videoID: String
        let isolated: Bool
    }
    private struct DetailRequest {
        let id: UUID
        let task: Task<Video, Error>
        var isPrefetch: Bool
    }
    private var titleDetails = VODRecentCache<DetailKey, Video>(limit: 32, lifetime: .seconds(120))
    private var detailRequests: [DetailKey: DetailRequest] = [:]
    private var detailHover: (key: DetailKey, task: Task<Void, Never>)?
    private var compatibleSites: [String: [Site]] = [:]
    private var indexedSearchSources: (ordered: [VODSearchSource], byID: [String: VODSearchSource])?
    private var visibleCatalogScope: CatalogScope?
    @Published private var hiddenDetails: [String: Date] = [:]
    private let webVideo = WebVideoResolver()
    let cspRuntime: CSPBundledRuntime
    private let searchRuntime: CSPBundledRuntime
    private let searchTransport: CSPRPCTransport?
    private var didPrewarmSearch = false
    let liveBrowser: LiveBrowserState
    let networkProbe = NetworkProbeModel()
    let updates = AppUpdateController(enabled: !ProcessInfo.processInfo.arguments.contains("--ui-test"))
    private var catalogTask: Task<Void, Never>?
    private var liveTask: Task<Void, Never>?
    private var resolutionTask: Task<Void, Never>?
    private var resolutionID = UUID()
    private var resolutionPosition: Double = 0
    private let prefetchClock = ContinuousClock()
    private var nextEpisodeTask: Task<Void, Never>?
    private var prefetchAttempt: UUID?
    private var preparedEpisode: PreparedEpisode?
    private var awaitingPreparedEpisode: (source: UUID, target: UUID)?
    private var playingPreparedEpisode: (session: UUID, deadline: Task<Void, Never>)?
    private var driveAuthorizationTask: Task<Void, Never>?
    private var requestID = UUID()
    private var liveRequestID = UUID()
    private var loadedLiveSourceID: String?
    private var lastSave = Date.distantPast
    private let defaults: UserDefaults
    private let preferenceWriter: PreferenceWriter
    private var channelCache: [String: (date: Date, index: ChannelIndex)] = [:]
    private var cacheOrder: [String] = []
    private var liveNavigation: [Channel] = []
    private var liveNavigationSource: String?
    private var workingLiveRoutes: [String: String] = [:]
    var channels: [Channel] { channelIndex.channels }
    var configuration: Configuration? { sourceLibrary.activeVOD?.configuration }
    var vodSources: [SavedVODSource] { sourceLibrary.vodSources }
    var liveSources: [SavedLiveSource] { sourceLibrary.liveSources }
    var selectedVODSource: SavedVODSource? { sourceLibrary.activeVOD }
    var selectedLiveSource: SavedLiveSource? { sourceLibrary.activeLive }
    var isDemo: Bool { sourceLibrary.activeVOD == nil }
    var hasSources: Bool { !vodSources.isEmpty || !liveSources.isEmpty }
    var site: Site? { sourceLibrary.activeVOD?.runtimeSite(siteID) }
    private var browsingService: TVService { playback?.site?.requiresCSP == true ? searchService : service }
    private func invalidateChangedVODSources(previous: [SavedVODSource]) {
        let current = sourceLibrary.vodSources
        guard previous != current else { return }
        let before = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let changed = Set(Set(before.keys).union(after.keys).filter { id in
            let old = before[id], new = after[id]
            return old?.configuration != new?.configuration || old?.componentOverrides != new?.componentOverrides ||
                old?.origin != new?.origin || old?.name != new?.name
        })
        if !changed.isEmpty || previous.map(\.id) != current.map(\.id) { indexedSearchSources = nil }
        guard !changed.isEmpty else { return }
        catalogPages.remove { changed.contains($0.scope.sourceID) }
        catalogCategories.remove { changed.contains($0.sourceID) }
        func affected(_ key: DetailKey) -> Bool { changed.contains { key.site.key.hasPrefix($0 + "::") } }
        titleDetails.remove(where: affected)
        for key in detailRequests.keys.filter(affected) { detailRequests.removeValue(forKey: key)?.task.cancel() }
        if let detailHover, affected(detailHover.key) { cancelDetailHover() }
        for id in changed { compatibleSites.removeValue(forKey: id) }
        aggregateSearch.clearCachedResults()
        playbackSearchCache = VODPlaybackSearchCache()
    }
    var supportedSites: [Site] {
        guard let source = selectedVODSource else { return [] }
        if let cached = compatibleSites[source.id] { return cached }
        let sites = source.configuration.sites.filter(service.supports)
        compatibleSites[source.id] = sites
        return sites
    }
    var searchSources: [VODSearchSource] { searchSourceIndex.ordered }
    func searchSource(id: String) -> VODSearchSource? { searchSourceIndex.byID[id] }

    private var searchSourceIndex: (ordered: [VODSearchSource], byID: [String: VODSearchSource]) {
        if let indexedSearchSources { return indexedSearchSources }
        let ordered = vodSources.flatMap { source in
            source.runtimeSites.compactMap { site -> VODSearchSource? in
                guard site.searchable, service.supports(site) else { return nil }
                return VODSearchSource(subscription: source.name, site: site)
            }
        }
        let byID = Dictionary(ordered.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let index = (ordered, byID)
        indexedSearchSources = index
        return index
    }

    var startupSearchPrewarmReady: Bool {
        section == .discover && playback == nil && detail == nil && (!loading || (!showingSavedCatalogPage && !videos.isEmpty))
    }

    func prewarmSearchRuntime(waitingForCatalog: Bool) async {
        guard let searchTransport else { return }
        if waitingForCatalog {
            guard !didPrewarmSearch, startupSearchPrewarmReady else { return }
            // Give the first catalogue render time to finish before booting another VM.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !didPrewarmSearch, startupSearchPrewarmReady else { return }
        } else {
            guard section == .search, playback == nil else { return }
        }
        guard !Task.isCancelled,
              vodSources.contains(where: { source in
                  source.configuration.sites.contains { $0.searchable && $0.requiresCSP }
              }) else { return }
        didPrewarmSearch = true
        await searchTransport.prepareForSearch()
    }

    private var searchHistory = VODSearchHistory()
    func prioritizedSearchSources(preferring site: Site?) -> [VODSearchSource] {
        VODSearchSource.prioritized(searchHistory.ranked(searchSources), preferred: site)
    }
    func recordSearch(_ source: VODSearchSource, elapsed: TimeInterval, resultCount: Int?) {
        searchHistory.record(source, elapsed: elapsed, resultCount: resultCount)
    }
    var filtersLoadedVideos: Bool { site?.searchable == false }
    var displayedVideos: [Video] {
        let currentSite = site
        let filter = currentSite?.searchable == false ? submittedQuery : ""
        guard !filter.isEmpty || (!hiddenDetails.isEmpty && currentSite != nil) else { return videos }
        let hiddenPrefix = currentSite.map { $0.key + "|" }
        let now = Date()
        return videos.filter { video in
            guard filter.isEmpty || video.title.localizedCaseInsensitiveContains(filter) else { return false }
            guard let hiddenPrefix, let expires = hiddenDetails[hiddenPrefix + video.id] else { return true }
            return expires <= now
        }
    }
    func isVisible(_ video: Video, site: Site?) -> Bool {
        guard let site else { return true }
        return (hiddenDetails[LibraryEntry(video: video, site: site).id] ?? .distantPast) <= Date()
    }
    var unavailableSearchKeys: Set<String> {
        let now = Date()
        return Set(hiddenDetails.compactMap { $0.value > now ? $0.key : nil })
    }
    func loadDetail(_ video: Video, site: Site?, prefetch: Bool = false) async throws -> Video {
        try Task.checkCancellation()
        guard let site, video.lines.isEmpty else { return video }
        let key = detailKey(video, site: site)
        if let cached = titleDetails.value(for: key) { return cached }
        let request: DetailRequest
        if let pending = detailRequests[key] {
            if !prefetch { detailRequests[key]?.isPrefetch = false }
            request = pending
        } else {
            let lookup = browsingService
            let id = UUID()
            let task = Task { [weak self] in
                defer { if self?.detailRequests[key]?.id == id { self?.detailRequests.removeValue(forKey: key) } }
                let loaded = try await lookup.detail(video: video, site: site)
                try Task.checkCancellation()
                guard let self, detailRequests[key]?.id == id else { throw CancellationError() }
                if !loaded.lines.isEmpty { titleDetails.store(loaded, for: key) }
                return loaded
            }
            request = DetailRequest(id: id, task: task, isPrefetch: prefetch)
            detailRequests[key] = request
        }
        let loaded = try await request.task.value
        try Task.checkCancellation()
        return loaded
    }
    private func detailKey(_ video: Video, site: Site) -> DetailKey {
        DetailKey(site: site, videoID: video.id, isolated: site.requiresCSP && playback?.site?.requiresCSP == true)
    }
    func hoverDetail(_ hovering: Bool, video: Video, site: Site?) {
        guard let site else { return }
        let key = detailKey(video, site: site)
        if !hovering {
            if detailHover?.key == key { cancelDetailHover() }
            return
        }
        cancelDetailHover()
        // Direct HTTP requests can be cancelled. The Android Worker serializes
        // crawler calls, so reserve it for explicit detail requests.
        guard video.lines.isEmpty, site.supported, detail == nil, playback == nil,
              titleDetails.value(for: key) == nil else { return }
        detailHover = (key, Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled, detail == nil, playback == nil, detailRequests.isEmpty else { return }
            _ = try? await loadDetail(video, site: site, prefetch: true)
        })
    }
    private func cancelDetailHover(keeping selection: DetailKey? = nil) {
        guard let hover = detailHover else { return }
        detailHover = nil
        hover.task.cancel()
        guard detailRequests[hover.key]?.isPrefetch == true else { return }
        if hover.key == selection {
            detailRequests[hover.key]?.isPrefetch = false
        } else {
            detailRequests.removeValue(forKey: hover.key)?.task.cancel()
        }
    }
    func checkDetail(_ video: Video, site: Site?, probeLimit: Int) async throws -> Video {
        let checked = await availability.filter([video], site: site, probeLimit: probeLimit).first
        try Task.checkCancellation()
        if let site { setUnavailable(checked?.lines.isEmpty != false, video: video, site: site) }
        var detail = checked ?? video
        if checked == nil { detail.lines = [] }
        return detail
    }
    private func setUnavailable(_ unavailable: Bool, video: Video, site: Site) {
        let key = LibraryEntry(video: video, site: site).id
        if !unavailable {
            if hiddenDetails[key] != nil { hiddenDetails.removeValue(forKey: key) }
            return
        }
        hiddenDetails = hiddenDetails.filter { $0.value > Date() }
        if hiddenDetails.count >= 512, let oldest = hiddenDetails.min(by: { $0.value < $1.value }) {
            hiddenDetails.removeValue(forKey: oldest.key)
        }
        hiddenDetails[key] = Date().addingTimeInterval(120)
    }
    func searchAll(_ text: String) {
        section = .search
        aggregateSearch.query = text
        let preferred = playback?.site ?? site
        let candidates = prioritizedSearchSources(preferring: preferred)
        let unique = VODSearchSource.playbackAlternatives(in: candidates, excluding: nil)
        aggregateSearch.submit(service: searchService, sources: unique, availability: availability) { [weak self] source, elapsed, count in
            self?.recordSearch(source, elapsed: elapsed, resultCount: count)
        }
    }
    func switchPlaybackSource(to hit: VODSearchHit, current: Playback) async throws {
        guard playback?.sessionID == current.sessionID else { throw CancellationError() }
        guard let source = searchSource(id: hit.source.id),
              VODMatch.sameTitle(current.video, hit.video) else {
            throw TVError.message("片源已更改，请重新搜索。")
        }
        let recent = hit.hasRecentPlaybackCheck(for: source.site) && !hit.video.lines.isEmpty
        var detail = hit.video
        if !recent { detail = try await browsingService.detail(video: hit.video, site: source.site, timeout: 5) }
        try Task.checkCancellation()
        guard playback?.sessionID == current.sessionID else { throw CancellationError() }
        guard VODMatch.sameTitle(current.video, detail),
              let (line, index) = VODMatch.matchingEpisode(current.episode, in: detail, singleEpisode: current.line.episodes.count == 1) else {
            throw VODSwitchFailure.noEpisode
        }
        var candidate = detail
        candidate.lines = [PlayLine(name: line.name, episodes: [line.episodes[index]])]
        let verified = await availability.filter([candidate], site: source.site, probeLimit: recent ? 0 : 1)
        try Task.checkCancellation()
        guard playback?.sessionID == current.sessionID else { throw CancellationError() }
        guard !verified.isEmpty else { throw VODSwitchFailure.noEpisode }
        let saved = history.first { $0.id == LibraryEntry(video: current.video, site: current.site).id && $0.episode?.id == current.episode.id }
        let position = player.ready && player.position.isFinite ? player.position : saved?.position ?? 0
        play(video: detail, site: source.site, line: line, index: index, position: max(0, position))
    }
    init(fullscreen: PlaybackFullscreenPresenter? = nil) {
        self.fullscreen = fullscreen ?? PlaybackFullscreenPresenter()
        let assets = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("CSPRuntime", isDirectory: true)
        let storage: URL
        if ProcessInfo.processInfo.arguments.contains("--ui-test") {
            storage = FileManager.default.temporaryDirectory.appendingPathComponent("tvbox-csp-ui-" + UUID().uuidString)
        } else {
            storage = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TVBoxMac/CSPRuntime", isDirectory: true)
        }
        let componentCache = CSPComponentCache()
        let runtime = CSPBundledRuntime(assets: assets, storage: storage)
        cspRuntime = runtime
        service = TVService(csp: runtime.available ? CSPRPCTransport(runtime: runtime, componentCache: componentCache) : nil)
        let worker = CSPBundledRuntime(assets: assets, storage: storage.appendingPathExtension("search"), preferWorkerRestart: true)
        searchRuntime = worker
        let transport = worker.available ? CSPRPCTransport(runtime: worker, transientSessions: true, componentCache: componentCache) : nil
        searchTransport = transport
        searchService = TVService(csp: transport)
        // The normal application domain is selected by .standard. Passing the
        // bundle identifier as a suite name can return nil in a packaged app.
        if ProcessInfo.processInfo.arguments.contains("--ui-test") {
            let arguments = ProcessInfo.processInfo.arguments
            let index = arguments.firstIndex(of: "--ui-test-suite")
            let suite = index.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? "local.tvboxmac.ui-test"
            defaults = UserDefaults(suiteName: suite) ?? .standard
        } else {
            defaults = .standard
        }
        playbackPreference = PlaybackPreference(rawValue: defaults.string(forKey: "playback.preference.v1") ?? "")
            ?? (ProcessInfo.processInfo.arguments.contains("--ui-test") ? .builtIn : .preferIINA)
        liveBrowser = LiveBrowserState(defaults: defaults)
        preferenceWriter = PreferenceWriter(defaults: defaults)
        var needsLibrarySave = false
        let legacy = read(Configuration.self, key: "configuration")
        var library: SourceLibrary
        if let saved = read(SourceLibrary.self, key: "sourceLibrary.v1") {
            library = saved; library.normalizeSelections()
            needsLibrarySave = library.compactPayloads()
        } else {
            library = SourceLibrary.migrating(legacy, siteID: defaults.string(forKey: "siteID") ?? "")
            needsLibrarySave = true
        }
        if let selection = read(SourceSelection.self, key: "sourceSelection.v1") { library.restoreSelection(selection) }
        sourceLibrary = library
        favorites = read([LibraryEntry].self, key: "favorites") ?? []
        history = read([LibraryEntry].self, key: "history") ?? []
        if let legacy {
            favorites = sourceLibrary.scopeLegacyEntries(favorites, legacyLocation: legacy.location)
            history = sourceLibrary.scopeLegacyEntries(history, legacyLocation: legacy.location)
            save(favorites, key: "favorites"); save(history, key: "history")
        }
        siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""
        if needsLibrarySave { persistLibrary() }
        refresh()
    }
    private func read<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }; return try? JSONDecoder().decode(type, from: data)
    }
    private func save<T: Encodable & Sendable>(_ value: T, key: String) { preferenceWriter.save(value, key: key) }
    private func persistLibrary() { save(sourceLibrary, key: "sourceLibrary.v1"); persistSelection() }
    private func persistSelection() { save(sourceLibrary.selection, key: "sourceSelection.v1") }
    func resetCSPComponent(sourceID: String, siteID: String) {
        do {
            try sourceLibrary.setCSPComponent(nil, sourceID: sourceID, siteID: siteID)
            persistLibrary()
            if playback?.site?.key == sourceID + "::" + siteID { stop() }
            if sourceLibrary.selectedVODID == sourceID && self.siteID == siteID { refresh() }
        } catch { alert = error.localizedDescription }
    }
    @Published var catalogNeedsRepositorySelection = false
    func refresh(append: Bool = false) {
        catalogTask?.cancel(); requestID = UUID(); let token = requestID
        catalogError = nil; catalogNeedsRepositorySelection = false
        if !append {
            cancelDetailHover(); showingSavedCatalogPage = false
            page = 1; pageCount = 1; videos = []; categories = []; visibleCatalogScope = nil
        }
        if isDemo {
            videos = Demo.videos.filter { submittedQuery.isEmpty || $0.title.localizedCaseInsensitiveContains(submittedQuery) }; loading = false; pageCount = 1; return
        }
        guard let source = selectedVODSource, let requestedSite = site else { loading = false; return }
        loading = true
        let selectedCategory = category; let search = filtersLoadedVideos ? "" : submittedQuery; let targetPage = append ? page + 1 : 1
        let selectedSiteID = siteID
        let previousPages = videos
        let previousIDs = Set(previousPages.map(\.id))
        let lookup = browsingService
        let isolated = requestedSite.requiresCSP && playback?.site?.requiresCSP == true
        let scope = CatalogScope(sourceID: source.id, site: requestedSite, isolated: isolated)
        let key = CatalogRequest(scope: scope, category: selectedCategory, search: search, page: targetPage)
        let cached = catalogPages.value(for: key)
        let isHomePage = !append && !isolated && selectedCategory.isEmpty && submittedQuery.isEmpty && service.supports(requestedSite)
        let knownCategories = catalogCategories.value(for: scope) ?? (append && visibleCatalogScope == scope && !categories.isEmpty ? categories : nil)
        if let knownCategories { categories = knownCategories; visibleCatalogScope = scope }
        func makePage(_ entries: [Video]) -> [Video] {
            guard append else { return entries }
            var ids = previousIDs
            return previousPages + entries.filter { ids.insert($0.id).inserted }
        }
        catalogTask = Task {
            if let cached {
                let preview = await lookup.catalogPreview(cached.videos, site: requestedSite, availability: availability)
                guard !Task.isCancelled, requestID == token else { return }
                videos = makePage(preview)
                page = targetPage; pageCount = cached.pageCount
            } else if isHomePage, let snapshotKey = CatalogSnapshot.key(for: requestedSite, origin: source.origin) {
                let snapshot = await preferenceWriter.load(CatalogSnapshot.self, key: CatalogSnapshot.preferenceKey)
                guard !Task.isCancelled, requestID == token else { return }
                if let snapshot, let preview = snapshot.preview(for: snapshotKey) {
                    showingSavedCatalogPage = true
                    categories = snapshot.categories
                    videos = preview
                }
            }
            do {
                let loaded = try await lookup.catalogRefreshingCSP(source: source, siteID: selectedSiteID, category: selectedCategory,
                                                                   search: search, page: targetPage, knownCategories: knownCategories)
                let result = loaded.catalog
                let resultSite = (loaded.refreshed ?? source).runtimeSite(selectedSiteID)
                guard !Task.isCancelled, requestID == token else { return }
                guard sourceLibrary.vodSources.first(where: { $0.id == source.id })?.runtimeSite(selectedSiteID) == requestedSite else {
                    loading = false; return
                }
                if let refreshed = loaded.refreshed {
                    guard sourceLibrary.vodSources.first(where: { $0.id == source.id }) == source else {
                        loading = false; return
                    }
                    try sourceLibrary.replaceVOD(source.id, configuration: refreshed.configuration, name: source.name)
                    persistLibrary()
                }
                showingSavedCatalogPage = false
                categories = loaded.categories ?? result.categories
                page = targetPage; pageCount = result.pageCount
                let fetchedKey = resultSite.map { site -> CatalogRequest in
                    let fetchedScope = CatalogScope(sourceID: source.id, site: site, isolated: isolated)
                    visibleCatalogScope = fetchedScope
                    if (loaded.refreshed != nil || knownCategories == nil || !result.categories.isEmpty),
                       loaded.categories != nil || !result.categories.isEmpty {
                        catalogCategories.store(categories, for: fetchedScope)
                    }
                    return CatalogRequest(scope: fetchedScope, category: selectedCategory, search: search, page: targetPage)
                }
                if let resultSite, resultSite.supported {
                    let preview = await service.catalogPreview(result.videos, site: resultSite, availability: availability)
                    guard !Task.isCancelled, requestID == token else { return }
                    let previewPage = makePage(preview)
                    if videos != previewPage { videos = previewPage }
                    if let fetchedKey { catalogPages.store(CatalogPage(videos: preview, pageCount: result.pageCount), for: fetchedKey) }
                }
                let checked = await service.checkedCatalogVideos(result.videos, site: resultSite, availability: availability)
                guard !Task.isCancelled, requestID == token else { return }
                let validatedPage = makePage(checked)
                if videos != validatedPage { videos = validatedPage }
                if let fetchedKey {
                    catalogPages.store(CatalogPage(videos: checked, pageCount: result.pageCount), for: fetchedKey)
                }
                if isHomePage, let resultSite, let snapshotKey = CatalogSnapshot.key(for: resultSite, origin: source.origin) {
                    save(CatalogSnapshot(key: snapshotKey, videos: checked, categories: categories), key: CatalogSnapshot.preferenceKey)
                }
                loading = false
            } catch {
                guard !Task.isCancelled, requestID == token else { return }
                catalogNeedsRepositorySelection = (error as? CSPFailure) == .entryClassMissing
                catalogError = L10n.string(error.localizedDescription); loading = false
            }
        }
    }
    func selectSite(_ id: String) {
        guard id != siteID else { return }
        sourceLibrary.selectSite(id); siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""
        persistSelection(); category = ""; query = ""; submittedQuery = ""; refresh()
    }
    func selectVODSource(_ id: String) {
        guard id != sourceLibrary.selectedVODID else { return }
        guard sourceLibrary.selectVOD(id) else { return }
        if playback?.isLive == false { stop() }
        siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""; category = ""; query = ""; submittedQuery = ""
        persistSelection(); refresh()
    }
    func selectLiveSource(_ id: String) {
        guard id != sourceLibrary.selectedLiveID else { return }
        guard sourceLibrary.selectLive(id) else { return }
        if playback?.isLive == true { stop() }
        liveBrowser.reset(); liveNavigation = []
        persistSelection(); refreshLive(force: false)
    }
    func showImport(_ target: SourceImportTarget = .automatic) { importTarget = target; importError = nil; importSheet = true }
    func search() {
        submittedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filtersLoadedVideos else { return }
        category = ""
        refresh()
    }
    func selectCategory(_ id: String) { category = id; refresh() }
    func importURL(_ text: String, target: SourceImportTarget = .automatic, name: String = "") async {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { importError = "请输入完整的 http:// 或 https:// 配置地址。"; return }
        importing = true; importError = nil
        do { let config = try await service.configuration(at: url); try apply(config, target: target, name: name); importSheet = false }
        catch { importError = error.localizedDescription }
        importing = false
    }
    func importFile(target: SourceImportTarget = .automatic, name: String = "") {
        let panel = NSOpenPanel(); panel.title = L10n.text("导入 TVBox 配置或直播列表"); panel.allowedContentTypes = [.json, .plainText, UTType(filenameExtension: "m3u") ?? .text, UTType(filenameExtension: "m3u8") ?? .text]; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await importURL(url.absoluteString, target: target, name: name); if let importError { alert = importError } }
    }
    func apply(_ config: Configuration, target: SourceImportTarget = .automatic, name: String = "") throws {
        let previousVODID = sourceLibrary.selectedVODID
        let result = try sourceLibrary.add(config, target: target, name: name)
        persistLibrary()
        if result.updatedVOD {
            if playback?.isLive == false { stop() }
            siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""; category = ""; query = ""; submittedQuery = ""; refresh()
        }
        if result.updatedLive {
            if playback?.isLive == true { stop() }
            channelCache.removeAll(); cacheOrder.removeAll(); liveBrowser.reset(); refreshLive()
        }
        importNotice = nil
        if result.updatedVOD && !config.sites.isEmpty && !config.sites.contains(where: { service.supports($0) }) {
            let keptExisting = previousVODID != nil && sourceLibrary.selectedVODID == previousVODID && config.location != selectedVODSource?.origin
            importNotice = "配置已保存：\(config.sites.count) 个点播接口暂不可调用。Java / CSP 接口需要完整运行时和有效的 spider 配置；旧配置请先刷新一次。" + (keptExisting ? "原点播源保持选中。" : "可在下方查看兼容状态。") + (result.updatedLive ? "另已保存直播来源，可在“电视直播”页选择。" : "")
            section = .sources
        }
        else if target == .live { section = .live }
        else if result.updatedVOD { section = .discover }
        else { section = .live }
    }
    func removeSource(_ id: String, live: Bool) {
        if live {
            let wasActive = sourceLibrary.selectedLiveID == id; sourceLibrary.removeLive(id)
            channelCache.removeValue(forKey: id); cacheOrder.removeAll { $0 == id }
            if wasActive { if playback?.isLive == true { stop() }; liveBrowser.reset(); refreshLive(force: false) }
        } else {
            let wasActive = sourceLibrary.selectedVODID == id; sourceLibrary.removeVOD(id)
            if wasActive {
                if playback?.isLive == false { stop() }
                siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""; category = ""; query = ""; submittedQuery = ""; refresh()
            }
        }
        persistLibrary()
    }
    func renameSource(_ id: String, name: String, live: Bool) {
        if live { sourceLibrary.renameLive(id, name: name) } else { sourceLibrary.renameVOD(id, name: name) }
        persistLibrary()
    }
    func sourceAddress(_ id: String, live: Bool) -> String? {
        if live { return liveSources.first { $0.id == id }.map { $0.feedURL ?? $0.configuration.location } }
        return vodSources.first { $0.id == id }?.configuration.location
    }
    func copySourceAddress(_ id: String, live: Bool, pasteboard: NSPasteboard = .general) {
        guard let address = sourceAddress(id, live: live), !address.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(address, forType: .string)
    }
    func updateSource(_ id: String, live: Bool, name: String, address: String) async throws {
        guard !refreshingSources.contains(id) else { throw TVError.message("这个源正在刷新，请稍后再修改。") }
        let oldVOD = vodSources.first { $0.id == id }
        let oldLive = liveSources.first { $0.id == id }
        guard let originalAddress = sourceAddress(id, live: live) else { throw TVError.message("这个源已被移除，请重新打开配置管理。") }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { throw TVError.message("请输入源名称。") }
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), ["http", "https", "file"].contains(url.scheme?.lowercased() ?? ""),
              url.isFileURL || !(url.host ?? "").isEmpty else {
            throw TVError.message("请输入完整的 http://、https:// 或本地 file:// 地址。")
        }
        try Task.checkCancellation()
        // A name-only edit works offline and never interrupts playback.
        if url.absoluteString == originalAddress {
            renameSource(id, name: label, live: live); return
        }
        refreshingSources.insert(id)
        defer { refreshingSources.remove(id) }
        let config: Configuration
        if live, var feed = oldLive?.feeds.first {
            // An individual subscription keeps its UA, authorization and EPG
            // defaults. Validate the replacement before touching saved state.
            feed.url = url.absoluteString; feed.name = label
            _ = try await service.channels(feed: feed)
            config = Configuration(name: label, location: url.absoluteString, feeds: [feed])
        } else { config = try await service.configuration(at: url) }
        try Task.checkCancellation()
        guard live ? liveSources.first(where: { $0.id == id }) == oldLive : vodSources.first(where: { $0.id == id }) == oldVOD else {
            throw TVError.message("这个源在验证期间已被修改或移除，请重新打开后再保存。")
        }
        if live { try sourceLibrary.replaceLive(id, configuration: config, name: label) }
        else { try sourceLibrary.replaceVOD(id, configuration: config, name: label) }
        persistLibrary()
        if live {
            channelCache.removeValue(forKey: id); cacheOrder.removeAll { $0 == id }
            if sourceLibrary.selectedLiveID == id {
                if playback?.isLive == true { stop() }
                liveBrowser.reset(); liveNavigation = []; refreshLive()
            }
        } else if sourceLibrary.selectedVODID == id {
            if playback?.isLive == false { stop() }
            siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""; category = ""; query = ""; submittedQuery = ""; refresh()
        }
    }
    func refreshSource(_ id: String, live: Bool) async {
        let origin = live ? liveSources.first(where: { $0.id == id })?.origin : vodSources.first(where: { $0.id == id })?.origin
        guard let origin, let url = URL(string: origin), ["http", "https", "file"].contains(url.scheme ?? "") else { alert = "此源没有可刷新的配置地址。"; return }
        let oldVOD = vodSources.first { $0.id == id }
        let oldLive = liveSources.first { $0.id == id }
        let affectedIDs = Set(live ? liveSources.filter { $0.origin == origin }.map(\.id) : vodSources.filter { $0.origin == origin }.map(\.id))
        guard refreshingSources.isDisjoint(with: affectedIDs) else { return }
        refreshingSources.formUnion(affectedIDs)
        defer { refreshingSources.subtract(affectedIDs) }
        do {
            let config: Configuration
            if live, let saved = oldLive, let feed = saved.feeds.first, feed.url == origin {
                _ = try await service.channels(feed: feed)
                config = Configuration(name: saved.configuration.name, location: origin, feeds: [feed])
            } else { config = try await service.configuration(at: url, reload: true) }
            // A source removed while its refresh was running must stay removed.
            guard live ? liveSources.first(where: { $0.id == id }) == oldLive : vodSources.first(where: { $0.id == id }) == oldVOD else { return }
            let activeOrigin = live ? selectedLiveSource?.origin : selectedVODSource?.origin
            _ = try sourceLibrary.add(config, target: live ? .live : .vod, activate: false)
            persistLibrary()
            if live {
                let affected = Set(liveSources.filter { $0.origin == origin }.map(\.id))
                channelCache = channelCache.filter { !affected.contains($0.key) }; cacheOrder.removeAll { affected.contains($0) }
            }
            if activeOrigin == origin {
                if live { refreshLive() }
                else { siteID = sourceLibrary.activeVOD?.selectedSiteID ?? ""; category = ""; refresh() }
            }
        } catch { alert = error.localizedDescription }
    }
    private func publishChannels(_ index: ChannelIndex) { channelIndex = index; channelRevision &+= 1 }
    func setLiveNavigation(_ channels: [Channel]) { liveNavigation = channels; liveNavigationSource = sourceLibrary.selectedLiveID }
    func loadLiveIfNeeded() {
        guard loadedLiveSourceID != selectedLiveSource?.id else { return }
        refreshLive(force: false)
    }
    var liveContentLoading: Bool { liveLoading || loadedLiveSourceID != selectedLiveSource?.id }
    func refreshLive(force: Bool = true) {
        liveTask?.cancel(); liveRequestID = UUID(); let token = liveRequestID
        liveError = nil
        loadedLiveSourceID = selectedLiveSource?.id
        guard let source = selectedLiveSource else { publishChannels(ChannelIndex(channels: [])); liveLoading = false; return }
        if !force, let cached = channelCache[source.id], Date().timeIntervalSince(cached.date) < 300 {
            cacheOrder.removeAll { $0 == source.id }; cacheOrder.append(source.id)
            publishChannels(cached.index); liveLoading = false; return
        }
        publishChannels(ChannelIndex(channels: [])); liveLoading = true
        let feeds = source.feeds
        liveTask = Task {
            var failures: [String] = []
            var rawChannels = source.channels
            for feed in feeds {
                do {
                    let list = try await service.channels(feed: feed)
                    guard !Task.isCancelled, liveRequestID == token else { return }
                    rawChannels += list
                } catch { if !Task.isCancelled { failures.append("\(feed.name)：\(error.localizedDescription)") } }
            }
            guard !Task.isCancelled, liveRequestID == token else { return }
            let input = rawChannels
            let index = await Task.detached(priority: .userInitiated) { ChannelIndex(channels: input) }.value
            guard !Task.isCancelled, liveRequestID == token else { return }
            if failures.isEmpty {
                channelCache[source.id] = (Date(), index); cacheOrder.removeAll { $0 == source.id }; cacheOrder.append(source.id)
                while cacheOrder.count > 8 { channelCache.removeValue(forKey: cacheOrder.removeFirst()) }
            }
            publishChannels(index); liveLoading = false; liveError = failures.isEmpty ? nil : failures.joined(separator: "\n")
        }
    }
    private func refreshedSite(_ site: Site?) -> Site? {
        guard let site else { return nil }
        for source in vodSources {
            let prefix = source.id + "::"
            if site.key.hasPrefix(prefix), let refreshed = source.runtimeSite(String(site.key.dropFirst(prefix.count))) { return refreshed }
        }
        return site
    }
    func show(_ video: Video, site: Site?, resume: LibraryEntry? = nil) {
        let current = refreshedSite(site)
        let key = current.map { detailKey(video, site: $0) }
        cancelDetailHover(keeping: video.lines.isEmpty ? key : nil)
        let cached = key.flatMap { titleDetails.value(for: $0) }
        detail = DetailSelection(video: cached ?? video, site: current, resume: resume)
    }
    func isFavorite(_ video: Video, site: Site?) -> Bool { favorites.contains { $0.id == LibraryEntry(video: video, site: site).id } }
    func toggleFavorite(_ video: Video, site: Site?) {
        let item = LibraryEntry(video: video, site: site)
        if favorites.contains(where: { $0.id == item.id }) { favorites.removeAll { $0.id == item.id } } else { favorites.insert(item, at: 0) }
        save(favorites, key: "favorites")
    }
    func clearHistory() { history = []; save(history, key: "history") }
    func play(video: Video, site: Site?, line: PlayLine, index: Int, position: Double = 0, headers: [String: String]? = nil, live: Bool = false) {
        guard line.episodes.indices.contains(index) else { return }
        let requestHeaders = headers ?? site?.headers ?? [:]
        let prefetchSession = playback.flatMap { current -> UUID? in
            guard !live, !current.isLive, prefetchAttempt == current.sessionID, current.index + 1 == index,
                  current.site == site, refreshedSite(site) == site, current.video.id == video.id,
                  current.line == line, requestHeaders == (site?.headers ?? [:]) else { return nil }
            return current.sessionID
        }
        let prepared = preparedEpisode.flatMap { prepared -> PreparedEpisode? in
            guard prepared.session == prefetchSession, prepared.index == index, prepared.expires > prefetchClock.now else { return nil }
            return prepared
        }
        let waitingForPrefetch = prepared == nil && prefetchSession != nil && nextEpisodeTask != nil
        if !waitingForPrefetch { cancelNextEpisodePreparation() }
        saveCurrentPosition(); playback?.cspLease?.stop()
        if site?.requiresCSP == true { catalogTask?.cancel(); requestID = UUID(); loading = false }
        playback = Playback(video: video, site: site, line: line, index: index, headers: requestHeaders, isLive: live)
        detail = nil
        if let prepared, let current = playback {
            startPreparedPlayback(prepared, current: current, position: position)
        } else if waitingForPrefetch, let prefetchSession, let target = playback?.sessionID {
            waitForEpisodePreparation(source: prefetchSession, target: target, position: position)
        } else { startPlayback(position: position) }
        if !live {
            var item = LibraryEntry(video: video, site: site, episode: line.episodes[index], position: position)
            item.updated = Date(); history.removeAll { $0.id == item.id }; history.insert(item, at: 0); history = Array(history.prefix(100)); save(history, key: "history")
        }
    }

    private func prepareNextEpisode(at position: Double) {
        guard let current = playback, !current.isLive, prefetchAttempt != current.sessionID,
              player.ready, player.playing, position.isFinite,
              (0...45).contains(player.duration - position), player.duration > 0 else { return }
        let index = current.index + 1
        guard current.line.episodes.indices.contains(index) else { return }
        let episode = current.line.episodes[index]
        let headers = current.site?.headers ?? [:]
        let crawler = current.site?.requiresCSP == true
        let page = URL(string: episode.url).flatMap { WebVideoResolver.shouldInspect($0) ? $0 : nil }
        guard crawler || (page != nil && Self.canInspectPlaybackPage(headers)) else { return }
        prefetchAttempt = current.sessionID
        nextEpisodeTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var prepared: PreparedEpisode?
            defer { finishEpisodePreparation(prepared, source: current.sessionID) }
            do {
                let media: URL, mediaHeaders: [String: String], webPage: URL?
                if crawler, let site = current.site {
                    guard let result = try await searchService.prefetchPlayback(site: site, line: current.line, episode: episode) else { return }
                    (media, mediaHeaders, webPage) = (result.url, result.headers, nil)
                } else if let page, case let .media(url, fields) = try await webVideo.resolve(page, headers: headers) {
                    (media, mediaHeaders, webPage) = (url, fields, page)
                } else { return }
                prepared = PreparedEpisode(session: current.sessionID, index: index, url: media, headers: mediaHeaders,
                                           webPage: webPage, expires: prefetchClock.now + .seconds(60))
            } catch {
                // Surface authorization and playback errors only on an explicit playback request.
            }
        }
    }

    private func waitForEpisodePreparation(source: UUID, target: UUID, position: Double) {
        cancelDriveAuthorization()
        clearPreparedPlaybackAttempt()
        resolutionTask?.cancel(); resolutionID = UUID(); resolutionPosition = position
        awaitingPreparedEpisode = (source, target)
        player.preparePlaybackResolution("正在解析播放地址…")
        resolutionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, !Task.isCancelled, awaitingPreparedEpisode?.target == target, playback?.sessionID == target else { return }
            startPlayback(position: position)
        }
    }

    private func finishEpisodePreparation(_ prepared: PreparedEpisode?, source: UUID) {
        guard !Task.isCancelled, prefetchAttempt == source else { return }
        nextEpisodeTask = nil
        if playback?.sessionID == source {
            preparedEpisode = prepared
        } else if let waiting = awaitingPreparedEpisode, waiting.source == source,
                  let current = playback, current.sessionID == waiting.target {
            awaitingPreparedEpisode = nil
            if let prepared, prepared.index == current.index, refreshedSite(current.site) == current.site {
                startPreparedPlayback(prepared, current: current, position: resolutionPosition)
            } else { startPlayback(position: resolutionPosition) }
        }
    }

    private func startPreparedPlayback(_ prepared: PreparedEpisode, current: Playback, position: Double) {
        cancelDriveAuthorization()
        resolutionTask?.cancel(); resolutionTask = nil; resolutionID = UUID(); resolutionPosition = position
        playback?.resolvedEpisode = Episode(name: current.episode.name, url: prepared.url.absoluteString)
        playback?.resolvedHeaders = prepared.headers
        playback?.webPageURL = prepared.webPage
        clearPreparedPlaybackAttempt()
        let session = current.sessionID
        playingPreparedEpisode = (session, Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, !Task.isCancelled, !player.ready, playback?.sessionID == session else { return }
            _ = retryPreparedEpisode()
        })
        startInternalPlayback(position: position)
    }

    private func cancelNextEpisodePreparation() {
        nextEpisodeTask?.cancel(); nextEpisodeTask = nil; preparedEpisode = nil
        awaitingPreparedEpisode = nil
    }

    private func retryPreparedEpisode() -> Bool {
        guard let current = playback, playingPreparedEpisode?.session == current.sessionID else { return false }
        startPlayback(position: resolutionPosition, forceResolve: true)
        return true
    }

    private func clearPreparedPlaybackAttempt() {
        playingPreparedEpisode?.deadline.cancel()
        playingPreparedEpisode = nil
    }

    private static func canInspectPlaybackPage(_ headers: [String: String]) -> Bool {
        headers.keys.allSatisfy { ["user-agent", "referer", "referrer"].contains($0.lowercased()) }
    }
    func playChannel(_ channel: Channel, index: Int? = nil) {
        liveBrowser.lastChannelID = channel.id
        if liveNavigationSource != sourceLibrary.selectedLiveID || !liveNavigation.contains(where: { $0.id == channel.id }) { setLiveNavigation(channels) }
        let line = PlayLine(name: channel.group, episodes: channel.urls.enumerated().map { Episode(name: "线路 \($0.offset + 1)", url: $0.element) })
        let selected = index ?? workingLiveRoutes[channel.id].flatMap { channel.urls.firstIndex(of: $0) } ?? 0
        play(video: Video(id: channel.id, title: channel.name, note: "正在直播"), site: nil, line: line, index: selected, headers: channel.headers, live: true)
    }
    var playingChannel: Channel? { channels.first { $0.id == playback?.video.id } }
    func playCatchup(_ programme: Programme, channel: Channel) {
        guard let url = channel.guide?.catchup?.playbackURL(programme: programme, liveURL: channel.urls.first ?? "") else { return }
        saveCurrentPosition()
        let line = PlayLine(name: "节目回看", episodes: [Episode(name: programme.title, url: url.absoluteString)])
        playback = Playback(video: Video(id: channel.id, title: channel.name, note: "节目回看"), site: nil, line: line, index: 0, headers: channel.headers, isLive: true, catchupProgramme: programme)
        detail = nil
        // A finite catch-up item must not trigger live route retries or history writes.
        startPlayback(position: 0)
    }
    private func startInternalPlayback(position: Double) {
        guard let current = playback else { return }
        player.preferMPV = playbackPreference == .preferIINA
        if current.isLive && current.catchupProgramme == nil {
            player.playLive(current.line.episodes, index: current.index, headers: current.headers) { [weak self] route in self?.playback?.index = route }
        } else { player.play(current.resolvedEpisode ?? current.episode, headers: current.resolvedHeaders ?? current.headers, position: position) }
    }
    private func startPlayback(position: Double, forceResolve: Bool = false) {
        clearPreparedPlaybackAttempt()
        cancelNextEpisodePreparation()
        cancelDriveAuthorization()
        resolutionTask?.cancel(); resolutionID = UUID(); let token = resolutionID
        guard let current = playback else { return }
        resolutionPosition = position
        if !current.isLive, current.site?.requiresCSP != true, forceResolve || current.resolvedEpisode == nil,
           let url = URL(string: current.episode.url), WebVideoResolver.shouldInspect(url),
           Self.canInspectPlaybackPage(current.headers) {
            playback?.resolvedEpisode = nil
            playback?.resolvedHeaders = nil
            playback?.webPageURL = nil
            player.preparePlaybackResolution("正在检查网页中的视频地址…")
            resolutionTask = Task {
                do {
                    let result = try await webVideo.resolve(url, headers: current.headers)
                    guard !Task.isCancelled, resolutionID == token, playback != nil else { return }
                    if case let .media(media, headers) = result {
                        playback?.resolvedEpisode = Episode(name: current.episode.name, url: media.absoluteString)
                        playback?.resolvedHeaders = headers
                        playback?.webPageURL = url
                    }
                    startInternalPlayback(position: position)
                } catch {
                    guard !Task.isCancelled, resolutionID == token, playback != nil else { return }
                    if let problem = error as? WebVideoResolver.Failure {
                        playback?.webPageURL = url
                        player.error = L10n.string(problem.localizedDescription)
                    } else {
                        // Let the player report the normal network or TLS error.
                        startInternalPlayback(position: position)
                    }
                }
            }
            return
        }
        guard let site = current.site, site.requiresCSP, !current.isLive, forceResolve || current.resolvedEpisode == nil else {
            startInternalPlayback(position: position); return
        }
        playback?.resolvedEpisode = nil
        playback?.resolvedHeaders = nil
        player.preparePlaybackResolution("正在解析播放地址…")
        playback?.cspLease?.stop(); playback?.cspLease = nil
        resolutionTask = Task {
            do {
                let result = try await service.resolvePlayback(site: site, line: current.line, episode: current.episode)
                guard !Task.isCancelled, resolutionID == token, playback != nil else { return }
                playback?.resolvedEpisode = Episode(name: current.episode.name, url: result.url.absoluteString)
                playback?.headers = result.headers
                playback?.cspLease = result.lease
                startInternalPlayback(position: position)
            } catch {
                guard !Task.isCancelled, resolutionID == token, playback != nil else { return }
                player.showPlaybackResolutionError(error)
                if error is CSPPlaybackUnavailable {
                    await availability.markCrawlerUnavailable(site: site, line: current.line, episode: current.episode)
                    let options = await availability.filter([current.video], site: site, probeLimit: 0)
                    guard !Task.isCancelled, resolutionID == token else { return }
                    if options.isEmpty { setUnavailable(true, video: current.video, site: site) }
                }
            }
        }
    }
    private var driveAuthorizationCandidate: (provider: CSPDriveProvider, configuration: Site)? {
        guard player.playbackRequiresLogin, let current = playback, let site = current.site, let definition = site.csp,
              let provider = CSPDriveProvider.identify(line: current.line.name, message: player.playbackLoginMessage, site: site.name) else { return nil }
        let source = vodSources.first { site.key.hasPrefix($0.id + "::") }
        let subscriptions = source.map { preferred in [preferred] + vodSources.filter { $0.id != preferred.id } } ?? vodSources
        for subscription in subscriptions {
            for entry in subscription.configuration.sites where entry.api.hasPrefix("csp_PanConfig") {
                guard let candidate = subscription.runtimeSite(entry.key), let component = candidate.csp?.component else { continue }
                if component == definition.component || (component.digest != nil && component.digest == definition.component.digest &&
                    component.algorithm == definition.component.algorithm) { return (provider, candidate) }
            }
        }
        return nil
    }

    var driveLoginProvider: CSPDriveProvider? { driveAuthorizationCandidate?.provider }

    func authorizeDrive() {
        guard driveAuthorizationTask == nil, let (provider, configuration) = driveAuthorizationCandidate, let site = playback?.site else { return }
        let playbackID = resolutionID
        let position = resolutionPosition
        driveAuthorization = .preparing
        driveAuthorizationTask = Task { [weak self] in
            guard let self else { return }
            var challenge: CSPDriveAuthorization?
            do {
                let login = try await service.beginDriveAuthorization(provider: provider, playbackSite: site, configurationSite: configuration)
                challenge = login
                try Task.checkCancellation()
                driveAuthorization = .waiting(provider, login.code, reconnecting: false)
                try await login.waitForConfirmation { [weak self] reconnecting in
                    guard let self, !Task.isCancelled, resolutionID == playbackID else { return }
                    driveAuthorization = .waiting(provider, login.code, reconnecting: reconnecting)
                }
                challenge = nil
                guard !Task.isCancelled, resolutionID == playbackID else { return }
                driveAuthorizationTask = nil
                startPlayback(position: position, forceResolve: true)
            } catch {
                if let challenge { Task.detached { await challenge.cancel() } }
                guard !Task.isCancelled, resolutionID == playbackID else { return }
                driveAuthorizationTask = nil
                let failure = (error as? CSPDriveAuthorization.Error) ?? .failed
                driveAuthorization = .failed(challenge?.code, L10n.string(failure.localizedDescription))
            }
        }
    }

    func refreshDriveAuthorization() {
        cancelDriveAuthorization()
        authorizeDrive()
    }

    func cancelDriveAuthorization() {
        driveAuthorizationTask?.cancel()
        driveAuthorizationTask = nil
        driveAuthorization = nil
    }
    func useBuiltInPlayback() {
        guard playback != nil else { return }
        let position = player.position
        playbackPreference = .builtIn; startPlayback(position: position)
    }
    func useIINAPlayback() {
        guard playback != nil else { return }
        guard MPVLibrary.componentURL != nil else { alert = "没有找到 IINA 的播放组件，当前继续使用内置 VLC。"; return }
        let position = player.position
        saveCurrentPosition(); playbackPreference = .preferIINA
        startPlayback(position: position)
    }
    func retryPlayback() {
        guard let current = playback else { return }
        if let programme = current.catchupProgramme, let channel = playingChannel { playCatchup(programme, channel: channel); return }
        if current.isLive { play(video: current.video, site: current.site, line: current.line, index: current.index, headers: current.headers, live: true) }
        else { startPlayback(position: 0, forceResolve: true) }
    }
    func nextLiveRoute() {
        guard let current = playback, current.isLive, current.line.episodes.count > 1 else { return }
        play(video: current.video, site: current.site, line: current.line, index: (current.index + 1) % current.line.episodes.count, headers: current.headers, live: true)
    }
    func canSwitchChannel(_ offset: Int) -> Bool {
        guard playback?.isLive == true, let id = playback?.video.id, let index = liveNavigation.firstIndex(where: { $0.id == id }) else { return false }
        return liveNavigation.indices.contains(index + offset)
    }
    func switchChannel(_ offset: Int) {
        guard playback?.isLive == true, let id = playback?.video.id, let index = liveNavigation.firstIndex(where: { $0.id == id }), liveNavigation.indices.contains(index + offset) else { return }
        playChannel(liveNavigation[index + offset])
    }
    func playDirect(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ["http", "https", "file", "rtsp", "rtmp"].contains(url.scheme?.lowercased() ?? "") else { alert = "请输入有效的视频地址。"; return false }
        let video = Video(id: value, title: url.deletingPathExtension().lastPathComponent.isEmpty ? "视频直链" : url.deletingPathExtension().lastPathComponent, lines: [PlayLine(name: "直链", episodes: [Episode(name: "播放", url: value)])])
        play(video: video, site: nil, line: video.lines[0], index: 0); return true
    }
    func openVideoFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.movie, .video, .audio]; panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { _ = playDirect(url.absoluteString) }
    }
    func nextEpisode() {
        guard let current = playback, !current.isLive, current.index + 1 < current.line.episodes.count else { return }
        play(video: current.video, site: current.site, line: current.line, index: current.index + 1)
    }
    func saveProgress(_ position: Double) {
        guard let current = playback, !current.isLive, position.isFinite, let index = history.firstIndex(where: { $0.id == LibraryEntry(video: current.video, site: current.site).id }) else { return }
        history[index].position = position; history[index].updated = Date()
        if Date().timeIntervalSince(lastSave) > 10 { save(history, key: "history"); lastSave = Date() }
    }
    func saveCurrentPosition() {
        guard let current = playback, !current.isLive else { return }
        let position = player.position; if position.isFinite { saveProgress(position) }; save(history, key: "history")
    }
    func stop() { cancelNextEpisodePreparation(); clearPreparedPlaybackAttempt(); cancelDriveAuthorization(); resolutionTask?.cancel(); resolutionID = UUID(); fullscreen.close(); saveCurrentPosition(); player.stopPresentation(); player.stop(); playback?.cspLease?.stop(); playback = nil }
    func shutdown() { cancelDetailHover(); detailRequests.values.forEach { $0.task.cancel() }; cancelNextEpisodePreparation(); clearPreparedPlaybackAttempt(); cancelDriveAuthorization(); resolutionTask?.cancel(); catalogTask?.cancel(); liveTask?.cancel(); aggregateSearch.cancel(); playback?.cspLease?.stop(); cspRuntime.stop(); searchRuntime.stop(); fullscreen.closeImmediately(); networkProbe.cancel(); saveCurrentPosition(); storedPlayer?.stopPresentation(); storedPlayer?.stop(); preferenceWriter.flush() }
    func copyURL() {
        guard let current = playback else { return }
        guard let url = current.resolvedEpisode?.url ?? (current.site?.requiresCSP == true ? nil : current.episode.url) else { alert = "播放地址尚未解析成功，请重试后复制。"; return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url, forType: .string)
    }
}
