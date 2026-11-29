import SwiftUI
import AVKit

/// The Videos tab: your subscriptions' newest uploads, search, history; channel pages; the player.
struct VideosView: View {
    @State private var hub = VideoHub.shared
    @State private var query = ""
    @State private var results: [YTVideo] = []
    @State private var channels: [YTChannel] = []
    @State private var more: String?
    @State private var searching = false
    @State private var searchError: String?
    @State private var pane = 0
    @State private var showSubs = false

    var body: some View {
        content
            .navigationTitle("Videos")
            .searchable(text: $query, prompt: "Search YouTube")
            .onSubmit(of: .search) { Task { await search() } }
            .onChange(of: query) { if query.isEmpty { results = []; channels = []; more = nil; searchError = nil } }
            .navigationDestination(for: YTChannel.self) { ChannelView(channel: $0) }
            .toolbar {
                ToolbarItem { Button { showSubs = true } label: { Image(systemName: "person.2") }.help("Subscriptions") }
            }
            .sheet(isPresented: $showSubs) { SubscriptionsSheet() }
            .task {
                if let q = DebugRoute.query { DebugRoute.query = nil; query = q; await search() }
                await hub.refreshFeed()
            }
            .videoPlayerPresenter()
    }

    @ViewBuilder var content: some View {
        if !query.isEmpty, searching || !results.isEmpty || !channels.isEmpty || searchError != nil {
            VideoList(videos: results, channels: channels, more: more, error: searchError) { await search(next: true) }
        } else {
            VStack(spacing: 0) {
                Picker("", selection: $pane) { Text("Subscriptions").tag(0); Text("History").tag(1) }
                    .pickerStyle(.segmented).labelsHidden().padding(.horizontal).padding(.bottom, 6)
                if pane == 0 {
                    if hub.subs.isEmpty {
                        EmptyState(title: "No subscriptions yet", icon: "play.rectangle",
                                   message: "Search for a channel and tap Subscribe. New uploads show up here, with no ads and sponsor segments skipped.")
                    } else {
                        VideoList(videos: hub.feed, loading: hub.feedLoading && hub.feed.isEmpty)
                            .refreshable { await hub.refreshFeed(force: true) }
                    }
                } else if hub.history.isEmpty {
                    EmptyState(title: "Nothing watched yet", icon: "clock", message: "Videos you play show up here.")
                } else {
                    VideoList(videos: hub.history)
                }
            }
        }
    }

    private func search(next: Bool = false) async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !searching, !next || more != nil else { return }
        searching = true; defer { searching = false }
        do {
            let r = try await YouTube.search(q, continuation: next ? more : nil)
            guard q == query.trimmingCharacters(in: .whitespaces) else { return }
            if next { results += r.videos.items.filter { v in !results.contains { $0.id == v.id } } }
            else { results = r.videos.items; channels = r.channels }
            more = r.videos.continuation; searchError = nil
        } catch { searchError = error.localizedDescription }
    }
}

struct VideoList: View {
    var videos: [YTVideo]
    var channels: [YTChannel] = []
    var more: String? = nil
    var loading = false
    var error: String? = nil
    var loadMore: (() async -> Void)? = nil

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let error { Text(error).foregroundStyle(.secondary).padding() }
                if !channels.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) { ForEach(channels) { ChannelChip(channel: $0) } }.padding(.horizontal)
                    }
                    .frame(height: 96)
                }
                ForEach(videos) { VideoCard(video: $0) }
                if loading || more != nil {
                    ProgressView().frame(maxWidth: .infinity).padding()
                        .task(id: videos.count) { if more != nil { await loadMore?() } }
                }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
    }
}

struct VideoCard: View {
    let video: YTVideo
    @State private var hub = VideoHub.shared

