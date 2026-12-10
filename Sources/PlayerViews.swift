import SwiftUI
import Letterpress
import AVKit
#if os(iOS)
import MediaPlayer
#endif

// MARK: - Mini players

#if os(macOS)
/// Bottom bar on the Mac.
struct MiniPlayerBar: View {
    @Environment(Player.self) var p
    @Environment(Router.self) var router
    @Environment(Library.self) var lib
    var body: some View {
        @Bindable var p = p
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Button { router.showFull = true } label: { Art(url: p.current?.art, size: 50, key: p.current.map { $0.album ?? $0.id }) }.buttonStyle(PressStyle()).help("Now Playing")
                VStack(alignment: .leading, spacing: 2) {
                    if let t = p.current { TrackLinks(t: t) }
                    status
                }
                if let t = p.current {
                    Button { lib.toggleLike(t) } label: { Image(systemName: lib.isLiked(t) ? "heart.fill" : "heart").foregroundStyle(lib.isLiked(t) ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).hit(32) }
                        .help("Love")
                }
            }.frame(width: 300, alignment: .leading)
            VStack(spacing: 2) {
                HStack(spacing: 12) {
                    ShuffleButton(); Button { p.prev() } label: { Image(systemName: "backward.fill").hit(32) }.help("Previous")
                    PlayPauseButton(size: 34)
                    Button { p.next() } label: { Image(systemName: "forward.fill").hit(32) }.help("Next"); RepeatButton()
                }
                SeekBar(compact: true).frame(maxWidth: 560)
            }.frame(maxWidth: .infinity)
            HStack(spacing: 6) {
                Button { router.showFull = true; router.panel = .lyrics } label: { Image(systemName: "quote.bubble").hit(32) }.help("Lyrics")
                Button { router.showQueue.toggle() } label: { Image(systemName: "list.bullet").foregroundStyle(router.showQueue ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary)).hit(32) }.help("Up Next")
                RoutePicker().frame(width: 32, height: 32).help("AirPlay")
                VolumeControl().frame(width: 110)
            }
        }
        .buttonStyle(.lpPlain).font(.title3)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(LP.surface)
        .overlay(alignment: .top) { Rectangle().fill(LP.ink).frame(height: 1) }
    }
    @ViewBuilder private var status: some View {
        if p.loading { Text("Loading…").font(.caption2).foregroundStyle(.secondary) }
        else if let e = p.error { Text(e).font(.caption2).foregroundStyle(e.hasPrefix("via") ? Color.secondary : Color.red).lineLimit(1).help(e) }
        else if let s = p.sleepAt { Text("Sleep in \(Int(s.timeIntervalSinceNow / 60) + 1) min").font(.caption2).foregroundStyle(.secondary) }
    }
}
#endif

#if os(iOS)
/// Mini player on iPhone: a ruled bar above the tab bar with a hairline of progress.
struct MiniPlayerAccessory: View {
    @Environment(Player.self) var p
    @Environment(Router.self) var router
    var body: some View {
        let d = max(p.duration ?? 1, 1)
        VStack(spacing: 0) {
            Rectangle().fill(LP.ink).frame(height: 1)
            HStack(spacing: 12) {
                Art(url: p.current?.art, size: 44, key: p.current.map { $0.album ?? $0.id })
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.current?.title ?? "").font(LP.display(17, .bold)).lineLimit(1)
                    Text(p.loading ? "Loading…" : p.error ?? p.current?.artist ?? "").font(LP.serif(14)).foregroundStyle(p.error != nil && p.error?.hasPrefix("via") == false ? LP.bad : LP.ink2).lineLimit(1)
                }
                Spacer(minLength: 4)
                PlayPauseButton(size: 22, filled: false)
                Button { p.next() } label: { LPIcon("arrow-right", size: 22).frame(width: 44, height: 44).contentShape(Rectangle()) }.accessibilityLabel("Next")
            }
            .padding(.horizontal, 16).padding(.vertical, 6).background(LP.surface)
            .overlay(alignment: .top) { GeometryReader { g in Rectangle().fill(LP.accent).frame(width: g.size.width * min(1, p.progress / d), height: 2) }.frame(height: 2).offset(y: -1) }
            .contentShape(Rectangle())
            .onTapGesture { router.showFull = true }
            .accessibilityElement(children: .contain).accessibilityHint("Opens Now Playing")
        }
        .buttonStyle(.lpPlain)
    }
}
#endif

