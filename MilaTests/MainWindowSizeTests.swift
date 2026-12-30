import AppKit
import SwiftUI
import XCTest
@testable import Mila

/// The window can be half of a screen, and the toolbar still fits in it.
@MainActor
final class MainWindowSizeTests: XCTestCase {
    // MARK: The window's limit

    func test_withoutTheSidebar_theWindowCanBeNarrower() {
        func minimum(_ columns: NavigationSplitViewVisibility, hidden: Bool = false, setup: Bool = false) -> CGFloat {
            MainWindowSize.minWidth(showsSidebar: MainWindowSize.showsSidebar(columns, hiddenByUser: hidden, isSetup: setup))
        }
        XCTAssertEqual(minimum(.all), 840)
        XCTAssertEqual(minimum(.detailOnly), 620)
        // The live page brings the sidebar back though the user had it hidden.
        XCTAssertEqual(minimum(.all, hidden: true), 840)
        XCTAssertEqual(minimum(.all, setup: true), 620, "setup has no sidebar")
        // Before the window's first layout.
        XCTAssertEqual(minimum(.automatic), 840)
        XCTAssertEqual(minimum(.automatic, hidden: true), 620)
    }

    /// The window has another name since it is the only one.
    func test_theSizeFromAnOlderMila_isKept_once() throws {
        let suite = "MainWindowSizeTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        MainWindowSize.keepSavedSize(in: defaults)
        XCTAssertNil(defaults.string(forKey: "NSWindow Frame main"))

        defaults.set("10 20 900 700 0 0 1512 900 ", forKey: "NSWindow Frame main-AppWindow-1")
        defaults.set(["0, 0, 240, 700"], forKey: "NSSplitView Subview Frames main-AppWindow-1, SidebarNavigationSplitView")
        MainWindowSize.keepSavedSize(in: defaults)
        XCTAssertEqual(defaults.string(forKey: "NSWindow Frame main"), "10 20 900 700 0 0 1512 900 ")
        XCTAssertEqual(defaults.stringArray(forKey: "NSSplitView Subview Frames main, SidebarNavigationSplitView"),
                       ["0, 0, 240, 700"])

        defaults.set("newer", forKey: "NSWindow Frame main")
        MainWindowSize.keepSavedSize(in: defaults)
        XCTAssertEqual(defaults.string(forKey: "NSWindow Frame main"), "newer")
    }

    /// macOS adds the sidebar to a window it remembers without one.
    func test_aWindowThatOpensWithTheSidebar_keepsItsWidth() {
        XCTAssertEqual(MainWindowSize.widthAfterOpening(1000, now: 1244, showsSidebar: true), 1000)
        XCTAssertEqual(MainWindowSize.widthAfterOpening(700, now: 944, showsSidebar: true), 840, "it has to fit")
        XCTAssertNil(MainWindowSize.widthAfterOpening(700, now: 840, showsSidebar: true))
        XCTAssertNil(MainWindowSize.widthAfterOpening(1000, now: 1000, showsSidebar: true))
        XCTAssertNil(MainWindowSize.widthAfterOpening(1000, now: 900, showsSidebar: true))
        XCTAssertNil(MainWindowSize.widthAfterOpening(1000, now: 1244, showsSidebar: false))
    }

    /// The window is never shown.
    func test_aWindowThatGrowsWhileItOpens_getsItsWidthBack_once() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let keeper = WidenedWindowStaysOnScreen.Keeper()
        window.contentView?.addSubview(keeper)
        let opened = window.frame.width
        window.setContentSize(NSSize(width: 1244, height: 700))
        for _ in 0..<100 where window.frame.width != opened { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(window.frame.width, opened)

        // From then on it is the user's.
        window.setContentSize(NSSize(width: 1244, height: 700))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertGreaterThan(window.frame.width, opened)
    }

    private final class Sidebar: ObservableObject { @Published var isShown = true }
    private struct Page: View {
        @ObservedObject var sidebar: Sidebar
        var body: some View { Color.clear.mainWindowMinimum(showsSidebar: sidebar.isShown) }
    }

