import SwiftUI
import AVFoundation
import MediaPlayer

/// Subscriptions (synced through your Lyd server like playlists), watch history, and the one video player.
/// Created the first time the Videos tab opens; until then only `registerSync()` runs (one closure).
@MainActor @Observable final class VideoHub {
    static let shared = VideoHub()

    private(set) var subs: [String: YTChannel] = [:]
    private(set) var history: [YTVideo] = []
    private(set) var feed: [YTVideo] = []
    var feedLoading = false
    private var feedAt: Date?
    private var titles: [String: String] = [:]

    // Playback
    var current: YTVideo?
    var stream: YTStream?
    var error: String?
    var skipped: String?
    let player = AVPlayer()
    private var segments: [YouTube.Segment] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    @ObservationIgnored @AppStorage("videos.sponsorblock") var sponsorBlock = true
    @ObservationIgnored @AppStorage("videos.dearrow") var deArrow = true
    @ObservationIgnored @AppStorage("videos.sbCategories") var sbCategories = "sponsor,selfpromo,interaction,intro,outro,preview,music_offtopic"

    private struct Saved: Codable { var subs: [String: YTChannel]; var history: [YTVideo]; var stamps: [String: Int64] }
    private var stamps: [String: Int64] = [:]

    private init() {
        let s = Store.load(Saved.self, "videos") ?? Saved(subs: [:], history: [], stamps: [:])
        subs = s.subs; history = s.history; stamps = s.stamps
        feed = DiskCache.load([YTVideo].self, "videos-feed") ?? []
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.allowsExternalPlayback = true
    }

    /// Subscriptions arrive through sync even before the tab is opened; keep them on disk without building the hub.
    static func registerSync() {
        Cloud.shared.handlers["ytsub"] = { ch in MainActor.assumeIsolated { VideoHub.shared.apply(ch) } }
    }

    private func persist() { Store.save(Saved(subs: subs, history: history, stamps: stamps), "videos") }

    private func apply(_ ch: Change) {
        guard ch.updatedAt > (stamps[ch.key] ?? 0) else { return }
        let c = try? ch.value?.decode(YTChannel.self)
        guard ch.deleted || c != nil else { return }   // unreadable: keep what we have
        stamps[ch.key] = ch.updatedAt
        subs[ch.key] = ch.deleted ? nil : c
        feedAt = nil
        persist()
    }

    // MARK: Subscriptions + feed

    func isSubscribed(_ id: String?) -> Bool { id.map { subs[$0] != nil } ?? false }

    func toggleSubscription(_ c: YTChannel) {
        let ts = max(nowMs(), (stamps[c.id] ?? 0) + 1)
        stamps[c.id] = ts
        if subs[c.id] != nil { subs[c.id] = nil; feed.removeAll { $0.channelId == c.id } } else { subs[c.id] = c; feedAt = nil }
        persist()
        Cloud.shared.record("ytsub", c.id, subs[c.id].flatMap { try? JSON($0) }, at: ts)
    }

    /// Newest uploads across your subscriptions (RSS, 15 per channel), at most every 15 minutes unless forced.
    func refreshFeed(force: Bool = false) async {
        guard !feedLoading, !subs.isEmpty, force || feedAt.map({ $0.timeIntervalSinceNow < -900 }) ?? true else { return }
        feedLoading = true; defer { feedLoading = false }
        let ids = Array(subs.keys)
        let all = await withTaskGroup(of: [YTVideo].self) { g in
            for id in ids { g.addTask { (try? await YouTube.feed(id)) ?? [] } }
            return await g.reduce(into: [YTVideo]()) { $0 += $1 }
        }
        guard !all.isEmpty else { return }
        feed = all.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
        feedAt = .now
        DiskCache.save(feed, "videos-feed")
    }

    // MARK: Your YouTube account (Google sign-in)

    private(set) var account: [String: [YTVideo]] = [:]       // browseId → videos
    private var accountMore: [String: String] = [:]
    private(set) var accountLoading: Set<String> = []
    var accountError: String?

    func loadAccount(_ browseId: String, more: Bool = false) async {
        guard !accountLoading.contains(browseId), !more || accountMore[browseId] != nil,
              let tok = await GoogleAuth.shared.token() else { return }
        accountLoading.insert(browseId); defer { accountLoading.remove(browseId) }
        do {
            let page = try await YouTube.feed(browseId, token: tok, continuation: more ? accountMore[browseId] : nil)
            var list = more ? account[browseId] ?? [] : []
            list += page.items.filter { v in !list.contains { $0.id == v.id } }
            account[browseId] = list
            accountMore[browseId] = page.items.isEmpty ? nil : page.continuation
            accountError = nil
        } catch { accountError = error.localizedDescription }
    }
    func hasMore(_ browseId: String) -> Bool { accountMore[browseId] != nil }
    func clearAccount() { account = [:]; accountMore = [:] }

