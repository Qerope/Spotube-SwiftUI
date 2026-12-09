import Foundation
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import UIKit
#endif

/// Sample library for screenshots and layout checks: launch with `-fixtures 1`. Never runs otherwise.
@MainActor enum Fixtures {
    static var on: Bool { UserDefaults.standard.bool(forKey: "fixtures") }

    static let songs: [Track] = [
        ("Weightless", "Marconi Union", "Weightless", 488), ("Night Drive", "Kalinka", "Tarkovsky", 261), ("Heavy Water", "Nils Frahm", "Spaces", 312),
        ("Teardrop", "Massive Attack", "Mezzanine", 329), ("Open Eye Signal", "Jon Hopkins", "Immunity", 466), ("Svefn-g-englar", "Sigur Rós", "Ágætis byrjun", 596),
        ("Re: Stacks", "Bon Iver", "For Emma, Forever Ago", 401), ("Avril 14th", "Aphex Twin", "Drukqs", 125), ("Resonance", "HOME", "Odyssey", 212),
        ("Porcelain", "Moby", "Play", 241), ("Says", "Nils Frahm", "Spaces", 468), ("Tadow", "Masego", "Lady Lady", 304),
    ].enumerated().map { i, s in
        Track(id: "fx\(i)", title: s.0, artist: s.1, album: s.2, art: nil, duration: Double(s.3), extra: ["albumUri": "spotify:album:fa\(i)", "artistUri": "spotify:artist:fr\(i)"])
    }

    static func install() {
        guard on else { return }
        let lib = Library.shared
        if lib.favorites.isEmpty { songs.prefix(9).forEach { lib.setLiked($0, true) } }
        if lib.localPlaylists.isEmpty {
            lib.createPlaylist("Night Drive", tracks: Array(songs[0..<6]))
            lib.createPlaylist("Focus", tracks: Array(songs[2..<9]))
            lib.createPlaylist("Sunday Kitchen", tracks: Array(songs[5..<11]))
            lib.createPlaylist("Morning Ragas", tracks: Array(songs[1..<5]))
        }
        let p = Player.shared
        p.queue = songs; p.index = 0; p.progress = 134; p.playing = true
        p.history = Array(songs.prefix(10))
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        Store.save(songs.prefix(6).enumerated().map { HistoryEntry(track: $1, at: now - Int64($0) * 3_600_000, device: "iPhone", context: nil) }, "remote-history")
        let top: [Stats.TopTrack] = songs.prefix(8).enumerated().map { (i: Int, t: Track) in Stats.TopTrack(track: t, plays: 240 - i * 23, minutes: Double(900 - i * 90)) }
        let names: [String] = Array(Set(songs.map(\.artist))).sorted()
        let artists: [Stats.TopArtist] = names.prefix(6).enumerated().map { (i: Int, n: String) in Stats.TopArtist(name: n, id: "spotify:artist:fr\(i)", plays: 400 - i * 55, minutes: Double(1500 - i * 200)) }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        var days: [Stats.Day] = []
        for i in 0..<30 { days.append(Stats.Day(day: df.string(from: Date().addingTimeInterval(Double(i - 29) * 86400)), minutes: Double(40 + (i * 37) % 90))) }
        let hourBase: [Double] = [1, 1, 1, 0, 0, 1, 2, 4, 5, 4, 3, 3, 4, 3, 3, 3, 4, 5, 6, 7, 9, 11, 10, 6]
        let albums = [Stats.TopAlbum(title: "Spaces", artist: "Nils Frahm", plays: 410, minutes: 1800, art: nil), Stats.TopAlbum(title: "Immunity", artist: "Jon Hopkins", plays: 330, minutes: 1500, art: nil)]
        let devs = [Stats.DeviceMinutes(device: "MacBook Pro", minutes: 22000), Stats.DeviceMinutes(device: "iPhone", minutes: 16000), Stats.DeviceMinutes(device: "iPad", minutes: 3200)]
        let st = Stats(days: 30, minutes: 41208, plays: 9840, uniqueTracks: 1120, uniqueArtists: 612, skipRate: 0.11, topTracks: top, topArtists: artists, topAlbums: albums,
                       byHour: hourBase.map { $0 * 40 }, byWeekday: [310, 280, 300, 330, 420, 520, 480], byDay: days, byDevice: devs)
        Store.save(st, "stats-30")
        struct LRC: Codable { var syncedLyrics: String? }
        let lrc = "[00:00.00] Underneath the weight of water,\n[00:12.00] I forgot what it was for,\n[00:24.00] and the slow hours folded over\n[00:36.00] like a letter by the door.\n[00:48.00] Nothing asked and nothing answered,\n[01:00.00] only light along the floor.\n[01:12.00] Somewhere past the window glass\n[01:24.00] the morning learns to wait."
        DiskCache.save(LRC(syncedLyrics: lrc), "lrc-fx0")
        #if os(macOS)
        // -fixtureSnapshot path: after launch, write the window to a PNG and quit (screencapture is not available over ssh).
        if let path = UserDefaults.standard.string(forKey: "fixtureSnapshot") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let v = w.contentView?.superview ?? w.contentView,
                      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { NSApp.terminate(nil); return }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                NSApp.terminate(nil)
            }
        }
        #endif
        #if os(iOS)
        // -fixtureScroll N: after launch, scroll the first scroll view N points (for screenshots).
        let y = UserDefaults.standard.double(forKey: "fixtureScroll")
        if y > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Self.scroll(y) } }
        #endif
    }
    #if os(iOS)
    private static func scroll(_ y: CGFloat) {
        func find(_ v: UIView) -> UIScrollView? {
            if let s = v as? UIScrollView, s.contentSize.height > s.bounds.height { return s }
            for c in v.subviews { if let r = find(c) { return r } }
            return nil
        }
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) {
            if let s = find(w) { s.setContentOffset(CGPoint(x: 0, y: y), animated: false); return }
        }
    }
    #endif
}