    /// The window is never shown.
    func test_theWindowsOwnLimit_followsTheSidebar_whileItIsOpen() async throws {
        let sidebar = Sidebar()
        let host = NSHostingController(rootView: Page(sidebar: sidebar))
        host.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func limit(is width: CGFloat) async throws {
            for _ in 0..<100 where window.contentMinSize.width != width {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(window.contentMinSize, NSSize(width: width, height: 640))
        }
        try await limit(is: 840)
        sidebar.isShown = false
        try await limit(is: 620)
        sidebar.isShown = true
        try await limit(is: 840)
    }

    func test_aWindowThatGrows_staysOnTheScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 900)
        func leftEdge(from x: CGFloat, _ width: CGFloat, to newWidth: CGFloat) -> CGFloat? {
            MainWindowSize.leftEdge(of: NSRect(x: x, y: 0, width: newWidth, height: 700),
                                    before: NSRect(x: x, y: 0, width: width, height: 700), on: screen)
        }
        XCTAssertEqual(leftEdge(from: 756, 756, to: 840), 672, "the right half")
        XCTAssertNil(leftEdge(from: 0, 756, to: 840), "the left half")
        XCTAssertNil(leftEdge(from: 1000, 620, to: 840), "the user had it partly outside")
    }

    // MARK: The toolbar

    private func room(window: CGFloat, sidebar: CGFloat) -> ToolbarRoom {
        let room = ToolbarRoom()
        room.set(ToolbarRoom.room(from: sidebar, to: window))
        return room
    }

    func test_atNormalWidths_everythingHasItsFullSize() {
        for room in [room(window: 1000, sidebar: 244), room(window: 1000, sidebar: 0), room(window: 1700, sidebar: 320)] {
            XCTAssertGreaterThanOrEqual(room.breadcrumbWidth(isRecording: false), 390)
            XCTAssertEqual(room.liveNameWidth, 260)
            XCTAssertFalse(room.hasShortLiveActions)
        }
        let wide = room(window: 1700, sidebar: 320)
        XCTAssertEqual(wide.breadcrumbWidth(isRecording: true), 420)
        XCTAssertFalse(wide.hasShortMicrophone)
    }

    /// Between 744 and 1000 a long name and the microphone's name took the
    /// room of the recording chip.
    func test_atEveryWidth_theItemsFitTogether() {
        for width in stride(from: CGFloat(436), through: 1100, by: 1) {
            let room = ToolbarRoom()
            room.set(min(ToolbarRoom.wide, width))
            // "MacBook Pro Microphone" instead of only the icon.
            let microphone: CGFloat = room.hasShortMicrophone ? 0 : 200
            XCTAssertLessThanOrEqual(room.breadcrumbWidth(isRecording: true) + 375 + microphone, width)
            XCTAssertLessThanOrEqual(room.breadcrumbWidth(isRecording: false) + 350, width)
            XCTAssertLessThanOrEqual(room.liveNameWidth + (room.hasShortLiveActions ? 325 : 483), width)
        }
    }

    func test_inTheNarrowestWindows_namesGetShorter_soThatStopStays() {
        for (window, sidebar) in [(620, 0), (840, 244), (840, 320)] as [(CGFloat, CGFloat)] {
            let room = room(window: window, sidebar: sidebar)
            XCTAssertTrue(room.hasShortLiveActions)
            XCTAssertTrue(room.hasShortMicrophone)
            XCTAssertLessThanOrEqual(room.breadcrumbWidth(isRecording: true) + 375, room.width)
            XCTAssertLessThanOrEqual(room.breadcrumbWidth(isRecording: false) + 350, room.width)
            XCTAssertLessThanOrEqual(room.liveNameWidth + 325, room.width)
            XCTAssertGreaterThanOrEqual(room.breadcrumbWidth(isRecording: true), 60, "something of the name is left")
        }
    }

    private struct PageWithToolbar: View {
        let room: ToolbarRoom
        struct Name: View {
            @EnvironmentObject var room: ToolbarRoom
            var body: some View {
                Text(String(repeating: "A long name ", count: 20))
                    .lineLimit(1)
                    .frame(maxWidth: room.breadcrumbWidth(isRecording: false), alignment: .leading)
            }
        }
        var body: some View {
            Color.clear
                .onGeometryChange(for: CGFloat.self) {
                    ToolbarRoom.room(from: 0, to: $0.frame(in: .global).maxX)
                } action: { room.set($0) }
                .toolbar {
                    ToolbarItem(placement: .navigation) { Name() }
                    ToolbarItem(placement: .primaryAction) { Text("Stop").frame(width: 200) }
                }
                .background(ToolbarItemsMeasurer(isRecording: false))
                .environmentObject(room)
        }
    }

    /// As when the window is put on half of the screen: one step, not a slow
    /// drag. Without `ToolbarItemsMeasurer` an item stays behind ">>" though
    /// there is room for it by then. The window is never shown.
    func test_afterTheWindowGetsNarrow_everyToolbarItemIsStillThere() async throws {
        let host = NSHostingController(rootView: PageWithToolbar(room: ToolbarRoom()))
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.contentViewController = host
        defer { window.close() }

        for (width, name) in [(1000, 420), (620, 137), (1000, 420), (620, 137)] as [(CGFloat, CGFloat)] {
            window.setFrame(NSRect(x: 0, y: 0, width: width, height: 640), display: true)
            var isRight: Bool {
                window.toolbar?.items.first?.view?.frame.width == name && window.toolbar?.visibleItems?.count == 2
            }
            for _ in 0..<100 where !isRight { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(window.toolbar?.items.first?.view?.frame.width, name, "at \(width)")
            XCTAssertEqual(window.toolbar?.visibleItems?.count, 2, "at \(width)")
        }
    }
}
