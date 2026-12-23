import SwiftUI
import Letterpress
import WebKit

enum LibrarySection: String, CaseIterable, Identifiable, Hashable {
    case playlists = "Playlists", artists = "Artists", albums = "Albums", songs = "Songs", downloaded = "Downloaded", recent = "Recently Played"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .playlists: "music.note.list"
        case .artists: "music.microphone"
        case .albums: "square.stack"
        case .songs: "heart"
        case .downloaded: "arrow.down.circle"
        case .recent: "clock"
        }
    }
}

enum Route: Hashable { case collection(Collection), library(LibrarySection), stats, settings }
enum SidebarItem: Hashable { case home, search, videos, stats, library(LibrarySection), collection(Collection) }
enum AppTab: Hashable { case home, library, videos, search }
enum PlayerPanel: Hashable { case art, lyrics, queue }

/// Navigation + app-wide sheets, shared by every screen, the player and the menu bar.
@MainActor @Observable final class Router {
    var sidebar: SidebarItem? = .home { didSet { if sidebar != oldValue { macPath = NavigationPath() } } }
    var tab: AppTab = .home
    var paths: [AppTab: NavigationPath] = [:]
    var macPath = NavigationPath()
    var showFull = false
    var panel: PlayerPanel = .art
    var showQueue = false
    var focusSearch = false
    var newPlaylistTracks: [Track]?
    /// Create (playlist nil) or edit a smart playlist.
    var smartEdit: SmartEdit?
    var addToPlaylist: [Track]?
    var chooseVersion: Track?
    var toast: String?

    func open(_ c: Collection) { push(.collection(c)) }
    func push(_ r: Route) {
        showFull = false
        #if os(macOS)
        if case .stats = r { sidebar = .stats; return }
        macPath.append(r)
        #else
        paths[tab, default: NavigationPath()].append(r)
        #endif
    }
    func path(_ t: AppTab) -> Binding<NavigationPath> {
        Binding(get: { self.paths[t] ?? NavigationPath() }, set: { self.paths[t] = $0 })
    }
    func flash(_ s: String) {
        toast = s
        Task { try? await Task.sleep(for: .seconds(2.2)); if toast == s { toast = nil } }
    }
}

struct RouteView: View {
    let route: Route
    var body: some View {
        switch route {
        case .collection(let c):
            if c.isArtist { ArtistView(c: c) } else { CollectionView(c: c) }
        case .library(let s): LibrarySectionView(section: s)
        case .stats: StatsView()
        case .settings: SettingsView()
        }
    }
}

extension View {
    func withDestinations() -> some View {
        #if os(iOS)
        navigationDestination(for: Route.self) { RouteView(route: $0).lpPush() }
        #else
        navigationDestination(for: Route.self) { RouteView(route: $0) }
        #endif
    }
}

struct RootView: View {
    @Environment(Router.self) var router
    @Environment(Player.self) var player
    @Environment(Library.self) var lib
    @Environment(PluginManager.self) var pm
    @Bindable var login = WebLogin.shared
    @State private var newName = ""
    @State private var pairing: Cloud.Config?   // from a lyd://pair link, until it's confirmed

