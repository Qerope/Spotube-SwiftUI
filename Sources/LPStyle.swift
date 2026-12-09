import SwiftUI
import Letterpress

/// App-level pieces of the Letterpress design language: prints for missing artwork, the tab bar, section heads, the toast.

extension String {
    /// Stable across launches (hashValue is not): picks a pigment for artwork that has no picture.
    var lpSeed: Int { unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) & 0xffff } }
}

/// Flat pigment field with engraved hatching and a simple landscape: stands in for artwork that is missing or still loading.
struct PrintArt: View {
    var key: String = ""
    var body: some View {
        let seed = key.lpSeed
        let c = LP.series[seed % LP.series.count]
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(c.opacity(0.16)))
            var h = Path(); let step: CGFloat = max(4, size.width / 30)
            var x: CGFloat = -size.height
            while x < size.width { h.move(to: .init(x: x, y: size.height)); h.addLine(to: .init(x: x + size.height, y: 0)); x += step }
            ctx.stroke(h, with: .color(c.opacity(0.28)), lineWidth: 0.7)
            let base = size.height * (0.62 + 0.06 * CGFloat(seed % 4))
            var hills = Path(); hills.move(to: .init(x: 0, y: size.height)); hills.addLine(to: .init(x: 0, y: base))
            hills.addCurve(to: .init(x: size.width * 0.55, y: base - size.height * 0.1), control1: .init(x: size.width * 0.2, y: base - size.height * 0.2), control2: .init(x: size.width * 0.38, y: base + size.height * 0.02))
            hills.addCurve(to: .init(x: size.width, y: base - size.height * 0.04), control1: .init(x: size.width * 0.72, y: base - size.height * 0.2), control2: .init(x: size.width * 0.86, y: base + size.height * 0.03))
            hills.addLine(to: .init(x: size.width, y: size.height)); hills.closeSubpath()
            ctx.fill(hills, with: .color(c.opacity(0.55)))
            let r = min(size.width, size.height) * 0.09
            ctx.fill(Path(ellipseIn: CGRect(x: size.width * (0.2 + 0.12 * CGFloat(seed % 5)), y: size.height * 0.2, width: r * 2, height: r * 2)), with: .color(c.opacity(0.85)))
        }
    }
}

/// Section heading: display type, optional italic subtitle, a hairline beneath, optional action in small caps.
struct LySectionHead: View {
    let title: String; var subtitle: String? = nil; var action: (String, () -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(LP.display(24, .bold)).accessibilityAddTraits(.isHeader)
                    if let subtitle { Text(subtitle).font(LP.display(15, .regular).italic()).foregroundStyle(LP.ink2) }
                }
                Spacer()
                if let action { Button(action.0, action: action.1).font(LP.serif(15, .semibold).smallCaps()).tracking(1.1).foregroundStyle(LP.accent).frame(minHeight: 44) }
            }
            Rectangle().fill(LP.line).frame(height: 1)
        }
    }
}

private struct LyPushedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues { var lyPushed: Bool { get { self[LyPushedKey.self] } set { self[LyPushedKey.self] = newValue } } }

/// Back chevron shown inline on pushed pages (the system bar is hidden; the edge swipe still works).
struct LyBackButton: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        Button { dismiss() } label: { LPIcon("chevron-left", size: 22).frame(width: 44, height: 44).contentShape(Rectangle()).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityLabel("Back")
    }
}

/// Screen title block at the top of a page. On iPhone it also carries the page's own actions and the back
/// chevron on its kicker row, so there is no separate navigation bar.
struct LyMasthead<A: View>: View {
    let kicker: String; let title: String; var trailing: String? = nil
    @ViewBuilder var actions: A
    @Environment(\.lyPushed) private var pushed
    var body: some View {
        VStack(spacing: 2) {
            LPDoubleRule()
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    if pushed { LyBackButton().padding(.leading, -12) }
                    Text(kicker).font(LP.serif(14, .semibold).smallCaps()).tracking(1.4).foregroundStyle(LP.ink2).lineLimit(1)
                    Spacer(minLength: 8)
                    if let trailing { Text(trailing).font(LP.serif(14, .semibold).smallCaps()).tracking(1.4).foregroundStyle(LP.ink2).monospacedDigit().lineLimit(1).padding(.trailing, A.self == EmptyView.self ? 0 : 12) }
                    actions.padding(.trailing, -12)
                }.frame(minHeight: 44)
                Text(title).font(LP.display(38, .bold)).lineLimit(1).minimumScaleFactor(0.6).frame(maxWidth: .infinity, alignment: .leading).accessibilityAddTraits(.isHeader)
            }.padding(.top, 2).padding(.bottom, 10)
            LPDoubleRule()
        }.padding(.top, 12)
    }
}
extension LyMasthead where A == EmptyView {
    init(kicker: String, title: String, trailing: String? = nil) { self.init(kicker: kicker, title: title, trailing: trailing) { EmptyView() } }
}

