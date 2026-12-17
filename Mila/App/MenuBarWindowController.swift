import AppKit

/// Resident controller for Mila's main window. The user-facing close button
/// hides the window with `orderOut` instead of destroying it, so the
/// ContentView's view-lifetime state (meeting detection, warm model, the
/// recording UI) survives while capture continues.
///
/// The window is held weakly; the controller never owns it. SwiftUI's
/// original `NSWindowDelegate` is preserved by a forwarding proxy, not
/// replaced wholesale, and is restored if registration is dismantled.
@MainActor
final class MenuBarWindowController: NSObject {
    typealias FirstClosePresenter = @MainActor (
        _ window: NSWindow,
        _ notice: MenuBarFirstCloseNotice,
        _ completion: @escaping @MainActor (Bool) -> Void
    ) -> Void

    /// AppKit's full-screen calls, behind a seam so the hide-after-exit
    /// sequencing can be tested without taking over a real Space.
    struct FullScreenOps {
        var isFullScreen: @MainActor (NSWindow) -> Bool
        var toggle: @MainActor (NSWindow) -> Void

        static let live = FullScreenOps(
            isFullScreen: { $0.styleMask.contains(.fullScreen) },
            toggle: { $0.toggleFullScreen(nil) }
        )
    }

    /// Posted (object: the window) once a close has ordered the main window
    /// out. Hiding keeps its views alive, so their `onDisappear` never runs:
    /// anything that relies on it to stop audible or continuous work —
    /// `RecordingDetailView`'s playback — has to stop on this instead.
    static let didHideMainWindow = Notification.Name("MenuBarWindowController.didHideMainWindow")

    /// What a close of a full-screen window is waiting for before it hides.
    private enum PendingHide { case enteredFullScreen, exitedFullScreen }
    private enum FullScreenTransition { case entering, exiting }

    private let defaults: UserDefaults
    private let presenter: FirstClosePresenter
    private let activate: @MainActor () -> Void
    private let fullScreen: FullScreenOps
    private let fullScreenTimeout: TimeInterval

    private(set) weak var mainWindow: NSWindow?
    private var proxy: MenuBarWindowDelegateProxy?
    private var notificationTokens: [NSObjectProtocol] = []
    private var noticeInFlight = false
    private var isTerminating = false
    /// A full-screen transition AppKit has announced and not yet finished.
    /// `.fullScreen` is already in the style mask while it ENTERS, and a
    /// toggle sent then is dropped, so the style mask alone can't say
    /// whether a toggle will do anything.
    private var fullScreenTransition: FullScreenTransition?
    /// Set while a close waits on full screen before ordering the window out
    /// (see `hide(_:blockingAtClose:)`). Cleared on every outcome: the exit,
    /// a failed transition, the deadline, a reopen, or detaching.
    private var pendingHide: PendingHide?
    /// The blocking-UI state when the close was requested, kept for a close
    /// waiting on full screen (see `hide(_:blockingAtClose:)`).
    private var blockingAtClose = false
    private var pendingHideDeadline: Task<Void, Never>?
    /// The exit a close during the full-screen entry sends once the entry
    /// has finished (see `fullScreenTransitionChanged`).
    private var deferredExit: Task<Void, Never>?
    /// Testable read-only view of `pendingHide`.
    var isHidingAfterFullScreen: Bool { pendingHide != nil }
    /// True while a background alert has the window on screen without
    /// focus (`revealIfHidden(.withoutFocus)`). Cleared once the window is
    /// the user's again: it becomes key, is restored, or is hidden.
    private(set) var isShownWithoutFocus = false

    /// Supplies the state-aware copy for the first-close explanation. Wired
    /// by the app delegate to the menu model; weak to avoid a cycle.
    var statusProvider: (@MainActor () -> MenuBarStatus)?
    /// The menu's blocking-UI check (`MilaAppDelegate.hasBlockingUIState`).
    /// A prompt that appears while a close is still leaving full screen must
    /// not be hidden with the window.
    var blockingStateProvider: (@MainActor () -> Bool)?

    init(defaults: UserDefaults = .standard,
         presenter: FirstClosePresenter? = nil,
         activate: @escaping @MainActor () -> Void = {
             NSApp.activate(ignoringOtherApps: true)
         },
         fullScreen: FullScreenOps = .live,
         fullScreenTimeout: TimeInterval = 3) {
        self.defaults = defaults
        self.presenter = presenter ?? Self.presentNativeNotice
        self.activate = activate
        self.fullScreen = fullScreen
        self.fullScreenTimeout = fullScreenTimeout
        super.init()
    }