/// Title + artist that jump to the album / artist.
struct TrackLinks: View {
    @Environment(Router.self) var router
    let t: Track
    var titleFont: Font = .body
    var center = false
    var body: some View {
        VStack(alignment: center ? .center : .leading, spacing: 2) {
            Button { if let a = t.albumLink { router.open(a) } } label: { Text(t.title).font(titleFont == .body ? LP.display(17, .bold) : titleFont).lineLimit(1) }
                .buttonStyle(.lpPlain).disabled(t.albumLink == nil).help(t.album.map { "Go to \($0)" } ?? "")
            Button { if let a = t.artistLink { router.open(a) } } label: { Text(t.artist).font(LP.serif(15)).foregroundStyle(LP.ink2).lineLimit(1) }
                .buttonStyle(.lpPlain).disabled(t.artistLink == nil).help("Go to artist")
        }
    }
}

// MARK: - Controls

struct PlayPauseButton: View {
    @Environment(Player.self) var p
    var size: CGFloat = 34
    var filled = true
    var body: some View {
        Button { p.toggle() } label: {
            ZStack {
                if p.loading { ProgressView().controlSize(size > 40 ? .large : .small) }
                else {
                    if filled {
                        Image(systemName: p.playing ? "pause.fill" : "play.fill").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(LP.accentInk)
                            .frame(width: size + 4, height: size + 4).background(LP.accent).contentTransition(.symbolEffect(.replace))
                    } else {
                        Image(systemName: p.playing ? "pause.fill" : "play.fill").font(.system(size: size)).contentTransition(.symbolEffect(.replace))
                    }
                }
            }.frame(width: size + 4, height: size + 4)
        }
        .buttonStyle(.lpPlain).keyboardShortcut(.init("p"), modifiers: [.command, .option])
        .sensoryFeedback(.impact(weight: .light), trigger: p.playing)
    }
}

struct ShuffleButton: View {
    @Environment(Player.self) var p
    var body: some View {
        Button { p.shuffle.toggle() } label: { Image(systemName: "shuffle").foregroundStyle(p.shuffle ? LP.accent : LP.ink2).hit() }
            .help(p.shuffle ? "Shuffle on" : "Shuffle off").buttonStyle(.lpPlain)
    }
}
struct RepeatButton: View {
    @Environment(Player.self) var p
    var body: some View {
        Button { p.cycleRepeat() } label: {
            Image(systemName: p.repeatMode == .one ? "repeat.1" : "repeat").foregroundStyle(p.repeatMode == .off ? LP.ink2 : LP.accent).hit()
        }.help("Repeat: \(p.repeatMode.rawValue)").buttonStyle(.lpPlain)
    }
}
struct AutoplayButton: View {
    @Environment(Player.self) var p
    var body: some View {
        Button { p.autoplay.toggle() } label: { Image(systemName: "infinity").foregroundStyle(p.autoplay ? LP.accent : LP.ink2).hit() }
            .help(p.autoplay ? "Autoplay on: keeps playing similar songs" : "Autoplay off").buttonStyle(.lpPlain)
    }
}