/// Slim action row for pages without a masthead (hero artwork pages): back on the left, actions on the right.
struct LyTopBar<A: View>: View {
    @ViewBuilder var actions: A
    @Environment(\.lyPushed) private var pushed
    var body: some View {
        HStack(spacing: 0) { if pushed { LyBackButton() }; Spacer(); actions }.padding(.horizontal, 4).frame(height: 44).padding(.top, 18)
    }
}

/// Paper behind the status bar so scrolled content never runs under the clock.
struct LyStatusScrim: View {
    var body: some View {
        #if os(iOS)
        let top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.top ?? 0
        LP.paper.frame(height: top).frame(maxHeight: .infinity, alignment: .top).ignoresSafeArea().allowsHitTesting(false)
        #else
        EmptyView()
        #endif
    }
}

/// Printed notice in place of the blurred capsule toast.
struct LyToast: View {
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(LP.accent)
            Text(text).font(LP.serif(16, .medium)).foregroundStyle(LP.ink).lineLimit(2)
        }
        .padding(.horizontal, 16).padding(.vertical, 12).background(LP.surface)
        .overlay(Rectangle().strokeBorder(LP.ink, lineWidth: 1))
        .padding(.horizontal, 16)
    }
}

/// Square, hairline-framed button for the primary action (play).
struct LySquareButton: View {
    let icon: String; var size: CGFloat = 56; var label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(LP.accentInk).frame(width: size, height: size).background(LP.accent) }
            .buttonStyle(.plain).accessibilityLabel(label)
    }
}

#if os(iOS)
/// Replaces the system tab bar: ruled, small-caps labels, line icons, 56 pt targets.
struct LyTabBar: View {
    @Binding var tab: AppTab
    @Namespace private var ns
    private let items: [(AppTab, String, String)] = [(.home, "Home", "home"), (.library, "Library", "layers"), (.videos, "Videos", "play"), (.search, "Search", "search")]
    var body: some View {
        VStack(spacing: 0) {
            LPDoubleRule()
            HStack(spacing: 0) {
                ForEach(items, id: \.0) { it in
                    let on = tab == it.0
                    Button { withAnimation(.snappy(duration: 0.22)) { tab = it.0 } } label: {
                        VStack(spacing: 3) {
                            ZStack {
                                if on {
                                    Rectangle().fill(LP.accent.opacity(0.12)).frame(width: 52, height: 30).matchedGeometryEffect(id: "plate", in: ns)
                                        .overlay(Rectangle().stroke(LP.accent.opacity(0.5), lineWidth: 1).matchedGeometryEffect(id: "frame", in: ns))
                                }
                                LPIcon(it.2, size: 22)
                            }.frame(height: 30)
                            Text(it.1).font(on ? LP.display(13, .bold) : LP.serif(13)).tracking(0.2)
                        }
                        .foregroundStyle(on ? LP.accent : LP.ink2).frame(maxWidth: .infinity, minHeight: 56).padding(.top, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : []).accessibilityLabel(it.1)
                }
            }
        }.background(LP.surface.ignoresSafeArea(edges: .bottom))
    }
}

enum LyNavBar {
    static func install() {
        let a = UINavigationBarAppearance()
        a.configureWithOpaqueBackground()
        a.backgroundColor = UIColor(LP.paper); a.shadowColor = UIColor(LP.line)
        let ink = UIColor(LP.ink)
        a.titleTextAttributes = [.font: UIFont(name: "Baskerville-Bold", size: 18) ?? .boldSystemFont(ofSize: 18), .foregroundColor: ink]
        a.largeTitleTextAttributes = [.font: UIFont(name: "Baskerville-Bold", size: 34) ?? .boldSystemFont(ofSize: 34), .foregroundColor: ink]
        UINavigationBar.appearance().standardAppearance = a; UINavigationBar.appearance().scrollEdgeAppearance = a; UINavigationBar.appearance().compactAppearance = a
        UINavigationBar.appearance().tintColor = UIColor(LP.accent)
    }
}
#endif

extension ToolbarContent {
    /// Drops the glass capsule iOS 26 puts behind toolbar items.
    @ToolbarContentBuilder func lyFlat() -> some ToolbarContent {
        if #available(iOS 26.0, macOS 26.0, *) { sharedBackgroundVisibility(.hidden) } else { self }
    }
}

/// Square filter field in place of the system search capsule.
struct LyFilterField: View {
    let prompt: String; @Binding var text: String
    var body: some View {
        HStack(spacing: 10) {
            LPIcon("search", size: 18).foregroundStyle(LP.ink2)
            TextField(prompt, text: $text).font(LP.serif(17))
                #if os(iOS)
                .textInputAutocapitalization(.never).submitLabel(.search)
                #endif
                .autocorrectionDisabled()
            if !text.isEmpty { Button { text = "" } label: { LPIcon("close", size: 16).frame(width: 44, height: 44) }.buttonStyle(.plain).accessibilityLabel("Clear") }
        }
        .padding(.leading, 12).frame(minHeight: 44).background(LP.surface).overlay(Rectangle().strokeBorder(LP.edge, lineWidth: 1))
    }
}

/// Small-caps scope chips (squared, ruled) in place of the capsule pills.
struct LyChips<T: Hashable>: View {
    let options: [(T, String)]; @Binding var selection: T
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options.indices, id: \.self) { i in
                    let on = options[i].0 == selection
                    Button { selection = options[i].0 } label: {
                        Text(options[i].1).font(LP.serif(15, .semibold).smallCaps()).tracking(1).foregroundStyle(on ? LP.accentInk : LP.ink)
                            .padding(.horizontal, 14).frame(minHeight: 44).background(on ? LP.accent : .clear).overlay(Rectangle().strokeBorder(on ? LP.accent : LP.edge, lineWidth: 1))
                    }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                }
            }.padding(.horizontal, Theme.gutter)
        }
    }
}

