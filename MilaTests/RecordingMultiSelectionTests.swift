import XCTest
import AppKit
@testable import Mila

/// Bulk actions on a multi-selection of recordings: the selection model, the
/// keys that drive it, and the store's batch mutations.
@MainActor
final class RecordingMultiSelectionTests: XCTestCase {

    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MilaTests-\(UUID())", isDirectory: true)
    }

    override func tearDown() {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        super.tearDown()
    }

    private func store(with titles: [String]) -> (RecordingStore, [Recording]) {
        let store = RecordingStore(rootDirectory: tempRoot)
        let recs = titles.map { Recording(title: $0, source: .meeting, audioFileName: "\($0).m4a") }
        recs.forEach { store.add($0) }
        return (store, recs)
    }

    // MARK: - Selection model

    func test_command_click_toggles_a_row() {
        let ids = (0..<3).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)

        sel.toggle(ids[1])
        XCTAssertEqual(sel.ids, [ids[1]])
        sel.toggle(ids[1])
        XCTAssertTrue(sel.isEmpty)
    }

    func test_shift_click_adds_the_range_from_the_anchor_in_either_direction() {
        let ids = (0..<6).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)

        sel.toggle(ids[4])
        sel.extend(to: ids[1])
        XCTAssertEqual(sel.ids, Set(ids[1...4]))

        sel.clear()
        sel.toggle(ids[1])
        sel.extend(to: ids[3])
        XCTAssertEqual(sel.ids, Set(ids[1...3]))
    }

    /// No row toggled yet: ⇧-click picks just that row instead of a range
    /// from nowhere.
    func test_shift_click_without_an_anchor_selects_one_row() {
        let ids = (0..<3).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)

        sel.extend(to: ids[2])
        XCTAssertEqual(sel.ids, [ids[2]])
        XCTAssertEqual(sel.anchor, ids[2], "the next ⇧-click ranges from here")
        sel.extend(to: ids[0])
        XCTAssertEqual(sel.ids, Set(ids))
    }

    /// ⌘A sets no anchor. A ⇧-click after it must not fall back to a toggle
    /// and uncheck the row the user clicked.
    func test_shift_click_after_select_all_keeps_every_row() {
        let ids = (0..<5).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)

        sel.selectAllVisible()
        sel.extend(to: ids[3])

        XCTAssertEqual(sel.ids, Set(ids))
    }

    func test_select_all_takes_every_visible_row() {
        let ids = (0..<4).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)

        XCTAssertFalse(sel.allVisibleSelected)
        sel.selectAllVisible()
        XCTAssertEqual(sel.ids, Set(ids))
        XCTAssertTrue(sel.allVisibleSelected)
    }

    /// A row that leaves the list (trashed, moved, filtered out by search)
    /// must not stay selected, or the next bulk action would hit a row the
    /// user can no longer see.
    func test_rows_that_leave_the_list_drop_out_of_the_selection() {
        let ids = (0..<4).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)
        sel.toggle(ids[0])
        sel.toggle(ids[2])

        sel.setVisible([ids[1], ids[2], ids[3]])

        XCTAssertEqual(sel.ids, [ids[2]])
        XCTAssertEqual(sel.anchor, ids[2], "the last toggled row is still listed")

        sel.setVisible([ids[3]])
        XCTAssertTrue(sel.isEmpty)
        XCTAssertNil(sel.anchor, "a ⇧-click range can't start from a row that's gone")
    }

    func test_the_arrow_keys_check_one_row_after_the_other() {
        let multi = RecordingMultiSelection(), rows = (0..<4).map { _ in UUID() }
        XCTAssertFalse(multi.move(down: true), "an empty list")
        multi.setVisible(rows)
        func row(_ down: Bool) -> Int? {
            XCTAssertTrue(multi.move(down: down))
            XCTAssertEqual(multi.count, 1)
            XCTAssertEqual(multi.movedTo, multi.ids.first)
            return multi.ids.first.flatMap(rows.firstIndex)
        }
        XCTAssertEqual([row(true), row(true), row(false), row(false)], [0, 1, 0, 0])
        multi.clear()
        XCTAssertEqual([row(false), row(true)], [3, 3])
        multi.toggle(rows[1])
        XCTAssertEqual(row(false), 0, "from the first checked one")
        multi.extend(to: rows[2])
        XCTAssertEqual(row(true), 3, "from the last checked one")
    }

    func test_the_arrow_keys_and_return_count_only_alone() {
        let keys: [(UInt16, RecordingListKey)] = [(125, .down), (126, .up), (36, .open), (76, .open)]
        for (code, key) in keys {
            // Arrow keys carry these two.
            XCTAssertEqual(RecordingListKey.classify(keyCode: code, characters: nil, modifiers: [.function, .numericPad]), key)
            for modifier: NSEvent.ModifierFlags in [.command, .shift, .option, .control] {
                XCTAssertNil(RecordingListKey.classify(keyCode: code, characters: nil, modifiers: modifier))
            }
        }
    }

    /// The bar's Select All is disabled while every visible row is checked.
    /// A recording arriving in such a list changes that without changing
    /// `ids`, so the selection must publish for the bar to re-enable it.
    func test_a_row_joining_a_fully_checked_list_re_enables_select_all() {
        let ids = (0..<3).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(Array(ids[0...1]))
        sel.selectAllVisible()
        XCTAssertTrue(sel.allVisibleSelected)
        var publishes = 0
        let sub = sel.objectWillChange.sink { publishes += 1 }
        defer { sub.cancel() }

        sel.setVisible(ids)

        XCTAssertFalse(sel.allVisibleSelected)
        XCTAssertEqual(publishes, 1)

        sel.setVisible(ids)
        XCTAssertEqual(publishes, 1, "the same order again changes nothing")
    }

    /// A list appearing (or changing) with nothing checked must not publish:
    /// every row and context menu observing the selection would re-render.
    func test_a_list_with_nothing_checked_publishes_nothing_on_order_changes() {
        let ids = (0..<3).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        var publishes = 0
        let sub = sel.objectWillChange.sink { publishes += 1 }
        defer { sub.cancel() }

        sel.setVisible(ids)
        sel.setVisible(Array(ids.reversed()))
        sel.setVisible([])

        XCTAssertEqual(publishes, 0)
    }

    /// Dragging one of several checked rows onto a folder or the Trash moves
    /// all of them, as in Finder. Any other row drags alone.
    func test_a_drag_from_a_checked_row_carries_the_whole_selection() {
        let ids = (0..<4).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)
        XCTAssertEqual(sel.dragIDs(for: ids[1]), [ids[1]], "nothing checked")

        sel.toggle(ids[3])
        XCTAssertEqual(sel.dragIDs(for: ids[3]), [ids[3]], "the only checked row")

        sel.toggle(ids[1])
        XCTAssertEqual(sel.dragIDs(for: ids[3]), [ids[1], ids[3]], "every checked row, in list order")
        XCTAssertEqual(sel.dragIDs(for: ids[0]), [ids[0]], "an unchecked row drags alone")
        XCTAssertEqual(RecordingDragPayload(id: ids[0]).ids, [ids[0]])
    }

    /// What `ContentView` does when the list itself goes away with the
    /// sidebar selection unchanged (Home's search cleared): nothing stays
    /// checked for a bulk action, and ⌘A has no rows to take.
    func test_a_list_that_goes_away_leaves_nothing_selected() {
        let ids = (0..<3).map { _ in UUID() }
        let sel = RecordingMultiSelection()
        sel.setVisible(ids)
        sel.toggle(ids[0])
        sel.extend(to: ids[2])

        sel.setVisible([])

        XCTAssertTrue(sel.isEmpty)
        XCTAssertNil(sel.anchor)
        XCTAssertTrue(sel.visibleOrder.isEmpty)
    }

    /// The Delete key and the context menu's Delete both use this, so
    /// trashing the open recording either way ends in the same list.
    func test_trashing_the_open_recording_returns_to_its_folder() {
        var rec = Recording(title: "A", source: .meeting, audioFileName: "A.m4a")
        XCTAssertEqual(SidebarSelection.afterTrashing(rec, folders: ["Work"]), .unfiled)
        rec.folder = "Work"
        XCTAssertEqual(SidebarSelection.afterTrashing(rec, folders: ["Work"]), .folder("Work"))
        XCTAssertEqual(SidebarSelection.afterTrashing(rec, folders: []), .defaultFolder,
                       "a folder deleted meanwhile falls back to All recordings")
    }

    /// The sidebar's highlighted row, and the way back above an open recording.
    func test_a_recording_belongs_to_its_folder_or_to_no_folder() {
        var rec = Recording(title: "A", source: .meeting, audioFileName: "A.m4a")
        XCTAssertEqual(SidebarSelection.place(of: rec), .unfiled)
        rec.folder = "Work"
        XCTAssertEqual(SidebarSelection.place(of: rec), .folder("Work"))
        rec.deletedAt = Date()
        XCTAssertEqual(SidebarSelection.place(of: rec), .category(.recentlyDeleted))
    }

    func test_an_empty_permanent_delete_request_is_ignored() {
        let sel = RecordingMultiSelection()
        sel.requestPermanentDelete([])
        XCTAssertNil(sel.pendingPermanentDelete)
    }

    // MARK: - Keys

    /// What `charactersIgnoringModifiers` reports for the Delete keys.
    private static let deleteCharacters: [UInt16: String] = [
        RecordingListKey.deleteKeyCode: "\u{7F}",
        RecordingListKey.forwardDeleteKeyCode: "\u{F728}",
    ]

    func test_delete_and_command_delete_remain_distinct() {
        for (code, chars) in Self.deleteCharacters {
            XCTAssertEqual(RecordingListKey.classify(keyCode: code, characters: chars, modifiers: []), .delete)
            XCTAssertEqual(RecordingListKey.classify(keyCode: code, characters: chars, modifiers: .command),
                           .commandDelete)
        }
        // Forward delete reports fn on laptop keyboards; Caps Lock is noise.
        XCTAssertEqual(RecordingListKey.classify(keyCode: RecordingListKey.forwardDeleteKeyCode,
                                                 characters: "\u{F728}",
                                                 modifiers: [.function, .capsLock]), .delete)
    }

    /// ⌥⌫ and ⇧⌫ are text-editing chords elsewhere; they must not trash a
    /// recording.
    func test_other_delete_chords_are_ignored() {
        for mods: NSEvent.ModifierFlags in [.option, .shift, .control, [.command, .shift]] {
            XCTAssertNil(RecordingListKey.classify(keyCode: RecordingListKey.deleteKeyCode,
                                                   characters: "\u{7F}", modifiers: mods),
                         "\(mods)")
        }
    }

    func test_select_all_and_escape() {
        XCTAssertEqual(RecordingListKey.classify(keyCode: 0, characters: "a", modifiers: .command), .selectAll)
        XCTAssertEqual(RecordingListKey.classify(keyCode: 0, characters: "A", modifiers: [.command, .capsLock]),
                       .selectAll, "Caps Lock reports a capital A")
        XCTAssertNil(RecordingListKey.classify(keyCode: 0, characters: "a", modifiers: []))
        XCTAssertNil(RecordingListKey.classify(keyCode: 0, characters: "A", modifiers: [.command, .shift]))
        XCTAssertNil(RecordingListKey.classify(keyCode: 0, characters: "a", modifiers: [.command, .option]))
        XCTAssertEqual(RecordingListKey.classify(keyCode: RecordingListKey.escapeKeyCode,
                                                 characters: "\u{1B}", modifiers: []), .clearSelection)
        XCTAssertNil(RecordingListKey.classify(keyCode: 13, characters: "w", modifiers: .command))
    }

    /// A key-down as macOS reports it: `characters` with the modifiers
    /// applied, `charactersIgnoringModifiers` without them.
    private func keyDown(_ keyCode: UInt16, characters: String, ignoringModifiers: String,
                         modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                       timestamp: 0, windowNumber: 0, context: nil,
                                       characters: characters,
                                       charactersIgnoringModifiers: ignoringModifiers,
                                       isARepeat: false, keyCode: keyCode))
    }

    /// ⌘A is the key that types "a" WITH ⌘ held, wherever it sits and
    /// whatever it types without ⌘. The character pairs are what the layouts
    /// produce for key code 0 (QWERTY's A) and 12 (QWERTY's Q).
    func test_select_all_follows_the_keyboard_layout() throws {
        let qwertyA: UInt16 = 0, qwertyQ: UInt16 = 12
        // Hebrew and Russian type their own letter on the key, and "a" with ⌘.
        XCTAssertEqual(RecordingListKey.classify(try keyDown(qwertyA, characters: "a", ignoringModifiers: "ש")),
                       .selectAll, "Hebrew ⌘A")
        XCTAssertEqual(RecordingListKey.classify(try keyDown(qwertyA, characters: "a", ignoringModifiers: "א")),
                       .selectAll, "Hebrew-QWERTY ⌘A")
        XCTAssertEqual(RecordingListKey.classify(try keyDown(qwertyA, characters: "a", ignoringModifiers: "ф")),
                       .selectAll, "Russian ⌘A")
        // AZERTY swaps the A and Q keys, with ⌘ held too: ⌘Q must still
        // reach the app to quit it.
        XCTAssertNil(RecordingListKey.classify(try keyDown(qwertyA, characters: "q", ignoringModifiers: "q")),
                     "AZERTY ⌘Q")
        XCTAssertEqual(RecordingListKey.classify(try keyDown(qwertyQ, characters: "a", ignoringModifiers: "a")),
                       .selectAll, "AZERTY ⌘A")
        // Typing "a" without ⌘ is not Select All on any layout.
        XCTAssertNil(RecordingListKey.classify(try keyDown(qwertyA, characters: "a", ignoringModifiers: "a",
                                                           modifiers: [])))
        XCTAssertNil(RecordingListKey.classify(keyCode: qwertyA, characters: nil, modifiers: .command))
    }

    func test_typing_in_an_editable_text_view_keeps_the_keys() {
        let editable = NSTextView()
        editable.isEditable = true
        let readOnly = NSTextView()
        readOnly.isEditable = false
        let label = NSTextField(labelWithString: "x")

        XCTAssertTrue(RecordingListKeyMonitor.Coordinator.isEditingText(editable))
        XCTAssertFalse(RecordingListKeyMonitor.Coordinator.isEditingText(readOnly),
                       "a selectable transcript is not text entry")
        XCTAssertFalse(RecordingListKeyMonitor.Coordinator.isEditingText(label))
        XCTAssertFalse(RecordingListKeyMonitor.Coordinator.isEditingText(nil))
    }

    // MARK: - Store batch mutations

    func test_bulk_soft_delete_trashes_only_the_given_rows_and_persists() {
        let (store, recs) = store(with: ["A", "B", "C"])

        XCTAssertEqual(store.softDelete(ids: [recs[0].id, recs[2].id]), 2)

        XCTAssertEqual(Set(store.recordings(in: .recentlyDeleted).map(\.id)), [recs[0].id, recs[2].id])
        let reloaded = RecordingStore(rootDirectory: tempRoot)
        XCTAssertEqual(reloaded.recordings(in: .transcriptions).map(\.id), [recs[1].id])
    }

    /// Re-trashing a row already in the bin keeps its original deletion date,
    /// so the trash's newest-first order doesn't reshuffle.
    func test_bulk_soft_delete_leaves_already_trashed_rows_alone() {
        let (store, recs) = store(with: ["A", "B"])
        store.softDelete(recs[0])
        let firstDeletedAt = store.recordings.first { $0.id == recs[0].id }?.deletedAt

        XCTAssertEqual(store.softDelete(ids: [recs[0].id, recs[1].id]), 1)
        XCTAssertEqual(store.recordings.first { $0.id == recs[0].id }?.deletedAt, firstDeletedAt)
    }

    func test_bulk_restore() {
        let (store, recs) = store(with: ["A", "B", "C"])
        store.softDelete(ids: Set(recs.map(\.id)))

        XCTAssertEqual(store.restore(ids: [recs[0].id, recs[1].id]), 2)

        XCTAssertEqual(store.recordings(in: .recentlyDeleted).map(\.id), [recs[2].id])
    }

    func test_bulk_move_to_folder_reuses_the_existing_folder_case_and_skips_trashed_rows() {
        let (store, recs) = store(with: ["A", "B", "C"])
        _ = store.createFolder("Work")
        store.softDelete(recs[2])

        XCTAssertEqual(store.assign(ids: Set(recs.map(\.id)), toFolder: " work "), 2)

        XCTAssertEqual(store.folders, ["Work"])
        XCTAssertEqual(Set(store.recordings(inFolder: "Work").map(\.id)), [recs[0].id, recs[1].id])
        XCTAssertNil(store.recordings.first { $0.id == recs[2].id }?.folder)
    }

    func test_bulk_move_to_a_new_folder_creates_it_and_unfiling_clears_it() {
        let (store, recs) = store(with: ["A", "B"])
        let ids = Set(recs.map(\.id))

        store.assign(ids: ids, toFolder: "1:1")
        XCTAssertEqual(store.folders, ["1:1"])
        XCTAssertEqual(store.recordings(inFolder: "1:1").count, 2)
        let reloaded = RecordingStore(rootDirectory: tempRoot)
        XCTAssertEqual(Set(reloaded.recordings(inFolder: "1:1").map(\.id)), ids)

        store.assign(ids: ids, toFolder: nil)
        XCTAssertEqual(store.unfiledRecordings().count, 2)
    }

    /// A permanent delete only removes rows already in the trash, so a stray
    /// live id can never skip the undo step.
    func test_bulk_permanent_delete_removes_only_trashed_rows_and_their_audio() throws {
        let store = RecordingStore(rootDirectory: tempRoot)
        var recs: [Recording] = []
        var urls: [URL] = []
        for title in ["A", "B", "C"] {
            let url = store.freshAudioURL(suggestedName: title)
            try Data(repeating: 0, count: 512).write(to: url)
            let rec = Recording(title: title, source: .meeting, audioFileName: url.lastPathComponent)
            store.add(rec)
            recs.append(rec)
            urls.append(url)
        }
        store.softDelete(ids: [recs[0].id, recs[1].id])
        var announced: [UUID] = []
        let sub = store.permanentlyDeleted.sink { announced += $0 }
        defer { sub.cancel() }

        let removed = store.permanentlyDelete(ids: [recs[0].id, recs[2].id])

        XCTAssertEqual(removed, 1)
        XCTAssertEqual(announced, [recs[0].id])
        XCTAssertEqual(Set(store.recordings.map(\.id)), [recs[1].id, recs[2].id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[2].path),
                      "a live recording's audio must survive a permanent delete")
    }
}
