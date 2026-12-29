import XCTest
@testable import Mila

/// A recording that Mila never got to save (it was quit, or crashed) comes
/// back the way Stop would have saved it.
@MainActor
final class RecordingNoteTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var store: RecordingStore!
    private var service: TranscriptionService!
    private var language: RecordingLanguageSettings!
    private var controller: QuickActionsController!

    override func setUp() async throws {
        try await super.setUp()
        root = TestSupport.makeTempRoot(label: "RecordingNoteTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "RecordingNoteTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        store = RecordingStore(rootDirectory: root)
        let manager = TestSupport.isolatedModelManager(modelsDirectory: root.appendingPathComponent("Models"),
                                                       label: "RecordingNoteTests")
        try TestSupport.installFakeModel(into: manager)
        service = TranscriptionService(
            store: store, modelManager: manager, diarizationSettings: DiarizationSettings(defaults: defaults),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: "RecordingNoteTests"), engine: StubWhisperEngine())
        language = RecordingLanguageSettings(defaults: defaults)
        controller = QuickActionsController(
            session: RecordingSession(), store: store, transcription: service, languageSettings: language,
            postRecording: PostRecordingCoordinator(store: store, transcription: service))
    }

    override func tearDown() async throws {
        await controller.discardFakeRecordingForTesting()
        await service.shutdown()
        store.waitForPendingWrites()
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: Helpers

    /// The audio of a recording that was running, with something in it.
    private func audio() throws -> URL {
        let url = store.freshAudioURL(suggestedName: "Recording")
        try Data(count: RecordingStore.emptyWAVByteCount + 1).write(to: url)
        return url
    }

    private func start() async throws -> URL {
        let url = try audio()
        await controller.startFakeRecordingForTesting(outputURL: url)
        XCTAssertTrue(controller.isRecording)
        return url
    }

    /// The next launch.
    private func relaunch() -> RecordingStore {
        store.waitForPendingWrites()
        return RecordingStore(rootDirectory: root)
    }

    private func note(for url: URL) -> RecordingNote? { RecordingNote.load(for: url) }
    private func hasNote(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: RecordingNote.url(for: url).path) }

    private func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    private func connectAI(asksFirst: Bool = false) -> LLMSettings {
        if asksFirst { defaults.set(true, forKey: "llm.automaticAINotice.pending") }
        let llm = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        llm.tool = .claude
        controller.llmSettings = llm
        return llm
    }

    // MARK: Coming back

    func test_a_recording_that_was_never_stopped_keeps_its_name_folder_and_language() async throws {
        store.add(Recording(title: "Earlier", source: .microphone, audioFileName: "earlier.wav"))
        let llm = connectAI()
        XCTAssertTrue(llm.isConfigured, "precondition")
        language.current = .english
        let url = try await start()
        controller.nextRecordingTitle = " Launch plan "
        controller.nextRecordingFolder = "Product"
        await wait("written soon after typing") { note(for: url)?.name == " Launch plan " && note(for: url)?.folder == "Product" }

        let next = relaunch()
        let row = try XCTUnwrap(next.recordings.first { $0.audioFileName == url.lastPathComponent })
        XCTAssertEqual(row.title, "Launch plan")
        XCTAssertTrue(row.isNamedByUser)
        XCTAssertEqual(row.folder, "Product")
        XCTAssertEqual(row.language, "en")
        XCTAssertEqual(row.source, .microphone)
        XCTAssertEqual(row.status, .pending)
        XCTAssertNotNil(row.pendingOrganizing)
        XCTAssertEqual(row.pendingOrganizing?.wantsName, false)
        XCTAssertEqual(row.pendingOrganizing?.wantsFolder, false)
        XCTAssertEqual(next.consumePendingRecoveryIDs(), [row.id])
        XCTAssertFalse(hasNote(url), "used up")
        XCTAssertEqual(relaunch().recordings.count, 2)
    }

    func test_without_a_typed_name_the_ai_gives_one_and_files_it() async throws {
        let llm = connectAI()
        let url = try await start()
        language.current = .english
        await wait("the language it has now") { note(for: url)?.language == "en" }

        let row = try XCTUnwrap(relaunch().recordings.first, "also the very first recording")
        XCTAssertTrue(row.title.hasPrefix("Recording at "), row.title)
        XCTAssertEqual(row.pendingOrganizing?.defaultTitle, row.title)
        XCTAssertEqual(row.pendingOrganizing?.wantsName, true)
        XCTAssertEqual(row.pendingOrganizing?.wantsFolder, true)
        XCTAssertFalse(row.isNamedByUser)
        XCTAssertFalse(llm.isFromBefore(row))
    }

    /// Nothing is sent that wouldn't be after a normal Stop.
    func test_the_ai_gets_only_what_it_would_get_after_stop() async throws {
        // None is connected when it starts, and one is later.
        let first = try await start()
        _ = connectAI()
        controller.nextRecordingTitle = "One"
        await wait("written") { note(for: first)?.name == "One" }
        XCTAssertEqual(note(for: first)?.isForAI, false)
        await controller.discardFakeRecordingForTesting()

        // Connected, but the user hasn't said yes yet.
        let llm = connectAI(asksFirst: true)
        XCTAssertTrue(llm.needsAutomaticAINotice, "precondition")
        let second = try await start()
        XCTAssertEqual(note(for: second)?.isForAI, false)
        XCTAssertNil(relaunch().recordings.first { $0.audioFileName == second.lastPathComponent }?.pendingOrganizing)
    }

    func test_the_meeting_and_the_app_come_back_too() throws {
        let url = try audio()
        let invite = MeetingInvite(CalendarEvent(id: "1", title: "Weekly", start: Date(), end: Date(),
                                                 people: [.init(email: "dana@example.com", name: "Dana")]))
        try RecordingNote(startedAt: Date(), source: .systemAudio, language: "he", appName: "Zoom",
                          appBundleID: "us.zoom.xos", invite: invite).save(for: url)
        let row = try XCTUnwrap(relaunch().recordings.first)
        XCTAssertEqual(row.source, .systemAudio)
        XCTAssertEqual(row.appName, "Zoom")
        XCTAssertEqual(row.appBundleID, "us.zoom.xos")
        XCTAssertEqual(row.meetingInvite, invite)
        XCTAssertNil(row.pendingOrganizing)
    }

    /// As after Stop: only this recording's summary gets them.
    func test_the_notes_for_the_summary_reach_the_summary_after_a_quit() async throws {
        let llm = connectAI()
        let liveAI = LiveAISettings(defaults: defaults)
        controller.liveAISettings = liveAI
        let url = try await start()
        XCTAssertNil(note(for: url)?.summaryNotes)
        liveAI.meetingContext = "FF = feature flag"
        await wait("written soon after typing") { note(for: url)?.summaryNotes == "FF = feature flag" }

        let next = relaunch()
        XCTAssertFalse(hasNote(url))
        var prompts: [String: String] = [:]
        let nextLiveAI = LiveAISettings(defaults: defaults)
        let summarizer = RecordingSummarizer(
            store: next, llmSettings: llm, liveAISettings: nextLiveAI,
            runLLM: { _, prompt, transcript, _, _, _, _, _, _, _, _ in
                prompts[transcript] = prompt
                return "A summary."
            })
        XCTAssertEqual(nextLiveAI.meetingContext, "", "not for the next recording")
        var recovered = try XCTUnwrap(next.recordings.first)
        (recovered.status, recovered.fullText) = (.completed, "recovered call")
        next.update(recovered)
        let other = Recording(title: "Other", source: .microphone, audioFileName: "other.wav", status: .completed,
                              fullText: "other call")
        next.add(other)
        for recording in [recovered, other] {
            summarizer.summarizeIfNeeded(recording)
            await summarizer.awaitInFlight(recording.id)
        }
        XCTAssertEqual(prompts["recovered call"]?.contains("FF = feature flag"), true)
        XCTAssertEqual(prompts["other call"]?.contains("FF = feature flag"), false)
    }

    func test_huge_notes_do_not_cost_the_name() throws {
        let url = try audio()
        try RecordingNote(startedAt: Date(), source: .microphone, language: "en", name: "Call",
                          summaryNotes: String(repeating: "agenda ", count: 40_000)).save(for: url)
        XCTAssertEqual(note(for: url)?.name, "Call")
        XCTAssertNil(note(for: url)?.summaryNotes)
    }

    func test_a_note_from_before_the_notes_were_in_it_still_loads() throws {
        let url = try audio()
        let old = #"{"startedAt": \#(Date().timeIntervalSinceReferenceDate), "source": "microphone", "language": "en", "name": "Call", "isForAI": false}"#
        try Data(old.utf8).write(to: RecordingNote.url(for: url))
        XCTAssertEqual(note(for: url)?.name, "Call")
    }

    // MARK: Notes that are no use

    func test_a_recording_without_a_usable_note_is_a_recovered_recording() throws {
        store.add(Recording(title: "Earlier", source: .microphone, audioFileName: "earlier.wav"))
        let good = RecordingNote(startedAt: Date(), source: .meeting, language: "en", name: "Not this")
        var old = good
        old.startedAt = Date().addingTimeInterval(-3 * 86_400)
        let encoder = JSONEncoder()
        let bad: [Data?] = [nil, Data(), Data("{".utf8), Data(#"{"name": "Not this"}"#.utf8), Data(count: 300_000),
                            try encoder.encode(old)]
        var urls: [URL] = []
        for data in bad {
            urls.append(try audio())
            try data?.write(to: RecordingNote.url(for: urls.last!))
        }
        let next = relaunch()
        for url in urls {
            let row = try XCTUnwrap(next.recordings.first { $0.audioFileName == url.lastPathComponent })
            XCTAssertTrue(row.title.hasPrefix("Recovered recording"), row.title)
            XCTAssertFalse(hasNote(url))
        }
        XCTAssertEqual(next.recordings.count, urls.count + 1)
    }

    func test_an_unknown_language_is_not_taken() throws {
        let url = try audio()
        try RecordingNote(startedAt: Date(), source: .microphone, language: "../x", name: "Call").save(for: url)
        let row = try XCTUnwrap(relaunch().recordings.first)
        XCTAssertEqual(row.title, "Call")
        XCTAssertNotNil(RecordingLanguage(rawValue: row.language))
    }

    /// A file of the user's with the same ending, in a folder they chose.
    func test_only_mila_s_own_notes_are_removed() throws {
        store.add(Recording(title: "Earlier", source: .microphone, audioFileName: "earlier.wav"))
        let own = store.recordingsDirectory.appendingPathComponent("Mine.\(RecordingNote.fileExtension)")
        try Data("hello".utf8).write(to: own)
        _ = relaunch()
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
    }

    // MARK: Gone when it isn't needed

    func test_stop_and_discard_remove_the_note() async throws {
        let stopped = store.freshAudioURL(suggestedName: "Recording")
        try TestSupport.writeStereo48kSineWav(at: stopped, durationSeconds: 0.6)
        await controller.startFakeRecordingForTesting(outputURL: stopped)
        XCTAssertTrue(hasNote(stopped))
        await controller.stopRecording()
        await controller.awaitFinalizeTails()
        store.waitForPendingWrites()
        await wait("the row is saved, so the note goes") { !hasNote(stopped) }
        XCTAssertEqual(store.recordings.count, 1)

        let discarded = try await start()
        XCTAssertTrue(hasNote(discarded))
        await controller.discardFakeRecordingForTesting()
        XCTAssertFalse(hasNote(discarded))
        controller.nextRecordingTitle = "Later"
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(hasNote(discarded), "nothing is written for a recording that is over")
    }
}
