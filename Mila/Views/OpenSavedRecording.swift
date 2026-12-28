import AppKit
import Combine
import SwiftUI

/// Opens a recording that was saved without the naming sheet (#288).
///
/// Only the main window does: it is the one the menu bar brings back after a
/// Stop. While a dialog is open there, the recording waits until it is
/// closed, as the naming sheet does. Changing the page would close the
/// dialog and lose what the user typed. Nor is a recording's page changed
/// while the user types on it: the new one is then only in the sidebar.
struct OpenSavedRecording: ViewModifier {
    @Binding var selection: SidebarSelection?
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var store: RecordingStore
    @Environment(\.menuBarWindow) private var menuBarWindow
    @StateObject private var host = HostWindow()
    @State private var openedID: UUID?

    func body(content: Content) -> some View {
        content
            .background(HostWindowReader(host: host))
            .onChange(of: actions.savedRecordingToOpen) { _, _ in openSavedRecording() }
            .onReceive(host.mayBeFree) { openSavedRecording() }
            // A short recording with no speech is discarded once it is
            // transcribed. Go back to Home rather than leave the page of a
            // recording that is gone.
            .onReceive(store.permanentlyDeleted) { ids in
                guard let openedID, ids.contains(openedID),
                      selection == .recording(openedID) else { return }
                selection = .home
            }
    }

    private func openSavedRecording() {
        guard let window = host.window, !host.hasOpenDialog else { return }
        if let main = menuBarWindow?.mainWindow, main !== window { return }
        guard let id = actions.takeSavedRecordingToOpen() else { return }
        // Not on Home: its meeting name field often still has the focus.
        if case .recording = selection, host.isTypingOnPage { return }
        openedID = id
        selection = .recording(id)
    }
}

extension EnvironmentValues {
    /// Knows which window is the main one.
    var menuBarWindow: MenuBarWindowController? {
        get { self[MenuBarWindowKey.self] }
        set { self[MenuBarWindowKey.self] = newValue }
    }

    private struct MenuBarWindowKey: EnvironmentKey {
        static var defaultValue: MenuBarWindowController? { nil }
    }
}

/// The window a view is in, and whether a sheet, alert or popover is open there.
@MainActor
private final class HostWindow: ObservableObject {
    private(set) weak var window: NSWindow?
    /// Fires when the view has got its window and whenever a dialog closes.
    let mayBeFree = PassthroughSubject<Void, Never>()
    /// AppKit has no list of a window's popovers, so note them as they open.
    private let popovers = NSHashTable<NSPopover>.weakObjects()
    private var observers: Set<AnyCancellable> = []

    init() {
        let center = NotificationCenter.default
        center.publisher(for: NSPopover.willShowNotification)
            .sink { [popovers] in popovers.add($0.object as? NSPopover) }
            .store(in: &observers)
        center.publisher(for: NSWindow.didEndSheetNotification)
            .merge(with: center.publisher(for: NSPopover.didCloseNotification))
            // Next turn: by then the dialog no longer counts as open.
            .receive(on: DispatchQueue.main)
            .sink { [mayBeFree] _ in mayBeFree.send() }
            .store(in: &observers)
    }

    var hasOpenDialog: Bool {
        guard let window else { return false }
        return window.attachedSheet != nil || popovers.allObjects.contains {
            $0.isShown && $0.contentViewController?.view.window?.parent === window
        }
    }

    /// Only the key window gets what is typed; any other keeps its focused
    /// field too. The search field is in the toolbar, not on the page, and
    /// keeps the focus after a recording was found with it.
    var isTypingOnPage: Bool {
        guard let window, window.isKeyWindow, let page = window.contentView,
              let focused = window.firstResponder as? NSView else { return false }
        return focused.isDescendant(of: page) && RecordingListKeyMonitor.Coordinator.isEditingText(focused)
    }

    func moved(to window: NSWindow?) {
        self.window = window
        guard window != nil else { return }
        // Next turn: this runs while SwiftUI is updating.
        DispatchQueue.main.async { [mayBeFree] in mayBeFree.send() }
    }
}

private struct HostWindowReader: NSViewRepresentable {
    let host: HostWindow

    func makeNSView(context: Context) -> NSView {
        let view = WindowView()
        view.host = host
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowView: NSView {
        weak var host: HostWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            host?.moved(to: window)
        }
    }
}
