import AppKit
import AVFoundation
import Combine
import SwiftUI
import TranscriptionCore
import XCTest
@testable import Mila

/// Stop with "Save without asking for a name" on (#288): the recording is
/// saved and opened, and nothing asks for a name.
///
/// Every test goes through the real `stopRecording`. Only the microphone, the
/// speech engine and the AI are stand-ins. A full disk, a drive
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
    private var summarizer: RecordingSummarizer!
    private var organizer: RecordingOrganizer!
    private var controller: QuickActionsController!
    private var suites: [String] = []
    /// The transcripts sent for a summary.
    private var summaryInputs: [String] = []
    /// How often the AI was asked for a name.
    private var titleCalls = 0
    /// Set to hold the name back.
    private var titleGate: AsyncStream<Void>?

    override func setUp() async throws {
        try await super.setUp()
        suites = []
        summaryInputs = []
        titleCalls = 0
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
        coordinator = PostRecordingCoordinator(store: store, transcription: service)
        summarizer = RecordingSummarizer(
            store: store, llmSettings: llm, liveAISettings: live,
            runLLM: { [weak self] _, _, transcript, _, _, _, _, _, _, _, _ in
                self?.summaryInputs.append(transcript)
                return "A summary."
            })
        organizer = RecordingOrganizer(
            store: store, llm: llm, liveAI: live, toasts: ToastCenter(), defaults: isolatedDefaults(),
            runLLM: { [weak self] _ in
                self?.titleCalls += 1
                if let gate = self?.titleGate { for await _ in gate {} }
                return #"{"name": "Generated Title"}"#
            })
        // As in `MilaApp.init`.
        organizer.isWaitingForUser = { [weak coordinator] in coordinator?.isOpen(for: $0) ?? false }
        coordinator.onSaved = { [weak organizer] _ in organizer?.userSaved() }
        summarizer.onSummaryFinished = { [weak organizer] in organizer?.summaryFinished($0) }
        service.onTranscriptionCompleted = { [weak summarizer] recording, _ in summarizer?.summarizeIfNeeded(recording) }
        controller = QuickActionsController(
            session: session, store: store, transcription: service,
            languageSettings: RecordingLanguageSettings(defaults: isolatedDefaults()),
            postRecording: coordinator)
        controller.storageSettings = storage
        controller.liveAISettings = live
        controller.liveTranscriber = transcriber
        controller.llmSettings = llm
        controller.summarizer = summarizer
    }

    override func tearDown() async throws {
        await controller.awaitFinalizeTails()
        await service.waitForIdle()
        await finishAIWork()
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
                    coordinator.save(name: "")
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

    /// Compares pictures: the page offers to transcribe, or says that the
    /// transcript is on its way.
    func test_the_page_turns_transcribe_off_while_the_transcript_is_prepared() throws {
        llm.tool = .none
        let recording = liveRecording("", status: .pending)
        let ready = try picture(of: recording)
        XCTAssertEqual(ready, try picture(of: recording))
        service.beginPreparingTranscript(recording.id)
        XCTAssertNotEqual(ready, try picture(of: recording))
    }

    /// Until Stop has finished with the live transcript, its speakers have no
    /// names yet, and merging or naming them would be overwritten.
    func test_the_page_hides_the_live_transcript_until_stop_has_finished_with_it() throws {
        // Without an AI the page opens on the transcript.
        llm.tool = .none
        func looksTheSame(_ status: TranscriptionStatus) throws -> Bool {
            // As if there were no text at all: it can't be copied either.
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

    /// The summary is written once the speakers are known. A click before that
    /// would keep one with the wrong speakers.
    func test_the_page_offers_no_summary_until_the_speakers_are_known() throws {
        let recording = liveRecording("hello", status: .completed)
        let ready = try picture(of: recording)
        XCTAssertEqual(ready, try picture(of: recording))
        service.beginSpeakerFinalization(recording.id)
        XCTAssertNotEqual(ready, try picture(of: recording))
        service.endSpeakerFinalization(recording.id)
        XCTAssertEqual(ready, try picture(of: recording))
    }

    func test_voiceover_finds_the_more_menu() {
        setScreenReader(true)
        defer { setScreenReader(false) }
        let recording = liveRecording("hello", status: .completed)
        let main = MainWindow(controller: controller, store: store,
                              content: detailPage(RecordingDetailView(recording: recording)))
        main.window.setContentSize(NSSize(width: 800, height: 300))
        main.window.contentView?.layoutSubtreeIfNeeded()
        func contains(_ identifier: String, _ element: AnyObject) -> Bool {
            element.accessibilityIdentifier?() == identifier
                || element.accessibilityChildren?()?.contains { contains(identifier, $0 as AnyObject) } ?? false
        }
        XCTAssertTrue(contains("detail.copyTranscript", main.window.contentView!))
        XCTAssertTrue(contains("detail.more.menu", main.window.contentView!))
    }

    /// What the ⋯ on a recording's row offers, read as VoiceOver reads it.
    func test_a_recordings_menu_offers_nothing_that_needs_the_finished_transcript() throws {
        setScreenReader(true)
        defer { setScreenReader(false) }
        let recording = liveRecording("hello", status: .running)
        let audio = store.audioURL(for: recording)
        try Data([0]).write(to: audio)
        func enabledItems() throws -> [String] {
            let menu = RecordingMenu(recording: recording, close: {}, newFolder: {}, shareWithVoices: { _ in })
            let main = MainWindow(controller: controller, store: store, content: withPageObjects(menu))
            main.window.contentView?.layoutSubtreeIfNeeded()
            var found: [String] = []
            func visit(_ element: AnyObject) {
                if let id = element.accessibilityIdentifier?(), id.hasPrefix("menu."),
                   element.isAccessibilityEnabled?() == true { found.append(String(id.dropFirst(5))) }
                element.accessibilityChildren?()?.forEach { visit($0 as AnyObject) }
            }
            visit(try XCTUnwrap(main.window.contentView))
            return found.filter { !["Move to folder", "Stop transcribing"].contains($0) }
        }
        XCTAssertEqual(try enabledItems(), ["Re-process", "Re-process in English", "Save subtitles…", "Show in Finder"])
        try FileManager.default.removeItem(at: audio)
        XCTAssertEqual(try enabledItems(), ["Save subtitles…"], "the rest needs the audio file")
        try Data([0]).write(to: audio)
        service.beginPreparingTranscript(recording.id)
        XCTAssertEqual(try enabledItems(), ["Show in Finder"])
    }

    /// Home's rows could be opened by VoiceOver, those in the lists couldn't.
    func test_a_row_in_a_list_opens_when_voiceover_presses_it() throws {
        setScreenReader(true)
        defer { setScreenReader(false) }
        let recording = liveRecording("hello", status: .completed)
        var opened: SidebarSelection?
        let list = DefaultFolderListView(searchText: .constant(""), search: "",
                                         selection: Binding(get: { nil }, set: { opened = $0 }))
        let main = MainWindow(controller: controller, store: store, content: withPageObjects(list))
        main.window.setContentSize(NSSize(width: 800, height: 600))
        main.window.contentView?.layoutSubtreeIfNeeded()
        func row(in element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == "history.row.\(recording.title)" { return element }
            for child in element.accessibilityChildren?() ?? [] {
                if let found = row(in: child as AnyObject) { return found }
            }
            return nil
        }
        let found = try XCTUnwrap(row(in: main.window.contentView!))
        XCTAssertEqual(found.accessibilityRole?(), .button)
        XCTAssertEqual(found.accessibilityPerformPress?(), true)
        XCTAssertEqual(opened, .recording(recording.id))
    }

    func test_the_arrow_keys_skip_what_cannot_be_picked() {
        let items: [PopoverMenu.Item] = [.init("a", isEnabled: false) {}, .init("b") {}, .init("c", isEnabled: false) {}, .init("d") {}]
        func next(_ current: Int?, down: Bool) -> Int? { PopoverMenu.next(from: current, in: items, down: down) }
        XCTAssertEqual([next(nil, down: true), next(1, down: true), next(3, down: true)], [1, 3, 1])
        XCTAssertEqual([next(nil, down: false), next(3, down: false), next(1, down: false)], [3, 1, 3])
        XCTAssertNil(PopoverMenu.next(from: nil, in: [items[0]], down: true))
        XCTAssertNil(PopoverMenu.next(from: nil, in: [], down: true))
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
                              content: detailPage(RecordingDetailView(recording: recording)))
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
            coordinator.save(name: "")
        }
    }

    func test_the_sheet_of_an_older_recording_stays_open() async throws {
        let old = Recording(title: "Older", source: .microphone, audioFileName: "older.wav",
                            status: .completed, fullText: "hello")
        store.add(old)
        coordinator.present(old)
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
        let url = try await startRecording()
        await controller.stopBecauseOfSleep()
        XCTAssertEqual(controller.sleepInterruption?.recordingID, row(for: url)?.id)
        XCTAssertNil(controller.savedRecordingToOpen)
        XCTAssertNil(coordinator.pending)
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

    /// Named without a dialog to wait for, but only once there is a transcript.
    func test_the_ai_names_the_recording_after_its_transcript_is_ready() async throws {
        storage.skipsNamingSheet = true
        await stub.setDefaultDelay(0.3)
        let url = try await startRecording()
        await controller.stopRecording()
        let saved = try XCTUnwrap(row(for: url))
        XCTAssertTrue(saved.isNameTemporary)
        XCTAssertTrue(summaryInputs.isEmpty, "there is no transcript yet")
        try await waitFor { self.row(for: url)?.title == "Generated Title" }
        XCTAssertEqual(summaryInputs.count, 1)
        XCTAssertTrue(try XCTUnwrap(summaryInputs.first).contains("stub"))
        XCTAssertEqual(titleCalls, 1)
    }

    func test_a_title_typed_before_stop_is_kept() async throws {
        storage.skipsNamingSheet = true
        let url = try await startRecording()
        controller.nextRecordingTitle = "Weekly Sync"
        await controller.stopRecording()
        await controller.awaitFinalizeTails()
        await service.waitForIdle()
        await finishAIWork()
        XCTAssertEqual(row(for: url)?.title, "Weekly Sync")
        XCTAssertNil(row(for: url)?.pendingOrganizing, "asked for a folder only")
        XCTAssertEqual(controller.nextRecordingTitle, "", "not carried into the next recording")
    }

    func test_a_late_name_does_not_replace_a_title_typed_after_stop() async throws {
        storage.skipsNamingSheet = true
        let (gate, answer) = AsyncStream<Void>.makeStream()
        titleGate = gate
        let url = try await startRecording()
        await controller.stopRecording()
        try await waitFor { self.titleCalls == 1 }
        store.rename(try XCTUnwrap(row(for: url)), to: "My title")
        answer.finish()
        await finishAIWork()
        XCTAssertEqual(row(for: url)?.title, "My title")
    }

    /// Nothing deleted goes to the AI: there is no Discard here that stops the
    /// work, as there is in the save dialog.
    func test_a_recording_deleted_before_its_transcript_is_final_is_not_sent_for_a_name() async throws {
        storage.skipsNamingSheet = true
        live.transcribeWhileRecording = true
        for isDeleted in [false, true] {
            (summaryInputs, titleCalls) = ([], 0)
            let url = try await startRecording()
            transcriber.start(language: "en")
            await stub.setDefaultDelay(0.5)
            transcriber.ingest(ArraySlice(Array(repeating: Float(0.3), count: 32_000)))
            let stop = Task { await controller.stopRecording() }
            try await waitFor { [self] in controller.takeSavedRecordingToOpen() != nil }
            let saved = try XCTUnwrap(row(for: url))
            XCTAssertTrue(service.preparingTranscriptIDs.contains(saved.id), "the transcript isn't final yet")
            if isDeleted { store.softDelete(saved) }
            await stop.value
            await controller.awaitFinalizeTails()
            await finishAIWork()
            XCTAssertEqual(row(for: url)?.status, .completed)
            XCTAssertEqual(row(for: url)?.fullText.isEmpty, false)
            XCTAssertEqual(titleCalls, isDeleted ? 0 : 1, "deleted: \(isDeleted)")
        }
    }

    func test_a_recording_deleted_while_the_ai_answers_keeps_its_title() async throws {
        storage.skipsNamingSheet = true
        let (gate, answer) = AsyncStream<Void>.makeStream()
        titleGate = gate
        let url = try await startRecording()
        await controller.stopRecording()
        try await waitFor { self.titleCalls == 1 }
        let saved = try XCTUnwrap(row(for: url))
        store.softDelete(saved)
        answer.finish()
        await finishAIWork()
        XCTAssertEqual(row(for: url)?.title, saved.title)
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

    /// Home shows the recording that is running now, or about to: a microphone
    /// can take seconds to start. One that waited for a dialog doesn't take its
    /// place.
    func test_a_recording_that_waited_does_not_open_over_a_newer_one() async throws {
        storage.skipsNamingSheet = true
        let main = MainWindow(controller: controller, store: store)
        func stopBehindADialog() async throws {
            main.window.openSheet = NSWindow()
            _ = try await startRecording()
            await controller.stopRecording()
        }
        func closeTheDialog() async throws {
            main.window.openSheet = nil
            NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: main.window)
            try await waitFor { [self] in controller.savedRecordingToOpen == nil }
        }

        // Held while starting, and then failing.
        try await stopBehindADialog()
        let (gate, release) = AsyncStream<Void>.makeStream()
        controller.microphonePermissionOverride = { true }
        session.mic.bringUpOverride = {
            for await _ in gate {}
            throw MicrophoneError.noInputDevice
        }
        let start = Task { await controller.toggleRecord(microphone: true, appAudio: false) }
        try await waitFor { [self] in controller.isStartingRecording }
        try await closeTheDialog()
        XCTAssertEqual(main.page.selection, .home, "starting")
        release.finish()
        await start.value

        main.page.selection = .home
        try await stopBehindADialog()
        let newer = try await startRecording()
        try await closeTheDialog()
        XCTAssertEqual(main.page.selection, .home, "running")

        await controller.stopRecording()
        let id = try XCTUnwrap(row(for: newer)?.id)
        try await waitFor { main.page.selection == .recording(id) }
    }

    /// The page isn't changed under someone who types on it, now or later. The
    /// recording is in the sidebar.
    func test_typing_on_another_recordings_page_keeps_that_page() async throws {
        storage.skipsNamingSheet = true
        let (older, main) = try olderRecordingPage(typed: "Older")
        main.window.isKey = true
        let typing = try main.focusTextField()
        _ = try await startRecording()
        typing.selectAll(nil)
        typing.insertText("Half", replacementRange: typing.selectedRange())
        await controller.stopRecording()
        try await waitFor { [self] in controller.savedRecordingToOpen == nil }
        XCTAssertEqual(main.page.selection, .recording(older.id))

        typing.insertText("-typed", replacementRange: typing.selectedRange())
        XCTAssertIdentical(main.window.firstResponder, typing)
        XCTAssertEqual(typing.string, "Half-typed")
        main.window.makeFirstResponder(nil)
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: main.window)
        try await waitFor { [self] in store.recordings.first { $0.id == older.id }?.title == "Half-typed" }
        XCTAssertEqual(main.page.selection, .recording(older.id))
    }

    /// The window keeps its focused field when the user goes to another app or
    /// closes it, but then nobody types there. The menu's own Stop makes a
    /// closed window key again.
    func test_a_title_editor_left_open_does_not_hold_the_recording_up() async throws {
        storage.skipsNamingSheet = true
        for (isClosed, fromMenu) in [(false, false), (false, true), (true, false), (true, true)] {
            let windows = MenuBarWindowController(defaults: isolatedDefaults(), activate: {})
            let delegate = appMenuBar(windows)
            let (_, main) = try olderRecordingPage(typed: "Older", menuBarWindow: windows)
            windows.attach(window: main.window)
            defer {
                windows.detach(window: main.window)
                main.window.contentView = nil
            }
            main.window.shown = !isClosed
            _ = try main.focusTextField()

            let url = try await startRecording()
            try await waitFor { delegate.menuBar.canStop }
            if fromMenu {
                delegate.menuBar.performRecord(stopRequested: true)
            } else {
                await controller.stopRecording()
            }
            try await waitFor { [self] in row(for: url) != nil && controller.savedRecordingToOpen == nil }
            let id = try XCTUnwrap(row(for: url)?.id)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(main.page.selection, .recording(id), "closed: \(isClosed), from the menu: \(fromMenu)")
            XCTAssertEqual(main.window.isKeyWindow, isClosed && fromMenu)
            try await waitFor { !self.controller.isFinalizingRecording }
        }
    }

    /// The meeting name field on Home often still has the focus at Stop, and
    /// the search field after a recording was found with it.
    func test_a_focused_field_that_is_not_on_a_recordings_page_does_not_hold_it_up() async throws {
        storage.skipsNamingSheet = true
        let home = MainWindow(controller: controller, store: store, content: homePage())
        home.window.isKey = true
        var url = try await startRecording()
        // Home asks for the name while it records.
        try await waitFor { home.textField != nil }
        let name = try home.focusTextField()
        name.insertText("Weekly", replacementRange: name.selectedRange())
        XCTAssertEqual(controller.nextRecordingTitle, "Weekly")
        XCTAssertIdentical(home.window.firstResponder, name)
        await controller.stopRecording()
        var id = try XCTUnwrap(row(for: url)?.id)
        try await waitFor { home.page.selection == .recording(id) }
        home.window.contentView = nil

        let (_, main) = try olderRecordingPage(typed: nil)
        main.window.isKey = true
        let toolbar = NSTitlebarAccessoryViewController()
        toolbar.view = NSTextField(string: "older")
        main.window.addTitlebarAccessoryViewController(toolbar)
        XCTAssertTrue(main.window.makeFirstResponder(toolbar.view))
        url = try await startRecording()
        await controller.stopRecording()
        id = try XCTUnwrap(row(for: url)?.id)
        try await waitFor { main.page.selection == .recording(id) }
    }

    /// An import can change the page while a title is being typed.
    func test_a_title_still_being_typed_is_kept_when_the_page_changes() async throws {
        let (older, main) = try olderRecordingPage(typed: "Half-typed")
        XCTAssertEqual(store.recordings.first { $0.id == older.id }?.title, "Older", "the editor is still open")
        main.page.selection = .home
        try await waitFor { [self] in store.recordings.first { $0.id == older.id }?.title == "Half-typed" }
    }

    /// The title was clicked, but nothing typed, when a suggested one arrived.
    func test_a_title_editor_left_untouched_keeps_the_suggested_title() async throws {
        let (older, main) = try olderRecordingPage(typed: "Older")
        store.rename(older, to: "Generated Title")
        try await Task.sleep(nanoseconds: 100_000_000)
        main.page.selection = .home
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(store.recordings.first { $0.id == older.id }?.title, "Generated Title")
    }

    /// The page of a recording titled "Older", with its title editor open and
    /// `typed` in it, or closed.
    private func olderRecordingPage(typed: String?, menuBarWindow: MenuBarWindowController? = nil)
        throws -> (Recording, MainWindow) {
        let older = Recording(title: "Older", source: .microphone, audioFileName: "older.wav",
                              status: .completed, fullText: "hello")
        store.add(older)
        let page = detailPage(RecordingDetailView(recording: older, isEditingTitle: typed != nil,
                                                  titleDraft: typed ?? "", titleBeforeEdit: "Older"))
        return (older, MainWindow(controller: controller, store: store, menuBarWindow: menuBarWindow,
                                  showing: .recording(older.id), content: page))
    }

    private func homePage() -> AnyView {
        AnyView(withPageObjects(HomeView(selection: .constant(.home)))
            .environmentObject(session)
            .environmentObject(session.meters)
            .environmentObject(RecordingLanguageSettings(defaults: isolatedDefaults()))
            .environmentObject(HotkeySettings(defaults: isolatedDefaults()))
            .environmentObject(AudioInputSettings(defaults: isolatedDefaults()))
            .environmentObject(SetupGuide(defaults: isolatedDefaults(), isNewUser: false, canUseTools: { true }))
            .defaultAppStorage(isolatedDefaults()))
    }

    private func detailPage(_ page: RecordingDetailView) -> AnyView {
        /// Follows the stored row, as the main window does.
        struct Live: View {
            let page: RecordingDetailView
            @EnvironmentObject var store: RecordingStore
            var body: some View {
                RecordingDetailView(recording: store.recordings.first { $0.id == page.recording.id } ?? page.recording,
                                    clock: page.clock, reading: page.reading, isEditingTitle: page.isEditingTitle, titleDraft: page.titleDraft,
                                    titleBeforeEdit: page.titleBeforeEdit)
            }
        }
        return withPageObjects(Live(page: page))
    }

    private func withPageObjects(_ view: some View) -> AnyView {
        let voice = VoiceRecognitionSettings(defaults: isolatedDefaults())
        let connections = ToolConnections(program: FakeClaude(), assistantName: { "Claude" }, openURL: { _ in },
                                          defaults: isolatedDefaults())
        let calendar = CalendarEvents(connections: connections)
        let afterMeeting = AfterMeetingSettings(defaults: isolatedDefaults())
        return AnyView(view
            .environmentObject(connections)
            .environmentObject(calendar)
            .environmentObject(afterMeeting)
            .environmentObject(AfterMeetingRunner(store: store, settings: afterMeeting, connections: connections,
                                                  calendar: calendar, folder: tempRoot.appendingPathComponent("attempts")))
            .environmentObject(VisualsHub(store: store, transcriber: transcriber, transcription: service, session: session,
                                          language: RecordingLanguageSettings(defaults: isolatedDefaults()),
                                          llm: llm, liveAI: live))
            .environmentObject(service)
            .environmentObject(RecordingLanguageSettings(defaults: isolatedDefaults()))
            .environmentObject(ModelManager(modelsDirectory: tempRoot.appendingPathComponent("Models"),
                                            defaults: isolatedDefaults()))
            .environmentObject(llm)
            .environmentObject(live)
            .environmentObject(summarizer)
            .environmentObject(organizer)
            .environmentObject(FolderSorter(store: store, llm: llm, liveAI: live, toasts: ToastCenter(),
                                            defaults: isolatedDefaults()))
            .environmentObject(SpeakerProfileStore(directory: tempRoot, settings: voice))
            .environmentObject(voice)
            .environmentObject(SpeakerDirectory(directory: tempRoot))
            .environmentObject(RecordingMultiSelection())
            .environmentObject(ToastCenter()))
    }

    // MARK: - Playing it right after Stop

    /// The page opens right after Stop, so the audio can be playing when it is
    /// compressed into another file.
    func test_playback_carries_on_when_the_audio_is_compressed() async throws {
        for playing in [true, false] {
            let page = try playerPage(speed: 1.5)
            try await page.play(from: 30)
            if !playing { try await page.pause() }
            let before = page.player.currentTime().seconds
            let (button, sliderStart, bar) = (page.picture(of: .button), page.picture(of: .sliderStart), page.picture(of: .bar))

            await store.compressRecordingAudio(id: page.id)
            XCTAssertEqual(store.recordings.first { $0.id == page.id }.map { ($0.audioFileName as NSString).pathExtension }, "m4a")
            // At 0:00 the slider's knob would be in this part of the picture.
            let end = Date().addingTimeInterval(0.5)
            while Date() < end {
                guard page.picture(of: .sliderStart) == sliderStart else {
                    XCTFail("the slider went back to the start (playing: \(playing))")
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(page.playing.count, playing ? 1 : 0, "players running (playing: \(playing))")
            XCTAssertEqual(page.picture(of: .button), button, "Play or Pause (playing: \(playing))")
            if !playing {
                XCTAssertEqual(page.picture(of: .bar), bar, "the same position is shown")
                page.player.play()
            }
            XCTAssertEqual(page.player.rate, 1.5, "playing: \(playing)")
            XCTAssertEqual((page.player.currentItem?.asset as? AVURLAsset)?.url.pathExtension, "m4a")
            XCTAssertGreaterThanOrEqual(page.player.currentTime().seconds, before - 0.1, "playing: \(playing)")
        }
    }

    /// Only the same audio carries on. Audio cut by "End Conversation Here",
    /// other audio from an import, and another recording start over, paused.
    func test_other_audio_starts_over() async throws {
        let changes: [(String, (PlayerPage) async throws -> Void)] = [
            ("trim", { [self] page in
                let outcome = await store.trimAudio(recordingID: page.id, toSeconds: 40)
                guard case .trimmed = outcome else { return XCTFail("\(outcome)") }
            }),
            ("import", { [self] page in
                var row = try XCTUnwrap(store.recordings.first { $0.id == page.id })
                row.audioFileName = "imported-\(UUID()).wav"
                try writeSilence(seconds: 60, to: store.audioURL(for: row))
                XCTAssertEqual(store.upsertImported(row), .saved)
            }),
            ("another recording", { [self] page in page.show(try silentRecording()) }),
        ]
        for (name, change) in changes {
            let page = try playerPage(speed: 1)
            try await page.play(from: 30)
            try await change(page)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(page.playing.isEmpty, name)
            XCTAssertEqual(page.player.currentTime().seconds, 0, name)
        }
    }

    /// The position is past the end of the new file: playback stops there.
    func test_playback_stops_at_the_end_of_a_shorter_file() async throws {
        let page = try playerPage(speed: 1)
        try await page.play(from: 30)
        var row = try XCTUnwrap(store.recordings.first { $0.id == page.id })
        row.audioFileName = (row.audioFileName as NSString).deletingPathExtension + ".m4a"
        row.duration = 2
        try writeSilence(seconds: 2, to: store.audioURL(for: row))
        XCTAssertTrue(store.update(row))
        try await waitFor { page.playing.isEmpty }
        XCTAssertLessThanOrEqual(page.player.currentTime().seconds, 2.05)
    }

    /// Stop opens the page also when the recordings drive is gone. An
    /// `AVPlayerItem` made then stays failed, even with the file back.
    func test_play_works_once_the_recordings_drive_is_back() async throws {
        let recording = try silentRecording()
        let url = store.audioURL(for: recording)
        let elsewhere = tempRoot.appendingPathComponent("unplugged.wav")
        try FileManager.default.moveItem(at: url, to: elsewhere)
        let page = try playerPage(speed: 1.5, showing: recording)
        try await waitFor { page.player.currentItem?.status == .failed }
        try await waitFor { page.has("detail.playback.missing") }
        XCTAssertFalse(page.isEnabled("Play"), "Play does nothing without the file")

        try FileManager.default.moveItem(at: elsewhere, to: url)
        try await waitFor { page.isEnabled("Play") }
        XCTAssertFalse(page.has("detail.playback.missing"))
        try await page.press("Play")
        try await waitFor { page.player.currentTime().seconds > 0.2 }
        XCTAssertEqual(page.playing.count, 1)
        XCTAssertEqual(page.player.rate, 1.5)
    }

    /// The open file plays on after it is gone, and Pause is off then.
    func test_the_sound_stops_when_the_file_turns_out_to_be_missing() async throws {
        let recording = try silentRecording()
        let url = store.audioURL(for: recording)
        let elsewhere = tempRoot.appendingPathComponent("moved.wav")
        let page = try playerPage(speed: 1, showing: recording)
        try await page.play(from: 30)
        try FileManager.default.moveItem(at: url, to: elsewhere)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await waitFor { page.has("detail.playback.missing") }
        XCTAssertTrue(page.playing.isEmpty)

        // The same when Play is what finds it out.
        try FileManager.default.moveItem(at: elsewhere, to: url)
        try await waitFor { page.isEnabled("Play") }
        try FileManager.default.moveItem(at: url, to: elsewhere)
        try await page.press("Play")
        try await waitFor { page.has("detail.playback.missing") }
        XCTAssertTrue(page.playing.isEmpty)
    }

    func test_play_goes_on_after_a_pause_with_the_same_file() async throws {
        let page = try playerPage(speed: 1)
        try await page.play(from: 30)
        let item = page.player.currentItem
        try await page.press("Pause")
        XCTAssertTrue(page.playing.isEmpty)
        try await page.press("Play")
        XCTAssertEqual(page.playing.count, 1)
        XCTAssertIdentical(page.player.currentItem, item)
        XCTAssertEqual(page.player.currentTime().seconds, 30, accuracy: 8)
    }

    // MARK: - The page of one recording

    /// Playing drew the whole page 30 times a second, and every row read the
    /// whole transcript again: a full core for a long recording.
    func test_playing_draws_the_page_again_only_for_another_line() async throws {
        llm.tool = .none    // opens on the transcript
        let lines = (0..<40).map { TranscriptSegment(start: Double($0), end: Double($0) + 1, text: "Line \($0)", speaker: "SPEAKER_0\($0 % 2)") }
        let recording = Recording(title: "Long", duration: 40, source: .microphone, audioFileName: "long.wav",
                                  status: .completed, segments: lines, fullText: lines.map(\.text).joined(separator: " "))
        try writeSilence(seconds: 1, to: store.audioURL(for: recording))
        store.add(recording)
        let (clock, reading) = (PlaybackClock(), TranscriptReading())
        let main = MainWindow(controller: controller, store: store,
                              content: detailPage(RecordingDetailView(recording: recording, clock: clock, reading: reading)))
        main.window.setContentSize(NSSize(width: 800, height: 500))
        func play(_ times: [Double]) async throws -> Int {
            let before = reading.questions
            for time in times {
                clock.time = time
                main.window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            for _ in 0..<5 {
                try await Task.sleep(nanoseconds: 50_000_000)
                main.window.contentView?.layoutSubtreeIfNeeded()
            }
            return reading.questions - before
        }
        _ = try await play([3.01])
        try await Task.sleep(nanoseconds: 300_000_000)
        let onOneLine = try await play((1...30).map { 3.01 + Double($0) / 31 })
        XCTAssertEqual(onOneLine, 0, "the page was drawn again while one line played")
        let onAnotherLine = try await play([4.5])
        XCTAssertGreaterThan(onAnotherLine, 0, "the line being played is not marked")
        XCTAssertEqual(reading.readings, 1, "the transcript was read again")
    }

    /// The notes of the earlier transcript stay while a new one is made, and
    /// nothing on them said so.
    func test_the_notes_say_that_the_transcript_is_being_written_again() async throws {
        setScreenReader(true)
        defer { setScreenReader(false) }
        let recording = try silentRecording(summary: "The team agreed to ship next week.")
        let main = MainWindow(controller: controller, store: store,
                              content: detailPage(RecordingDetailView(recording: recording)))
        main.window.setContentSize(NSSize(width: 800, height: 500))
        XCTAssertFalse(contains("recording.stopTranscribing", in: main))
        await stub.setDefaultDelay(1)
        await stub.setDefaultCanned([TranscriptSegment(start: 0, end: 1, text: "hello again")])
        service.reprocess(recording.id, withAI: false)
        try await waitFor { self.contains("recording.stopTranscribing", in: main) }
        await service.waitForIdle()
        try await waitFor { !self.contains("recording.stopTranscribing", in: main) }
    }

    /// A click on something that takes no focus left the title editor open.
    func test_a_click_elsewhere_closes_the_title_editor_and_keeps_the_name() async throws {
        let (older, main) = try olderRecordingPage(typed: "Typed name")
        main.window.setContentSize(NSSize(width: 800, height: 500))
        let field = try XCTUnwrap(main.textField)
        let inside = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
        for (point, name) in [(inside, "Older"), (NSPoint(x: 400, y: 100), "Typed name")] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: main.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            clickWatcher(in: main)?.clicked(click)
            XCTAssertEqual(store.recordings.first { $0.id == older.id }?.title, name)
        }
        try await waitFor { main.textField == nil }
    }

    func test_voiceover_can_press_the_title() async throws {
        setScreenReader(true)
        defer { setScreenReader(false) }
        let (_, main) = try olderRecordingPage(typed: nil)
        main.window.setContentSize(NSSize(width: 800, height: 500))
        var title: AnyObject?
        try await waitFor {
            title = self.element("detail.title.label", in: main)
            return title != nil
        }
        XCTAssertEqual(title?.accessibilityPerformPress?(), true)
        try await waitFor { main.textField != nil }
    }

    private func clickWatcher(in main: MainWindow) -> ClickOutside.Watcher? {
        func find(_ view: NSView) -> ClickOutside.Watcher? {
            view as? ClickOutside.Watcher ?? view.subviews.lazy.compactMap(find).first
        }
        return main.window.contentView.flatMap(find)
    }

    /// The name in a line is a link, which VoiceOver read as dimmed.
    func test_voiceover_reads_a_line_with_its_speaker_as_one_text() async throws {
        setScreenReader(true)
        defer { setScreenReader(false) }
        llm.tool = .none    // opens on the transcript
        let recording = Recording(title: "Call", duration: 1, source: .microphone, audioFileName: "call.wav", status: .completed,
                                  segments: [.init(start: 0, end: 1, text: "Hello there.", speaker: "SPEAKER_00")], fullText: "Hello there.")
        try writeSilence(seconds: 1, to: store.audioURL(for: recording))
        store.add(recording)
        let main = MainWindow(controller: controller, store: store, content: detailPage(RecordingDetailView(recording: recording)))
        main.window.setContentSize(NSSize(width: 800, height: 500))
        main.window.contentView?.layoutSubtreeIfNeeded()
        var texts: [String] = [], links = 0
        func read(_ element: AnyObject) {
            if let label = element.accessibilityLabel?() { texts.append(label) }
            let value = Selector(("accessibilityValue"))
            if element.responds?(to: value) == true, let text = element.perform(value)?.takeUnretainedValue() as? String { texts.append(text) }
            if element.accessibilityRole?() == .link { links += 1 }
            element.accessibilityChildren?()?.forEach { read($0 as AnyObject) }
        }
        read(try XCTUnwrap(main.window.contentView))
        XCTAssertTrue(texts.contains("דובר א׳: Hello there."), "\(texts)")
        XCTAssertEqual(links, 0)
    }

    private func contains(_ identifier: String, in main: MainWindow) -> Bool { element(identifier, in: main) != nil }

    private func element(_ identifier: String, in main: MainWindow) -> AnyObject? {
        func find(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == identifier { return element }
            return element.accessibilityChildren?()?.lazy.compactMap { find($0 as AnyObject) }.first
        }
        main.window.contentView?.layoutSubtreeIfNeeded()
        return main.window.contentView.flatMap(find)
    }

    private func playerPage(speed: Double, showing recording: Recording? = nil) throws -> PlayerPage {
        let defaults = isolatedDefaults()
        defaults.set(speed, forKey: "detail.playback.speed")
        return PlayerPage(try recording ?? silentRecording()) { [self] content in
            MainWindow(controller: controller, store: store,
                       content: AnyView(withPageObjects(content).defaultAppStorage(defaults)))
        }
    }

    private func silentRecording(summary: String? = nil) throws -> Recording {
        var recording = Recording(title: "Silence", duration: 60, source: .microphone,
                                  audioFileName: "silence-\(UUID()).wav", status: .completed, fullText: "hello")
        recording.summary = summary
        try writeSilence(seconds: 60, to: store.audioURL(for: recording))
        store.add(recording)
        return recording
    }

    /// Silent, so nothing is heard on the Mac that runs the tests.
    private func writeSilence(seconds: Double, to url: URL) throws {
        let isWAV = url.pathExtension == "wav"
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: isWAV ? kAudioFormatLinearPCM : kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(seconds * 16_000)))
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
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

    private func appMenuBar(_ windows: MenuBarWindowController) -> MilaAppDelegate {
        let delegate = MilaAppDelegate(menuBarWindow: windows)
        let language = RecordingLanguageSettings(defaults: isolatedDefaults())
        delegate.configureMenuBar(
            actions: controller, transcription: service, liveAISettings: live, session: session,
            postRecording: coordinator, shareImporter: RecordingShareImporter(store: store),
            configImporter: MilaConfigImporter(
                remote: RemoteTranscriptionSettings(defaults: isolatedDefaults()), language: language,
                liveAI: live, llm: llm, diarization: DiarizationSettings(defaults: isolatedDefaults()),
                meetingDetection: MeetingDetectionSettings(defaults: isolatedDefaults())),
            store: store)
        return delegate
    }

    /// Stop with the main window closed, through the app's own menu bar
    /// wiring. The window comes back with the recording. It takes focus only
    /// for the menu's own Stop: any other can come while the user is in a call.
    func test_a_closed_main_window_comes_back_with_the_recording() async throws {
        storage.skipsNamingSheet = true
        var activations = 0
        let windows = MenuBarWindowController(defaults: isolatedDefaults(), activate: { activations += 1 })
        let delegate = appMenuBar(windows)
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

    private func finishAIWork() async {
        for recording in store.recordings { await summarizer.awaitInFlight(recording.id) }
        await organizer.finish()
    }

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
        @Published var selection: SidebarSelection?
        init(_ selection: SidebarSelection) { self.selection = selection }
    }

    private struct Content: View {
        @ObservedObject var page: Page
        let first: SidebarSelection
        let content: AnyView
        var body: some View {
            Group { if page.selection == first { content } else { Color.clear } }
                .modifier(OpenSavedRecording(selection: $page.selection))
        }
    }

    /// Records being shown instead of appearing.
    final class Window: NSWindow {
        var shown = false
        var isKey = false
        override var isVisible: Bool { shown }
        override var isKeyWindow: Bool { isKey }
        override func orderFrontRegardless() { shown = true }
        override func makeKeyAndOrderFront(_ sender: Any?) { (shown, isKey) = (true, true) }
        var openSheet: NSWindow?
        override var attachedSheet: NSWindow? { openSheet }
    }

    let page: Page
    let window = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                        styleMask: [.titled], backing: .buffered, defer: false)

    init(controller: QuickActionsController, store: RecordingStore,
         menuBarWindow: MenuBarWindowController? = nil,
         showing first: SidebarSelection = .home, content: AnyView = AnyView(Color.clear)) {
        page = Page(first)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Content(page: page, first: first, content: content)
            .environmentObject(controller).environmentObject(store)
            .environment(\.menuBarWindow, menuBarWindow))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    var textField: NSTextField? {
        func find(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(find).first
        }
        window.contentView!.layoutSubtreeIfNeeded()
        return find(in: window.contentView!)
    }

    /// Clicks into the page's text field, and returns what then takes the keys.
    func focusTextField() throws -> NSTextView {
        let field = try XCTUnwrap(textField)
        XCTAssertTrue(window.makeFirstResponder(field))
        return try XCTUnwrap(window.firstResponder as? NSTextView)
    }
}