    var body: some View {
        @Bindable var router = router
        content
            .overlay(alignment: .top) {
                if let t = router.toast {
                    LPToast(t).padding(.top, 12).transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.35), value: router.toast)
            .alert("New Playlist", isPresented: Binding(get: { router.newPlaylistTracks != nil }, set: { if !$0 { router.newPlaylistTracks = nil } })) {
                TextField("Playlist name", text: $newName)
                Button("Create") {
                    let p = lib.createPlaylist(newName, tracks: router.newPlaylistTracks ?? [])
                    router.flash("Created \(p.name)")
                    router.newPlaylistTracks = nil; newName = ""
                }
                Button("Cancel", role: .cancel) { router.newPlaylistTracks = nil; newName = "" }
            }
            .sheet(item: $router.chooseVersion) { VersionPicker(t: $0) }
            .sheet(item: $router.smartEdit) { SmartPlaylistEditor(edit: $0) }
            .sheet(isPresented: Binding(get: { router.addToPlaylist != nil }, set: { if !$0 { router.addToPlaylist = nil } })) {
                AddToPlaylistSheet(tracks: router.addToPlaylist ?? [])
            }
            .sheet(isPresented: Binding(get: { login.url != nil }, set: { if !$0 { login.cancel() } })) {
                VStack(spacing: 0) {
                    HStack { Text("Log in").font(.headline); Spacer(); Button("Cancel") { login.cancel() } }.padding()
                    WebViewBox(web: login.web)
                }
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 640)
                #endif
            }
            .onOpenURL { u in
                // lyd:// or spotubelite://nowplaying (widget / Live Activity tap)
                if u.host() == "nowplaying" { if Player.shared.current != nil { router.showFull = true }; return }
                // lyd://pair?url=…&token=… (from the QR code in Settings on another device)
                guard u.host() == "pair", let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems,
                      let url = q.first(where: { $0.name == "url" })?.value, let token = q.first(where: { $0.name == "token" })?.value else { return }
                // Any web page can open this link, and the server gets the Spotify login and the library.
                let c = Cloud.Config(url: url, token: token)
                if c.origin == nil { router.flash("That link has no server address") }
                else if c.origin == Cloud.shared.origin { connect(c) }
                else {
                    let covered = router.showFull   // an alert can't open under the full-screen player
                    router.showFull = false
                    Task { if covered { try? await Task.sleep(for: .seconds(0.6)) }; pairing = c }
                }
            }
            .alert("Connect to \(pairing?.origin ?? "")?", isPresented: Binding(get: { pairing != nil }, set: { if !$0 { pairing = nil } }), presenting: pairing) { c in
                Button("Connect") { connect(c) }
                Button("Cancel", role: .cancel) {}
            }
            .task { await Library.shared.refreshSpotify() }
            .task { await DebugRoute.run(router) }
    }

    private func connect(_ c: Cloud.Config) {
        Cloud.shared.url = c.url; Cloud.shared.token = c.token
        PluginStorage.setup()
        router.flash("Connected to your server")
    }

    @ViewBuilder var content: some View {
        #if os(macOS)
        @Bindable var router = router
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 240, ideal: 250).toolbar(removing: router.showFull ? .sidebarToggle : nil)
        } detail: {
            NavigationStack(path: $router.macPath) {
                Group {
                    switch router.sidebar ?? .home {
                    case .home: HomeView()
                    case .search: SearchView()
                    case .videos: VideosView()
                    case .stats: StatsView()
                    case .library(let s): LibrarySectionView(section: s)
                    case .collection(let c): CollectionView(c: c).id(c.id)
                    }
                }.withDestinations()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if player.current != nil { MiniPlayerBar() } }
        .inspector(isPresented: $router.showQueue) { QueuePanel().inspectorColumnWidth(min: 280, ideal: 320) }
        .overlay {
            if router.showFull { FullPlayer().ignoresSafeArea().transition(.move(edge: .bottom)).zIndex(1) }
        }
        .animation(.spring(duration: 0.4), value: router.showFull)
        #else
        @Bindable var router = router
        TabView(selection: $router.tab) {
            Tab("Home", systemImage: "house.fill", value: AppTab.home) {
                NavigationStack(path: router.path(.home)) { HomeView().withDestinations() }
            }
            Tab("Library", systemImage: "square.stack.fill", value: AppTab.library) {
                NavigationStack(path: router.path(.library)) { LibraryView().withDestinations() }
            }
            Tab("Videos", systemImage: "play.rectangle.fill", value: AppTab.videos) {
                NavigationStack(path: router.path(.videos)) { VideosView() }
            }
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                NavigationStack(path: router.path(.search)) { SearchView().withDestinations() }
            }
        }
        .toolbarVisibility(.hidden, for: .tabBar)
        .overlay(alignment: .top) { LPStatusScrim() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) { if player.current != nil { MiniPlayerAccessory() }; LPTabBar(selection: $router.tab, items: [(AppTab.home, "Home", "home"), (.library, "Library", "layers"), (.videos, "Videos", "play"), (.search, "Search", "search")]) }
        }
        .fullScreenCover(isPresented: $router.showFull) { FullPlayer() }
        #endif
    }
}


