import AppKit
import SwiftUI
import XCTest
@testable import Mila

/// Right-clicking the AI overview must open Mila's menu, not the standard
/// macOS text menu.
///
/// `.textSelection(.enabled)` puts an AppKit text view over the glyphs, and
/// that view answers a right-click with its own Cut / Copy / Font menu, so a
/// `.contextMenu` on the same `Text` is never consulted there.
///
/// In CI (`MILA_MENU_E2E=1`) the tests hand a click to the view it hits and
/// read the menu that opens. On a developer's Mac that would take over the
/// mouse, so there they only ask the hit view, and the views above it, which
/// menu they offer. That is weaker: up to macOS 26 the text is an
/// `NSTextField`, which opens its menu without being asked for it this way, so
/// only the CI form sees the bug there.
@MainActor
final class SummaryContextMenuTests: XCTestCase {

    private let summary = "The team agreed to ship next week and Dana owns the deck."

    func test_right_click_on_the_summary_text_opens_the_summary_menu() {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en",
                                            onRegenerateSummary: {},
                                            onSetSummaryLanguage: { _ in }))
        let titles = menuTitles(in: window, at: summaryPoint, .rightMouseDown)
        XCTAssertEqual(titles?.filter { !$0.isEmpty },
                       ["Copy summary", "Regenerate summary", "Summary language"])
    }

    /// Picking a language starts a new summary. All gray, the menu looked broken.
    func test_another_language_can_be_picked_while_a_summary_is_written() throws {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en",
                                            onRegenerateSummary: {}, isSummarizing: true, summaryLanguage: .english,
                                            onSetSummaryLanguage: { _ in }))
        // Below "Writing the summary in English".
        let menu = try XCTUnwrap(menu(in: window, at: NSPoint(x: 60, y: 200 - 42), .rightMouseDown))
        menu.update()
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["Copy summary", "Writing the summary\u{2026}", "Summary language"])
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.isEnabled), [true, false, true])
    }

    /// The text rarely fills its line; the empty rest of the row is part of
    /// the summary to anyone aiming at it.
    func test_right_click_beside_the_summary_text_opens_the_summary_menu() {
        let window = host(AIOverviewSection(summary: "Short.", items: [], recordingLanguage: "en"))
        XCTAssertEqual(menuTitles(in: window, at: NSPoint(x: 500, y: summaryPoint.y), .rightMouseDown),
                       ["Copy summary"])
    }

    func test_right_click_on_the_action_items_opens_their_menu() {
        let window = host(AIOverviewSection(summary: nil, items: [item], recordingLanguage: "en"))
        XCTAssertEqual(menuTitles(in: window, at: onlyActionItemsPoint, .rightMouseDown), ["Copy action items"])
    }

    /// A control-click arrives as an ordinary `mouseDown`, so offering a menu
    /// is not enough: the view that takes the click has to open it.
    func test_control_click_on_the_summary_text_opens_the_summary_menu() throws {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en"))
        XCTAssertEqual(menuTitles(in: window, at: summaryPoint, .leftMouseDown, modifiers: .control),
                       ["Copy summary"])

        try select(NSRange(location: 4, length: 4), in: window, at: summaryPoint)
        XCTAssertEqual(menuTitles(in: window, at: summaryPoint, .leftMouseDown, modifiers: .control),
                       ["Copy selected text", "Copy summary"])
    }

    // MARK: - Selected words

    /// The standard menu this one replaces could copy just the selection.
    func test_right_click_with_words_selected_can_copy_just_those() throws {
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en"))
        let text = try select(NSRange(location: 4, length: 4), in: window, at: summaryPoint)
        XCTAssertEqual(text.accessibilitySelectedText(), "team")

        // Twice: an entry added for one click must not still be there for the next.
        for _ in 1...2 {
            XCTAssertEqual(menuTitles(in: window, at: summaryPoint, .rightMouseDown),
                           ["Copy selected text", "Copy summary"])
            let menu = try XCTUnwrap(menu(in: window, at: summaryPoint, .rightMouseDown))
            // The entry is ⌘C for the text that holds the selection.
            XCTAssertEqual(menu.items.first?.action, #selector(NSText.copy(_:)))
            XCTAssertTrue(menu.items.first?.target === text)
        }
        XCTAssertEqual(text.accessibilitySelectedText(), "team", "the right-click changed the selection")

        try select(NSRange(location: 0, length: 0), in: window, at: summaryPoint)
        XCTAssertEqual(menuTitles(in: window, at: summaryPoint, .rightMouseDown), ["Copy summary"])
    }

    func test_copy_selected_text_copies_only_the_selection() throws {
        // Uses the real clipboard, which is the user's on a developer's Mac.
        try skipUnlessMenusMayOpen()
        let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en"))
        try select(NSRange(location: 4, length: 4), in: window, at: summaryPoint)
        let menu = try XCTUnwrap(menu(in: window, at: summaryPoint, .rightMouseDown))
        NSPasteboard.general.clearContents()

        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Copy selected text"))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "team")

        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Copy summary"))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), summary)
    }

    /// Words selected in the summary are not what a right-click on the action
    /// items is about.
    func test_a_selection_in_the_summary_adds_nothing_to_the_action_items_menu() throws {
        let window = host(AIOverviewSection(summary: summary, items: [item], recordingLanguage: "en"))
        try select(NSRange(location: 4, length: 4), in: window, at: summaryPoint)
        XCTAssertEqual(menuTitles(in: window, at: actionItemsPoint, .rightMouseDown), ["Copy action items"])

        try select(NSRange(location: 2, length: 4), in: window, at: actionItemsPoint)
        XCTAssertEqual(menuTitles(in: window, at: actionItemsPoint, .rightMouseDown),
                       ["Copy selected text", "Copy action items"])
        XCTAssertEqual(menuTitles(in: window, at: summaryPoint, .rightMouseDown), ["Copy summary"])
    }

    /// The summary sits in a short scroll view under the recording's title.
    /// Scrolled down, its hidden part lies behind the title, and a selection
    /// in the title must not count as one in the summary.
    func test_a_selection_in_the_title_adds_nothing_to_a_scrolled_summary() throws {
        let long = (1...30).map { "Point number \($0) was agreed." }.joined(separator: "\n")
        let window = host(VStack(spacing: 0) {
            TextField("Title", text: .constant("Weekly sync"))
            ScrollView {
                AIOverviewSection(summary: long, items: [], recordingLanguage: "en")
            }
            .frame(height: 100)
        })
        let content = try XCTUnwrap(window.contentView)
        let title = try XCTUnwrap(descendant(of: content, as: NSTextField.self))
        let scroll = try XCTUnwrap(descendant(of: content, as: NSScrollView.self))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
        scroll.reflectScrolledClipView(scroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(window.makeFirstResponder(title))
        XCTAssertEqual((window.firstResponder as? NSView)?.accessibilitySelectedText(), "Weekly sync")

        let inSummary = NSPoint(x: 60, y: 200 - 80)
        XCTAssertEqual(menuTitles(in: window, at: inSummary, .rightMouseDown), ["Copy summary"])

        try select(NSRange(location: 0, length: 5), in: window, at: inSummary)
        XCTAssertEqual(menuTitles(in: window, at: inSummary, .rightMouseDown),
                       ["Copy selected text", "Copy summary"])
    }

    // MARK: - What must not change

    /// Taking over right-clicks must not cost anything else the text does:
    /// selecting by click, shift-click and drag, following a link, scrolling
    /// and the pointer's shape all depend on the text being the view that is
    /// hit, exactly as it is without the menu.
    func test_everything_but_a_right_click_still_reaches_the_selectable_text() throws {
        let window = host(AIOverviewSection(summary: summary, items: [item], recordingLanguage: "en"))
        let plain = host(Text(summary).font(.system(size: 15)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading))
        let expected = try XCTUnwrap(hitView(in: plain, at: summaryPoint, .leftMouseDown).view)
        try XCTSkipIf(expected is NSHostingView<AnyView>,
                      "this macOS draws selectable text without a view of its own")

        for point in [summaryPoint, actionItemsPoint] {
            let text = try XCTUnwrap(hitView(in: window, at: point, .leftMouseDown).view)
            XCTAssertTrue(type(of: text) == type(of: expected),
                          "a click reached \(type(of: text)), not \(type(of: expected))")
            XCTAssertTrue(hitView(in: window, at: point, .leftMouseDown, modifiers: .shift).view === text)
            XCTAssertTrue(hitView(in: window, at: point, .leftMouseDragged).view === text)
            XCTAssertTrue(hitView(in: window, at: point, .mouseMoved).view === text)
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: 10, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
            XCTAssertTrue(hitView(in: window, at: point, during: wheel) === text)
        }
    }

    /// VoiceOver doesn't click: it opens the menu through an action on the
    /// text itself, which the click layer on top can't provide. The layer must
    /// not show up as an element of its own either.
    func test_voiceover_finds_the_text_and_its_menu() throws {
        try withAccessibilityTree {
            let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en"))
            let plain = host(Text(summary).textSelection(.enabled).contextMenu { Button("Plain") {} })
            let expected = accessibilityActions(in: plain)
            try XCTSkipIf(expected.isEmpty,
                          "this macOS doesn't expose a context menu as a custom action")
            XCTAssertEqual(accessibilityActions(in: window).map(\.name), expected.map(\.name))

            let values = accessibilityElements(in: window)
                .filter { $0.accessibilityRole() == .staticText }
                .compactMap { $0.accessibilityValue() as? String }
            XCTAssertEqual(values.filter { $0 == summary }.count, 1, "found \(values)")
        }
    }

    func test_voiceover_can_open_the_summary_menu() throws {
        try skipUnlessMenusMayOpen()
        try withAccessibilityTree {
            let window = host(AIOverviewSection(summary: summary, items: [], recordingLanguage: "en"))
            let showMenu = try XCTUnwrap(accessibilityActions(in: window).first)
            XCTAssertEqual(menusOpened { perform(showMenu) }, [["Copy summary"]])
        }
    }

    // MARK: - Harness

    private let item = ActionItem(id: "a", text: "Send the deck to the whole team", speaker: nil,
                                  timestampSeconds: 0, source: .llmInferred, addedAt: Date())

    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
    }

    private let menusMayOpen = ProcessInfo.processInfo.environment["MILA_MENU_E2E"] == "1"

    private func skipUnlessMenusMayOpen() throws {
        try XCTSkipUnless(menusMayOpen,
                          "Set MILA_MENU_E2E=1 to run — opens a menu or uses the clipboard (CI only).")
    }

    /// A point on the summary's first line. Bottom-left origin, 200 pt tall
    /// window.
    private let summaryPoint = NSPoint(x: 60, y: 200 - 10)
    /// The first action item when there is a one-line summary above it.
    private let actionItemsPoint = NSPoint(x: 60, y: 200 - 104)
    /// The same without a summary, right below the heading.
    private let onlyActionItemsPoint = NSPoint(x: 60, y: 200 - 38)

    /// A window outside every screen, put on the window list only where menus
    /// may open.
    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AnyView(
            view.frame(width: 600, height: 200, alignment: .topLeading)))
        window.contentView?.layoutSubtreeIfNeeded()
        if menusMayOpen { window.orderBack(nil) }
        windows.append(window)
        // The text's own AppKit view is attached a turn after layout.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return window
    }

    private func descendant<T: NSView>(of view: NSView, as type: T.Type) -> T? {
        for subview in view.subviews {
            if let match = subview as? T ?? descendant(of: subview, as: type) { return match }
        }
        return nil
    }

    /// Focuses the selectable text at `point`, selects `range` in it and returns
    /// the view that holds the selection.
    @discardableResult
    private func select(_ range: NSRange, in window: NSWindow, at point: NSPoint) throws -> NSView {
        let hit = try XCTUnwrap(hitView(in: window, at: point, .leftMouseDown).view)
        // Up to macOS 26 the text is a text field, and the window's field
        // editor holds the selection for it.
        if let field = hit as? NSTextField {
            field.selectText(nil)
        } else {
            XCTAssertTrue(window.makeFirstResponder(hit))
        }
        let text = try XCTUnwrap(window.firstResponder as? NSView)
        // On a busy machine a text that was just focused forgets the first one.
        for _ in 0..<20 {
            text.setAccessibilitySelectedTextRange(range)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if text.accessibilitySelectedText()?.isEmpty == false { break }
        }
        return text
    }

    private func hitView(in window: NSWindow, at point: NSPoint, _ type: NSEvent.EventType,
                         modifiers: NSEvent.ModifierFlags = []) -> (view: NSView?, event: NSEvent?) {
        guard let event = mouseEvent(in: window, at: point, type, modifiers: modifiers) else { return (nil, nil) }
        return (hitView(in: window, at: point, during: event), event)
    }

    private func mouseEvent(in window: NSWindow, at point: NSPoint, _ type: NSEvent.EventType,
                            modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                           timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)
    }

    /// Hit-test the way a real click does: with the click as the app's
    /// current event, which is what an event-dependent `hitTest` reads.
    private func hitView(in window: NSWindow, at point: NSPoint, during event: NSEvent) -> NSView? {
        NSApp.postEvent(event, atStart: true)
        _ = NSApp.nextEvent(matching: NSEvent.EventTypeMask(type: event.type),
                            until: Date().addingTimeInterval(1), inMode: .default, dequeue: true)
        XCTAssertEqual(NSApp.currentEvent?.type, event.type)
        return window.contentView?.hitTest(point)
    }

    /// The menu the hit view offers for a click, or else the first one a view
    /// above it does.
    private func menu(in window: NSWindow, at point: NSPoint, _ type: NSEvent.EventType,
                      modifiers: NSEvent.ModifierFlags = []) -> NSMenu? {
        let hit = hitView(in: window, at: point, type, modifiers: modifiers)
        guard let event = hit.event else { return nil }
        var view = hit.view
        while let current = view {
            if let menu = current.menu(for: event) { return menu }
            view = current.superview
        }
        return nil
    }

    /// The entries of the menu a click opens, or nil if none does. Where menus
    /// may not open, the entries of the one that is offered.
    private func menuTitles(in window: NSWindow, at point: NSPoint, _ type: NSEvent.EventType,
                            modifiers: NSEvent.ModifierFlags = []) -> [String]? {
        guard menusMayOpen else {
            return menu(in: window, at: point, type, modifiers: modifiers)?.items.map(\.title)
        }
        let isRight = type == .rightMouseDown
        let hit = hitView(in: window, at: point, type, modifiers: modifiers)
        guard let view = hit.view, let event = hit.event,
              let mouseUp = mouseEvent(in: window, at: point, isRight ? .rightMouseUp : .leftMouseUp,
                                       modifiers: modifiers) else { return nil }
        // A view that follows the mouse waits for the button to come up again.
        NSApp.postEvent(mouseUp, atStart: false)
        let opened = menusOpened { isRight ? view.rightMouseDown(with: event) : view.mouseDown(with: event) }
        _ = NSApp.nextEvent(matching: [.leftMouseUp, .rightMouseUp], until: nil, inMode: .default, dequeue: true)
        XCTAssertLessThanOrEqual(opened.count, 1, "opened \(opened)")
        return opened.first
    }

    /// Titles of every menu that starts tracking while `action` runs.
    private func menusOpened(by action: () -> Void) -> [[String]] {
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
        action()
        return opened
    }

    // MARK: Accessibility

    /// SwiftUI builds its accessibility tree only once an assistive app has
    /// announced itself this way.
    private func withAccessibilityTree(_ body: () throws -> Void) rethrows {
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { NSApp.accessibilitySetValue(false, forAttribute: enhancedUI) }
        try body()
    }

    private func perform(_ action: NSAccessibilityCustomAction) {
        if let handler = action.handler {
            _ = handler()
        } else if let selector = action.selector {
            _ = action.target?.perform(selector, with: action)
        }
        // SwiftUI may open the menu a turn later.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    private func accessibilityElements(in window: NSWindow) -> [NSAccessibilityProtocol] {
        var found: [NSAccessibilityProtocol] = []
        var queue: [Any] = window.contentView.map { [$0] } ?? []
        while !queue.isEmpty {
            guard let element = queue.removeFirst() as? NSAccessibilityProtocol else { continue }
            found.append(element)
            queue += element.accessibilityChildren() ?? []
        }
        return found
    }

    /// Custom accessibility actions on the window's selectable text.
    private func accessibilityActions(in window: NSWindow) -> [NSAccessibilityCustomAction] {
        accessibilityElements(in: window)
            .filter { $0.accessibilityRole() == .staticText }
            .flatMap { $0.accessibilityCustomActions() ?? [] }
    }
}
