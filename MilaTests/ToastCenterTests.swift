import XCTest
@testable import Mila

/// What was deleted in the window can be brought back from the message about it.
@MainActor
final class ToastCenterTests: XCTestCase {
    private var root: URL!
    private var store: RecordingStore!
    private let toasts = ToastCenter()

    override func setUp() async throws {
        root = TestSupport.makeTempRoot(label: "ToastCenterTests")
        store = RecordingStore(rootDirectory: root)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func add(_ title: String, in folder: String? = nil) -> UUID {
        if let folder { store.createFolder(folder) }
        let recording = Recording(title: title, source: .microphone, audioFileName: "\(title).wav",
                                  status: .completed, folder: folder)
        store.add(recording)
        return recording.id
    }

    private func undo() throws { toasts.undo(try XCTUnwrap(toasts.toasts.last)) }
    private var trashed: Set<UUID> { Set(store.recordings.filter(\.isTrashed).map(\.id)) }
    private func folder(_ id: UUID) -> String? { store.recordings.first { $0.id == id }?.folder }

    func test_moving_one_or_several_to_the_trash_can_be_undone() throws {
        let one = add("One"), two = add("Two"), old = add("Old")
        store.softDelete(ids: [old])

        XCTAssertTrue(toasts.moveToTrash([one], in: store))
        XCTAssertEqual(toasts.toasts.last?.text, "Moved to Trash")
        try undo()
        XCTAssertEqual(trashed, [old])

        XCTAssertTrue(toasts.moveToTrash([one, two, old], in: store))
        XCTAssertEqual(toasts.toasts.last?.text, "2 recordings moved to Trash")
        XCTAssertEqual(trashed, [one, two, old])
        try undo()
        XCTAssertEqual(trashed, [old], "it was in the trash before")

        XCTAssertFalse(toasts.moveToTrash([old], in: store))
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func test_a_deleted_folder_comes_back_with_what_was_in_it() throws {
        let kept = add("Kept", in: "Work"), inTrash = add("In trash", in: "Work"), moved = add("Moved", in: "Work")
        let other = add("Other", in: "Family"), loose = add("Loose")
        store.softDelete(ids: [inTrash])

        toasts.deleteFolder("Work", in: store)
        XCTAssertEqual(toasts.toasts.last?.text, "Deleted the folder “Work”")
        XCTAssertEqual(store.folders, ["Family"])
        XCTAssertNil(folder(inTrash))
        store.assign(ids: [moved], toFolder: "Family")

        try undo()
        XCTAssertEqual(Set(store.folders), ["Family", "Work"])
        XCTAssertEqual([kept, inTrash, moved, other, loose].map(folder), ["Work", "Work", "Family", "Family", nil])
        XCTAssertEqual(trashed, [inTrash])

        store.waitForPendingWrites()
        let reloaded = RecordingStore(rootDirectory: root)
        XCTAssertEqual(reloaded.recordings.first { $0.id == inTrash }?.folder, "Work")
    }
}
