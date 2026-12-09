import SwiftUI
import Letterpress

/// iOS Library tab root (on the Mac these are sidebar entries).
struct LibraryView: View {
    @Environment(Library.self) var lib
    @Environment(Router.self) var router
    @Environment(Downloads.self) var dl
    @Environment(Player.self) var player
    private func count(_ s: LibrarySection) -> Int {
        switch s { case .playlists: lib.allPlaylists.count; case .artists: lib.artists.count; case .albums: lib.albums.count; case .songs: lib.favorites.count; case .downloaded: dl.tracks.count; case .recent: player.history.count }
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                LPPageHead(kicker: "Your music", title: "Library") {
                    #if os(iOS)
                    Menu {
                        Button { router.newPlaylistTracks = [] } label: { Label("New Playlist", systemImage: "music.note.list") }
                        Button { router.smartEdit = SmartEdit() } label: { Label("New Smart Playlist", systemImage: "gearshape.2") }
                    } label: { LPIcon("plus", size: 22).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("New")
                    ProfileMenu()
                    #endif
                }.padding(.horizontal, Theme.gutter)
                VStack(spacing: 0) {
                    ForEach(LibrarySection.allCases) { s in
                        NavigationLink(value: Route.library(s)) {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                LPIcon(s.lpIcon, size: 22).foregroundStyle(LP.accent).frame(width: 28).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                                Text(s.rawValue).font(LP.serif(21)).lineLimit(1).fixedSize()
                                Rectangle().stroke(LP.ink3, style: .init(lineWidth: 2, dash: [1, 4])).frame(height: 1).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 4 }
                                Text(count(s).formatted()).font(LP.display(17, .bold)).monospacedDigit().foregroundStyle(LP.ink2)
                                LPIcon("chevron-right", size: 16).foregroundStyle(LP.ink3)
                            }
                            .frame(minHeight: 56).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Rectangle().fill(LP.line).frame(height: 1)
                    }
                }.padding(.horizontal, Theme.gutter)
                if !lib.recentlyAdded.isEmpty || !lib.allPlaylists.isEmpty {
                    Shelf(title: "Recently added") { ForEach((lib.recentlyAdded + lib.allPlaylists).uniqueByID.prefix(24)) { CollectionCard(c: $0, size: 160) } }
                }
            }.padding(.bottom, 12)
        }
        .scrollContentBackground(.hidden).background(LP.paper)
        #if os(iOS)
        .lpChrome()
        #endif
        .refreshable { await lib.refreshSpotify() }
    }
}

extension Array where Element == Collection {
    var uniqueByID: [Collection] { var s = Set<String>(); return filter { s.insert($0.id).inserted } }
}

struct LibrarySectionView: View {
    let section: LibrarySection
    var body: some View {
        switch section {
        case .songs: CollectionView(c: .favorites)
        case .downloaded: CollectionView(c: .downloads)
        case .recent: CollectionView(c: .history)
        case .playlists, .albums, .artists: CollectionGrid(section: section)
        }
    }
}

/// Playlists / Albums / Artists grids with sorting and filtering.
struct CollectionGrid: View {
    enum Sort: String, CaseIterable { case recent = "Recently Added", title = "Title", subtitle = "Artist / Owner" }
    let section: LibrarySection
    @Environment(Library.self) var lib
    @Environment(Router.self) var router
    @State private var filter = ""
    @AppStorage private var sortRaw: String

    init(section: LibrarySection) {
        self.section = section
        _sortRaw = AppStorage(wrappedValue: Sort.recent.rawValue, "libsort." + section.rawValue)
    }

    private var items: [Collection] {
        var base: [Collection] = switch section {
        case .albums: lib.albums
        case .artists: lib.artists
        default: [Collection(id: "liked", title: "Liked Songs", subtitle: "Spotify", kind: "playlist")].filter { _ in !lib.spotifyPlaylists.isEmpty }
            + [.favorites] + lib.allPlaylists.filter { $0.id != "liked" }
        }
        let f = filter.lowercased()
        if !f.isEmpty { base = base.filter { "\($0.title) \($0.subtitle ?? "")".lowercased().contains(f) } }
        switch Sort(rawValue: sortRaw) ?? .recent {
        case .recent: return base
        case .title: return base.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .subtitle: return base.sorted { ($0.subtitle ?? "").localizedCaseInsensitiveCompare($1.subtitle ?? "") == .orderedAscending }
        }
    }

