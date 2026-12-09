// Letterpress · Hamed SwiftUI kit 1.0
// The web kit's tokens and signature details for SwiftUI apps. One file, no dependencies:
// add it as a package, or copy it into an app (sync.py does that for Pyd and Lyd).
import SwiftUI

public enum LP {
    // MARK: Colours (light, dark), same values as web/letterpress.css
    public static let paper   = Color(light: 0xefe9dd, dark: 0x1a1320)
    public static let surface = Color(light: 0xf7f2e8, dark: 0x231a2b)
    public static let sunk    = Color(light: 0xe6dece, dark: 0x150f1a)
    public static let ink     = Color(light: 0x231a2b, dark: 0xefe6dc)
    public static let ink2    = Color(light: 0x645a6d, dark: 0xb3a6b9)
    public static let ink3    = Color(light: 0x8c8294, dark: 0x81758a)
    public static let line    = Color(light: 0xd3c8b4, dark: 0x3a2d45)
    public static let edge    = Color(light: 0x8f8472, dark: 0x6f6279)
    public static let accent  = Color(light: 0x5a2d9c, dark: 0xb99cf0)
    public static let accentInk = Color(light: 0xf7f2e8, dark: 0x1a1320)
    public static let ok      = Color(light: 0x2f6b45, dark: 0x6fc48f)
    public static let warn    = Color(light: 0x8f5a00, dark: 0xe0a94a)
    public static let bad     = Color(light: 0xa8281d, dark: 0xf08475)

    // MARK: Type: Baskerville display, Palatino body, system mono. All ship with macOS and iOS.
    public static func display(_ size: CGFloat, _ weight: Font.Weight = .semibold, relativeTo style: Font.TextStyle = .title) -> Font {
        .custom("Baskerville", size: size, relativeTo: style).weight(weight)
    }
    public static func serif(_ size: CGFloat = 17, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Palatino", size: size, relativeTo: style).weight(weight)
    }
    public static func mono(_ size: CGFloat = 14) -> Font { .system(size: size, design: .monospaced) }

    // MARK: Spacing and corners
    public static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s5: CGFloat = 24, s6: CGFloat = 32, s7: CGFloat = 48
    public static let r: CGFloat = 1, rLarge: CGFloat = 2
}

extension Color {
    /// A colour that follows the light or dark appearance.
    public init(light: UInt32, dark: UInt32) {
        func rgb(_ v: UInt32) -> (Double, Double, Double) { (Double(v >> 16 & 0xff) / 255, Double(v >> 8 & 0xff) / 255, Double(v & 0xff) / 255) }
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { a in
            let (r, g, b) = rgb(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        })
        #else
        self.init(uiColor: UIColor { t in
            let (r, g, b) = rgb(t.userInterfaceStyle == .dark ? dark : light)
            return UIColor(red: r, green: g, blue: b, alpha: 1)
        })
        #endif
    }
}

// MARK: Text styles

/// Small caps, tracked: section labels, column heads, stat captions.
public struct LPLabel: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text.uppercased()).font(LP.serif(12, .semibold, relativeTo: .caption)).tracking(1.7).foregroundStyle(LP.ink2)
    }
}

/// Debossed headline: a one-pixel highlight under the ink, as if pressed into paper.
public struct LPHeadline: View {
    let text: String; let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    public init(_ text: String, size: CGFloat = 34) { self.text = text; self.size = size }
    public var body: some View {
        Text(text).font(LP.display(size)).foregroundStyle(LP.ink)
            .shadow(color: scheme == .dark ? .black.opacity(0.55) : .white.opacity(0.75), radius: 0, y: scheme == .dark ? -1 : 1)
    }
}

