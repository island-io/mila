import XCTest
import AppKit
import Combine
@testable import Mila

@MainActor
final class MenuBarWindowLifecycleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var presentations: [MenuBarFirstCloseNotice] = []
    private var pendingAcknowledgement: (() -> Void)?
    /// Calls to the injected activate, which stands in for
    /// `NSApp.activate(ignoringOtherApps:)`.
    private var activateCalls = 0

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "MenuBarWindowLifecycleTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        presentations = []
        pendingAcknowledgement = nil
        activateCalls = 0
    }

    override func tearDown() async throws {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    private func makeWindow(_ identifier: String = "Mila") -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier(identifier)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        return window
    }

    private func makeController(
        acknowledgeImmediately: Bool = true,
        status: MenuBarStatus = .ready
    ) -> MenuBarWindowController {
        let controller = MenuBarWindowController(
            defaults: defaults,
            presenter: { _, notice, completion in
                self.presentations.append(notice)
                if acknowledgeImmediately {
                    completion(true)
                } else {
                    self.pendingAcknowledgement = { completion(true) }
                }
            },
            activate: { self.activateCalls += 1 }
        )
        controller.statusProvider = { status }
        return controller
    }

    func test_close_hides_the_original_window_and_reopen_brings_it_back() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        XCTAssertTrue(window.isVisible)

        window.performClose(nil)

        XCTAssertFalse(window.isVisible, "X must hide, not destroy, the main window")
        XCTAssertEqual(presentations.count, 1)
        XCTAssertTrue(MenuBarFirstCloseStore(defaults: defaults).hasExplained)

        XCTAssertTrue(controller.restoreMainWindow())
        XCTAssertTrue(window.isVisible, "Open Mila must restore the SAME resident window")

        // A second close after the acknowledgement hides with no new sheet.
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(presentations.count, 1, "The explanation is once only")
    }

    func test_window_without_an_original_delegate_is_still_wrapped() {
        let controller = makeController()
        let window = makeWindow()
        XCTAssertNil(window.delegate)
        controller.attach(window: window)
        XCTAssertTrue(window.delegate is MenuBarWindowDelegateProxy,
                      "An absent original delegate must not be mistaken for an installed proxy")
        window.orderFront(nil)
        window.performClose(nil)
        XCTAssertEqual(presentations.count, 1)
        XCTAssertFalse(window.isVisible)
        controller.detach(window: window)
        XCTAssertNil(window.delegate)
    }

    func test_notice_is_once_per_injected_defaults_suite() {
        let first = makeController()
        let firstWindow = makeWindow()
        first.attach(window: firstWindow)
        firstWindow.orderFront(nil)
        firstWindow.performClose(nil)
        XCTAssertEqual(presentations.count, 1)
        first.detach(window: firstWindow)

        // Same suite: no second explanation.
        let sameSuite = makeController()
        let sameWindow = makeWindow()
        sameSuite.attach(window: sameWindow)
        sameWindow.orderFront(nil)
        sameWindow.performClose(nil)
        XCTAssertEqual(presentations.count, 1)
        sameSuite.detach(window: sameWindow)

        // A different test-owned suite has its own acknowledgement state.
        // `tearDown` removes only the suite in use at the end, so drop the
        // first one here.
        defaults.removePersistentDomain(forName: suiteName)
        suiteName = "MenuBarWindowLifecycleTests.other.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        let otherSuite = makeController()
        let otherWindow = makeWindow()
        otherSuite.attach(window: otherWindow)
        otherWindow.orderFront(nil)
        otherWindow.performClose(nil)
        XCTAssertEqual(presentations.count, 2)
    }

    func test_notice_copy_tracks_capture_state() {
        let controller = makeController(status: .paused)
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.performClose(nil)

        XCTAssertEqual(presentations.first?.title, "Mila keeps running")
        XCTAssertTrue(presentations.first?.message.contains("Your recording will stay paused.") == true)
        XCTAssertFalse(window.isVisible)
    }

    func test_repeated_close_while_notice_is_pending_is_guarded() {
        let controller = makeController(acknowledgeImmediately: false)
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)

        window.performClose(nil)
        window.performClose(nil)

        XCTAssertEqual(presentations.count, 1)
        XCTAssertTrue(window.isVisible, "The window stays up behind the sheet")

        pendingAcknowledgement?()
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(MenuBarFirstCloseStore(defaults: defaults).hasExplained)
    }

    func test_prompt_that_appears_behind_the_notice_keeps_the_window_up() {
        var blocking = false
        let controller = makeController(acknowledgeImmediately: false)
        controller.blockingStateProvider = { blocking }
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        defer { controller.detach(window: window) }

        window.performClose(nil)
        // e.g. a background transcription error queued behind the notice.
        blocking = true
        pendingAcknowledgement?()

        XCTAssertTrue(window.isVisible,
                      "Its reveal was a no-op behind the sheet; hiding now would bury it")
        XCTAssertTrue(MenuBarFirstCloseStore(defaults: defaults).hasExplained)

        // A prompt that was already up when the user closed does not stop it.
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
    }

    func test_settings_window_is_not_registered_and_closes_normally() {
        let controller = makeController()
        let main = makeWindow()
        controller.attach(window: main)
        main.orderFront(nil)

        let settings = makeWindow("com_apple_SwiftUI_Settings_window")
        settings.orderFront(nil)
        controller.attach(window: settings)
        XCTAssertTrue(controller.mainWindow === main,
                      "Only the first/main window may be resident")

        settings.performClose(nil)
        XCTAssertFalse(settings.isVisible)
        XCTAssertEqual(presentations.count, 0, "Settings close must never show the notice")
        XCTAssertTrue(main.isVisible, "Closing Settings must not hide the main window")
    }

    func test_quit_allows_close_without_explanation() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)

        controller.beginTermination()
        window.performClose(nil)

        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(presentations.count, 0, "Quit must not block on the background notice")
        XCTAssertFalse(MenuBarFirstCloseStore(defaults: defaults).hasExplained)
    }

    func test_quit_ignores_a_late_notice_acknowledgement() {
        let controller = makeController(acknowledgeImmediately: false)
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.performClose(nil)
        XCTAssertEqual(presentations.count, 1)

        controller.beginTermination()
        pendingAcknowledgement?()

        XCTAssertTrue(window.isVisible, "The notice must not hide the window during Quit")
        XCTAssertFalse(MenuBarFirstCloseStore(defaults: defaults).hasExplained)
    }

    func test_dismissing_the_native_sheet_without_continue_does_not_acknowledge() async throws {
        let completed = expectation(description: "The native sheet finished dismissing")
        let controller = MenuBarWindowController(
            defaults: defaults,
            presenter: { window, notice, completion in
                MenuBarWindowController.presentNativeNotice(window, notice) { acknowledged in
                    completion(acknowledged)
                    completed.fulfill()
                }
            },
            activate: {}
        )
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        defer {
            controller.detach(window: window)
            window.close()
        }
        window.performClose(nil)

        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: .abort)
        await fulfillment(of: [completed], timeout: 5)

        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(MenuBarFirstCloseStore(defaults: defaults).hasExplained)
    }

    func test_minimized_window_is_deminiaturized_by_restore() async {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.miniaturize(nil)
        let minimized = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in window.isMiniaturized }, object: window)
        await fulfillment(of: [minimized], timeout: 3)
        XCTAssertTrue(window.isMiniaturized)

        XCTAssertTrue(controller.restoreMainWindow())
        let restored = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !window.isMiniaturized && window.isVisible }, object: window)
        await fulfillment(of: [restored], timeout: 3)
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertTrue(window.isVisible)
    }

    func test_reveal_if_hidden_only_acts_when_not_usable() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)

        // Visible: no focus theft.
        controller.revealIfHidden(.activating)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(activateCalls, 0)

        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        controller.revealIfHidden(.activating)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(activateCalls, 1, "A prompt the user's action raised takes focus")
    }

    // MARK: - Revealing for an alert Mila raised on its own

    func test_background_alert_shows_a_hidden_window_without_activating() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)

        controller.revealIfHidden(.withoutFocus)
        XCTAssertTrue(window.isVisible, "The alert must be on screen")
        XCTAssertFalse(window.isKeyWindow, "Keystrokes stay with the app the user is in")
        XCTAssertEqual(activateCalls, 0, "No focus taken for an error Mila raised on its own")
        XCTAssertTrue(controller.isShownWithoutFocus)

        controller.revealIfHidden(.withoutFocus)
        XCTAssertEqual(activateCalls, 0)

        // Closing it again is an ordinary close.
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(controller.isShownWithoutFocus)
    }

    func test_background_alert_leaves_a_visible_window_alone() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)

        controller.revealIfHidden(.withoutFocus)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(controller.isShownWithoutFocus)
        XCTAssertEqual(activateCalls, 0)
    }

    func test_background_alert_brings_back_a_minimized_window_without_activating() async {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.miniaturize(nil)
        await waitUntil { window.isMiniaturized }

        controller.revealIfHidden(.withoutFocus)
        await waitUntil { !window.isMiniaturized && window.isVisible }
        XCTAssertEqual(activateCalls, 0)
        XCTAssertTrue(controller.isShownWithoutFocus)
    }

    func test_prompt_after_a_background_alert_still_takes_focus() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.performClose(nil)
        controller.revealIfHidden(.withoutFocus)
        XCTAssertEqual(activateCalls, 0)

        // Visible, but not yet the user's: a prompt that follows their
        // action (a refused menu Start) must still reach them.
        controller.revealIfHidden(.activating)
        XCTAssertEqual(activateCalls, 1)
        XCTAssertFalse(controller.isShownWithoutFocus)

        // From here it is an ordinary visible window again.
        controller.revealIfHidden(.activating)
        XCTAssertEqual(activateCalls, 1)
    }

    func test_open_mila_after_a_background_alert_activates_as_usual() {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.performClose(nil)
        controller.revealIfHidden(.withoutFocus)

        XCTAssertTrue(controller.restoreMainWindow())
        XCTAssertEqual(activateCalls, 1)
        XCTAssertFalse(controller.isShownWithoutFocus)
    }

    func test_window_becoming_key_makes_it_the_users_again() async {
        let controller = makeController()
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        window.performClose(nil)
        controller.revealIfHidden(.withoutFocus)

        // The user clicked into it.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await waitUntil { !controller.isShownWithoutFocus }
        controller.revealIfHidden(.activating)
        XCTAssertEqual(activateCalls, 0, "A visible window the user is in is left alone")
    }

    func test_dock_reopen_restores_the_resident_window_and_last_close_does_not_quit() {
        // A no-op activate, as everywhere else here: the real one would pull
        // the test host in front of whatever the developer is doing.
        let delegate = MilaAppDelegate(menuBarWindow: makeController())
        let window = makeWindow()
        delegate.menuBarWindow.attach(window: window)
        window.orderFront(nil)
        window.orderOut(nil)
        XCTAssertFalse(window.isVisible)

        let shouldUseDefaultReopen = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        XCTAssertFalse(shouldUseDefaultReopen, "AppKit must not handle reopening after the resident window was restored")
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(delegate.menuBarWindow.mainWindow === window)
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp),
                       "The app must stay alive after the last window is hidden/closed")
    }

    func test_dock_reopen_uses_default_behavior_without_a_resident_window() {
        let delegate = MilaAppDelegate()
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
    }

    // MARK: - Closing a full-screen window

    func test_full_screen_close_leaves_full_screen_before_hiding() {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 1)
        XCTAssertTrue(window.isVisible, "Ordering out a full-screen window strands an empty Space")

        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 1, "A second close during the exit must not toggle back in")

        post(NSWindow.willExitFullScreenNotification, window)
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(controller.isHidingAfterFullScreen)
    }

    func test_close_while_entering_full_screen_leaves_once_the_entry_finishes() async {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        post(NSWindow.willEnterFullScreenNotification, window)
        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 0, "AppKit drops a toggle sent while the window is still entering")

        post(NSWindow.didEnterFullScreenNotification, window)
        XCTAssertEqual(fake.toggles, 0, "Nor one sent from inside its entry notification")
        await waitUntil { fake.toggles == 1 }
        XCTAssertTrue(window.isVisible)

        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(window.isVisible)
    }

    func test_reopen_right_after_the_entry_cancels_the_deferred_exit() async {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        post(NSWindow.willEnterFullScreenNotification, window)
        window.performClose(nil)
        post(NSWindow.didEnterFullScreenNotification, window)
        XCTAssertTrue(controller.restoreMainWindow())

        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fake.toggles, 0, "Reopened: it must stay in full screen")
        XCTAssertFalse(controller.isHidingAfterFullScreen)
        XCTAssertTrue(window.isVisible)
    }

    func test_exit_started_before_the_deferred_toggle_is_not_turned_around() async {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        post(NSWindow.willEnterFullScreenNotification, window)
        window.performClose(nil)
        post(NSWindow.didEnterFullScreenNotification, window)
        // Esc in the same turn.
        post(NSWindow.willExitFullScreenNotification, window)

        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fake.toggles, 0)
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(window.isVisible, "That exit still finishes the close")
    }

    func test_dropped_exit_after_the_entry_is_settled_and_the_next_close_retries() async {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake, timeout: 0.05)
        defer { controller.detach(window: window) }

        post(NSWindow.willEnterFullScreenNotification, window)
        window.performClose(nil)
        post(NSWindow.didEnterFullScreenNotification, window)
        await waitUntil { fake.toggles == 1 }

        // AppKit dropped that toggle too, and nothing reports back.
        await waitUntil { !controller.isHidingAfterFullScreen }
        XCTAssertTrue(window.isVisible, "Still full screen: leave it up rather than strand it")

        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 2, "The next close must retry")
    }

    func test_failed_entry_hides_the_window_it_left_windowed() throws {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        post(NSWindow.willEnterFullScreenNotification, window)
        window.performClose(nil)
        fake.isFullScreen = false
        try XCTUnwrap(window.delegate as? MenuBarWindowDelegateProxy)
            .windowDidFailToEnterFullScreen(window)

        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(controller.isHidingAfterFullScreen)
    }

    func test_failed_exit_keeps_the_window_and_a_later_exit_does_not_hide_it() throws {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 1)
        try XCTUnwrap(window.delegate as? MenuBarWindowDelegateProxy)
            .windowDidFailToExitFullScreen(window)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(controller.isHidingAfterFullScreen)

        // The user leaves full screen later with the green button: the window
        // must not vanish on them.
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertTrue(window.isVisible)

        // And the next close is not swallowed by a stale wait.
        fake.isFullScreen = true
        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 2)
    }

    func test_an_exit_that_never_reports_back_is_settled_by_the_deadline() async {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake, timeout: 0.05)
        defer { controller.detach(window: window) }

        // The toggle is dropped and no notification ever comes.
        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 1)
        await waitUntil { !controller.isHidingAfterFullScreen }
        XCTAssertTrue(window.isVisible, "Still full screen: leave it up rather than strand it")

        window.performClose(nil)
        XCTAssertEqual(fake.toggles, 2, "The next close must retry")

        // This time the window did leave full screen, unreported: hide it.
        fake.isFullScreen = false
        await waitUntil { !controller.isHidingAfterFullScreen }
        XCTAssertFalse(window.isVisible)
    }

    func test_prompt_that_appears_during_the_exit_keeps_the_window_up() {
        let fake = FakeFullScreen()
        var blocking = false
        let (controller, window) = makeFullScreenController(fake, blocking: { blocking })
        defer { controller.detach(window: window) }

        window.performClose(nil)
        // e.g. the rename sheet: its reveal was a no-op, the window was visible.
        blocking = true
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertTrue(window.isVisible, "Hiding now would bury the prompt that just appeared")

        // A prompt that was already up when the user closed does not stop it.
        fake.isFullScreen = true
        window.performClose(nil)
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(window.isVisible)
    }

    func test_every_hide_posts_did_hide_and_a_window_kept_up_does_not() {
        let fake = FakeFullScreen()
        var blocking = false
        let (controller, window) = makeFullScreenController(fake, blocking: { blocking })
        defer { controller.detach(window: window) }
        // What RecordingDetailView pauses its player on: hiding keeps the
        // views alive, so their onDisappear never runs.
        var hides = 0
        let subscription = NotificationCenter.default
            .publisher(for: MenuBarWindowController.didHideMainWindow, object: window)
            .sink { _ in hides += 1 }
        defer { subscription.cancel() }

        // Full screen: posted once the exit has ordered the window out.
        window.performClose(nil)
        XCTAssertEqual(hides, 0, "Nothing is hidden until the exit finishes")
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(hides, 1)

        // Windowed: posted straight away.
        XCTAssertTrue(controller.restoreMainWindow())
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(hides, 2)

        // A window kept up for a new prompt is not hidden, so nothing pauses.
        XCTAssertTrue(controller.restoreMainWindow())
        fake.isFullScreen = true
        window.performClose(nil)
        blocking = true
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(hides, 2)
    }

    func test_reopen_during_the_exit_keeps_the_window() {
        let fake = FakeFullScreen()
        let (controller, window) = makeFullScreenController(fake)
        defer { controller.detach(window: window) }

        window.performClose(nil)
        XCTAssertTrue(controller.restoreMainWindow())
        fake.isFullScreen = false
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertTrue(window.isVisible)
    }

    @MainActor
    private final class FakeFullScreen {
        var isFullScreen = true
        var toggles = 0

        var ops: MenuBarWindowController.FullScreenOps {
            MenuBarWindowController.FullScreenOps(
                isFullScreen: { _ in self.isFullScreen },
                toggle: { _ in self.toggles += 1 }
            )
        }
    }

    /// A controller past the first-close notice, with its window on screen.
    private func makeFullScreenController(
        _ fake: FakeFullScreen,
        timeout: TimeInterval = 60,
        blocking: @escaping @MainActor () -> Bool = { false }
    ) -> (MenuBarWindowController, NSWindow) {
        MenuBarFirstCloseStore(defaults: defaults).markExplained()
        let controller = MenuBarWindowController(
            defaults: defaults,
            presenter: { _, notice, completion in
                self.presentations.append(notice)
                completion(true)
            },
            activate: {},
            fullScreen: fake.ops,
            fullScreenTimeout: timeout
        )
        controller.blockingStateProvider = blocking
        let window = makeWindow()
        controller.attach(window: window)
        window.orderFront(nil)
        return (controller, window)
    }

    private func post(_ name: Notification.Name, _ window: NSWindow) {
        NotificationCenter.default.post(name: name, object: window)
    }

    /// Polls on the main actor, where the controller's deadline also runs.
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Condition not met within \(timeout)s") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func test_swiftui_original_delegate_still_receives_optional_callbacks() {
        final class OriginalDelegate: NSObject, NSWindowDelegate {
            var becameKey = 0
            func windowDidBecomeKey(_ notification: Notification) { becameKey += 1 }
        }
        let original = OriginalDelegate()
        let controller = makeController()
        let window = makeWindow()
        window.delegate = original

        controller.attach(window: window)
        guard let proxy = window.delegate as? MenuBarWindowDelegateProxy else {
            return XCTFail("The main window must be wrapped by the forwarding proxy")
        }
        XCTAssertFalse((window.delegate as AnyObject?) === original)

        let delegate: NSWindowDelegate = proxy
        delegate.windowDidBecomeKey?(Notification(name: NSWindow.didBecomeKeyNotification,
                                                  object: window))
        XCTAssertEqual(original.becameKey, 1,
                       "SwiftUI's optional delegate behaviour must be forwarded, not replaced")

        controller.detach(window: window)
        XCTAssertTrue((window.delegate as AnyObject?) === original,
                      "Dismantling must restore the original delegate")
        XCTAssertNil(controller.mainWindow)
    }
}