/// Measure-rule scrubber: a ruled line with ticks and a diamond at the playhead; drag anywhere on it to seek.
struct SeekBar: View {
    @Environment(Player.self) var p
    var compact = false
    @State private var drag: Double?
    var body: some View {
        let d = max(p.duration ?? 1, 1)
        let v = min(drag ?? p.progress, d)
        let bar = GeometryReader { g in
            let x = g.size.width * v / d
            ZStack(alignment: .leading) {
                Rectangle().fill(LP.ink3).frame(height: 1)
                Rectangle().fill(LP.accent).frame(width: max(0, x), height: 2)
                if !compact { Canvas { ctx, size in
                    var t = Path(); var i: CGFloat = 0
                    while i <= size.width { t.move(to: .init(x: i, y: size.height - 5)); t.addLine(to: .init(x: i, y: size.height)); i += size.width / 40 }
                    ctx.stroke(t, with: .color(LP.ink3), lineWidth: 1)
                }.frame(height: 14).offset(y: 9).allowsHitTesting(false) }
                Rectangle().fill(LP.accent).frame(width: drag == nil ? 9 : 13, height: drag == nil ? 9 : 13).rotationEffect(.degrees(45)).offset(x: x - (drag == nil ? 4.5 : 6.5))
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag = max(0, min(d, Double($0.location.x / g.size.width) * d)) }
                .onEnded { _ in if let x = drag { p.seek(x) }; drag = nil })
            .animation(LP.ease, value: drag == nil)
        }
        .frame(height: 28)
        .accessibilityElement().accessibilityLabel("Playback position").accessibilityValue("\(v.mmss) of \(d.mmss)")
        .accessibilityAdjustableAction { dir in p.seek(max(0, min(d, p.progress + (dir == .increment ? 10 : -10)))) }
        if compact {
            HStack(spacing: 8) {
                Text(v.mmss).frame(width: 42, alignment: .trailing)
                bar
                Text("-" + (d - v).mmss).frame(width: 42, alignment: .leading)
            }.font(LP.display(13)).monospacedDigit().foregroundStyle(LP.ink2)
        } else {
            VStack(spacing: 2) {
                bar
                HStack { Text(v.mmss); Spacer(); Text("-" + (d - v).mmss) }.font(LP.display(14)).monospacedDigit().foregroundStyle(LP.ink2)
            }
        }
    }
}

struct VolumeControl: View {
    @Environment(Player.self) var p
    var body: some View {
        #if os(iOS)
        SystemVolume().frame(height: 30)
        #else
        @Bindable var p = p
        HStack(spacing: 8) {
            Image(systemName: p.volume == 0 ? "speaker.slash.fill" : "speaker.fill").font(.caption).foregroundStyle(.secondary)
            LPSlider(value: $p.volume).accessibilityLabel("Volume")
        }
        #endif
    }
}

#if os(iOS)
/// The system volume slider (hardware volume, AirPlay aware).
struct SystemVolume: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView { let v = MPVolumeView(); v.showsVolumeSlider = true; v.tintColor = UIColor(LP.ink); return v }
    func updateUIView(_: MPVolumeView, context: Context) {}
}
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { let v = AVRoutePickerView(); v.tintColor = UIColor(LP.ink); v.prioritizesVideoDevices = false; return v }
    func updateUIView(_: AVRoutePickerView, context: Context) {}
}
#else
struct RoutePicker: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView { let v = AVRoutePickerView(); v.isRoutePickerButtonBordered = false; return v }
    func updateNSView(_: AVRoutePickerView, context: Context) {}
}
#endif

struct SleepTimerMenu: View {
    @Environment(Player.self) var p
    var body: some View {
        Menu {
            if p.sleepAt != nil || p.sleepEndOfTrack { Button("Turn Off Timer") { p.setSleep(minutes: nil) } }
            ForEach([5, 15, 30, 45, 60, 90], id: \.self) { m in Button("\(m) minutes") { p.setSleep(minutes: m) } }
            Button("End of Current Song") { p.setSleepEndOfTrack() }
        } label: {
            LPIcon("moon", size: 24).frame(width: 44, height: 44)
                .foregroundStyle(p.sleepAt != nil || p.sleepEndOfTrack ? LP.accent : LP.ink)
        }
        .menuIndicator(.hidden).fixedSize().help("Sleep Timer")
    }
}

// MARK: - Now Playing

struct FullPlayer: View {
    @Environment(Player.self) var p
    @Environment(Router.self) var router
    @Environment(Library.self) var lib
    @State private var dragY: CGFloat = 0

