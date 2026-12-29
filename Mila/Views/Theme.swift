import SwiftUI
import AppKit

/// Mila's look, defined once: colors, sizes, text styles and the three
/// buttons (#502). Views take these instead of picking their own values.
enum Theme {

    // MARK: Colors

    /// Behind white text: the primary button and selected rows. The
    /// `AccentColor` asset holds the same two values, because system controls
    /// (default buttons, sidebar selection) read the asset, not this file.
    /// `ThemeTests` keeps the two equal.
    static let fill = Color(nsColor: fillNSColor)
    static let fillNSColor = dynamic(light: 0x0E5040, dark: 0x1A6B57)
    /// Links, icons and highlights. Lighter than `fill` in dark mode, where
    /// the fill green is too dark to read on the background.
    static let accent = Color(nsColor: dynamic(light: 0x0E5040, dark: 0x6CC3A9))
    /// A soft green behind small labels and hints.
    static let softFill = Color(nsColor: dynamic(light: 0xE3EEEA, dark: 0x1C352E))

    static let background = Color(nsColor: backgroundNSColor)
    static let backgroundNSColor = dynamic(light: 0xFFFFFF, dark: 0x1C1E1D)
    static let sidebar = Color(nsColor: dynamic(light: 0xF4F6F5, dark: 0x282B2A))
    /// Grouped lists and fields, on top of `background`.
    static let surface = Color(nsColor: dynamic(light: 0xFFFFFF, dark: 0x262928))
    /// Behind a drawing.
    static let slide = Color(nsColor: slideNSColor)
    static let slideNSColor = dynamic(light: 0xFFFFFF, dark: 0x212423)
    static let hover = Color(nsColor: dynamic(light: 0xEEF1EF, dark: 0x2D3130))
    static let line = Color(nsColor: dynamic(light: 0xE6E9E7, dark: 0x343837))

    static let ink = Color(nsColor: dynamic(light: 0x1C1E1D, dark: 0xECEEED))
    static let muted = Color(nsColor: dynamic(light: 0x666B69, dark: 0xA0A6A3))
    static let switchOff = muted.opacity(0.4)
    /// The dot on the green Record button; a deeper red disappears there.
    static let recordDot = Color(nsColor: dynamic(light: 0xFF7469, dark: 0xFF7469))
    /// Recording, problems and buttons that delete.
    static let red = Color(nsColor: redNSColor)
    static let redNSColor = dynamic(light: 0xE0382C, dark: 0xFF6B60)

    // MARK: Sizes

    enum Radius {
        static let small: CGFloat = 9
        static let list: CGFloat = 12
        static let large: CGFloat = 16
    }

    enum Height {
        static let button: CGFloat = 32
        static let bigButton: CGFloat = 44
    }

    // MARK: Text

    static let pageTitle = Font.system(size: 26, weight: .semibold)
    static let dialogTitle = Font.system(size: 18, weight: .semibold)
    static let settingsTitle = Font.system(size: 20, weight: .semibold)
    static let sectionHeading = Font.system(size: 14, weight: .semibold)
    static let text = Font.system(size: 14)
    static let small = Font.system(size: 13)

    static func dynamicColor(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: dynamic(light: light, dark: dark))
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(rgb: isDark ? dark : light)
        }
    }
}

private extension NSColor {
    convenience init(rgb: UInt32) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                  green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255,
                  alpha: 1)
    }
}

/// Mila's line icons, drawn at one weight so they sit together (SF Symbols'
/// weights and shapes differ per symbol). Decorative: give the control a
/// text label. They take the surrounding `foregroundStyle`.
enum MilaIcon: String {
    case home, tray, folder, plus, gear, mic, trash, wave
    case check, copy, disk, flow, hash, key, left, list, mail, more, pause, pen, play, right, screen, search, star, users
    case calendar = "cal"
    case timeline = "line"
    case close = "x"
    case language = "lang"
    case importFile = "up"
    case chevronDown = "down"
    case sidebar = "side"
    case noFolder = "nofolder"
    case again, undo, out, send

    func view(size: CGFloat = 17) -> some View {
        Image("Icons/\(rawValue)")
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    /// For a menu that shows only an icon: VoiceOver doesn't find a menu whose
    /// whole label is hidden from it.
    func menuLabel(size: CGFloat) -> some View {
        view(size: size).accessibilityHidden(false)
    }
}

/// The only three buttons: `primary` (one per screen), `normal`, and `plain`
/// for a quiet action that shows its shape on hover.
struct MilaButtonStyle: ButtonStyle {
    enum Kind { case primary, normal, plain }

