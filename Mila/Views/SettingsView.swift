import SwiftUI
import AppKit

/// One page in Settings. `allCases` is the order in the sidebar.
///
/// The accessibility IDs are used by `MilaUITests`, which can't import this
/// type, and are pinned by `AISettingsKeyCompatibilityTests`.
enum SettingsTab: String, Hashable, CaseIterable, Identifiable {
    case ai, calendar, afterMeetings, recording, speakers, general, storage

    var id: String { rawValue }

    /// Sidebar label, page title, and the window's title while it shows.
    var title: String {
        switch self {
        case .ai: return "AI"
        case .calendar: return "Calendar"
        case .afterMeetings: return "After meetings"
        case .recording: return "Recording"
        case .speakers: return "Speakers"
        case .general: return "General"
        case .storage: return "Storage"
        }
    }

    var icon: MilaIcon {
        switch self {
        case .ai: return .star
        case .calendar: return .calendar
        case .afterMeetings: return .check
        case .recording: return .mic
        case .speakers: return .users
        case .general: return .key
        case .storage: return .disk
        }
    }

    var accessibilityID: String { "settings.section.\(rawValue)" }
}

@Observable
final class SettingsNavigation {
    @MainActor static let shared = SettingsNavigation()

    /// Set this to show a page. `SettingsView` clears it once it does.
    var pendingTab: SettingsTab?

    /// Set with `pendingTab` to also scroll that page to one section.
    /// `SettingsPage` clears it.
    var pendingAnchor: SettingsAnchor?

    /// Opens the Settings window. Only a view in one of the app's scenes can,
    /// so the main window leaves its way of doing it here (`opensSettings`).
    @ObservationIgnored var openWindow: () -> Void = {}

    /// Open Settings at one section, from anywhere: a menu, a popover that is
    /// closing, or the meeting prompt, which is a window of its own.
    @MainActor func show(_ anchor: SettingsAnchor) {
        pendingTab = anchor.tab
        pendingAnchor = anchor
        NSApp.activate(ignoringOtherApps: true)
        openWindow()
    }
}

extension View {
    /// Lets `SettingsNavigation.show` work. For the main window.
    func opensSettings() -> some View { modifier(SettingsOpener()) }
}

private struct SettingsOpener: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear { SettingsNavigation.shared.openWindow = { openSettings() } }
    }
}

/// A section inside a Settings page that a link can scroll to.
enum SettingsAnchor: String, Hashable {
    /// Where the notice about damaged voice profiles is (#336, #342).
    case voiceRecognition = "settings.anchor.voiceRecognition"
    /// The languages in the menus.
    case languages = "settings.anchor.languages"

    var tab: SettingsTab {
        switch self {
        case .voiceRecognition: return .speakers
        case .languages: return .recording
        }
    }
}

/// The Settings window: pages on the left, the chosen one on the right.
///
/// Two plain columns on purpose. **Neither may report a size larger than it is
/// offered**: a `NavigationSplitView` here once grew to 6,115 points and
/// pushed every control out of the window, which then looked empty (#194).
/// The sidebar has a fixed width and every page is a `ScrollView`
/// (`SettingsPage`), so both are bounded.
struct SettingsView: View {
    @State private var selectedTab: SettingsTab = .ai

    private static let sidebarWidth: CGFloat = 200
    static let minWindowWidth: CGFloat = 760
    static let idealWindowWidth: CGFloat = 900
    /// The window opens at its smallest height, plus 32 for the title bar.
    private static let minWindowHeight: CGFloat = 588

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Theme.background)
                // A new identity per page: it starts at the top, and the
                // last page's microphone meter really stops.
                .id(selectedTab)
        }
        .frame(minWidth: Self.minWindowWidth,
               idealWidth: Self.idealWindowWidth,
               maxWidth: .infinity,
               minHeight: Self.minWindowHeight,
               maxHeight: .infinity)
        .ignoresSafeArea()
        // The system draws one over the page's heading whenever another app
        // is in front.
        .toolbarBackground(.hidden, for: .windowToolbar)
        .background(SettingsWindowSetup(title: selectedTab.title).frame(width: 0, height: 0))
        .onChange(of: SettingsNavigation.shared.pendingTab, initial: true) { _, tab in
            guard let tab else { return }
            selectedTab = tab
            SettingsNavigation.shared.pendingTab = nil
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Settings")
                .font(Theme.sectionHeading)
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            ForEach(SettingsTab.allCases) { tab in
                SettingsTabButton(tab: tab, isSelected: tab == selectedTab) { selectedTab = tab }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        // Below the window's close and zoom buttons.
        .padding(.top, 44)
        .padding(.bottom, 16)
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Theme.sidebar)
        .overlay(alignment: .trailing) { Theme.line.frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings pages")
    }

    @ViewBuilder
    private var page: some View {
        switch selectedTab {
        case .ai: AISettingsPage()
        case .calendar: CalendarSettingsPage()
        case .afterMeetings: AfterMeetingsSettingsPage()
        case .recording: RecordingSettingsPage()
        case .speakers: SpeakersSettingsPage()
        case .general: GeneralSettingsPage()
        case .storage: StorageSettingsPage()
        }
    }
}

private struct SettingsTabButton: View {
    let tab: SettingsTab
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
        Button(action: action) {
            HStack(spacing: 9) {
                tab.icon.view(size: 16)
                    .foregroundStyle(isSelected ? .white : Theme.muted)
                Text(tab.title)
                    .font(Theme.text)
                    .foregroundStyle(isSelected ? .white : Theme.ink)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 31)
            .background(isSelected ? Theme.fill : hovering ? Theme.hover : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(tab.accessibilityID)
    }
}

/// Lets the content fill the window up to its top edge, and names the window
/// after the page (for the Window menu, VoiceOver and the UI tests).
private struct SettingsWindowSetup: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        let title = title
        // The view has no window yet on its first update.
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.title = title
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert([.fullSizeContentView, .resizable])
            window.isMovableByWindowBackground = false
        }
    }
}
