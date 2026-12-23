// Run by scripts/test-app.sh.
import AppKit
import AVFoundation

// The parts of the app that need the UI
struct SmartRules: Codable, Hashable {}
struct TrackPlays: Codable {}
extension Playlist { var isSmart: Bool { smart != nil } }
@MainActor enum SmartEngine { static func tracks(_ r: SmartRules) -> [Track] { [] } }

func song(_ id: String, _ file: String = "a", duration: Double = 40) -> Track { Track(id: id, title: id, artist: "X", duration: duration, extra: ["file": file]) }
@MainActor func until(_ what: String, _ seconds: Double = 12, _ ok: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !ok() {
        if Date() > end { print("FAILED:", what, "|", Player.shared.current?.id ?? "-", Player.shared.source ?? "-", Player.shared.progress, Player.shared.error ?? ""); exit(1) }
        try? await Task.sleep(for: .milliseconds(50))
    }
    print("ok:", what)
}
@MainActor func check(_ what: String, _ ok: Bool) { print(ok ? "ok:" : "FAILED:", what); if !ok { exit(1) } }

@MainActor func run() async {
    precondition(NSHomeDirectory().contains("/home"), "needs its own home folder")
    let www = URL(fileURLWithPath: ProcessInfo.processInfo.environment["WWW"]!)
    func cached(_ key: String) -> URL { AudioCache.path("yt-" + key) }
    func down(_ id: String, _ on: Bool) { PluginStorage.set("yt", "down:" + id, on ? "1" : nil) }

    // Pairing links
    let c = { Cloud.Config(url: $0, token: "t").origin }
    check("a link's server", c("https://QEROPE.me/lyd") == "https://qerope.me" && c("https://qerope.me@evil.example/lyd") == "https://evil.example"
        && c("http://qerope.me") != c("https://qerope.me") && c("http://h:8770/x") == "http://h:8770" && c("javascript:x") == nil && c("") == nil)

    // Handoff
    var s = RemoteState(queue: [song("h", duration: 200)], index: 0, position: 50, playing: true, at: 1_000_000)
    check("handoff: playing", s.position(at: 1_030_000) == 80)
    check("handoff: went quiet", s.position(at: 4_600_000) == 50 && !s.live(at: 4_600_000))
    s.position = 190; check("handoff: not past the end", s.position(at: 1_030_000) == 190)

    // State of an older version: all in one file
    struct Old: Codable { var queue, original: [Track]; var index: Int; var progress: Double; var shuffle: Bool; var repeatMode: RepeatMode; var autoplay: Bool; var volume: Float }
    let old = song("old")
    Store.save(Old(queue: [old], original: [old], index: 0, progress: 25, shuffle: false, repeatMode: .off, autoplay: true, volume: 1), "player")
    let p = Player.shared
    p.crossfade = 0
    check("an older version's queue", p.current == old && p.progress == 25)
    p.seek(10); p.resume()
    await until("seek before play") { p.playing && p.progress > 10.2 && p.progress < 15 }
    p.play([song("one"), song("two", "b"), song("three")])
    await until("another song starts at its beginning") { p.playing && p.current?.id == "one" && p.progress > 0.2 && p.progress < 5 }

    // Pre-loaded copy
    await until("the next song is pre-loaded") { FileManager.default.fileExists(atPath: cached("twob").path) }
    down("two", true); p.next()
    await until("and played from the copy") { p.playing && p.current?.id == "two" && p.source == "Cached" }

    // Damaged copy
    try! Data("broken".utf8).write(to: cached("bada"))
    p.play([song("bad")])
    await until("a damaged copy is fetched again") { p.playing && p.current?.id == "bad" && p.source == "Whole" }

    // A preview found while pre-loading
    down("late", true); p.play([song("one"), song("late")])
    await until("playing") { p.playing && p.current?.id == "one" && p.progress > 2 }
    down("late", false); p.next()
    await until("the whole song after a pre-loaded preview") { p.playing && p.current?.id == "late" && p.source != "iTunes (previews)" }

    // A stream that breaks off, twice at the same place
    p.seek(20); await until("at 20 s") { p.progress > 20.5 }
    let listens = Cloud.shared.pending, item = p.av.currentItem
    NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
    await until("goes on where it broke off") { p.playing && !p.loading && p.av.currentItem !== item && p.progress > 20.4 && p.progress < 24 }
    check("as the same listen", Cloud.shared.pending == listens)
    NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: p.av.currentItem)
    check("no endless retries", !p.playing && p.error != nil && !p.loading)
    p.resume(); await until("play tries again from there") { p.playing && !p.loading && p.progress > 20.4 && p.progress < 27 }

    // Next at the end of the queue, paused, when similar songs only turn up now
    p.play([song("end")]); await until("the last song") { p.playing && p.current?.id == "end" }
    p.pause(); PluginStorage.set("yt", "radio", "1"); p.next()
    await until("Next plays on") { p.playing && p.current?.id == "radio1" }
    p.play([song("end")]); await until("the last song again") { p.playing && p.current?.id == "end" && p.queue.count == 2 }
    p.pause()

    // Downloads
    let dl = Downloads.shared, d = song("dl")
    dl.download([d]); await until("downloaded") { dl.state(d) == .done && dl.file(for: "dl") != nil }
    let first = try! Data(contentsOf: dl.file(for: "dl")!)
    down("dl", true); PluginStorage.set("yt", "file:dl", "new"); p.reloadAudio(for: d)
    try? await Task.sleep(for: .seconds(1))
    check("another version: the old file stays until it's here", dl.file(for: "dl") == nil && dl.file(for: "dl", outdated: true) != nil)
    p.play([d]); await until("and plays when nothing else does") { p.playing && p.source == "Downloaded" }
    down("dl", false)
    await until("then it's replaced, after another try", 30) { dl.file(for: "dl").flatMap { try? Data(contentsOf: $0) } == (try! Data(contentsOf: www.appending(path: "new.m4a"))) }
    check("by another file", first != (try! Data(contentsOf: dl.file(for: "dl")!)))
    let many = (0..<20).map { song("m\($0)") }
    dl.download(many); dl.cancelAll()
    check("cancelled", dl.queued.isEmpty && dl.active.isEmpty && (Store.load([Track].self, "download-queue") ?? many).isEmpty)

    // Sync: the library is saved once per batch
    let lib = Library.shared, file = Store.dir.appending(path: "library.json")
    Cloud.shared.handlers["like"]!(Change(kind: "like", key: "s1", value: try! JSON(Library.Liked(track: song("s1"), at: .now)), updatedAt: nowMs(), deleted: false))
    check("not saved per item", lib.isLiked(song("s1")) && !FileManager.default.fileExists(atPath: file.path))
    Cloud.shared.onApplied.forEach { $0() }
    check("saved after the batch", FileManager.default.fileExists(atPath: file.path))

    // The queue file is left alone while only the position moves
    p.play([song("one"), song("two")]); await until("playing again") { p.playing }
    let q = Store.dir.appending(path: "player.json"); try! FileManager.default.removeItem(at: q)
    p.volume = 0.5; check("volume doesn't write the queue", !FileManager.default.fileExists(atPath: q.path))
    p.addToQueue([song("three")]); check("a change does", FileManager.default.fileExists(atPath: q.path))
    print("app ok"); exit(0)
}
Task { @MainActor in await run() }
RunLoop.main.run()