    var body: some View {
        @Bindable var router = router
        ZStack {
            background
            #if os(macOS)
            HStack(spacing: 0) {
                VStack(spacing: 22) {
                    HStack {
                        Button { router.showFull = false } label: { Image(systemName: "chevron.down").font(.title2) }.keyboardShortcut(.escape, modifiers: [])
                        Spacer()
                        if let c = p.context { Text("Playing from \(c.title)").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                        Spacer()
                        SleepTimerMenu()
                    }
                    Spacer(minLength: 0)
                    artwork(maxSide: 420)
                    titleRow
                    SeekBar()
                    controls
                    HStack(spacing: 10) { ShuffleButton(); RepeatButton(); AutoplayButton(); RoutePicker().frame(width: 36, height: 36); VolumeControl().frame(width: 140) }.font(.title3)
                    if let e = p.error { Text(e).font(.caption).foregroundStyle(e.hasPrefix("via") ? Color.secondary : Color.red) }
                    Spacer(minLength: 0)
                }
                .padding(36).frame(minWidth: 460, maxWidth: 620)
                VStack(spacing: 0) {
                    LPSegmented([(PlayerPanel.lyrics, "Lyrics"), (PlayerPanel.queue, "Up Next")], selection: $router.panel).padding(.top, 36)
                    if router.panel == .queue { QueuePanel() } else { LyricsView() }
                }
                .frame(maxWidth: .infinity)
                .onAppear { if router.panel == .art { router.panel = .lyrics } }
            }
            .buttonStyle(.lpPlain)
            #else
            VStack(spacing: 18) {
                Rectangle().fill(LP.ink3).frame(width: 40, height: 3).padding(.top, 8).frame(minHeight: 24)
                    .contentShape(Rectangle()).onTapGesture { router.showFull = false }
                switch router.panel {
                case .art: Spacer(minLength: 0); artwork(maxSide: 360); Spacer(minLength: 0)
                case .lyrics: compactHeader; LyricsView()
                case .queue: compactHeader; QueuePanel()
                }
                if router.panel == .art { titleRow }
                SeekBar()
                controls
                VolumeControl().padding(.horizontal, 4)
                HStack {
                    Button { withAnimation(.spring) { router.panel = router.panel == .lyrics ? .art : .lyrics } } label: {
                        LPIcon("quote", size: 24).frame(width: 44, height: 44).foregroundStyle(router.panel == .lyrics ? LP.accent : LP.ink)
                    }.accessibilityLabel("Lyrics")
                    Spacer()
                    RoutePicker().frame(width: 44, height: 44)
                    Spacer()
                    SleepTimerMenu()
                    Spacer()
                    Button { withAnimation(.spring) { router.panel = router.panel == .queue ? .art : .queue } } label: {
                        LPIcon("list", size: 24).frame(width: 44, height: 44).foregroundStyle(router.panel == .queue ? LP.accent : LP.ink)
                    }.accessibilityLabel("Up next")
                }
                .font(.title2).foregroundStyle(LP.ink).padding(.horizontal, 24).padding(.bottom, 6)
            }
            .padding(.horizontal, 26)
            .buttonStyle(.lpPlain)
            .offset(y: dragY)
            .gesture(DragGesture().onChanged { dragY = max(0, $0.translation.height) }
                .onEnded { v in if v.translation.height > 140 || v.predictedEndTranslation.height > 400 { router.showFull = false }; withAnimation(.spring) { dragY = 0 } })
            #endif
        }
        .foregroundStyle(LP.ink)
        #if os(iOS)
        .presentationBackground(LP.paper)
        #endif
    }

    private var background: some View { LP.paper.overlay { LPGrain() }.ignoresSafeArea() }

    private func artwork(maxSide: CGFloat) -> some View {
        Art(url: p.current?.art, size: nil, radius: 0, key: p.current.map { $0.album ?? $0.id })
            .frame(maxWidth: maxSide, maxHeight: maxSide)
            .aspectRatio(1, contentMode: .fit)
            .padding(10).lpCropMarks()
            .scaleEffect(p.playing || p.loading ? 1 : 0.94)
            .animation(LP.ease, value: p.playing)
            .contextMenu { if let t = p.current { TrackMenu(t: t) } }
            #if os(iOS)
            .gesture(DragGesture(minimumDistance: 30).onEnded { v in
                if abs(v.translation.width) > abs(v.translation.height) { v.translation.width < 0 ? p.next() : p.prev() }
            })
            #endif
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 12) {
            if let t = p.current { TrackLinks(t: t, titleFont: LP.display(30, .bold)) }
            Spacer()
            if let t = p.current {
                Button { lib.toggleLike(t) } label: { Group { if lib.isLiked(t) { Image(systemName: "heart.fill").font(.system(size: 22)) } else { LPIcon("heart", size: 24) } }.frame(width: 44, height: 44) }.accessibilityLabel(lib.isLiked(t) ? "Unlove" : "Love")
                    .foregroundStyle(lib.isLiked(t) ? LP.accent : LP.ink)
                    .sensoryFeedback(.success, trigger: lib.isLiked(t))
                Menu { TrackMenu(t: t) } label: { LPIcon("more", size: 24).frame(width: 44, height: 44).foregroundStyle(LP.ink) }
                    .menuIndicator(.hidden).fixedSize()
            }
        }
    }

