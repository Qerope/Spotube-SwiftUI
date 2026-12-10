import SwiftUI

// Letterpress · app chrome (0.3.0): the pieces a whole app needs around its content.
// Page head with inline actions and back, tab bar, forms, filter field, chips, toast, placeholder art, OLED switch.

extension LP {
    /// Side margin of a page: 16 pt on the phone, 24 pt on the Mac.
    #if os(macOS)
    public static let gutter: CGFloat = 24
    #else
    public static let gutter: CGFloat = 16
    #endif
}

extension String {
    /// Stable across launches (hashValue is not): picks a pigment for artwork that has no picture.
    public var lpSeed: Int { unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) & 0xffff } }
}

// MARK: Placeholder art

/// Flat pigment field with engraved hatching and a simple landscape: stands in for artwork that is missing or still loading.
public struct LPPrintArt: View {
    let key: String
    public init(key: String = "") { self.key = key }
    public var body: some View {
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

// MARK: Page head

private struct LPPushedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// True inside a page pushed with `lpPush()`: the page head shows a back chevron.
    public var lpPushed: Bool { get { self[LPPushedKey.self] } set { self[LPPushedKey.self] = newValue } }
}

/// Back chevron, a 44 pt target. The system bar is hidden on pages that use `lpPush()`; the edge swipe still works.
public struct LPBackButton: View {
    @Environment(\.dismiss) private var dismiss
    public init() {}
    public var body: some View {
        Button { dismiss() } label: { LPIcon("chevron-left", size: 22).frame(width: 44, height: 44).contentShape(Rectangle()) }
            .buttonStyle(.lpPlain).accessibilityLabel("Back")
    }
}

/// Title block at the top of a page. The kicker row also carries the back chevron (pushed pages) and the page's own actions,
/// so there is no separate navigation bar. Give actions a 44 pt frame (`.frame(width: 44, height: 44).contentShape(Rectangle())`).
public struct LPPageHead<A: View>: View {
    let kicker: String; let title: String; var trailing: String?
    @ViewBuilder var actions: A
    @Environment(\.lpPushed) private var pushed
    public init(kicker: String, title: String, trailing: String? = nil, @ViewBuilder actions: () -> A) {
        self.kicker = kicker; self.title = title; self.trailing = trailing; self.actions = actions()
    }
    public var body: some View {
        VStack(spacing: 2) {
            LPDoubleRule()
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    if pushed { LPBackButton().padding(.leading, -12) }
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
extension LPPageHead where A == EmptyView {
    public init(kicker: String, title: String, trailing: String? = nil) { self.init(kicker: kicker, title: title, trailing: trailing) { EmptyView() } }
}

/// Slim action row for pages without a head (hero artwork pages): back on the left, actions on the right.
public struct LPTopBar<A: View>: View {
    @ViewBuilder var actions: A
    @Environment(\.lpPushed) private var pushed
    public init(@ViewBuilder actions: () -> A) { self.actions = actions() }
    public var body: some View {
        HStack(spacing: 0) { if pushed { LPBackButton() }; Spacer(); actions }.padding(.horizontal, 4).frame(height: 44).padding(.top, 18)
    }
}

/// Paper behind the status bar so scrolled content never runs under the clock. Overlay it at the top of the root view.
public struct LPStatusScrim: View {
    public init() {}
    public var body: some View {
        #if os(iOS)
        let top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.top ?? 0
        LP.paper.frame(height: top).frame(maxHeight: .infinity, alignment: .top).ignoresSafeArea().allowsHitTesting(false)
        #else
        EmptyView()
        #endif
    }
}

extension View {
    /// Hides the system navigation bar on iPhone: the page draws its own `LPPageHead`.
    @ViewBuilder public func lpChrome() -> some View {
        #if os(iOS)
        toolbar(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }
    /// A page pushed onto a stack: no system bar, back chevron inside `LPPageHead` / `LPTopBar` (iPhone).
    @ViewBuilder public func lpPush() -> some View {
        #if os(iOS)
        environment(\.lpPushed, true).toolbar(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }
}

extension ToolbarContent {
    // An `if #available` here can't link in Release builds that target 26 (the SDK lacks the symbol for
    // ToolbarContentBuilder.buildLimitedAvailability), so there is no runtime check: iOS calls the API directly.
    #if os(iOS)
    /// Drops the glass capsule iOS 26 puts behind toolbar items.
    @available(iOS 26.0, *)
    public func lpFlat() -> some ToolbarContent { sharedBackgroundVisibility(.hidden) }
    #else
    /// macOS toolbars keep the system look.
    public func lpFlat() -> Self { self }
    #endif
}

#if os(iOS)
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() { super.viewDidLoad(); interactivePopGestureRecognizer?.delegate = self }
    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { viewControllers.count > 1 }
}

/// Call once at launch for any system bars that remain (sheets): paper, hairline, Baskerville titles, accent tint.
public enum LPNavBar {
    public static func install() {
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

// MARK: Tab bar

/// Replaces the system tab bar: double rule, line icons, sentence-case labels, an accent plate that slides to the selection, 56 pt targets.
/// Hide the system one with `.toolbarVisibility(.hidden, for: .tabBar)` and inset this at the bottom.
public struct LPTabBar<T: Hashable>: View {
    @Binding var selection: T
    let items: [(tag: T, title: String, icon: String)]
    @Namespace private var ns
    public init(selection: Binding<T>, items: [(tag: T, title: String, icon: String)]) { self._selection = selection; self.items = items }
    public var body: some View {
        VStack(spacing: 0) {
            LPDoubleRule()
            HStack(spacing: 0) {
                ForEach(items.indices, id: \.self) { i in
                    let it = items[i]; let on = selection == it.tag
                    Button { withAnimation(.snappy(duration: 0.22)) { selection = it.tag } } label: {
                        VStack(spacing: 3) {
                            ZStack {
                                if on {
                                    Rectangle().fill(LP.accent.opacity(0.12)).frame(width: 52, height: 30).matchedGeometryEffect(id: "plate", in: ns)
                                        .overlay(Rectangle().stroke(LP.accent.opacity(0.5), lineWidth: 1).matchedGeometryEffect(id: "frame", in: ns))
                                }
                                LPIcon(it.icon, size: 22)
                            }.frame(height: 30)
                            Text(it.title).font(on ? LP.display(13, .bold) : LP.serif(13)).tracking(0.2)
                        }
                        .foregroundStyle(on ? LP.accent : LP.ink2).frame(maxWidth: .infinity, minHeight: 56).padding(.top, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.lpPlain).accessibilityAddTraits(on ? .isSelected : []).accessibilityLabel(it.title)
                }
            }
        }.background(LP.surface.ignoresSafeArea(edges: .bottom))
    }
}
#endif

// MARK: Fields, chips, notice

/// Square filter field in place of the system search capsule.
public struct LPFilterField: View {
    let prompt: String; @Binding var text: String
    public init(prompt: String, text: Binding<String>) { self.prompt = prompt; self._text = text }
    public var body: some View {
        HStack(spacing: 10) {
            LPIcon("search", size: 18).foregroundStyle(LP.ink2)
            TextField(prompt, text: $text).font(LP.serif(17))
                #if os(iOS)
                .textInputAutocapitalization(.never).submitLabel(.search)
                #endif
                .autocorrectionDisabled()
            if !text.isEmpty { Button { text = "" } label: { LPIcon("close", size: 16).frame(width: 44, height: 44).contentShape(Rectangle()) }.buttonStyle(.lpPlain).accessibilityLabel("Clear") }
        }
        .padding(.leading, 12).frame(minHeight: 44).background(LP.surface).overlay(Rectangle().strokeBorder(LP.edge, lineWidth: 1))
    }
}

/// A scrolling row of squared small-caps choices (scope, range). One is always selected.
public struct LPChoiceChips<T: Hashable>: View {
    let options: [(T, String)]; @Binding var selection: T
    public init(options: [(T, String)], selection: Binding<T>) { self.options = options; self._selection = selection }
    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options.indices, id: \.self) { i in
                    let on = options[i].0 == selection
                    Button { selection = options[i].0 } label: {
                        Text(options[i].1).font(LP.serif(15, .semibold).smallCaps()).tracking(1).foregroundStyle(on ? LP.accentInk : LP.ink)
                            .padding(.horizontal, 14).frame(minHeight: 44).background(on ? LP.accent : .clear).overlay(Rectangle().strokeBorder(on ? LP.accent : LP.edge, lineWidth: 1))
                    }.buttonStyle(.lpPlain).accessibilityAddTraits(on ? .isSelected : [])
                }
            }.padding(.horizontal, LP.gutter)
        }
    }
}

/// Printed notice in place of the blurred capsule toast.
public struct LPToast: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(LP.accent).frame(width: 6, height: 6).rotationEffect(.degrees(45))
            Text(text).font(LP.serif(16, .medium)).foregroundStyle(LP.ink).lineLimit(2)
        }
        .padding(.horizontal, 16).padding(.vertical, 12).background(LP.surface)
        .overlay(Rectangle().strokeBorder(LP.ink, lineWidth: 1))
        .padding(.horizontal, 16)
    }
}

// MARK: Forms and lists

/// Small-caps tracked header for list and form sections (the system one is plain body text).
public struct LPFormHeader: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View { Text(text).font(LP.serif(14, .semibold).smallCaps()).tracking(1.4).foregroundStyle(LP.ink2).textCase(nil) }
}

