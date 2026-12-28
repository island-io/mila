import AppKit
import Combine
import SwiftUI
import TranscriptionCore
import XCTest
@testable import Mila

/// Stop with "Save without asking for a name" on (#288): the recording is
/// saved and opened, and nothing asks for a name.
///
/// Every test goes through the real `stopRecording`. Only the microphone, the
/// speech engine and the title provider are stand-ins. A full disk, a drive
/// that is gone and a new recording started during Stop are covered where
/// those already have their tests (`RecordingWriteFailureStopTests`,
/// `RecordWhileDrainingTests`).
@MainActor
final class SkipNamingSheetTests: XCTestCase {
    private var tempRoot: URL!
    private var store: RecordingStore!
    private var stub: StubWhisperEngine!
    private var service: TranscriptionService!
    private var session: RecordingSession!
    private var storage: RecordingStorageSettings!
    private var live: LiveAISettings!
    private var transcriber: LiveTranscriber!
    private var llm: LLMSettings!
    private var coordinator: PostRecordingCoordinator!
    private var controller: QuickActionsController!
    private var suites: [String] = []
    private var titleInputs: [String] = []
    /// Set to hold the title provider's answer back.
    private var titleGate: AsyncStream<Void>?

    override func setUp() async throws {
        try await super.setUp()
        suites = []
        titleInputs = []
        titleGate = nil
        tempRoot = TestSupport.makeTempRoot(label: "SkipNamingSheetTests")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        let manager = ModelManager(
            modelsDirectory: tempRoot.appendingPathComponent("Models"), defaults: isolatedDefaults())
        try TestSupport.installFakeModel(into: manager)
        stub = StubWhisperEngine()
        service = TranscriptionService(
            store: store, modelManager: manager,
            diarizationSettings: DiarizationSettings(defaults: isolatedDefaults()),
            remoteSettings: RemoteTranscriptionSettings(defaults: isolatedDefaults()),
            engine: stub)
        session = RecordingSession()
        storage = RecordingStorageSettings(defaults: isolatedDefaults())
        live = LiveAISettings(defaults: isolatedDefaults(), capabilities: SystemCapabilities(
            modelIdentifier: "Mac15,3", marketingName: "MacBook Pro", isMacBookAir: false,
            physicalRamGB: 32, performanceCoreCount: 10))
        live.enabled = false
        live.transcribeWhileRecording = false
        live.useVAD = true
        transcriber = LiveTranscriber(transcription: service)
        transcriber.useVAD = true
        transcriber.chunkSeconds = 60
        transcriber.windowSeconds = 10
        llm = LLMSettings(defaults: isolatedDefaults(), apiKeyKeychainKey: "SkipNamingSheetTests.\(UUID())")
        llm.tool = .claude
        llm.nameGenerationEnabled = false
        coordinator = PostRecordingCoordinator(
            store: store, transcription: service, llm: llm,
            runLLM: { [weak self] _, _, transcript, _, _, _, _, _, _, _, _, _, _, _ in
                self?.titleInputs.append(transcript)
                if let gate = self?.titleGate { for await _ in gate {} }
                return "Generated Title"
            })
        coordinator.transcriptWaitTimeout = 5
        controller = QuickActionsController(
            session: session, store: store, transcription: service,
            languageSettings: RecordingLanguageSettings(defaults: isolatedDefaults()),
            postRecording: coordinator)
        controller.storageSettings = storage
        controller.liveAISettings = live
        controller.liveTranscriber = transcriber
    }

    override func tearDown() async throws {
        await controller.awaitFinalizeTails()
        await service.waitForIdle()
        for id in coordinator.autoSuggestingIDs { coordinator.cancelLLMWork(for: id) }
        transcriber.stop()
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        try await super.tearDown()
    }

    // MARK: - Stop

