import AppKit
import SwiftUI
import XCTest
@testable import Mila

/// Right-clicking the AI overview must open Mila's menu, not the standard
/// macOS text menu.
///
/// `.textSelection(.enabled)` puts an AppKit text view over the glyphs, and
/// that view answers a right-click with its own Cut / Copy / Font menu, so a
/// `.contextMenu` on the same `Text` is never consulted there. These tests ask
/// AppKit the question a click asks: which view is hit, and what menu does it
/// offer. No menu is opened and the window stays off screen.
@MainActor
final class SummaryContextMenuTests: XCTestCase {

    private let summary = "The team agreed to ship next week and Dana owns the deck."

    func test_right_click_on_the_summary_text_opens_the_summary_menu() {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en",
                                            onRegenerateSummary: {},
                                            showsBlockCopyButtons: false,
                                            onSetSummaryLanguage: { _ in }))
        let titles = menuTitles(in: window, at: summaryPoint, .rightMouseDown)
        XCTAssertEqual(titles?.filter { !$0.isEmpty },
                       ["Copy summary", "Regenerate summary", "Summary language"])
    }

    /// The text rarely fills its line; the empty rest of the row is part of
    /// the summary to anyone aiming at it.
    func test_right_click_beside_the_summary_text_opens_the_summary_menu() {
        let window = host(AIOverviewSection(summary: "Short.", items: [], recordingLanguage: "en",
                                            showsBlockCopyButtons: false))
        XCTAssertEqual(menuTitles(in: window, at: NSPoint(x: 500, y: summaryPoint.y), .rightMouseDown),
                       ["Copy summary"])
    }

    /// A control-click arrives as an ordinary `mouseDown`, so offering a menu
    /// is not enough: the view that takes the click has to open it. This one
    /// hands the click over and waits for the menu to start tracking.
    func test_control_click_on_the_summary_text_opens_the_summary_menu() throws {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en",
                                            showsBlockCopyButtons: false))
        let hit = hitView(in: window, at: summaryPoint, .leftMouseDown, modifiers: .control)
        let view = try XCTUnwrap(hit.view)
        let event = try XCTUnwrap(hit.event)

        var opened: [[String]] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                guard let menu = note.object as? NSMenu else { return }
                opened.append(menu.items.map(\.title))
                // Tracking blocks this thread until the menu closes, so close
                // it from a timer that runs in the tracking run loop mode.
                let close = Timer(timeInterval: 0.05, repeats: false) { _ in menu.cancelTracking() }
                RunLoop.main.add(close, forMode: .eventTracking)
            }
        defer { NotificationCenter.default.removeObserver(observer) }
        view.mouseDown(with: event)

        XCTAssertEqual(opened, [["Copy summary"]])
    }

    func test_right_click_on_the_action_items_opens_their_menu() {
        let item = ActionItem(id: "a", text: "Send the deck to the whole team", speaker: nil,
                              timestampSeconds: 0, source: .llmInferred, addedAt: Date())
        let window = host(AIOverviewSection(summary: nil, items: [item], recordingLanguage: "en",
                                            showsBlockCopyButtons: false))
        XCTAssertEqual(menuTitles(in: window, at: summaryPoint, .rightMouseDown), ["Copy"])
    }

    /// Taking over right-clicks must not cost drag-selection: a plain click
    /// has to reach the same view it reaches without the menu.
    func test_a_plain_click_still_reaches_the_selectable_text() throws {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en",
                                            showsBlockCopyButtons: false))
        let plain = host(Text(summary).font(.callout).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 20))
        let expected = try XCTUnwrap(hitView(in: plain, at: summaryPoint, .leftMouseDown).view)
        let actual = try XCTUnwrap(hitView(in: window, at: summaryPoint, .leftMouseDown).view)
        try XCTSkipIf(expected is NSHostingView<AnyView>,
                      "this macOS draws selectable text without a view of its own")
        XCTAssertTrue(type(of: actual) == type(of: expected),
                      "a click landed on \(type(of: actual)), not \(type(of: expected))")
    }

    // MARK: - Harness

    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
    }

    /// A point on the first text line: below the "Summary" / "Action items"
    /// header, near the leading edge. Bottom-left origin, 200 pt tall window.
    private let summaryPoint = NSPoint(x: 60, y: 200 - 28)

    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AnyView(
            view.frame(width: 600, height: 200, alignment: .topLeading)))
        window.orderBack(nil)
        windows.append(window)
        // The text's own AppKit view is attached a turn after layout.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return window
    }

    /// Hit-test the way a real click does: with the click as the app's
    /// current event, which is what an event-dependent `hitTest` reads.
    private func hitView(in window: NSWindow, at point: NSPoint, _ type: NSEvent.EventType,
                         modifiers: NSEvent.ModifierFlags = []) -> (view: NSView?, event: NSEvent?) {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1) else {
            return (nil, nil)
        }
        NSApp.postEvent(event, atStart: true)
        let mask: NSEvent.EventTypeMask = type == .rightMouseDown ? .rightMouseDown : .leftMouseDown
        _ = NSApp.nextEvent(matching: mask, until: Date().addingTimeInterval(1),
                            inMode: .default, dequeue: true)
        return (window.contentView?.hitTest(point), event)
    }

    private func menuTitles(in window: NSWindow, at point: NSPoint, _ type: NSEvent.EventType,
                            modifiers: NSEvent.ModifierFlags = []) -> [String]? {
        let hit = hitView(in: window, at: point, type, modifiers: modifiers)
        guard let event = hit.event else { return nil }
        var view = hit.view
        while let current = view {
            if let menu = current.menu(for: event) { return menu.items.map(\.title) }
            view = current.superview
        }
        return nil
    }
}
