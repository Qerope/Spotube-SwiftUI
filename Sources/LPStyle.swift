import SwiftUI
import Letterpress

/// App-level pieces of the Letterpress design language: prints for missing artwork, the tab bar, section heads, the toast.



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







/// Square, hairline-framed button for the primary action (play).
struct LySquareButton: View {
    let icon: String; var size: CGFloat = 56; var label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(LP.accentInk).frame(width: size, height: size).background(LP.accent) }
            .buttonStyle(.lpPlain).accessibilityLabel(label)
    }
}

#if os(iOS)

#endif




extension LibrarySection {
    var lpIcon: String {
        switch self { case .playlists: "list"; case .artists: "user"; case .albums: "layers"; case .songs: "heart"; case .downloaded: "download"; case .recent: "clock" }
    }
}

#if os(iOS)
#endif








extension View {
    /// A square hit target around a small icon: 44 pt on touch screens, 32 pt for the Mac's pointer.
    func hit(_ side: CGFloat? = nil) -> some View {
        #if os(iOS)
        frame(minWidth: side ?? 44, minHeight: side ?? 44).contentShape(Rectangle())
        #else
        frame(minWidth: side ?? 32, minHeight: side ?? 32).contentShape(Rectangle())
        #endif
    }
}