    /// Off: asks for a name, as before. On: opens the recording instead. What
    /// is saved and transcribed is the same, live transcription on or off.
    func test_stop_asks_for_a_name_or_opens_the_recording_and_saves_the_same() async throws {
        XCTAssertFalse(storage.skipsNamingSheet, "off unless the user turns it on")
        for liveOn in [false, true] {
            for skips in [false, true] {
                live.transcribeWhileRecording = liveOn
                storage.skipsNamingSheet = skips
                let text = "last utterance live=\(liveOn) skips=\(skips)"
                await stub.setDefaultCanned([TranscriptSegment(start: 0, end: 1, text: text)])
                let callsBefore = await stub.transcribeCalls.count
                let url = try await startRecording()
                XCTAssertEqual(controller.recordingRunsLivePipeline, liveOn)
                if liveOn {
                    // Left in the buffer: Stop has to transcribe it before
                    // the live transcript counts as final.
                    transcriber.start(language: "en")
                    transcriber.ingest(ArraySlice(Array(repeating: Float(0.3), count: 32_000)))
                    XCTAssertTrue(transcriber.segments.isEmpty)
                }
                await controller.stopRecording()

                let saved = try XCTUnwrap(row(for: url))
                if skips {
                    XCTAssertNil(coordinator.pending, "nothing asks for a name")
                    XCTAssertEqual(controller.takeSavedRecordingToOpen(), saved.id)
                    XCTAssertNil(controller.takeSavedRecordingToOpen(), "opened once")
                } else {
                    XCTAssertEqual(coordinator.pending?.id, saved.id)
                    XCTAssertNil(controller.savedRecordingToOpen)
                    coordinator.pending = nil
                }

                await controller.awaitFinalizeTails()
                await service.waitForIdle()
                let final = try XCTUnwrap(row(for: url))
                XCTAssertEqual(final.status, .completed)
                XCTAssertEqual(final.fullText, text)
                let callsAfter = await stub.transcribeCalls.count
                XCTAssertEqual(callsAfter - callsBefore, 1, "transcribed once")
                XCTAssertTrue(FileManager.default.fileExists(atPath: store.audioURL(for: final).path))
                store.waitForPendingWrites()
                let onDisk = RecordingStore(rootDirectory: tempRoot).recordings.filter { $0.id == final.id }
                XCTAssertEqual(onDisk.map(\.fullText), [text], "saved once")
            }
        }
    }

    func test_the_setting_applies_to_the_recording_already_running() async throws {
        for atStop in [true, false] {
            storage.skipsNamingSheet = !atStop
            _ = try await startRecording()
            storage.skipsNamingSheet = atStop
            await controller.stopRecording()
            XCTAssertEqual(coordinator.pending == nil, atStop)
            XCTAssertEqual(controller.takeSavedRecordingToOpen() != nil, atStop)
            coordinator.pending = nil
        }
    }

    func test_the_sheet_of_an_older_recording_stays_open() async throws {
        let old = Recording(title: "Older", source: .microphone, audioFileName: "older.wav",
                            status: .completed, fullText: "hello")
        store.add(old)
        coordinator.present(old, titleWasUserProvided: true)
        storage.skipsNamingSheet = true
        let url = try await startRecording()
        await controller.stopRecording()
        XCTAssertEqual(controller.takeSavedRecordingToOpen(), row(for: url)?.id)
        XCTAssertEqual(coordinator.pending?.id, old.id)
    }

    func test_a_recording_deleted_in_the_meantime_is_not_opened() async throws {
        storage.skipsNamingSheet = true
        for remove in [store.softDelete, store.permanentlyDelete] as [(Recording) -> Void] {
            let url = try await startRecording()
            await controller.stopRecording()
            await controller.awaitFinalizeTails()
            await service.waitForIdle()
            remove(try XCTUnwrap(row(for: url)))
            XCTAssertNotNil(controller.savedRecordingToOpen)
            XCTAssertNil(controller.takeSavedRecordingToOpen())
            XCTAssertNil(controller.savedRecordingToOpen)
        }
    }

    /// Closing the lid stops the recording with an alert of its own, which
    /// offers to open it.
    func test_a_stop_for_sleep_keeps_its_own_alert() async throws {
        storage.skipsNamingSheet = true
        llm.nameGenerationEnabled = true
        let url = try await startRecording()
        await controller.stopBecauseOfSleep()
        XCTAssertEqual(controller.sleepInterruption?.recordingID, row(for: url)?.id)
        XCTAssertNil(controller.savedRecordingToOpen)
        XCTAssertNil(coordinator.pending)
        XCTAssertTrue(coordinator.autoSuggestingIDs.isEmpty)
    }