#if os(macOS)
struct Sidebar: View {
    @Environment(Router.self) var router
    @Environment(Library.self) var lib
    @Environment(Cloud.self) var cloud
    @Environment(Downloads.self) var dl
    @Environment(Player.self) var player
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Lyd").font(LP.display(34, .bold)).padding(.top, 8).accessibilityAddTraits(.isHeader)
                    LPDoubleRule().padding(.top, 4).padding(.bottom, 8)
                    row("Home", nil, .home); row("Search", nil, .search); row("Videos", nil, .videos); row("Replay", nil, .stats)
                    part("Library")
                    ForEach(LibrarySection.allCases) { s in row(s.rawValue, count(s), .library(s)) }
                    part("Playlists")
                    ForEach(lib.allPlaylists) { c in
                        LySideRow(title: c.title, folio: nil, selected: router.sidebar == .collection(c)) { router.sidebar = .collection(c) }
                            .contextMenu { CollectionMenu(c: c) }
                            .dropDestination(for: String.self) { ids, _ in dropTracks(ids, on: c) }
                    }
                }.padding(.horizontal, 14).padding(.bottom, 12)
            }
            Rectangle().fill(LP.edge).frame(height: 1)
            HStack {
                Menu {
                    Button { router.newPlaylistTracks = [] } label: { Label("New Playlist", systemImage: "music.note.list") }
                    Button { router.smartEdit = SmartEdit() } label: { Label("New Smart Playlist", systemImage: "gearshape.2") }
                } label: { Text("New playlist").font(LP.serif(15, .semibold).smallCaps()).tracking(1) } primaryAction: { router.newPlaylistTracks = [] }
                .menuStyle(.borderlessButton).fixedSize().foregroundStyle(LP.accent)
                Spacer()
                SyncBadge()
                SettingsLink { LPIcon("gear", size: 18) }.buttonStyle(.borderless).help("Settings")
            }.padding(.horizontal, 18).padding(.vertical, 10)
        }.background(LP.sunk)
    }
    private func count(_ s: LibrarySection) -> Int? {
        switch s {
        case .playlists: lib.allPlaylists.count
        case .artists: lib.artists.count
        case .albums: lib.albums.count
        case .songs: lib.favorites.count
        case .downloaded: dl.tracks.count
        case .recent: player.history.count
        }
    }
    private func row(_ title: String, _ folio: Int?, _ item: SidebarItem) -> some View {
        LySideRow(title: title, folio: folio, selected: router.sidebar == item) { router.sidebar = item }
    }
    private func part(_ t: String) -> some View { LPLabel(t).padding(.top, 22).padding(.bottom, 4) }
    private func dropTracks(_ ids: [String], on c: Collection) -> Bool {
        guard c.type == .local, lib.playlists[c.id]?.isSmart != true else { return false }
        let tracks = ids.compactMap { DragTrack.decode($0) }
        guard !tracks.isEmpty else { return false }
        let n = lib.add(tracks, to: c.id)
        router.flash(n > 0 ? "Added to \(c.title)" : "Already in \(c.title)")
        return true
    }
}
#endif

/// Contents-page row: name, dotted leader, count.
struct LySideRow: View {
    let title: String; let folio: Int?; let selected: Bool; let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(LP.serif(17, selected ? .semibold : .regular)).foregroundStyle(selected ? LP.ink : LP.ink2).lineLimit(1).layoutPriority(1)
                if let folio {
                    LPLeaderDots().frame(minWidth: 8).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 4 }
                    Text(folio.formatted()).font(LP.display(14, .bold)).monospacedDigit().fixedSize().foregroundStyle(selected ? LP.accent : LP.ink2)
                } else { Spacer(minLength: 0) }
            }
            .frame(minHeight: 32).padding(.horizontal, 6).contentShape(Rectangle())
            .background(selected ? LP.accent.opacity(0.10) : hover ? LP.accent.opacity(0.05) : .clear)
            .overlay(alignment: .leading) { if selected { Rectangle().fill(LP.accent).frame(width: 2) } }
        }.buttonStyle(.lpPlain).onHover { hover = $0 }.accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Sync status dot (green online, orange syncing/pending, red offline).