    #if os(iOS)
    private var compactHeader: some View {
        HStack(spacing: 12) {
            Art(url: p.current?.art, size: 58, radius: 0, key: p.current.map { $0.album ?? $0.id })
            if let t = p.current { TrackLinks(t: t, titleFont: LP.display(19, .bold)) }
            Spacer()
            if let t = p.current {
                Button { lib.toggleLike(t) } label: { Image(systemName: lib.isLiked(t) ? "heart.fill" : "heart").font(.title3) }
                    .foregroundStyle(lib.isLiked(t) ? LP.accent : LP.ink)
            }
        }
    }
    #endif

    private var controls: some View {
        HStack {
            Spacer()
            Button { p.prev() } label: { LPIcon("arrow-left", size: 30).frame(width: 52, height: 52) }.accessibilityLabel("Previous")
            Spacer()
            PlayPauseButton(size: 68)
            Spacer()
            Button { p.next() } label: { LPIcon("arrow-right", size: 30).frame(width: 52, height: 52) }.accessibilityLabel("Next")
            Spacer()
        }
        .overlay(alignment: .leading) {
            #if os(iOS)
            ShuffleButton().font(.title3)
            #endif
        }
        .overlay(alignment: .trailing) {
            #if os(iOS)
            RepeatButton().font(.title3)
            #endif
        }
    }
}

// MARK: - Lyrics

struct LyricsView: View {
    @Environment(Player.self) var p
    @State private var lyrics = Lyrics.shared
    var body: some View {
        Group {
            if lyrics.loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if lyrics.missing {
                ContentUnavailableView("No Lyrics", systemImage: "quote.bubble", description: Text("Lyrics for this song aren't available."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let active = lyrics.synced ? lyrics.lines.lastIndex { ($0.time ?? 0) <= p.progress + 0.3 } : nil
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 22) {
                            ForEach(lyrics.lines) { l in
                                Text(l.text.isEmpty ? "♪" : l.text)
                                    .font(l.id == active ? LP.display(lyrics.synced ? 30 : 22, .bold).italic() : LP.display(lyrics.synced ? 26 : 22, .regular))
                                    .foregroundStyle(!lyrics.synced ? LP.ink : l.id == active ? LP.accent : (active.map { l.id < $0 } ?? false) ? LP.ink3 : LP.ink2)
                                    .animation(LP.ease, value: active)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .onTapGesture { if let t = l.time { p.seek(t) } }
                                    .id(l.id)
                            }
                            Text("Lyrics from LRCLIB").font(LP.serif(13).italic()).foregroundStyle(LP.ink3).padding(.top, 20)
                        }.padding(.vertical, 120).padding(.horizontal, 24)
                    }
                    .onChange(of: active) { if let a = active { withAnimation(.easeInOut(duration: 0.5)) { proxy.scrollTo(a, anchor: UnitPoint(x: 0, y: 0.35)) } } }
                }
            }
        }
        .task(id: p.current?.id) { await lyrics.load(p.current) }
    }
}

// MARK: - Queue