/// SwiftUI lists its buttons only while a screen reader is on.
private func setScreenReader(_ on: Bool) {
    _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                      with: on as NSNumber, with: "AXEnhancedUserInterface")
}

/// A recording's page and its real player. The page keeps the player to itself,
/// but sets the speed on each one it makes, so that call is watched.
@MainActor
private final class PlayerPage {
    final class Shown: ObservableObject {
        @Published var recording: Recording
        init(_ recording: Recording) { self.recording = recording }
    }

    /// Follows the stored row and the selection, as the main window does.
    private struct Content: View {
        @ObservedObject var shown: Shown
        @EnvironmentObject var store: RecordingStore
        var body: some View {
            RecordingDetailView(recording: store.recordings.first { $0.id == shown.recording.id } ?? shown.recording)
                .id(shown.recording.id)
        }
    }

    /// The playback bar is at the bottom: the button at its left end, the time,
    /// then the slider. SwiftUI draws both, so they are looked at in a picture.
    enum Area {
        case bar, button, sliderStart
        var rect: NSRect {
            switch self {
            case .bar: NSRect(x: 0, y: 0, width: 800, height: 57)
            case .button: NSRect(x: 18, y: 8, width: 40, height: 40)
            case .sliderStart: NSRect(x: 118, y: 13, width: 60, height: 30)
            }
        }
    }

