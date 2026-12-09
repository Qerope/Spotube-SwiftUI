import SwiftUI
import Letterpress

struct HomeView: View {
    @Environment(Player.self) var player
    @Environment(Library.self) var lib
    @Environment(Cloud.self) var cloud
    @Environment(Router.self) var router
    @Environment(PluginManager.self) var pm
    @State private var remote: [HistoryEntry] = Store.load([HistoryEntry].self, "remote-history") ?? []
    @State private var stats: Stats? = Store.load(Stats.self, "stats-30")

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 34) {
                LyMasthead(kicker: Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide)), title: greeting, trailing: Date.now.formatted(.dateTime.year()))
                    .padding(.horizontal, Theme.gutter)
                HandoffCard()
                if pm.metadata?.has("login") == true, lib.spotifyPlaylists.isEmpty, recent.isEmpty, lib.favorites.isEmpty { onboarding }
                let mixes = Mixes.all()
                if let lead = mixes.first { LeadStory(c: lead).padding(.horizontal, Theme.gutter) }
                if let s = stats, !s.topTracks.isEmpty { topSongs(s) }
                if !recent.isEmpty {
                    Shelf(title: "Recently played") { ForEach(recent) { CollectionCard(c: $0) } }
                }
                let releases = Discovery.shared.shelf
                if !releases.isEmpty {
                    Shelf(title: "New releases", subtitle: "From artists you listen to") { ForEach(releases) { CollectionCard(c: $0) } }
                }
                if mixes.count > 1 {
                    Shelf(title: "Made for you", subtitle: "Mixes built from your listening") { ForEach(mixes.dropFirst()) { CollectionCard(c: $0) } }
                }
                if !lib.allPlaylists.isEmpty {
                    Shelf(title: "Your playlists", seeAll: { router.push(.library(.playlists)) }) { ForEach(lib.allPlaylists.prefix(20)) { CollectionCard(c: $0) } }
                }
                if !lib.albums.isEmpty {
                    Shelf(title: "Your albums", seeAll: { router.push(.library(.albums)) }) { ForEach(lib.albums.prefix(20)) { CollectionCard(c: $0) } }
                }
                let artists = topArtists
                if !artists.isEmpty {
                    Shelf(title: "Your top artists", subtitle: "Last 30 days") { ForEach(artists) { CollectionCard(c: $0, size: 130) } }
                }
                if !player.history.isEmpty {
                    Shelf(title: "Played on this device", seeAll: { router.push(.library(.recent)) }) {
                        ForEach(Array(player.history.prefix(15).enumerated()), id: \.element.id) { i, t in
                            TrackCard(t: t) { player.play(Array(player.history.prefix(50)), at: i, context: PlayContext(id: "history", title: "Recently Played")) }
                        }
                    }
                }
            }
            .padding(.vertical, 12)
        }
        .scrollContentBackground(.hidden).background(LP.paper)
        #if os(iOS)
        .navigationTitle("").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { ProfileMenu() }.sharedBackgroundVisibility(.hidden) }
        #endif
        .refreshable { await load() }
        .task(id: cloud.status == .online) { await load() }
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: .now)
        return h < 5 ? "Up late" : h < 12 ? "Good morning" : h < 18 ? "Good afternoon" : "Good evening"
    }

    /// Albums / playlists / artists you played recently, across devices (server) and this device.
    private var recent: [Collection] {
        var seen = Set<String>(), out: [Collection] = []
        let entries = remote.map { ($0.context, $0.track) } + player.history.map { (Optional<PlayContext>.none, $0) }
        for (ctx, t) in entries {
            let c: Collection?
            if let ctx, !ctx.id.isEmpty, !["history", "favorites", "downloads"].contains(ctx.id), !ctx.id.hasPrefix("radio:"), !ctx.id.hasPrefix("mix:") {
                c = Collection(id: ctx.id, title: ctx.title, subtitle: ctx.id.hasPrefix("spotify:album:") ? t.primaryArtist : nil, art: ctx.art,
                               kind: ctx.id.hasPrefix("spotify:artist:") ? "artist" : nil,
                               mosaic: ctx.id.hasPrefix("local:") ? lib.tracks(ofPlaylist: ctx.id).mosaic : nil)
            } else if let a = t.albumLink {
                c = Collection(id: a.id, title: a.title, subtitle: t.primaryArtist, art: a.art, kind: "album")
            } else { c = nil }
            if let c, !c.title.isEmpty, seen.insert(c.id).inserted { out.append(c) }
            if out.count >= 20 { break }
        }
        return out
    }

    private var topArtists: [Collection] {
        (stats?.topArtists ?? []).prefix(15).compactMap { a in
            a.id.map { Collection(id: $0, title: a.name, subtitle: "Artist", art: Catalog.cachedArtist($0)?.art, kind: "artist") }
        }
    }

    private func topSongs(_ s: Stats) -> some View {
        let tracks = s.topTracks.prefix(20).map(\.track)
        return VStack(alignment: .leading, spacing: 8) {
            LySectionHead(title: "Top songs", subtitle: "Your most played, last 30 days", action: ("Replay", { router.push(.stats) })).padding(.horizontal, Theme.gutter)
            VStack(spacing: 0) {
                ForEach(Array(tracks.prefix(5).enumerated()), id: \.element.id) { i, t in
                    TrackRow(t: t, number: i + 1, showAlbum: false, trailing: "\(s.topTracks[i].plays) plays") {
                        player.play(Array(tracks), at: i, context: PlayContext(id: "mix:replay", title: "Top Songs"))
                    }
                }
            }.padding(.horizontal, Theme.gutter)
        }
    }

    private var onboarding: some View {
        VStack(alignment: .leading, spacing: 12) {
            LPLabel("Spotify")
            Text("Bring in your library").font(LP.display(24, .bold))
            Text("Log in to Spotify to see your playlists, Liked Songs and saved albums on every device.").font(LP.serif(17)).foregroundStyle(LP.ink2)
            Button("Log in to Spotify") {
                guard let p = pm.plugins.first(where: { $0.has("login") }) else { return }
                Task { let _: String? = try? await p.call("login", timeout: 900); pm.revision += 1; await lib.refreshSpotify() }
            }.buttonStyle(.lpPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).lpPanel().padding(.horizontal, Theme.gutter)
    }

    private func load() async {
        guard cloud.enabled else { await Discovery.shared.refresh(); return }
        if let h = try? await cloud.history(limit: 120) { remote = h; Store.save(h, "remote-history") }
        if let s = try? await cloud.stats(days: 30) { stats = s; Mixes.stats = s; Store.save(s, "stats-30") }
        await PlayCounts.shared.refresh()
        await Discovery.shared.refresh()
        await cloud.refreshDevices()
    }
}