struct SyncBadge: View {
    @Environment(Cloud.self) var cloud
    var body: some View {
        let (color, text): (Color, String) = switch cloud.status {
        case .online: (cloud.pending > 0 ? LP.warn : LP.ok, cloud.pending > 0 ? "Syncing \(cloud.pending) changes" : "Synced")
        case .connecting: (LP.warn, "Connecting to server…")
        case .offline(let e): (LP.bad, "Server unreachable: \(e)")
        case .off: (LP.ink3, "No server configured")
        }
        Rectangle().fill(color).frame(width: 8, height: 8).rotationEffect(.degrees(45)).help(text).accessibilityLabel(text)
    }
}

/// Tracks dragged onto sidebar playlists travel as JSON strings.
enum DragTrack {
    static func encode(_ t: Track) -> String { (try? String(data: JSONEncoder().encode(t), encoding: .utf8)) ?? "" }
    static func decode(_ s: String) -> Track? { try? JSONDecoder().decode(Track.self, from: Data(s.utf8)) }
}

#if os(macOS)
struct WebViewBox: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_: WKWebView, context: Context) {}
}
#else
struct WebViewBox: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_: WKWebView, context: Context) {}
}
#endif

/// Launch arguments for automated screenshots: `-debugRoute search:daft punk|artist:<uri>|album:<uri>|player|lyrics|queue|stats|settings|library`
/// and `-debugPlay <query>` to start playing the first search result.
enum DebugRoute {
    @MainActor static func run(_ router: Router) async {
        let d = UserDefaults.standard
        if let q = d.string(forKey: "debugPlay"), let m = PluginManager.shared.metadata {
            if let r: SearchResult = try? await m.call("searchAll", [q]), !r.tracks.isEmpty { Player.shared.play(r.tracks, at: 0) }
        }
        if d.double(forKey: "debugSkip") > 0 {
            let n = d.double(forKey: "debugSkip")
            Task { try? await Task.sleep(for: .seconds(n)); Player.shared.next() }
        }
        // -debugSeekEnd N: after N s jump to 10 s before the end (crossfade testing).
        if d.double(forKey: "debugSeekEnd") > 0 {
            let n = d.double(forKey: "debugSeekEnd")
            Task { try? await Task.sleep(for: .seconds(n)); if let du = Player.shared.duration { Player.shared.seek(du - 10) } }
        }
        guard let r = d.string(forKey: "debugRoute") else { return }
        try? await Task.sleep(for: .seconds(1))
        let parts = r.split(separator: ":", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "search":
            #if os(macOS)
            router.sidebar = .search
            #else
            router.tab = .search
            #endif
            DebugRoute.query = arg
        case "videos":
            #if os(macOS)
            router.sidebar = .videos
            #else
            router.tab = .videos
            #endif
            if arg.hasPrefix("?") { DebugRoute.query = String(arg.dropFirst()) }
            else if !arg.isEmpty { VideoHub.shared.play(YTVideo(id: arg, title: "", channel: "")) }
        case "smart": router.smartEdit = SmartEdit()
        case "artist": router.open(Collection(id: arg, title: "Artist", kind: "artist"))
        case "album", "playlist", "collection": router.open(Collection(id: arg, title: arg == "favorites" ? "Favorite Songs" : ""))
        case "player": router.showFull = true
        case "lyrics": router.showFull = true; router.panel = .lyrics
        case "queue": router.showFull = true; router.panel = .queue
        case "stats": router.push(.stats)
        case "settings": router.push(.settings)
        case "library":
            #if os(macOS)
            router.sidebar = .library(LibrarySection(rawValue: arg) ?? .playlists)
            #else
            router.tab = .library
            if let s = LibrarySection(rawValue: arg) { router.push(.library(s)) }
            #endif
        default: break
        }
    }
    @MainActor static var query: String?
}
