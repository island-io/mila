import SwiftUI
import XCTest
@testable import Mila

/// VoiceOver's press opens a menu with Mila's own look, in a window and in its
/// toolbar. Runs on CI only, because the menus appear on screen.
@MainActor
final class MilaMenuTests: XCTestCase {
    private struct Page: View {
        var body: some View {
            menu("content").frame(width: 400, height: 150)
                .toolbar { ToolbarItem { menu("toolbar") } }
        }

        private func menu(_ id: String) -> some View {
            Menu { Button("One in \(id)") {} } label: { MilaIcon.more.menuLabel(size: 16) }
                .milaMenu(.milaIcon)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("More"))
                .accessibilityIdentifier(id)
        }
    }

    override func setUp() async throws { setAssistiveAppPresent(true) }
    override func tearDown() async throws { setAssistiveAppPresent(false) }

    private func setAssistiveAppPresent(_ present: Bool) {
        NSApplication.shared.accessibilitySetValue(present, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
    }

    private func find(_ id: String, in element: NSObject, depth: Int = 0) -> NSObject? {
        if (element as AnyObject).accessibilityIdentifier?() == id { return element }
        guard depth < 12, let children = (element as AnyObject).accessibilityChildren?() ?? nil else { return nil }
        return children.lazy.compactMap { $0 as? NSObject }
            .compactMap { self.find(id, in: $0, depth: depth + 1) }.first
    }

    func test_voiceovers_press_opens_menus_in_the_window_and_in_the_toolbar() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MILA_APP_CHURN_E2E"] == "1", "opens menus on screen")
        let window = NSWindow(contentRect: NSRect(x: 100, y: 300, width: 400, height: 150), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = NSHostingView(rootView: Page())
        page.sceneBridgingOptions = [.toolbars]
        window.contentView = page
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(1))

        var opened: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            opened += menu.items.map(\.title)
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { menu.cancelTracking() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for id in ["content", "toolbar"] {
            opened = []
            let menu = try XCTUnwrap(find(id, in: window), id)
            _ = (menu as AnyObject).accessibilityPerformPress?()
            let deadline = Date().addingTimeInterval(3)
            while opened.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertEqual(opened, ["One in \(id)"])
        }
    }
}
