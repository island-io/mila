import XCTest
@testable import Mila

@MainActor
final class RecordingStoreUpsertTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "RecordingStoreUpsertTests")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func recording(_ title: String, at seconds: TimeInterval, id: UUID = UUID()) -> Recording {
        Recording(id: id, title: title, createdAt: Date(timeIntervalSince1970: seconds),
                  source: .microphone, audioFileName: "\(title).wav", status: .completed,
                  fullText: "text of \(title)")
    }

    func test_upsert_inserts_by_creation_date_into_a_newest_first_list() {
        let store = RecordingStore(rootDirectory: root)
        store.add(recording("old", at: 100))
        store.add(recording("new", at: 300))
        XCTAssertEqual(store.recordings.map(\.title), ["new", "old"])

        XCTAssertEqual(store.upsertImported(recording("middle", at: 200)), .saved)
        XCTAssertEqual(store.recordings.map(\.title), ["new", "middle", "old"])
        XCTAssertEqual(store.upsertImported(recording("newest", at: 400)), .saved)
        XCTAssertEqual(store.upsertImported(recording("oldest", at: 50)), .saved)
        XCTAssertEqual(store.recordings.map(\.title), ["newest", "new", "middle", "old", "oldest"])
    }

    func test_upsert_replaces_in_place_by_id_and_never_duplicates() {
        let store = RecordingStore(rootDirectory: root)
        let id = UUID()
        store.add(recording("first", at: 100, id: id))
        store.add(recording("other", at: 200))

        XCTAssertEqual(store.upsertImported(recording("replaced", at: 100, id: id)), .saved)
        XCTAssertEqual(store.recordings.filter { $0.id == id }.count, 1)
        XCTAssertEqual(store.recordings.map(\.title), ["other", "replaced"])
        XCTAssertEqual(try? String(contentsOf: store.transcriptURL(for: store.recordings[1]), encoding: .utf8),
                       "text of replaced")

        let relaunched = RecordingStore(rootDirectory: root)
        XCTAssertEqual(relaunched.recordings.map(\.title), ["other", "replaced"])
    }

    /// A shared file never holds the meeting's invitation.
    func test_replacing_a_recording_keeps_its_calendar_event() {
        let store = RecordingStore(rootDirectory: root)
        let id = UUID()
        store.add(recording("first", at: 100, id: id))
        store.setMeetingInvite(MeetingInvite(CalendarEvent(id: "1", title: "Weekly", start: Date(), end: Date())), recordingID: id)
        XCTAssertEqual(store.upsertImported(recording("replaced", at: 100, id: id)), .saved)
        XCTAssertEqual(store.recordings.first?.meetingInvite?.title, "Weekly")
    }

    /// `recordings.json` is the commit point. When it cannot be written the
    /// in-memory list and the sidecars are rolled back, so the caller can
    /// safely treat `.notSaved` as "nothing happened" — and delete the audio
    /// it copied without orphaning a row that references it.
    func test_upsert_rolls_back_when_the_store_cannot_be_written() throws {
        let store = RecordingStore(rootDirectory: root)
        store.add(recording("existing", at: 50))
        // Make recordings.json a directory so the atomic write cannot land.
        try? FileManager.default.removeItem(at: store.storeURL)
        try FileManager.default.createDirectory(at: store.storeURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store.storeURL) }

        let doomed = recording("doomed", at: 100)
        XCTAssertEqual(store.upsertImported(doomed), .notSaved)
        XCTAssertEqual(store.recordings.map(\.title), ["existing"], "in-memory list rolled back")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.transcriptURL(for: doomed).path),
                       "the sidecar written before the failed persist is removed again")
    }
}
