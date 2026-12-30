import XCTest
@testable import Mila

/// Save and Discard in the dialog that opens when a recording stops.
@MainActor
final class PostRecordingCoordinatorTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var store: RecordingStore!
    private var stub: StubWhisperEngine!
    private var service: TranscriptionService!
    private var coordinator: PostRecordingCoordinator!
    private var saves = 0

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "PostRecordingCoordinatorTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "PostRecordingCoordinatorTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        store = RecordingStore(rootDirectory: root)
        let models = ModelManager(modelsDirectory: root.appendingPathComponent("Models"), defaults: defaults)
        try TestSupport.installFakeModel(into: models)
        stub = StubWhisperEngine()
        service = TranscriptionService(
            store: store, modelManager: models, diarizationSettings: DiarizationSettings(defaults: defaults),
            remoteSettings: RemoteTranscriptionSettings(defaults: defaults), engine: stub)
        coordinator = PostRecordingCoordinator(store: store, transcription: service)
        saves = 0
        coordinator.onSaved = { [unowned self] _ in saves += 1 }
    }

    override func tearDown() async throws {
        await service.waitForIdle()
        store.waitForPendingWrites()
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func add(_ title: String, wantsName: Bool = true) throws -> Recording {
        let url = store.freshAudioURL(suggestedName: "Rec-\(UUID())")
        try TestSupport.writeSineWav(at: url)
        let recording = Recording(
            title: title, source: .microphone, audioFileName: url.lastPathComponent, fullText: "hello",
            pendingOrganizing: PendingOrganizing(defaultTitle: "Recording at 14:05", wantsName: wantsName,
                                                 wantsFolder: true))
        store.add(recording)
        return recording
    }

    private func row(_ recording: Recording) -> Recording? { store.recordings.first { $0.id == recording.id } }

    func test_save_uses_the_typed_name() throws {
        let recording = try add("Recording at 14:05")
        coordinator.present(recording, defaultTitle: "Recording at 14:05")
        XCTAssertTrue(coordinator.isOpen(for: recording.id))
        XCTAssertEqual(saves, 0)
        coordinator.save(name: "  Weekly sync ")
        XCTAssertEqual(row(recording)?.title, "Weekly sync")
        XCTAssertNil(coordinator.pending)
        XCTAssertEqual(saves, 1)
    }

    func test_save_without_a_name_leaves_the_naming_to_the_ai() throws {
        let recording = try add("Recording at 14:05")
        coordinator.present(recording, defaultTitle: "Recording at 14:05")
        coordinator.save(name: " ")
        XCTAssertEqual(row(recording)?.title, "Recording at 14:05")
        XCTAssertEqual(row(recording)?.isNameTemporary, true)
    }

    /// The name typed while recording fills the field. Clearing it is a choice.
    func test_a_name_typed_while_recording_can_be_taken_back() throws {
        for cleared in [true, false] {
            let recording = try add("Weekly sync", wantsName: false)
            coordinator.present(recording, typedName: "Weekly sync", defaultTitle: "Recording at 14:05")
            XCTAssertEqual(coordinator.typedName, "Weekly sync")
            coordinator.save(name: cleared ? "" : coordinator.typedName)
            XCTAssertEqual(row(recording)?.title, cleared ? "Recording at 14:05" : "Weekly sync")
            XCTAssertEqual(row(recording)?.isNameTemporary, cleared)
        }
    }

    func test_discard_deletes_the_recording_and_its_note() throws {
        let vault = root.appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: suite)!
        let settings = ObsidianVaultSettings(defaults: defaults)
        settings.enabled = true
        settings.subfolder = ""
        XCTAssertTrue(settings.setVault(vault))
        let exporter = ObsidianExporter(settings: settings, defaults: defaults)
        coordinator.obsidianExporter = exporter

        let recording = try add("Recording at 14:05")
        coordinator.present(recording)
        // The note is named after the title, which can change behind the dialog.
        store.rename(recording, to: "Launch plan")
        let note = try XCTUnwrap(exporter.export(try XCTUnwrap(row(recording))))
        coordinator.discard()

        XCTAssertNil(row(recording))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(for: recording).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.path))
        XCTAssertNil(coordinator.pending)
        XCTAssertEqual(saves, 0)
    }

    func test_discard_stops_the_transcription() async throws {
        await stub.setDefaultDelay(5)
        let recording = try add("Recording at 14:05")
        coordinator.present(recording)
        service.enqueue(recording)
        XCTAssertTrue(service.isQueuedOrActive(recording.id))
        coordinator.discard()
        await service.waitForIdle()
        XCTAssertFalse(service.isQueuedOrActive(recording.id))
        XCTAssertTrue(store.recordings.isEmpty)
    }

    /// Nobody may be there to close the first dialog before the next call ends.
    func test_a_second_recording_is_saved_without_asking() throws {
        let (first, second) = (try add("Recording at 14:05"), try add("Recording at 15:00"))
        coordinator.present(first, typedName: "First")
        coordinator.present(second, typedName: "Second", userIsActing: false)
        XCTAssertTrue(coordinator.isOpen(for: first.id))
        XCTAssertFalse(coordinator.isOpen(for: second.id))
        XCTAssertEqual(coordinator.typedName, "First")
        XCTAssertTrue(coordinator.pendingFollowsClick)

        coordinator.discard()
        XCTAssertEqual(store.recordings.map(\.id), [second.id])
    }

    func test_the_dialog_closes_when_its_recording_is_deleted_elsewhere() throws {
        let (shown, other) = (try add("Recording at 14:05"), try add("Recording at 15:00"))
        coordinator.present(shown)
        store.permanentlyDelete(other)
        XCTAssertTrue(coordinator.isOpen(for: shown.id))
        store.permanentlyDelete(shown)
        XCTAssertNil(coordinator.pending)
        // Buttons pressed at the last moment.
        coordinator.save(name: "Late")
        coordinator.discard()
        XCTAssertEqual(saves, 0)
    }
}