    let kind: Kind
    var height = Theme.Height.button
    var isDestructive = false

    func makeBody(configuration: Configuration) -> some View {
        Chrome(kind: kind, height: height, isDestructive: isDestructive, configuration: configuration)
    }

    private struct Chrome: View {
        let kind: Kind
        let height: CGFloat
        let isDestructive: Bool
        let configuration: Configuration

        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        private var isBig: Bool { height > Theme.Height.button }

        var body: some View {
            configuration.label
                .font(.system(size: isBig ? 15 : 14, weight: .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
                .padding(.horizontal, isBig ? 22 : 12)
                .frame(height: height)
                .background(background, in: Capsule())
                .overlay {
                    if kind == .normal { Capsule().strokeBorder(Theme.line) }
                }
                .contentShape(Capsule())
                .brightness(kind == .primary && isEnabled && (hovering || configuration.isPressed) ? 0.05 : 0)
                .opacity(!isEnabled ? 0.5 : (configuration.isPressed ? 0.8 : 1))
                .onHover { hovering = $0 }
        }

        private var ink: Color {
            if isDestructive { return Theme.red }
            switch kind {
            case .primary: return .white
            case .normal: return Theme.ink
            case .plain: return hovering && isEnabled ? Theme.ink : Theme.muted
            }
        }

        private var background: Color {
            switch kind {
            case .primary: return Theme.fill
            case .normal: return hovering && isEnabled ? Theme.hover : Theme.surface
            case .plain: return hovering && isEnabled ? Theme.hover : .clear
            }
        }
    }
}

extension ButtonStyle where Self == MilaButtonStyle {
    static var milaPrimary: MilaButtonStyle { MilaButtonStyle(kind: .primary) }
    static var milaNormal: MilaButtonStyle { MilaButtonStyle(kind: .normal) }
    static var milaPlain: MilaButtonStyle { MilaButtonStyle(kind: .plain) }
}

/// A menu button's icon, text and arrow. Custom button styles drop the
/// system's own arrow.
struct MenuLabel: View {
    let icon: MilaIcon
    /// Nil where there is only room for the icon.
    let text: String?

    var body: some View {
        HStack(spacing: 7) {
            icon.view(size: 16)
            if let text { Text(text) }
            MilaIcon.chevronDown.view(size: 13)
        }
    }
}

/// A recording's folder, as a quiet gray label.
struct FolderChip: View {
    let name: String
    var opensMenu = false

    var body: some View {
        HStack(spacing: 5) {
            MilaIcon.folder.view(size: 13)
            Text(name).lineLimit(1)
            if opensMenu { MilaIcon.chevronDown.view(size: 12) }
        }
        .font(Theme.small)
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Theme.hover, in: Capsule())
    }
}

extension View {
    /// The sidebar as a light card floating on the page. macOS 26 draws that
    /// card itself, and a fill of ours would flatten it; every other version
    /// draws an edge-to-edge gray panel instead.
    @ViewBuilder
    func floatingSidebar() -> some View {
        if #available(macOS 26, *), ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
            self
        } else {
            scrollContentBackground(.hidden)
                .padding(.leading, 8)
                .padding(.bottom, 8)
                .background {
                    ZStack {
                        Theme.background
                        RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous)
                            .fill(Theme.sidebar)
                            .strokeBorder(Theme.line)
                            .shadow(color: .black.opacity(0.05), radius: 5, y: 2)
                            .padding([.leading, .vertical], 8)
                    }
                    .ignoresSafeArea()
                }
        }
    }

    /// A card floating over the page: notices and toasts.
    func floatingCard() -> some View {
        background {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(Theme.surface)
                .strokeBorder(Theme.line)
                .shadow(color: .black.opacity(0.14), radius: 14, y: 5)
        }
    }

    /// The inside of a small dialog.
    func milaDialog(width: CGFloat) -> some View {
        padding(22)
            .frame(width: width, alignment: .leading)
            .foregroundStyle(Theme.ink)
            .background(Theme.background)
    }

    /// A rounded group of rows with a hairline border, the page's own color.
    func groupedList() -> some View {
        clipShape(RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous)
                .strokeBorder(Theme.line))
    }
}
