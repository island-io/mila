import XCTest
@testable import Mila

/// `MilaAppDelegate.application(_:open:)` routes by document type. The
/// routing is a pure function so it can be pinned without AppKit.
final class MilaAppDelegateRoutingTests: XCTestCase {

    func test_partition_routes_by_extension_case_insensitively_and_drops_the_rest() {
        let config = URL(fileURLWithPath: "/tmp/team.milaconfig")
        let configUpper = URL(fileURLWithPath: "/tmp/TEAM.MILACONFIG")
        let share = URL(fileURLWithPath: "/tmp/Weekly sync.milashare")
        let other = URL(fileURLWithPath: "/tmp/notes.txt")
        let audio = URL(fileURLWithPath: "/tmp/memo.wav")

        let (configs, shares) = MilaAppDelegate.partition([config, share, other, configUpper, audio])
        XCTAssertEqual(configs, [config, configUpper])
        XCTAssertEqual(shares, [share])
    }

    func test_partition_of_nothing_relevant_is_empty() {
        let (configs, shares) = MilaAppDelegate.partition([URL(fileURLWithPath: "/tmp/x.zip")])
        XCTAssertTrue(configs.isEmpty)
        XCTAssertTrue(shares.isEmpty)
    }

    private final class Window: NSWindow {
        var shown = 0
        override func makeKeyAndOrderFront(_ sender: Any?) { shown += 1 }
    }

    /// The dialog is in the main window, and closing that only hides it.
    @MainActor
    func test_a_file_opened_while_the_window_is_closed_brings_the_window_back() async throws {
        let suite = "MilaAppDelegateRoutingTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = MenuBarWindowController(defaults: defaults, activate: {})
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled],
                            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        controller.attach(window: window)
        let delegate = MilaAppDelegate(menuBarWindow: controller)

        delegate.application(NSApp, open: [URL(fileURLWithPath: "/tmp/notes.txt")])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(window.shown, 0)
        delegate.application(NSApp, open: [URL(fileURLWithPath: "/tmp/team.milaconfig")])
        for _ in 0..<100 where window.shown == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(window.shown, 1)
        controller.detach(window: window)
    }
}
