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

    /// The page is up while Stop is still working on the transcript. Clicking
    /// Transcribe then would transcribe the recording twice.
    func test_transcribe_waits_until_the_transcript_is_final_or_queued() async throws {
        storage.skipsNamingSheet = true
        for liveOn in [false, true] {
            live.transcribeWhileRecording = liveOn
            let url = try await startRecording()
            if liveOn {
                transcriber.start(language: "en")
                transcriber.ingest(ArraySlice(Array(repeating: Float(0.3), count: 32_000)))
            }
            var log: [String] = []
            let opened = controller.$savedRecordingToOpen.compactMap { $0 }.sink { [service = service!] id in
                log.append(service.preparingTranscriptIDs == [id] ? "opened, preparing" : "opened")
            }
            let ready = service.$preparingTranscriptIDs.dropFirst().filter(\.isEmpty).sink { [unowned self] _ in
                let row = row(for: url)
                let isQueued = row.map { service.pendingIDs.contains($0.id) || service.activeRecordingID == $0.id }
                log.append(row?.status == .completed ? "final" : isQueued == true ? "queued" : "neither")
            }
            await controller.stopRecording()
            await controller.awaitFinalizeTails()
            XCTAssertEqual(log, ["opened, preparing", liveOn ? "final" : "queued"])
            opened.cancel()
            ready.cancel()
            _ = controller.takeSavedRecordingToOpen()
            await service.waitForIdle()
        }
    }

    /// With more than three live speakers, their labels are worked out again
    /// after Stop, from the transcript as it is now. A merge made meanwhile
    /// would be undone.
    func test_the_page_stays_locked_until_the_speakers_are_final() async throws {
        let python = tempRoot.appendingPathComponent("python3")
        try "#!/bin/sh\nexit 1\n".write(to: python, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        // Looks installed, but the pass itself fails and keeps the labels.
        for package in ["torch", "torchaudio"] {
            let folder = tempRoot.appendingPathComponent(package)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("__init__.py"))
        }
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: "diarization.enabled")
        defaults.set(python.path, forKey: "diarization.pythonPath")
        let service = TranscriptionService(
            store: store, modelManager: ModelManager(modelsDirectory: tempRoot.appendingPathComponent("Models"),
                                                     defaults: isolatedDefaults()),
            diarizationSettings: DiarizationSettings(defaults: defaults, bootstrap: DiarizationBootstrap(
                bundledPython: python.path, sitePackages: tempRoot)),
            remoteSettings: RemoteTranscriptionSettings(defaults: isolatedDefaults()), engine: stub)
        XCTAssertTrue(service.isDiarizationConfigured)
        let controller = QuickActionsController(
            session: RecordingSession(), store: store, transcription: service,
            languageSettings: RecordingLanguageSettings(defaults: isolatedDefaults()),
            postRecording: coordinator)
        let url = store.freshAudioURL(suggestedName: "speakers")
        try TestSupport.writeStereo48kSineWav(at: url, durationSeconds: 0.4)
        let recording = Recording(
            title: "New", source: .meeting, audioFileName: url.lastPathComponent, status: .completed,
            segments: (0..<4).map {
                TranscriptSegment(start: Double($0), end: Double($0 + 1), text: "line", speaker: "SPEAKER_0\($0)")
            }, fullText: "line line line line")
        store.add(recording)
        service.beginPreparingTranscript(recording.id)

        controller.finalizeTail(for: recording, liveTranscriptIsAuthoritative: true)
        XCTAssertTrue(service.isAwaitingSpeakerFinalization(recording.id))
        XCTAssertTrue(service.preparingTranscriptIDs.contains(recording.id))
        await controller.awaitFinalizeTails()
        XCTAssertFalse(service.isAwaitingSpeakerFinalization(recording.id))
        XCTAssertTrue(service.preparingTranscriptIDs.isEmpty)
    }

    /// Compares pictures: the two pages differ only in what Transcribe being
    /// off changes.
    func test_the_page_turns_transcribe_off_while_the_transcript_is_prepared() throws {
        let recording = liveRecording("hello", status: .pending)
        let ready = try picture(of: recording)
        XCTAssertEqual(ready, try picture(of: recording))
        service.beginPreparingTranscript(recording.id)
        XCTAssertNotEqual(ready, try picture(of: recording))
    }

    /// Until Stop has finished with the live transcript, its speakers have no
    /// names yet, and merging or naming them would be overwritten.
    func test_the_page_hides_the_live_transcript_until_stop_has_finished_with_it() throws {
        func looksTheSame(_ status: TranscriptionStatus) throws -> Bool {
            // As if there were no text at all: it can't be exported either.
            let pictures = try ["hello", "goodbye", ""].map { text in
                let recording = liveRecording(text, status: status)
                service.beginPreparingTranscript(recording.id)
                return try picture(of: recording)
            }
            return Set(pictures).count == 1
        }
        XCTAssertTrue(try looksTheSame(.running), "the text is not shown")
        // Finished, but waiting for the drive with the audio.
        XCTAssertFalse(try looksTheSame(.completed), "the text is shown")
    }

    /// Builds the right-click menu of a recording in a list, without showing it.
    func test_the_right_click_menu_offers_nothing_that_needs_the_finished_transcript() throws {
        let recording = liveRecording("hello", status: .running)
        func enabledItems() throws -> [String] {
            let row = Text("row").frame(width: 200, height: 200)
                .recordingContextMenu(recording: recording, selection: .constant(.home))
                .environmentObject(RecordingMultiSelection())
            let main = MainWindow(controller: controller, store: store, home: withPageObjects(row))
            let view = try XCTUnwrap(main.window.contentView)
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: NSPoint(x: 100, y: 100), modifierFlags: [], timestamp: 0,
                windowNumber: main.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let menu = try XCTUnwrap(view.hitTest(NSPoint(x: 100, y: 100))?.menu(for: click))
            menu.update()
            return ["Re-transcribe (", "Re-transcribe in", "Send to", "Export Subtitles"].filter { title in
                menu.items.contains { $0.title.hasPrefix(title) && $0.isEnabled }
            }
        }
        XCTAssertEqual(try enabledItems(), ["Re-transcribe (", "Re-transcribe in", "Send to", "Export Subtitles"])
        service.beginPreparingTranscript(recording.id)
        XCTAssertEqual(try enabledItems(), [])
    }

    private func liveRecording(_ text: String, status: TranscriptionStatus) -> Recording {
        let recording = Recording(title: "New", createdAt: Date(timeIntervalSince1970: 0), source: .microphone,
                                  audioFileName: "new.wav", status: status,
                                  segments: text.isEmpty ? [] : [TranscriptSegment(start: 0, end: 1, text: text)],
                                  fullText: text)
        store.add(recording)
        return recording
    }

    private func picture(of recording: Recording) throws -> Data {
        let main = MainWindow(controller: controller, store: store,
                              home: detailPage(RecordingDetailView(recording: recording)))
        let page = try XCTUnwrap(main.window.contentView)
        // Wide enough for every button in the header.
        main.window.setContentSize(NSSize(width: 800, height: 300))
        page.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
        page.cacheDisplay(in: page.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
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

    /// A second main window keeps its page: the menu bar brings back the
    /// first one, so that is where the recording has to be.
    func test_only_the_main_window_opens_the_recording() async throws {
        storage.skipsNamingSheet = true
        for mainComesFirst in [true, false] {
            let windows = MenuBarWindowController(defaults: isolatedDefaults(), activate: {})
            let first = MainWindow(controller: controller, store: store, menuBarWindow: windows)
            let last = MainWindow(controller: controller, store: store, menuBarWindow: windows)
            let (main, second) = mainComesFirst ? (first, last) : (last, first)
            windows.attach(window: main.window)
            defer { windows.detach(window: main.window) }
            let url = try await startRecording()
            await controller.stopRecording()
            let id = try XCTUnwrap(row(for: url)?.id)
            try await waitFor { main.page.selection == .recording(id) }
            XCTAssertEqual(second.page.selection, .home)
        }
    }

    /// Changing the page closes a dialog that belongs to it, with whatever
    /// was typed there.
    func test_the_recording_waits_for_an_open_dialog() async throws {
        storage.skipsNamingSheet = true
        let main = MainWindow(controller: controller, store: store)
        let popover = Popover(in: main.window)
        // One in another window, open all along, is no reason to wait.
        let elsewhere = Popover(in: NSWindow())
        elsewhere.open()
        for isPopover in [false, true] {
            main.page.selection = .home
            if isPopover { popover.open() } else { main.window.openSheet = NSWindow() }

            let url = try await startRecording()
            await controller.stopRecording()
            let id = try XCTUnwrap(row(for: url)?.id)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(main.page.selection, .home, "the dialog is still open (popover: \(isPopover))")

            if isPopover {
                popover.close()
            } else {
                main.window.openSheet = nil
                NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: main.window)
            }
            try await waitFor { main.page.selection == .recording(id) }
        }
    }

    /// The page changes by itself, possibly while the user is renaming
    /// another recording.
    func test_a_title_still_being_typed_is_kept_when_another_recording_opens() async throws {
        let title = try await titleAfterStop(whileEditing: "Older", typed: "Half-typed", suggested: nil)
        XCTAssertEqual(title, "Half-typed")
    }

    /// The title was clicked, but nothing typed, when a suggested one arrived.
    func test_a_title_editor_left_untouched_keeps_the_suggested_title() async throws {
        let title = try await titleAfterStop(whileEditing: "Older", typed: "Older", suggested: "Generated Title")
        XCTAssertEqual(title, "Generated Title")
    }

    /// Stops a recording while the page of another one is up with its title
    /// editor open, and returns that one's title afterwards.
    private func titleAfterStop(whileEditing title: String, typed: String,
                                suggested: String?) async throws -> String? {
        storage.skipsNamingSheet = true
        let old = Recording(title: title, source: .microphone, audioFileName: "older.wav",
                            status: .completed, fullText: "hello")
        store.add(old)
        let main = MainWindow(controller: controller, store: store, home: detailPage(
            RecordingDetailView(recording: old, isEditingTitle: true, titleDraft: typed,
                                titleBeforeEdit: title)))
        if let suggested {
            store.rename(old, to: suggested)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let url = try await startRecording()
        let before = store.recordings.first { $0.id == old.id }?.title
        XCTAssertEqual(before, suggested ?? title, "nothing is saved while the editor is open")
        await controller.stopRecording()
        let id = try XCTUnwrap(row(for: url)?.id)
        try await waitFor { main.page.selection == .recording(id) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotEqual(row(for: url)?.title, typed)
        return store.recordings.first { $0.id == old.id }?.title
    }

    private func detailPage(_ page: RecordingDetailView) -> AnyView {
        /// Follows the stored row, as the main window does.
        struct Live: View {
            let page: RecordingDetailView
            @EnvironmentObject var store: RecordingStore
            var body: some View {
                RecordingDetailView(recording: store.recordings.first { $0.id == page.recording.id } ?? page.recording,
                                    isEditingTitle: page.isEditingTitle, titleDraft: page.titleDraft,
                                    titleBeforeEdit: page.titleBeforeEdit)
            }
        }
        return withPageObjects(Live(page: page))
    }

    private func withPageObjects(_ view: some View) -> AnyView {
        let voice = VoiceRecognitionSettings(defaults: isolatedDefaults())
        return AnyView(view
            .environmentObject(service)
            .environmentObject(ModelManager(modelsDirectory: tempRoot.appendingPathComponent("Models"),
                                            defaults: isolatedDefaults()))
            .environmentObject(llm)
            .environmentObject(live)
            .environmentObject(RecordingSummarizer(store: store, llmSettings: llm, liveAISettings: live))
            .environmentObject(SpeakerProfileStore(directory: tempRoot, settings: voice))
            .environmentObject(voice)
            .environmentObject(SpeakerDirectory(directory: tempRoot)))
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
        let main = MainWindow(controller: controller, store: store, menuBarWindow: windows)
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
        var openSheet: NSWindow?
        override var attachedSheet: NSWindow? { openSheet }
    }

    let page = Page()
    let window = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                        styleMask: [.titled], backing: .buffered, defer: false)

    init(controller: QuickActionsController, store: RecordingStore,
         menuBarWindow: MenuBarWindowController? = nil, home: AnyView = AnyView(Color.clear)) {
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Content(page: page, home: home)
            .environmentObject(controller).environmentObject(store)
            .environment(\.menuBarWindow, menuBarWindow))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }
}

/// A popover that says it is open instead of appearing.
@MainActor
private final class Popover: NSPopover {
    private final class Window: NSWindow {
        weak var owner: NSWindow?
        override var parent: NSWindow? { get { owner } set { owner = newValue } }
    }

    private var isOpen = false
    private let window = Window()
    private let owner: NSWindow
    override var isShown: Bool { isOpen }

    init(in owner: NSWindow) {
        self.owner = owner
        super.init()
        contentViewController = NSViewController()
        contentViewController?.view = NSView()
        window.isReleasedWhenClosed = false
        window.owner = owner
        window.contentView = contentViewController?.view
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func open() {
        NotificationCenter.default.post(name: NSPopover.willShowNotification, object: self)
        isOpen = true
    }

    override func close() {
        isOpen = false
        NotificationCenter.default.post(name: NSPopover.didCloseNotification, object: self)
    }
}