/// Square card for a single song (plays on tap).
struct TrackCard: View {
    let t: Track
    var size: CGFloat = 150
    let play: () -> Void
    var body: some View {
        Button(action: play) {
            VStack(alignment: .leading, spacing: 6) {
                Art(url: t.art, size: size, key: t.album ?? t.id)
                Text(t.title).font(LP.display(17, .bold)).lineLimit(1)
                Text(t.artist).font(LP.serif(14)).foregroundStyle(LP.ink2).lineLimit(1)
            }.frame(width: size).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle()).foregroundStyle(LP.ink)
        .contextMenu { TrackMenu(t: t) }
    }
}

/// The front-page story: the first mix, with its cover framed by crop marks.
struct LeadStory: View {
    let c: Collection
    @Environment(Player.self) var player
    @Environment(Router.self) var router
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 28) { text; plate(240) }
            VStack(alignment: .leading, spacing: 20) { plate(220).frame(maxWidth: .infinity); text }
        }
    }
    private func plate(_ side: CGFloat) -> some View { CollectionArt(c: c, size: side).lpCropMarks().padding(10) }
    private var text: some View {
        VStack(alignment: .leading, spacing: 10) {
            LPLabel("Made for you")
            Text(c.title).font(LP.display(34, .bold)).fixedSize(horizontal: false, vertical: true)
            if let s = c.subtitle { Text(s).font(LP.display(18, .regular).italic()).foregroundStyle(LP.ink2) }
            HStack(spacing: 12) {
                Button("Play") { Task { if let t = try? await Catalog.tracks(c), !t.isEmpty { player.play(t, context: c.context) } } }.buttonStyle(.lpPrimary)
                Button("Open") { router.open(c) }.buttonStyle(.lp)
            }.padding(.top, 6)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Continue from <device>": pick up what another device was playing.
struct HandoffCard: View {
    @Environment(Cloud.self) var cloud
    @Environment(Player.self) var player
    var body: some View {
        if let d = candidate, let s = d.state, let t = s.current {
            HStack(spacing: 14) {
                Art(url: t.art, size: 64, key: t.album ?? t.id)
                VStack(alignment: .leading, spacing: 3) {
                    LPLabel(s.playing ? "Playing on \(d.name ?? "another device")" : "Continue from \(d.name ?? "another device")")
                    Text(t.title).font(LP.display(19, .bold)).lineLimit(1)
                    Text("\(t.artist) · \(s.position.mmss)").font(LP.serif(15)).foregroundStyle(LP.ink2).lineLimit(1)
                }
                Spacer()
                Button("Play here") { player.takeOver(d) }.buttonStyle(.lpPrimary).fixedSize()
            }
            .lpPanel().padding(.horizontal, Theme.gutter)
        }
    }
    private var candidate: Device? {
        cloud.otherDevices
            .filter { d in
                guard let s = d.state, let t = s.current else { return false }
                return Double(nowMs() - s.at) < 6 * 3600 * 1000 && (t.id != player.current?.id || !player.playing)
            }
            .max { ($0.state?.at ?? 0) < ($1.state?.at ?? 0) }
    }
}

#if os(iOS)
struct ProfileMenu: View {
    @Environment(Router.self) var router
    var body: some View {
        Menu {
            Button { router.push(.stats) } label: { Label("Replay", systemImage: "chart.bar.xaxis") }
            Button { router.push(.settings) } label: { Label("Settings", systemImage: "gearshape") }
        } label: { LPIcon("user", size: 22).frame(width: 44, height: 44) }
    }
}
#endif