    /// Register the first (main) window only. A later window — Settings, a
    /// panel, or a secondary WindowGroup window — is left alone.
    func attach(window: NSWindow) {
        guard !isTerminating else { return }
        if let existing = mainWindow {
            if existing === window {
                reassertDelegate(on: window)
            }
            return
        }
        mainWindow = window
        installDelegate(on: window)
        observeDelegateReplacement(on: window)
        observeFullScreenTransitions(on: window)
        // SwiftUI can still be configuring the window on the first
        // `viewDidMoveToWindow`; re-check after this runloop turn too, so a
        // delegate installed later is wrapped rather than silently replacing
        // the close interception.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            self.reassertDelegate(on: window)
        }
    }

    /// Stop forwarding and put SwiftUI's original delegate back if it is
    /// still the one we wrapped.
    func detach(window: NSWindow) {
        guard window === mainWindow else { return }
        if (window.delegate as AnyObject?) === proxy {
            window.delegate = proxy?.original
        }
        removeObservers()
        clearPendingHide()
        fullScreenTransition = nil
        isShownWithoutFocus = false
        proxy = nil
        mainWindow = nil
        noticeInFlight = false
    }

    /// Quit must be allowed to close the window without the background
    /// explanation or the close interception.
    func beginTermination() {
        isTerminating = true
    }

    /// Bring the resident window forward without creating a new one. A
    /// minimized window is deminiaturized first, then made key and front.
    @discardableResult
    func restoreMainWindow() -> Bool {
        guard let window = mainWindow else { return false }
        // Reopened while a close was still waiting on full screen: keep it up.
        clearPendingHide()
        isShownWithoutFocus = false
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        activate()
        return true
    }

    /// Bring the window back for blocking UI that came up while it was not
    /// usable (hidden or minimized). A window the user can already see is
    /// left alone, so nothing takes focus from a window they are using.
    ///
    /// - `.activating` restores it as Open Mila does: key, in front, Mila
    ///   active. It is for a prompt that follows the user's own action (a
    ///   refused menu Start, the rename sheet after a Stop, an import): they
    ///   are already dealing with Mila. A window a background alert put up
    ///   without focus still counts as not usable here, so a prompt that
    ///   comes after the alert gets the focus it needs.
    /// - `.withoutFocus` orders it in front of other apps' windows
    ///   (`orderFrontRegardless`) without activating Mila or making it key.
    ///   It is for an alert Mila raised on its own, typically mid-recording
    ///   with the user in a call: the alert is visible and keystrokes keep
    ///   going to the app they are in. Clicking the window, the Dock icon or
    ///   Open Mila then activates Mila as usual.
    func revealIfHidden(_ mode: MenuBarRevealMode) {
        guard let window = mainWindow else { return }
        let hidden = !window.isVisible || window.isMiniaturized
        switch mode {
        case .activating:
            guard hidden || isShownWithoutFocus else { return }
            restoreMainWindow()
        case .withoutFocus:
            guard hidden else { return }
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.orderFrontRegardless()
            isShownWithoutFocus = true
        }
    }

    // MARK: - Close interception

    func handleShouldClose(_ window: NSWindow) -> Bool {
        guard window === mainWindow else { return true }
        guard !isTerminating else { return true }
        // A repeated close while the explanation is up is a no-op.
        guard !noticeInFlight else { return false }

        // Taken now, not when the window is finally ordered out: a prompt
        // that comes up after this point must keep the window on screen.
        let blockingAtClose = blockingStateProvider?() ?? false
        let store = MenuBarFirstCloseStore(defaults: defaults)
        if store.hasExplained {
            hide(window, blockingAtClose: blockingAtClose)
            return false
        }

        noticeInFlight = true
        let status = statusProvider?() ?? .ready
        presenter(window, MenuBarFirstCloseNotice.forStatus(status)) { [weak self, weak window] acknowledged in
            guard let self else { return }
            self.noticeInFlight = false
            guard acknowledged, !self.isTerminating, let window else { return }
            // Persist only after acknowledgement, then hide. The recording,
            // if any, has been running behind the sheet the whole time.
            store.markExplained()
            self.hide(window, blockingAtClose: blockingAtClose)
        }
        return false
    }

    /// Both close paths come through here: a plain close, and the
    /// first-close notice's Continue, which can come long after the close.
    ///
    /// Neither may hide a prompt that came up after the close was requested
    /// (an error alert queued behind the notice, the rename sheet during a
    /// full-screen exit). Its reveal was a no-op while the window still
    /// counted as visible, and the reveal fires only on that edge, so
    /// hiding the window now would bury it until Mila is reopened.
    ///
    /// `orderOut` on a full-screen window leaves its Space behind, empty and
    /// black, so a full-screen window leaves full screen first and is
    /// ordered out once AppKit reports the exit.
    private func hide(_ window: NSWindow, blockingAtClose: Bool) {
        // A close already waiting on full screen will hide the window.
        guard pendingHide == nil else { return }
        guard fullScreenTransition != nil || fullScreen.isFullScreen(window) else {
            if !promptAppeared(since: blockingAtClose) {
                orderOut(window)
            }
            return
        }
        self.blockingAtClose = blockingAtClose
        switch fullScreenTransition {
        case .entering:
            // A toggle now would be dropped: leave once the entry finishes.
            pendingHide = .enteredFullScreen
        case .exiting:
            // Already leaving (green button, Esc): wait for that exit.
            pendingHide = .exitedFullScreen
        case nil:
            pendingHide = .exitedFullScreen
            fullScreen.toggle(window)
        }
        armPendingHideDeadline(for: window)
    }

    private func observeFullScreenTransitions(on window: NSWindow) {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.willEnterFullScreenNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ]
        for name in names {
            // Handled synchronously (queue: .main), so a close in the same
            // runloop turn already sees the transition.
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] note in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.fullScreenTransitionChanged(note.name, window: window)
                }
            }
            notificationTokens.append(token)
        }
    }

    private func fullScreenTransitionChanged(_ name: Notification.Name, window: NSWindow) {
        guard window === mainWindow else { return }
        switch name {
        case NSWindow.willEnterFullScreenNotification:
            fullScreenTransition = .entering
        case NSWindow.willExitFullScreenNotification:
            fullScreenTransition = .exiting
        case NSWindow.didEnterFullScreenNotification:
            fullScreenTransition = nil
            if pendingHide == .enteredFullScreen {
                pendingHide = .exitedFullScreen
                armPendingHideDeadline(for: window)
                // Not from in here: AppKit posts this while it is still
                // finishing the entry, and a toggle sent from inside it can
                // be dropped, leaving the close to the deadline (which keeps
                // the window in full screen). Send it on the next turn.
                deferredExit?.cancel()
                deferredExit = Task { @MainActor [weak self, weak window] in
                    guard !Task.isCancelled, let self, let window else { return }
                    self.deferredExit = nil
                    self.leaveFullScreenForPendingHide(window)
                }
            }
        case NSWindow.didExitFullScreenNotification:
            fullScreenTransition = nil
            if pendingHide == .exitedFullScreen {
                finishPendingHide(window)
            }
        default:
            break
        }
    }

    /// The deferred half of a close during the full-screen entry. A reopen
    /// or detach in between has cancelled it (`clearPendingHide`). An exit
    /// the user started meanwhile (Esc, the green button) reports back on
    /// its own, and a toggle now would be dropped or turn it around.
    private func leaveFullScreenForPendingHide(_ window: NSWindow) {
        guard window === mainWindow, pendingHide == .exitedFullScreen,
              fullScreenTransition == nil else { return }
        if fullScreen.isFullScreen(window) {
            fullScreen.toggle(window)
        } else {
            finishPendingHide(window)
        }
    }

    /// `windowDidFailToEnterFullScreen` / `windowDidFailToExitFullScreen`,
    /// which AppKit sends only to the delegate (the proxy forwards them).
    func fullScreenTransitionFailed(_ window: NSWindow) {
        guard window === mainWindow else { return }
        fullScreenTransition = nil
        settlePendingHide(window)
    }

    /// The transition a close was waiting on failed or never reported back.
    /// Hide if the window did get out of full screen; otherwise leave it up
    /// rather than strand it in a black Space, and let the next close retry.
    private func settlePendingHide(_ window: NSWindow) {
        guard pendingHide != nil else { return }
        if fullScreen.isFullScreen(window) {
            clearPendingHide()
        } else {
            finishPendingHide(window)
        }
    }

    private func finishPendingHide(_ window: NSWindow) {
        let keepUp = promptAppeared(since: blockingAtClose)
        clearPendingHide()
        guard !isTerminating, !keepUp else { return }
        orderOut(window)
    }

    private func orderOut(_ window: NSWindow) {
        window.orderOut(nil)
        isShownWithoutFocus = false
        NotificationCenter.default.post(name: Self.didHideMainWindow, object: window)
    }

    /// True when blocking UI came up after the close was requested (see
    /// `hide(_:blockingAtClose:)`). A prompt that was already showing does
    /// not stop the close: the user closed the window over it.
    private func promptAppeared(since blockingAtClose: Bool) -> Bool {
        !blockingAtClose && (blockingStateProvider?() ?? false)
    }

    private func armPendingHideDeadline(for window: NSWindow) {
        pendingHideDeadline?.cancel()
        let timeout = UInt64(fullScreenTimeout * 1_000_000_000)
        pendingHideDeadline = Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(nanoseconds: timeout)
            guard !Task.isCancelled, let self else { return }
            guard let window else { self.clearPendingHide(); return }
            // A transition that never reported its end must not make every
            // later close wait on it too.
            self.fullScreenTransition = nil
            self.settlePendingHide(window)
        }
    }

    private func clearPendingHide() {
        pendingHide = nil
        blockingAtClose = false
        pendingHideDeadline?.cancel()
        pendingHideDeadline = nil
        deferredExit?.cancel()
        deferredExit = nil
    }

    // MARK: - Delegate forwarding

    private func installDelegate(on window: NSWindow) {
        if let proxy, (window.delegate as AnyObject?) === proxy { return }
        let forwarding = proxy ?? MenuBarWindowDelegateProxy(controller: self)
        forwarding.original = window.delegate
        proxy = forwarding
        window.delegate = forwarding
    }

    /// SwiftUI can reapply its own delegate. Re-wrap whatever it installed
    /// (rather than discarding it) when the window becomes key/main again.
    private func reassertDelegate(on window: NSWindow) {
        guard !isTerminating, window === mainWindow else { return }
        if let proxy, (window.delegate as AnyObject?) === proxy { return }
        installDelegate(on: window)
    }

    private func observeDelegateReplacement(on window: NSWindow) {
        removeObservers()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
            let becameKey = name == NSWindow.didBecomeKeyNotification
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self, let window else { return }
                    // Key means Mila is active with this window in front:
                    // it is the user's again.
                    if becameKey { self.isShownWithoutFocus = false }
                    self.reassertDelegate(on: window)
                }
            }
            notificationTokens.append(token)
        }
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for token in notificationTokens { center.removeObserver(token) }
        notificationTokens.removeAll()
    }

    static func presentNativeNotice(
        _ window: NSWindow,
        _ notice: MenuBarFirstCloseNotice,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = notice.title
        alert.informativeText = notice.message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Continue")
        alert.beginSheetModal(for: window) { response in
            let acknowledged = response == .alertFirstButtonReturn
            Task { @MainActor in completion(acknowledged) }
        }
    }
}