    /// Quit, or a crash, at the moment the recording is opened: the next
    /// launch finds it once, with its audio, still to be transcribed.
    func test_quitting_right_after_stop_keeps_the_recording_once() async throws {
        storage.skipsNamingSheet = true
        await stub.setDefaultDelay(0.3)
        let afterQuit = TestSupport.makeTempRoot(label: "SkipNamingSheetTests.afterQuit")
        defer { try? FileManager.default.removeItem(at: afterQuit) }
        let quit = controller.$savedRecordingToOpen.compactMap { $0 }.sink { [tempRoot] _ in
            do { try FileManager.default.copyItem(at: tempRoot!, to: afterQuit) } catch { XCTFail("\(error)") }
        }
        defer { quit.cancel() }
        let url = try await startRecording()
        controller.nextRecordingTitle = "Weekly Sync"
        await controller.stopRecording()

        let relaunched = RecordingStore(rootDirectory: afterQuit)
        XCTAssertEqual(relaunched.recordings.map(\.title), ["Weekly Sync"])
        let saved = try XCTUnwrap(relaunched.recordings.first)
        XCTAssertEqual(saved.id, row(for: url)?.id)
        XCTAssertEqual(saved.status, .pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: relaunched.audioURL(for: saved).path))
    }

    // MARK: - Title

    func test_the_suggested_title_waits_for_the_transcript() async throws {
        storage.skipsNamingSheet = true
        llm.nameGenerationEnabled = true
        await stub.setDefaultDelay(0.3)
        let url = try await startRecording()
        await controller.stopRecording()
        let saved = try XCTUnwrap(row(for: url))
        XCTAssertTrue(coordinator.autoSuggestingIDs.contains(saved.id))
        XCTAssertTrue(titleInputs.isEmpty, "there is no transcript yet")
        try await waitFor { self.coordinator.autoSuggestingIDs.isEmpty }
        XCTAssertEqual(titleInputs.count, 1)
        XCTAssertTrue(try XCTUnwrap(titleInputs.first).contains("stub"))
        XCTAssertEqual(row(for: url)?.title, "Generated Title")
    }

    func test_a_title_typed_before_stop_is_kept() async throws {
        storage.skipsNamingSheet = true
        llm.nameGenerationEnabled = true
        let url = try await startRecording()
        controller.nextRecordingTitle = "Weekly Sync"
        await controller.stopRecording()
        XCTAssertTrue(coordinator.autoSuggestingIDs.isEmpty)
        await controller.awaitFinalizeTails()
        await service.waitForIdle()
        XCTAssertTrue(titleInputs.isEmpty)
        XCTAssertEqual(row(for: url)?.title, "Weekly Sync")
        XCTAssertEqual(controller.nextRecordingTitle, "", "not carried into the next recording")
    }

    func test_a_late_suggestion_does_not_replace_a_title_typed_after_stop() async throws {
        storage.skipsNamingSheet = true
        llm.nameGenerationEnabled = true
        let (gate, answer) = AsyncStream<Void>.makeStream()
        titleGate = gate
        let url = try await startRecording()
        await controller.stopRecording()
        try await waitFor { !self.titleInputs.isEmpty }
        store.rename(try XCTUnwrap(row(for: url)), to: "My title")
        answer.finish()
        try await waitFor { self.coordinator.autoSuggestingIDs.isEmpty }
        XCTAssertEqual(row(for: url)?.title, "My title")
    }

    // MARK: - The main window

    func test_the_main_window_opens_the_recording() async throws {
        storage.skipsNamingSheet = true
        let main = MainWindow(controller: controller, store: store)
        let url = try await startRecording()
        await controller.stopRecording()
        let id = try XCTUnwrap(row(for: url)?.id)
        try await waitFor { main.page.selection == .recording(id) }

        // A window that comes up only later has nothing left to open.
        let second = MainWindow(controller: controller, store: store)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(second.page.selection, .home)
    }

    func test_a_window_that_comes_up_after_stop_still_opens_the_recording() async throws {
        storage.skipsNamingSheet = true
        let url = try await startRecording()
        await controller.stopRecording()
        let main = MainWindow(controller: controller, store: store)
        let id = try XCTUnwrap(row(for: url)?.id)
        try await waitFor { main.page.selection == .recording(id) }
    }

    /// The page changes by itself, possibly while the user is renaming
    /// another recording.
    func test_a_title_still_being_typed_is_kept_when_another_recording_opens() async throws {
        storage.skipsNamingSheet = true
        let old = Recording(title: "Older", source: .microphone, audioFileName: "older.wav",
                            status: .completed, fullText: "hello")
        store.add(old)
        let voice = VoiceRecognitionSettings(defaults: isolatedDefaults())
        let editing = RecordingDetailView(recording: old, isEditingTitle: true, titleDraft: "Half-typed")
            .environmentObject(service)
            .environmentObject(ModelManager(modelsDirectory: tempRoot.appendingPathComponent("Models"),
                                            defaults: isolatedDefaults()))
            .environmentObject(llm)
            .environmentObject(live)
            .environmentObject(RecordingSummarizer(store: store, llmSettings: llm, liveAISettings: live))
            .environmentObject(SpeakerProfileStore(directory: tempRoot, settings: voice))
            .environmentObject(voice)
            .environmentObject(SpeakerDirectory(directory: tempRoot))
        let main = MainWindow(controller: controller, store: store, home: AnyView(editing))
        let url = try await startRecording()
        XCTAssertEqual(store.recordings.first { $0.id == old.id }?.title, "Older")
        await controller.stopRecording()
        let id = try XCTUnwrap(row(for: url)?.id)
        try await waitFor { main.page.selection == .recording(id) }
        try await waitFor { self.store.recordings.first { $0.id == old.id }?.title == "Half-typed" }
        XCTAssertNotEqual(row(for: url)?.title, "Half-typed")
    }

    /// A short recording with no speech is deleted once it is transcribed.
    func test_the_window_goes_home_when_the_opened_recording_is_discarded() async throws {
        storage.skipsNamingSheet = true
        service.shouldAutoDropShortEmpty = { [storage = storage!] duration, text in
            storage.shouldAutoDrop(duration: duration, transcript: text)
        }
        await stub.setDefaultCanned([])
        await stub.setDefaultDelay(0.3)
        let main = MainWindow(controller: controller, store: store)
        for userMovedOn in [false, true] {
            let url = try await startRecording()
            await controller.stopRecording()
            let id = try XCTUnwrap(row(for: url)?.id)
            try await waitFor { main.page.selection == .recording(id) }
            if userMovedOn { main.page.selection = .queue }
            try await waitFor { self.row(for: url) == nil }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(main.page.selection, userMovedOn ? .queue : .home)
        }
    }

    /// Stop with the main window closed, through the app's own menu bar
    /// wiring. The window comes back with the recording. It takes focus only
    /// for the menu's own Stop: any other can come while the user is in a call.
    func test_a_closed_main_window_comes_back_with_the_recording() async throws {
        storage.skipsNamingSheet = true
        var activations = 0
        let windows = MenuBarWindowController(defaults: isolatedDefaults(), activate: { activations += 1 })
        let delegate = MilaAppDelegate(menuBarWindow: windows)
        let language = RecordingLanguageSettings(defaults: isolatedDefaults())
        delegate.configureMenuBar(
            actions: controller, transcription: service, liveAISettings: live, session: session,
            postRecording: coordinator, shareImporter: RecordingShareImporter(store: store),
            configImporter: MilaConfigImporter(
                remote: RemoteTranscriptionSettings(defaults: isolatedDefaults()), language: language,
                liveAI: live, diarization: DiarizationSettings(defaults: isolatedDefaults()),
                meetingDetection: MeetingDetectionSettings(defaults: isolatedDefaults())),
            store: store)
        let main = MainWindow(controller: controller, store: store)
        windows.attach(window: main.window)
        defer { windows.detach(window: main.window) }

        for fromMenu in [false, true] {
            main.window.shown = false
            activations = 0
            let url = try await startRecording()
            try await waitFor { delegate.menuBar.canStop }
            if fromMenu {
                delegate.menuBar.performRecord(stopRequested: true)
            } else {
                await controller.stopRecording()
            }
            try await waitFor { main.window.shown }
            let id = try XCTUnwrap(row(for: url)?.id)
            try await waitFor { main.page.selection == .recording(id) }
            XCTAssertEqual(activations, fromMenu ? 1 : 0)
            try await waitFor { !self.controller.isFinalizingRecording }
        }
    }

    // MARK: - Helpers

    private func isolatedDefaults() -> UserDefaults {
        let name = "SkipNamingSheetTests.\(UUID())"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func startRecording() async throws -> URL {
        let url = store.freshAudioURL(suggestedName: "SkipNamingSheet-\(UUID())")
        try TestSupport.writeStereo48kSineWav(at: url, durationSeconds: 0.4)
        await controller.startFakeRecordingForTesting(outputURL: url)
        XCTAssertTrue(controller.isRecording)
        return url
    }

    /// By stem: the audio is compressed to `.m4a` after transcription.
    private func row(for url: URL) -> Recording? {
        let stem = url.deletingPathExtension().lastPathComponent
        return store.recordings.first { ($0.audioFileName as NSString).deletingPathExtension == stem }
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool,
                         line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out", line: line)
        throw CancellationError()
    }
}

/// The part of the main window that opens a saved recording, in a window that
/// is never put on screen.
@MainActor
private final class MainWindow {
    final class Page: ObservableObject {
        @Published var selection: SidebarSelection? = .home
    }

    private struct Content: View {
        @ObservedObject var page: Page
        let home: AnyView
        var body: some View {
            Group { if page.selection == .home { home } else { Color.clear } }
                .modifier(OpenSavedRecording(selection: $page.selection))
        }
    }

    /// Records being shown instead of appearing.
    final class Window: NSWindow {
        var shown = false
        override var isVisible: Bool { shown }
        override func orderFrontRegardless() { shown = true }
        override func makeKeyAndOrderFront(_ sender: Any?) { shown = true }
    }

    let page = Page()
    let window = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                        styleMask: [.titled], backing: .buffered, defer: false)

    init(controller: QuickActionsController, store: RecordingStore, home: AnyView = AnyView(Color.clear)) {
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Content(page: page, home: home)
            .environmentObject(controller).environmentObject(store))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }
}