    var body: some View {
        ScrollView {
            LPPageHead(kicker: "Library", title: section.rawValue, trailing: items.count.formatted()) {
                #if os(iOS)
                sortMenu
                #endif
            }.padding(.horizontal, Theme.gutter)
            #if os(iOS)
            LPFilterField(prompt: "Find in \(section.rawValue.lowercased())", text: $filter).padding(.horizontal, Theme.gutter).padding(.top, 12)
            #endif
            if section == .playlists {
                HStack(spacing: 12) {
                    Button("New playlist") { router.newPlaylistTracks = [] }.buttonStyle(.lp)
                    Button("Smart playlist") { router.smartEdit = SmartEdit() }.buttonStyle(.lp)
                    Spacer()
                }.padding(.horizontal, Theme.gutter).padding(.top, 12)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: section == .artists ? 130 : 160), spacing: 18, alignment: .top)], spacing: 22) {
                ForEach(items) { CollectionCard(c: $0, size: section == .artists ? 130 : 160) }
            }
            .padding(Theme.gutter)
            if items.isEmpty {
                EmptyState(title: filter.isEmpty ? "No \(section.rawValue) Yet" : "No Matches", icon: section.icon,
                           message: filter.isEmpty ? (section == .playlists ? "Create one, or log in to Spotify to see yours." : "Use “Add to Library” on any \(section == .albums ? "album" : "artist") page.") : nil)
            }
            if lib.refreshing { ProgressView().padding() }
            if let e = lib.spotifyError, items.isEmpty { Text(e).font(.footnote).foregroundStyle(.secondary).padding() }
        }
        .scrollContentBackground(.hidden).background(LP.paper)
        .navigationTitle(section.rawValue)
        #if os(iOS)
        .lpChrome()
        #else
        .searchable(text: $filter, placement: .toolbar, prompt: "Find in \(section.rawValue)")
        .toolbar { ToolbarItem { sortMenu } }
        #endif
        .refreshable { await lib.refreshSpotify() }
    }

    var sortMenu: some View {
        Menu {
            Picker("Sort By", selection: $sortRaw) {
                ForEach(Sort.allCases, id: \.self) { Text($0 == .subtitle && section == .playlists ? "Owner" : $0 == .subtitle ? "Artist" : $0.rawValue).tag($0.rawValue) }
            }.pickerStyle(.inline)
            Button { Task { await lib.refreshSpotify() } } label: { Label("Refresh from Spotify", systemImage: "arrow.clockwise") }
        } label: { LPIcon("sort", size: 22).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("Sort")
    }
}

struct AddToPlaylistSheet: View {
    let tracks: [Track]
    @Environment(Library.self) var lib
    @Environment(Router.self) var router
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Button { dismiss(); router.newPlaylistTracks = tracks } label: { Label("New Playlist…", systemImage: "plus") }
                ForEach(lib.editablePlaylists) { p in
                    Button {
                        let n = lib.add(tracks, to: p.id)
                        router.flash(n > 0 ? "Added \(n) song\(n == 1 ? "" : "s") to \(p.name)" : "Already in \(p.name)")
                        dismiss()
                    } label: {
                        HStack { CollectionArt(c: lib.collection(p), size: 40); Text(p.name); Spacer(); Text("\(p.items.count)").foregroundStyle(.secondary) }
                    }.buttonStyle(.plain)
                }
            }
            .navigationTitle("Add \(tracks.count) Song\(tracks.count == 1 ? "" : "s")")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button { dismiss() } label: { Text("Cancel").font(LP.serif(16, .semibold).smallCaps()).tracking(1).foregroundStyle(LP.accent).frame(minHeight: 44) }.buttonStyle(.plain) }.lpFlat() }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}