/// Form section with the printed header.
public struct LPFormSection<C: View>: View {
    let title: String; @ViewBuilder var content: C
    public init(_ title: String, @ViewBuilder content: () -> C) { self.title = title; self.content = content() }
    public var body: some View { Section { content } header: { LPFormHeader(title) } }
}

/// Settings-style form: a plain ruled list on the phone (no rounded cards), the grouped form on the Mac.
public struct LPForm<C: View>: View {
    @ViewBuilder let content: C
    public init(@ViewBuilder content: () -> C) { self.content = content() }
    public var body: some View {
        #if os(iOS)
        List { content.listRowBackground(LP.paper) }.listStyle(.plain).listRowSeparatorTint(LP.line).scrollContentBackground(.hidden).background(LP.paper)
        #else
        Form { content }.formStyle(.grouped).scrollContentBackground(.hidden).background(LP.paper)
        #endif
    }
}

/// List with flat rows on paper (no white row cards), ruled by the kit's hairline.
public struct LPFlatList<C: View>: View {
    @ViewBuilder let content: C
    public init(@ViewBuilder content: () -> C) { self.content = content() }
    public var body: some View {
        #if os(iOS)
        List { content.listRowBackground(Color.clear) }.lpList().listStyle(.plain)
        #else
        List { content.listRowBackground(Color.clear) }.lpList()
        #endif
    }
}

// MARK: OLED

/// Settings row for true-black dark mode (`LP.oled`).
public struct LPOLEDToggle: View {
    @AppStorage(LP.oledKey) private var on = false
    public init() {}
    public var body: some View { Toggle("OLED black in dark mode", isOn: $on).onChange(of: on) { _, _ in lpRefreshAppearance() } }
}

/// Dynamic colours are cached per trait set: nudge the appearance so they resolve again after `LP.oled` changes.
public func lpRefreshAppearance() {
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