/// A transparent forwarding delegate. It intercepts only the user close; every
/// other optional `NSWindowDelegate` method is forwarded to the delegate
/// SwiftUI installed, so its behaviour is preserved rather than replaced.
@MainActor
final class MenuBarWindowDelegateProxy: NSObject, NSWindowDelegate {
    weak var controller: MenuBarWindowController?

    /// Strong on purpose: `NSWindow.delegate` is a weak reference, and this
    /// proxy is the object the window now points at. The original delegate
    /// cannot own the proxy or the window, so this is not a cycle.
    var original: (any NSWindowDelegate)?

    init(controller: MenuBarWindowController) {
        self.controller = controller
        super.init()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Preserve SwiftUI's own answer when it has one (it can veto a close
        // for state it owns); interception only decides what happens after
        // the close is allowed.
        if let original,
           original.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))),
           original.windowShouldClose?(sender) == false {
            return false
        }
        return controller?.handleShouldClose(sender) ?? true
    }

    // Delegate-only (no notification exists), so the proxy forwards them to
    // the original delegate itself and then tells the controller.
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        original?.windowDidFailToEnterFullScreen?(window)
        controller?.fullScreenTransitionFailed(window)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        original?.windowDidFailToExitFullScreen?(window)
        controller?.fullScreenTransitionFailed(window)
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return original?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original, original.responds(to: aSelector) {
            return original
        }
        return super.forwardingTarget(for: aSelector)
    }
}