extension LibrarySection {
    var lpIcon: String {
        switch self { case .playlists: "list"; case .artists: "user"; case .albums: "layers"; case .songs: "heart"; case .downloaded: "download"; case .recent: "clock" }
    }
}

#if os(iOS)
/// Replaces the glass back button; the edge-swipe still works (see the delegate below).
struct LyBack: ViewModifier {
    @Environment(\.dismiss) var dismiss
    func body(content: Content) -> some View {
        content.environment(\.lyPushed, true).toolbar(.hidden, for: .navigationBar)
    }
}
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() { super.viewDidLoad(); interactivePopGestureRecognizer?.delegate = self }
    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { viewControllers.count > 1 }
}
#endif

/// Settings-style form: a plain ruled list on iPhone (no rounded cards), the grouped form on the Mac.
struct LyForm<C: View>: View {
    @ViewBuilder let content: C
    var body: some View {
        #if os(iOS)
        List { content.listRowBackground(LP.paper) }.listStyle(.plain).listRowSeparatorTint(LP.line).scrollContentBackground(.hidden)
        #else
        Form { content }.formStyle(.grouped)
        #endif
    }
}

extension View {
    /// Hides the system navigation bar on iPhone: the page draws its own masthead.
    @ViewBuilder func lyChrome() -> some View {
        #if os(iOS)
        toolbar(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }
}

extension View {
    /// A page pushed onto a stack: inline back button, no system bar (iPhone).
    @ViewBuilder func lyPush() -> some View {
        #if os(iOS)
        modifier(LyBack())
        #else
        self
        #endif
    }
}

/// Form section with the printed small-caps header (the system one is plain body text).
struct LySection<C: View>: View {
    let title: String; @ViewBuilder var content: C
    init(_ title: String, @ViewBuilder content: () -> C) { self.title = title; self.content = content() }
    var body: some View {
        Section { content } header: { LyHeader(title) }
    }
}

/// Settings row: true-black dark mode for OLED screens.
struct LyOLEDToggle: View {
    @AppStorage(LP.oledKey) private var on = false
    var body: some View {
        Toggle("OLED black in dark mode", isOn: $on).onChange(of: on) { _, _ in lyRefreshAppearance() }
    }
}

/// Dynamic colours cache per trait set, so nudge the appearance for them to resolve again.
func lyRefreshAppearance() {
    #if os(iOS)
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
        for w in scene.windows {
            let was = w.overrideUserInterfaceStyle
            w.overrideUserInterfaceStyle = w.traitCollection.userInterfaceStyle == .dark ? .light : .dark
            DispatchQueue.main.async { w.overrideUserInterfaceStyle = was }
        }
    }
    #else
    let was = NSApp.appearance
    NSApp.appearance = NSAppearance(named: NSApp.effectiveAppearance.name == .darkAqua ? .aqua : .darkAqua)
    DispatchQueue.main.async { NSApp.appearance = was }
    #endif
}

struct LyHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(LP.serif(14, .semibold).smallCaps()).tracking(1.4).foregroundStyle(LP.ink2).textCase(nil) }
}