    // MARK: DeArrow titles

    func title(_ v: YTVideo) -> String { titles[v.id] ?? v.title }
    func loadTitle(_ v: YTVideo) async {
        guard deArrow, titles[v.id] == nil else { return }
        titles[v.id] = await YouTube.betterTitle(v.id) ?? v.title
    }

    // MARK: Playback

    func play(_ v: YTVideo) {
        if Player.shared.playing || Player.shared.loading { Player.shared.pause() }
        current = v; stream = nil; error = nil; skipped = nil; segments = []
        player.replaceCurrentItem(with: nil)
        takeControls()
        history.removeAll { $0.id == v.id }
        history.insert(v, at: 0)
        if history.count > 200 { history.removeLast(history.count - 200) }
        persist()
        Task {
            do {
                let s: YTStream
                do { s = try await YouTube.stream(v.id) } catch {
                    // YouTube refused this device: your Lyd server fetches the sound through your home IP instead.
                    guard Cloud.shared.enabled, let u = try? await Cloud.shared.prepareAudio(v.id) else { throw error }
                    s = YTStream(url: u, title: v.title, channel: v.channel, channelId: v.channelId, description: "",
                                 views: nil, length: nil, live: false, audioOnly: true)
                }
                guard current?.id == v.id else { return }
                stream = s
                if current?.channelId == nil { current?.channelId = s.channelId }
                if current?.channel.isEmpty == true { current?.channel = s.channel }
                if current?.title.isEmpty == true { current?.title = s.title; history[0].title = s.title; history[0].channel = s.channel; persist() }
                let item = s.headers.isEmpty ? AVPlayerItem(url: s.url)
                    : AVPlayerItem(asset: AVURLAsset(url: s.url, options: ["AVURLAssetHTTPHeaderFieldsKey": s.headers]))
                item.preferredForwardBufferDuration = 20
                player.replaceCurrentItem(with: item)
                #if os(iOS)
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                #endif
                player.play()
                observe()
                nowPlaying()
                if sponsorBlock { segments = await YouTube.segments(v.id, categories: sbCategories.split(separator: ",").map(String.init)) }
            } catch { if current?.id == v.id { self.error = error.localizedDescription } }
        }
    }

    func close() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil; stream = nil; segments = []
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if Player.remote != nil { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }   // music may have it back already
        Player.remote = nil; Player.onMusicStart = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        #endif
    }

    /// The video owns the lock screen controls while it plays; music starting pauses it and takes them back.
    private func takeControls() {
        Player.shared.artworkFor = nil
        Player.remote = { [weak self] cmd in self?.remote(cmd) ?? false }
        Player.onMusicStart = { [weak self] in
            self?.player.pause(); Player.remote = nil; Player.onMusicStart = nil
        }
    }

    private func observe() {
        if timeObserver == nil {
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
                MainActor.assumeIsolated { self?.tick(t.seconds) }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.nowPlaying() }
        }
    }

    /// SponsorBlock: jump over a segment the moment playback enters it.
    private func tick(_ t: Double) {
        if player.rate > 0, Player.remote == nil { if Player.shared.playing { Player.shared.pause() }; takeControls(); nowPlaying() }
        guard let s = segments.first(where: { t >= $0.start && t < $0.end - 0.5 }) else { return }
        player.seek(to: CMTime(seconds: s.end, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        let label = s.category == "music_offtopic" ? "non-music part" : s.category == "selfpromo" ? "self-promotion" : s.category
        skipped = "Skipped \(label)"
        nowPlaying()
        Task { try? await Task.sleep(for: .seconds(2.5)); if skipped == "Skipped \(label)" { skipped = nil } }
    }

    /// Lock screen / AirPods controls while a video is the active player (see `Player.remote`).
    private func remote(_ cmd: Player.RemoteCommand) -> Bool {
        guard current != nil else { return false }
        switch cmd {
        case .toggle: player.timeControlStatus == .paused ? player.play() : player.pause()
        case .play: player.play()
        case .pause: player.pause()
        case .seek(let s): player.seek(to: CMTime(seconds: s, preferredTimescale: 600))
        }
        nowPlaying()
        return true
    }

    private func nowPlaying() {
        guard let v = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title(v), MPMediaItemPropertyArtist: stream?.channel ?? v.channel,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate, MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let l = stream?.length, !(stream?.live ?? false) { info[MPMediaItemPropertyPlaybackDuration] = l }
        if stream?.live == true { info[MPNowPlayingInfoPropertyIsLiveStream] = true }
        if let img = ImageStore.shared.cached(v.thumb) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
