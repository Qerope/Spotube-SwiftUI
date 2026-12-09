import SwiftUI
import Letterpress
import Charts

/// "Replay": listening stats across all your devices, from the server's play history.
struct StatsView: View {
    @Environment(Cloud.self) var cloud
    @Environment(Player.self) var player
    @Environment(Router.self) var router
    @AppStorage("stats.days") private var days = 30
    @State private var stats: Stats?
    @State private var err: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                LyMasthead(kicker: "Replay", title: stats.map { "\(Int($0.minutes).formatted()) minutes" } ?? "Replay", trailing: days == 0 ? "All time" : days == 365 ? "Past year" : days == 7 ? "Past week" : "Past month").padding(.horizontal, Theme.gutter)
                LyChips(options: [(7, "Week"), (30, "Month"), (365, "Year"), (0, "All time")], selection: $days)
                if let s = stats {
                    if s.plays == 0 { EmptyState(title: "No listening yet", icon: "chart.bar", message: "Play some music and your stats will show up here.") }
                    else { content(s) }
                } else if let err {
                    EmptyState(title: cloud.enabled ? "Couldn't load stats" : "Server needed", icon: "chart.bar.xaxis",
                               message: cloud.enabled ? err : "Replay uses your Lyd server's listening history. Set it up in Settings, under Server.")
                } else { ProgressView().frame(maxWidth: .infinity).padding(60) }
            }.padding(.vertical, 16)
        }
        .scrollContentBackground(.hidden).background(LP.paper)
        .navigationTitle("").navigationBarTitleDisplayModeInline()
        .task(id: days) { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private func content(_ s: Stats) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 24, alignment: .leading)], alignment: .leading, spacing: 22) {
            LPStat("Minutes", Int(s.minutes).formatted(), key: true)
            LPStat("Plays", s.plays.formatted())
            LPStat("Songs", s.uniqueTracks.formatted())
            LPStat("Artists", s.uniqueArtists.formatted())
            LPStat("Skipped", "\(Int(s.skipRate * 100))%")
        }.padding(.horizontal, Theme.gutter)
        LPOrnament().padding(.horizontal, Theme.gutter)

        if s.byDay.count > 1 {
            block("Minutes per day") {
                Chart(s.byDay, id: \.day) { d in
                    BarMark(x: .value("Day", Self.date(d.day) ?? .now, unit: .day), y: .value("Minutes", d.minutes)).foregroundStyle(LP.accent)
                }.chartYAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(LP.line); AxisValueLabel().font(LP.display(12)).foregroundStyle(LP.ink2) } }
                .chartXAxis { AxisMarks { _ in AxisValueLabel().font(LP.display(12)).foregroundStyle(LP.ink2) } }.frame(height: 180)
            }
        }
        block("When you listen") {
            Chart(Array(s.byHour.enumerated()), id: \.offset) { h, m in
                BarMark(x: .value("Hour", h), y: .value("Minutes", m)).foregroundStyle(h >= 20 && h <= 22 ? LP.accent : LP.ink3.opacity(0.6))
            }
            .chartYAxis(.hidden)
            .chartXAxis { AxisMarks(values: [0, 6, 12, 18, 23]) { v in AxisValueLabel { Text(Self.hour(v.as(Int.self) ?? 0)).font(LP.display(12)).foregroundStyle(LP.ink2) } } }
            .frame(height: 140)
        }

        if !s.topTracks.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                LySectionHead(title: "Top songs", action: ("Play all", { player.play(s.topTracks.map(\.track), context: PlayContext(id: "mix:replay", title: "Replay")) }))
                ForEach(Array(s.topTracks.prefix(25).enumerated()), id: \.offset) { i, t in
                    TrackRow(t: t.track, number: i + 1, showAlbum: false, trailing: "\(t.plays) plays") {
                        player.play(s.topTracks.map(\.track), at: i, context: PlayContext(id: "mix:replay", title: "Replay"))
                    }
                }
            }.padding(.horizontal, Theme.gutter)
        }
        if !s.topArtists.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                LySectionHead(title: "Top artists")
                ForEach(Array(s.topArtists.prefix(10).enumerated()), id: \.offset) { i, a in
                    Button { if let id = a.id { router.open(Collection(id: id, title: a.name, subtitle: "Artist", kind: "artist")) } } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(i + 1)").font(LP.display(16, .bold)).foregroundStyle(LP.accent).frame(width: 22, alignment: .leading)
                            Text(a.name).font(LP.serif(19)).lineLimit(1)
                            Rectangle().stroke(LP.ink3, style: .init(lineWidth: 2, dash: [1, 4])).frame(height: 1).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 4 }
                            Text("\(Int(a.minutes).formatted()) min").font(LP.display(15, .bold)).monospacedDigit().foregroundStyle(LP.ink2)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, Theme.gutter)
        }
        if !s.topAlbums.isEmpty {
            Shelf(title: "Top albums") {
                ForEach(Array(s.topAlbums.prefix(20).enumerated()), id: \.offset) { i, a in
                    VStack(alignment: .leading, spacing: 6) {
                        Art(url: a.art, size: 140, key: a.title)
                        Text("\(i + 1). \(a.title)").font(LP.display(16, .bold)).lineLimit(1)
                        Text("\(a.artist) · \(a.plays) plays").font(LP.serif(14)).foregroundStyle(LP.ink2).lineLimit(1)
                    }.frame(width: 140)
                }
            }
        }
        if s.byDevice.count > 1 {
            block("Devices") {
                let total = max(s.byDevice.reduce(0) { $0 + $1.minutes }, 1)
                VStack(spacing: 12) {
                    ForEach(Array(s.byDevice.enumerated()), id: \.offset) { i, d in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(d.device).font(LP.serif(17)); Spacer(); Text("\(Int(d.minutes / total * 100))%").font(LP.display(15, .bold)).monospacedDigit().foregroundStyle(LP.ink2) }
                            LPMeasure(d.minutes / total)
                        }
                    }
                }
            }
        }
    }

    private func block<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) { LySectionHead(title: title); c() }.padding(.horizontal, Theme.gutter)
    }
    private static func date(_ s: String) -> Date? { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.date(from: s) }
    private static func hour(_ h: Int) -> String { h == 0 ? "12a" : h < 12 ? "\(h)a" : h == 12 ? "12p" : "\(h - 12)p" }

    private func load() async {
        guard cloud.enabled || Fixtures.on else { err = "No server"; return }
        if stats == nil || stats?.days != days { stats = Store.load(Stats.self, "stats-\(days)") }
        do { let s = try await cloud.stats(days: days); stats = s; err = nil; Store.save(s, "stats-\(days)") }
        catch { if stats == nil { err = error.localizedDescription } }
    }
}

extension View {
    /// Inline title on iPhone (the screen draws its own masthead); no-op on the Mac.
    func navigationBarTitleDisplayModeInline() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
