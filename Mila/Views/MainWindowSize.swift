import SwiftUI

/// The smallest the main window can be. With the sidebar it still fits half of
/// a laptop's screen; without it, less.
enum MainWindowSize {
    static func minWidth(showsSidebar: Bool) -> CGFloat { showsSidebar ? 840 : 620 }
    static let minHeight: CGFloat = 640

    /// Until the window appears, `columns` is still `.automatic`.
    static func showsSidebar(_ columns: NavigationSplitViewVisibility, hiddenByUser: Bool, isSetup: Bool) -> Bool {
        if isSetup { return false }
        return columns == .automatic ? !hiddenByUser : columns != .detailOnly
    }

    /// Where a window that grew past the right edge of `screen` belongs. Nil
    /// when it can stay, also because it was partly outside before.
    static func leftEdge(of window: NSRect, before: NSRect, on screen: NSRect) -> CGFloat? {
        guard before.maxX <= screen.maxX, window.maxX > screen.maxX else { return nil }
        return max(screen.minX, screen.maxX - window.width)
    }

    /// The main window was a `WindowGroup` until 2.1, and macOS saved its size
    /// and the sidebar's width under that name.
    static func keepSavedSize(in defaults: UserDefaults) {
        for (old, new) in [
            ("NSWindow Frame main-AppWindow-1", "NSWindow Frame main"),
            ("NSSplitView Subview Frames main-AppWindow-1, SidebarNavigationSplitView",
             "NSSplitView Subview Frames main, SidebarNavigationSplitView")
        ] where defaults.object(forKey: new) == nil {
            guard let saved = defaults.object(forKey: old) else { continue }
            defaults.set(saved, forKey: new)
        }
    }

    /// How wide a window that just opened should be, when showing the sidebar
    /// made it wider than `opened`. macOS adds the sidebar's width to a window
    /// it remembers without one, which it is after a quit on the live page: so
    /// the window got wider with every such start. Nil when it is right.
    static func widthAfterOpening(_ opened: CGFloat, now: CGFloat, showsSidebar: Bool) -> CGFloat? {
        let right = max(opened, minWidth(showsSidebar: showsSidebar))
        return showsSidebar && now > right ? right : nil
    }
}

extension View {
    /// The window's own limit follows this, also while it is open.
    func mainWindowMinimum(showsSidebar: Bool) -> some View {
        frame(minWidth: MainWindowSize.minWidth(showsSidebar: showsSidebar), minHeight: MainWindowSize.minHeight)
            .background(WidenedWindowStaysOnScreen(showsSidebar: showsSidebar))
    }
}

/// Opening the sidebar can widen a narrow window, and macOS widens it to the
/// right: half of it could be off the screen when it was on the right half.
/// A window that opens with the sidebar also gets its own width back here.
struct WidenedWindowStaysOnScreen: NSViewRepresentable {
    let showsSidebar: Bool

    func makeNSView(context: Context) -> Keeper { Keeper() }
    func updateNSView(_ view: Keeper, context: Context) { view.showsSidebar = showsSidebar }

    final class Keeper: NSView {
        private var before = NSRect.zero
        private var openedAt = Date.distantPast
        /// The window's width when it opened, until that was looked at.
        private var openedWidth: CGFloat?
        var showsSidebar = true {
            didSet {
                guard showsSidebar, !oldValue, let window else { return }
                before = window.frame
                openedAt = Date()
            }
        }

        override func viewWillMove(toWindow new: NSWindow?) {
            super.viewWillMove(toWindow: new)
            NotificationCenter.default.removeObserver(self)
            guard let new else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(resized),
                                                   name: NSWindow.didResizeNotification, object: new)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // An open window keeps the size the user gives it.
            openedWidth = window?.isVisible == false ? window?.frame.width : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.openedWidth = nil }
        }

        @objc private func resized() {
            if let window, let opened = openedWidth, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
               let width = MainWindowSize.widthAfterOpening(opened, now: window.frame.width, showsSidebar: showsSidebar) {
                openedWidth = nil
                // Next turn: the window is in the middle of its layout.
                DispatchQueue.main.async {
                    window.setFrame(NSRect(origin: window.frame.origin,
                                           size: NSSize(width: width, height: window.frame.height)), display: true)
                }
                return
            }
            guard let window, let screen = window.screen?.visibleFrame, !window.inLiveResize,
                  Date().timeIntervalSince(openedAt) < 1,
                  let x = MainWindowSize.leftEdge(of: window.frame, before: before, on: screen) else { return }
            window.setFrameOrigin(NSPoint(x: x, y: window.frame.minY))
        }
    }
}

/// How much room the toolbar's items have beside the sidebar or the window's
/// own buttons. macOS never shrinks an item: it moves those that don't fit
/// behind a ">>" button, Stop included. So the names get shorter first, and
/// then some buttons show only their icon.
///
/// Only the items observe it. The page would be laid out again on every step
/// of a resize.
@MainActor
final class ToolbarRoom: ObservableObject {
    @Published private(set) var width = wide

    /// With this much every item has its full size, the microphone's name
    /// beside the recording chip included.
    nonisolated static let wide: CGFloat = 1000

    /// The page's left and right edge in the window. Without a sidebar the
    /// window's buttons and the sidebar's button come first.
    nonisolated static func room(from left: CGFloat, to right: CGFloat) -> CGFloat {
        min(wide, right - max(left + 12, 133))
    }

    func set(_ new: CGFloat) { if new != width { width = new } }

    // The numbers are what the other items take together, with an hour on the
    // clock and every warning showing.

    /// An open recording's folder and name.
    func breadcrumbWidth(isRecording: Bool) -> CGFloat {
        min(420, max(60, width - (isRecording ? 375 : 350)))
    }

    /// The name on the live page.
    var liveNameWidth: CGFloat { min(260, max(60, width - (hasShortLiveActions ? 325 : 483))) }
    var hasShortLiveActions: Bool { width < 620 }
    /// Beside the recording chip.
    var hasShortMicrophone: Bool { width < Self.wide }
}

/// macOS measures a toolbar item once and keeps that size, so after a resize
/// the items would stay cut off in a wide window, or behind ">>" in a narrow
/// one. This has them measured again when their room changes, and when a
/// recording starts or ends: the chip takes some of the name's room.
struct ToolbarItemsMeasurer: NSViewRepresentable {
    let isRecording: Bool
    @EnvironmentObject private var room: ToolbarRoom

    struct Measured: Equatable {
        let width: CGFloat
        let isRecording: Bool
    }
    final class Coordinator { var last: Measured? }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let now = Measured(width: room.width, isRecording: isRecording)
        guard context.coordinator.last != now else { return }
        context.coordinator.last = now
        // After the items themselves got the new width.
        DispatchQueue.main.async {
            for case let item? in view.window?.toolbar?.items.map(\.view) ?? [] {
                item.invalidateIntrinsicContentSize()
                item.layoutSubtreeIfNeeded()
            }
        }
    }
}