    private final class Seen { var players: [AVPlayer] = [] }

    private let shown: Shown
    private let main: MainWindow
    private let seen = Seen()
    private let setSpeed = class_getInstanceMethod(AVPlayer.self, #selector(setter: AVPlayer.defaultRate))!
    private let original: IMP

    init(_ recording: Recording, window: (AnyView) -> MainWindow) {
        shown = Shown(recording)
        original = method_getImplementation(setSpeed)
        typealias Setter = @convention(c) (AVPlayer, Selector, Float) -> Void
        let (setter, selector) = (unsafeBitCast(original, to: Setter.self), method_getName(setSpeed))
        let watch: @convention(block) (AVPlayer, Float) -> Void = { [seen] player, speed in
            setter(player, selector, speed)
            seen.players.append(player)
        }
        method_setImplementation(setSpeed, imp_implementationWithBlock(watch))
        main = window(AnyView(Content(shown: shown)))
        main.window.setContentSize(NSSize(width: 800, height: 400))
        _ = picture(of: .bar)
    }

    deinit {
        setScreenReader(false)
        method_setImplementation(setSpeed, original)
        seen.players.forEach { $0.pause() }
    }

    var id: UUID { shown.recording.id }
    var player: AVPlayer { seen.players.last! }
    var playing: [AVPlayer] { seen.players.filter { $0.rate > 0 } }

    func show(_ recording: Recording) { shown.recording = recording }

    func picture(of area: Area) -> Data {
        let view = main.window.contentView!
        view.layoutSubtreeIfNeeded()
        let rect = view.convert(area.rect, from: nil)
        let bitmap = view.bitmapImageRepForCachingDisplay(in: rect)!
        view.cacheDisplay(in: rect, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])!
    }