struct QueuePanel: View {
    @Environment(Player.self) var p
    @Environment(Router.self) var router
    var body: some View {
        List {
            if let t = p.current {
                Section {
                    QueueRow(t: t, now: true)
                } header: {
                    HStack {
                        Text(p.context.map { "Playing from \($0.title)" } ?? "Now Playing").lineLimit(1)
                        Spacer()
                        HStack(spacing: 16) { ShuffleButton(); RepeatButton(); AutoplayButton() }.font(.body)
                    }
                }
            }
            Section {
                ForEach(Array(p.upcoming.enumerated()), id: \.offset) { off, t in
                    let i = p.index + 1 + off
                    QueueRow(t: t).contentShape(Rectangle())
                        .onTapGesture { p.jump(to: i) }
                        .contextMenu { Button("Play Now") { p.jump(to: i) }; Button("Remove from Queue", role: .destructive) { p.remove(at: i) }; Divider(); TrackMenu(t: t) }
                        .listRowBackground(Color.clear)
                }
                .onMove { from, to in p.move(from: IndexSet(from.map { $0 + p.index + 1 }), to: to + p.index + 1) }
                .onDelete { s in s.map { $0 + p.index + 1 }.sorted(by: >).forEach { p.remove(at: $0) } }
            } header: {
                HStack {
                    Text("Up Next")
                    Spacer()
                    if !p.upcoming.isEmpty { Button("Clear") { p.clearUpcoming() }.buttonStyle(.borderless).foregroundStyle(LP.accent) }
                }
            } footer: {
                if p.upcoming.isEmpty { Text(p.autoplay ? "Autoplay will keep the music going with similar songs." : "Nothing queued.").foregroundStyle(.secondary) }
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).listRowSeparatorTint(LP.line)
        .overlay { if p.current == nil { ContentUnavailableView("Queue is empty", systemImage: "list.bullet") } }
    }
}

struct QueueRow: View {
    let t: Track; var now = false
    @Environment(Player.self) var p
    var body: some View {
        HStack(spacing: 12) {
            Art(url: t.art, size: 40, key: t.album ?? t.id)
                .overlay { if now { LP.paper.opacity(0.72).overlay { NowPlayingBars(playing: p.playing) } } }
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(LP.serif(17, now ? .semibold : .regular)).lineLimit(1).foregroundStyle(now ? LP.accent : LP.ink)
                Text(t.artist).font(LP.serif(14)).foregroundStyle(LP.ink2).lineLimit(1)
            }
            Spacer()
            if let d = t.duration { Text(d.mmss).font(LP.display(14)).monospacedDigit().foregroundStyle(LP.ink2) }
        }
        .listRowBackground(Color.clear)
    }
}

// MARK: - Choose version (YouTube match)

struct VersionPicker: View {
    let t: Track
    @Environment(\.dismiss) var dismiss
    @Environment(Router.self) var router
    @State private var items: [Candidate] = []
    @State private var err: String?
    @State private var loading = true
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(items) { c in
                        Button {
                            Task { await AudioFix.choose(t, c); router.flash("Using “\(c.title)”"); dismiss() }
                        } label: {
                            HStack(spacing: 12) {
                                Art(url: "https://i.ytimg.com/vi/\(c.id)/mqdefault.jpg", size: 54, radius: 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.title).lineLimit(2)
                                    Text([c.channel, c.duration.map { $0.mmss }, c.music ? "YouTube Music" : nil].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if c.current { Image(systemName: "checkmark").foregroundStyle(.tint) }
                                else if c.score < 0 { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help("Different length") }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.lpPlain)
                    }
                } header: {
                    Text("“\(t.title)” · \(t.artist)\(t.duration.map { " · " + $0.mmss } ?? "")")
                } footer: {
                    Text("Best match first. Your choice is remembered and synced to your other devices.")
                }
            }
            .overlay {
                if loading { ProgressView() }
                else if let err { ContentUnavailableView("Couldn't search YouTube", systemImage: "exclamationmark.triangle", description: Text(err)) }
            }
            .navigationTitle("Choose Version")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button { dismiss() } label: { Text("Done").font(LP.serif(16, .semibold).smallCaps()).tracking(1).foregroundStyle(LP.accent).frame(minHeight: 44) }.buttonStyle(.lpPlain) }.lpFlat() }
            .task {
                defer { loading = false }
                guard let p = PluginManager.shared.audio, p.has("candidates"), let arg = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(t)) else {
                    err = "The audio plugin can't list versions"; return
                }
                do { items = try await p.call("candidates", [arg]) } catch { err = error.localizedDescription }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 520)
        #endif
    }
}