/// Section head: a 2pt rule, an accent numeral and a tracked label.
public struct LPSectionHeader: View {
    let number: Int?; let title: String
    public init(_ title: String, number: Int? = nil) { self.title = title; self.number = number }
    public var body: some View {
        VStack(alignment: .leading, spacing: LP.s2) {
            Rectangle().fill(LP.ink).frame(height: 2)
            HStack(alignment: .firstTextBaseline, spacing: LP.s3) {
                if let number { Text(String(format: "%02d", number)).font(LP.display(12, .bold)).tracking(1.2).foregroundStyle(LP.accent) }
                LPLabel(title)
            }
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

/// A figure with its caption: lining tabular numerals, the key one in the accent.
public struct LPStat: View {
    let label: String; let value: String; let key: Bool
    public init(_ label: String, _ value: String, key: Bool = false) { self.label = label; self.value = value; self.key = key }
    public var body: some View {
        VStack(alignment: .leading, spacing: LP.s1) {
            Text(value).font(LP.display(30, .semibold, relativeTo: .title)).monospacedDigit().foregroundStyle(key ? LP.accent : LP.ink)
            LPLabel(label)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Rules and ornaments

/// Two hairlines, three points apart.
public struct LPDoubleRule: View {
    public init() {}
    public var body: some View {
        VStack(spacing: 2) { Rectangle().frame(height: 1); Rectangle().frame(height: 1) }.foregroundStyle(LP.ink.opacity(0.85)).accessibilityHidden(true)
    }
}

/// Double rule with an accent diamond in the middle.
public struct LPOrnament: View {
    public init() {}
    public var body: some View {
        HStack(spacing: LP.s3) {
            LPDoubleRule()
            Rectangle().fill(LP.accent).frame(width: 8, height: 8).rotationEffect(.degrees(45))
            LPDoubleRule()
        }
        .accessibilityHidden(true)
    }
}

// MARK: Surfaces

/// Panel: surface fill, hairline edge and an inset second rule, square corners.
public struct LPPanel: ViewModifier {
    public func body(content: Content) -> some View {
        content.padding(LP.s5)
            .background(LP.surface, in: RoundedRectangle(cornerRadius: LP.rLarge))
            .overlay(RoundedRectangle(cornerRadius: LP.rLarge).strokeBorder(LP.line, lineWidth: 1))
            .overlay(RoundedRectangle(cornerRadius: LP.rLarge).strokeBorder(LP.line.opacity(0.7), lineWidth: 1).padding(3))
    }
}

/// Printed notice: an accent bar down the left edge, for status and errors that need reading.
public struct LPNotice: View {
    public enum Tone { case info, ok, warn, bad }
    let text: String; let tone: Tone
    public init(_ text: String, tone: Tone = .info) { self.text = text; self.tone = tone }
    var color: Color { switch tone { case .info: LP.accent; case .ok: LP.ok; case .warn: LP.warn; case .bad: LP.bad } }
    public var body: some View {
        Text(text).font(LP.serif(15)).foregroundStyle(LP.ink).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, LP.s3).padding(.horizontal, LP.s4)
            .background(LP.surface)
            .overlay(alignment: .leading) { Rectangle().fill(color).frame(width: 3) }
            .overlay(Rectangle().strokeBorder(LP.line, lineWidth: 1))
    }
}

/// Stamp tag: tracked caps in a thin box, slightly rotated like an ink stamp.
public struct LPTag: View {
    let text: String; let color: Color
    public init(_ text: String, color: Color = LP.accent) { self.text = text; self.color = color }
    public var body: some View {
        Text(text.uppercased()).font(LP.serif(11, .bold, relativeTo: .caption2)).tracking(1.4).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(Rectangle().strokeBorder(color, lineWidth: 1))
            .rotationEffect(.degrees(-1.5))
    }
}

/// Measure-rule progress: a hairline track with tick marks and an accent bar.
public struct LPMeasure: View {
    let value: Double
    public init(_ value: Double) { self.value = min(max(value, 0), 1) }
    public var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Path { p in for x in stride(from: 0, through: g.size.width, by: 12) { p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: 5)) } }
                    .stroke(LP.edge, lineWidth: 1)
                Rectangle().fill(LP.line).frame(height: 1).offset(y: 3)
                Rectangle().fill(LP.accent).frame(width: g.size.width * value, height: 3).offset(y: 2)
            }
        }
        .frame(height: 8)
        .accessibilityElement().accessibilityValue(Text(value, format: .percent.precision(.fractionLength(0))))
    }
}