    /// Plays from `seconds`, and returns once the page shows it.
    func play(from seconds: Double) async throws {
        let (button, start) = (picture(of: .button), picture(of: .sliderStart))
        await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        try await wait("the page doesn't show it") {
            self.picture(of: .button) != button && self.picture(of: .sliderStart) != start
        }
    }

    func pause() async throws {
        let button = picture(of: .button)
        player.pause()
        try await wait("the page doesn't show it") { self.picture(of: .button) != button }
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    /// Presses the page's own button, as VoiceOver does. A click doesn't reach
    /// it in a window that is never shown.
    func press(_ label: String) async throws {
        setScreenReader(true)
        var button: AnyObject?
        try await wait("no \(label) button") {
            button = self.button(label, in: self.main.window.contentView!)
            return button != nil
        }
        _ = button?.accessibilityPerformPress?()
    }

    func isEnabled(_ label: String) -> Bool {
        setScreenReader(true)
        return button(label, in: main.window.contentView!)?.isAccessibilityEnabled?() == true
    }

    func has(_ identifier: String) -> Bool {
        setScreenReader(true)
        func find(_ element: AnyObject) -> Bool {
            element.accessibilityIdentifier?() == identifier
                || element.accessibilityChildren?()?.contains { find($0 as AnyObject) } ?? false
        }
        return find(main.window.contentView!)
    }

    private func button(_ label: String, in element: AnyObject) -> AnyObject? {
        if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
        return element.accessibilityChildren?()?.lazy.compactMap { self.button(label, in: $0 as AnyObject) }.first
    }

    private func wait(_ problem: String, for condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else {
                XCTFail(problem)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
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