    var body: some View {
        Button { hub.play(video) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { Thumbnail(url: video.thumb) }
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if let d = video.duration {
                            Text(d).font(.caption2.weight(.semibold).monospacedDigit()).padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.black.opacity(0.75), in: .rect(cornerRadius: 4)).padding(6)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(hub.title(video)).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    Text([video.channel, video.meta ?? video.published.map { $0.formatted(.relative(presentation: .named)) }]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(PressStyle())
        .padding(.horizontal)
        .task { await hub.loadTitle(video) }
        .contextMenu {
            if let id = video.channelId {
                NavigationLink(value: YTChannel(id: id, name: video.channel)) { Label("Go to Channel", systemImage: "person.crop.square") }
            }
            ShareLink(item: URL(string: "https://youtu.be/\(video.id)")!) { Label("Share", systemImage: "square.and.arrow.up") }
        }
    }
}

/// A video thumbnail filling its frame (YouTube's hqdefault is 4:3 with bars; filling 16:9 crops them off).
struct Thumbnail: View {
    let url: String
    @State private var img: PlatformImage?
    var body: some View {
        Color(white: 0.1)
            .overlay { if let img { Image(platformImage: img).resizable().scaledToFill().transition(.opacity) } }
            .clipped()
            .task(id: url) {
                if let c = ImageStore.shared.cached(url) { img = c; return }
                let i = await ImageStore.shared.image(url)
                withAnimation(.easeOut(duration: 0.2)) { img = i }
            }
    }
}

struct ChannelChip: View {
    let channel: YTChannel
    var body: some View {
        NavigationLink(value: channel) {
            VStack(spacing: 6) {
                Art(url: channel.avatar, size: 64, radius: 32)
                Text(channel.name).font(.caption).lineLimit(1).frame(width: 80)
            }
        }
        .buttonStyle(.plain)
    }
}

struct ChannelView: View {
    let channel: YTChannel
    @State private var hub = VideoHub.shared
    @State private var info: YTChannel?
    @State private var videos: [YTVideo] = []
    @State private var more: String?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        let c = info ?? channel
        ScrollView {
            VStack(spacing: 10) {
                Art(url: c.avatar, size: 96, radius: 48)
                Text(c.name).font(.title2.bold())
                Button(hub.isSubscribed(c.id) ? "Subscribed" : "Subscribe") { hub.toggleSubscription(c) }
                    .buttonStyle(CapsuleButton())
            }
            .padding(.top)
            VideoList(videos: videos, more: more, loading: loading && videos.isEmpty, error: error) { await load(next: true) }
                .scrollDisabled(true)
        }
        .navigationTitle(c.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { if videos.isEmpty { await load() } }
    }

    private func load(next: Bool = false) async {
        guard !loading, !next || more != nil else { return }
        loading = true; defer { loading = false }
        do {
            let r = try await YouTube.channel(channel.id, continuation: next ? more : nil)
            if let ch = r.channel { info = ch }
            videos += r.videos.items.filter { v in !videos.contains { $0.id == v.id } }
            more = r.videos.continuation
        } catch { self.error = error.localizedDescription }
    }
}

private struct SubscriptionsSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var hub = VideoHub.shared
    var body: some View {
        NavigationStack {
            List {
                ForEach(hub.subs.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { c in
                    HStack(spacing: 12) {
                        Art(url: c.avatar, size: 36, radius: 18)
                        Text(c.name)
                        Spacer()
                        Button("Unsubscribe", role: .destructive) { hub.toggleSubscription(c) }.buttonStyle(.borderless).font(.callout)
                    }
                }
                Section("Playback") {
                    Toggle("Skip sponsors (SponsorBlock)", isOn: Binding(get: { hub.sponsorBlock }, set: { hub.sponsorBlock = $0 }))
                    Toggle("Community titles (DeArrow)", isOn: Binding(get: { hub.deArrow }, set: { hub.deArrow = $0 }))
                }
            }
            .navigationTitle("Subscriptions")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }
}

// MARK: - Player

extension View {
    /// Presents the player whenever a video is playing.
    func videoPlayerPresenter() -> some View { modifier(VideoPlayerPresenter()) }
}

private struct VideoPlayerPresenter: ViewModifier {
    @State private var hub = VideoHub.shared
    func body(content: Content) -> some View {
        let shown = Binding(get: { hub.current != nil }, set: { if !$0 { hub.close() } })
        #if os(iOS)
        content.fullScreenCover(isPresented: shown) { VideoPlayerScreen() }
        #else
        content.sheet(isPresented: shown) { VideoPlayerScreen().frame(minWidth: 820, minHeight: 640) }
        #endif
    }
}

struct VideoPlayerScreen: View {
    @State private var hub = VideoHub.shared
    @State private var expanded = false
    @State private var channelPage: YTChannel?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PlayerSurface(player: hub.player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(.black)
                    .overlay {
                        if let e = hub.error { Text(e).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding() }
                        else if hub.stream == nil { ProgressView() }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let s = hub.skipped {
                            Label(s, systemImage: "forward.fill").font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: .capsule).padding(10).transition(.opacity)
                        }
                    }
                    .animation(.easeOut, value: hub.skipped)
                if let v = hub.current { details(v) }
            }
            .background(.black)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button { hub.close() } label: { Image(systemName: "chevron.down") } }
            }
            .navigationDestination(item: $channelPage) { ChannelView(channel: $0) }
        }
        .preferredColorScheme(.dark)
    }

    func details(_ v: YTVideo) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(hub.title(v)).font(.title3.bold())
                if let s = hub.stream {
                    Text([s.views.map { "\($0.formatted(.number.notation(.compactName))) views" }, s.live ? "Live" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    let c = YTChannel(id: v.channelId ?? hub.stream?.channelId ?? "", name: hub.stream?.channel ?? v.channel)
                    Button { if !c.id.isEmpty { channelPage = c } } label: {
                        Text(c.name).font(.headline).lineLimit(1)
                    }.buttonStyle(.plain)
                    Spacer()
                    if !c.id.isEmpty {
                        Button(hub.isSubscribed(c.id) ? "Subscribed" : "Subscribe") { hub.toggleSubscription(hub.subs[c.id] ?? c) }
                            .buttonStyle(CapsuleButton())
                    }
                    ShareLink(item: URL(string: "https://youtu.be/\(v.id)")!) { Image(systemName: "square.and.arrow.up") }
                }
                if let d = hub.stream?.description, !d.isEmpty {
                    Text(d).font(.callout).foregroundStyle(.secondary).lineLimit(expanded ? nil : 4)
                        .onTapGesture { withAnimation { expanded.toggle() } }
                        .textSelection(.enabled)
                }
            }
            .padding()
        }
    }
}

#if os(iOS)
/// AVPlayerViewController: full screen, Picture in Picture, AirPlay, keeps playing (as audio) in the background.
private struct PlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let c = AVPlayerViewController()
        c.player = player
        c.allowsPictureInPicturePlayback = true
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.updatesNowPlayingInfoCenter = false   // VideoHub publishes Now Playing (shared with the music player)
        return c
    }
    func updateUIViewController(_ c: AVPlayerViewController, context: Context) { if c.player !== player { c.player = player } }
}
#else
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .floating
        v.allowsPictureInPicturePlayback = true
        v.showsFullScreenToggleButton = true
        v.updatesNowPlayingInfoCenter = false
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}
#endif