// MARK: Buttons

/// Square, 1pt-corner buttons: .primary is the accent fill, .plain a hairline frame, .quiet a soft one.
public struct LPButtonStyle: ButtonStyle {
    public enum Kind { case primary, plain, quiet, danger }
    let kind: Kind
    @Environment(\.isEnabled) private var enabled
    public init(_ kind: Kind = .plain) { self.kind = kind }
    public func makeBody(configuration c: Configuration) -> some View {
        let fg: Color = switch kind { case .primary: LP.accentInk; case .plain: LP.ink; case .quiet: LP.ink2; case .danger: LP.bad }
        let border: Color = switch kind { case .primary: LP.accent; case .plain: LP.ink; case .quiet: LP.edge; case .danger: LP.bad }
        c.label.font(LP.serif(13, .semibold)).tracking(1.3).textCase(.uppercase).foregroundStyle(fg)
            .padding(.horizontal, LP.s4).frame(minHeight: 36)
            .background(kind == .primary ? AnyShapeStyle(LP.accent) : AnyShapeStyle(c.isPressed ? LP.accent.opacity(0.12) : .clear),
                        in: RoundedRectangle(cornerRadius: LP.r))
            .overlay(RoundedRectangle(cornerRadius: LP.r).strokeBorder(border, lineWidth: 1))
            .overlay(alignment: .bottom) { if kind == .primary { Rectangle().fill(.black.opacity(0.24)).frame(height: 2) } }
            .opacity(enabled ? (c.isPressed && kind == .primary ? 0.85 : 1) : 0.45)
            .contentShape(Rectangle())
    }
}
extension ButtonStyle where Self == LPButtonStyle {
    public static var lpPrimary: LPButtonStyle { .init(.primary) }
    public static var lp: LPButtonStyle { .init(.plain) }
    public static var lpQuiet: LPButtonStyle { .init(.quiet) }
    public static var lpDanger: LPButtonStyle { .init(.danger) }
}

// MARK: Marks

/// Script letter mark (Snell Roundhand Black), as on the web apps' headers and icons.
public struct LPMark: View {
    let letter: String; let size: CGFloat
    public init(_ letter: String, size: CGFloat = 32) { self.letter = letter; self.size = size }
    public var body: some View {
        Text(letter).font(.custom("SnellRoundhand-Black", size: size)).foregroundStyle(LP.accent).accessibilityHidden(true)
    }
}

extension View {
    public func lpPanel() -> some View { modifier(LPPanel()) }
    /// Paper background with ink text, for a whole screen.
    public func lpPage() -> some View { background(LP.paper.ignoresSafeArea()).foregroundStyle(LP.ink).tint(LP.accent) }
}

/// Every component on one page, light or dark: the SwiftUI counterpart of web/index.html.
public struct LPShowcase: View {
    public init() {}
    public var body: some View {
    ScrollView {
        VStack(alignment: .leading, spacing: LP.s5) {
            HStack(alignment: .firstTextBaseline) { LPMark("P", size: 44); LPHeadline("Letterpress") }
            LPSectionHeader("Figures", number: 1)
            HStack(spacing: LP.s6) { LPStat("Visitors", "1,284", key: true); LPStat("Pages", "3,902"); LPStat("Bounce", "41%") }
            LPOrnament()
            VStack(alignment: .leading, spacing: LP.s3) { LPLabel("Proof"); Text("Northwind").font(LP.display(24)); LPMeasure(0.62) }.lpPanel()
            LPNotice("Backup finished at 04:12.", tone: .ok)
            HStack { Button("Open") {}.buttonStyle(.lpPrimary); Button("Cancel") {}.buttonStyle(.lp); LPTag("Draft") }
        }
        .padding(LP.s6)
    }
    .lpPage()
}
}

struct LPShowcase_Previews: PreviewProvider {
    static var previews: some View { LPShowcase(); LPShowcase().preferredColorScheme(.dark) }
}
