import AppKit
import AVFoundation
import Combine
import os
import XCTest
import TranscriptionCore
@testable import Mila

/// The language menu in the "meeting detected" prompt (#377): what picking a
/// language does, and what it must not do. The recorder is a stub and there is
/// no panel, so the countdown is moved by hand.
@MainActor
final class MeetingPromptLanguageTests: XCTestCase {
    private final class Recorder: MeetingRecordingActions {
        var meetingRecordingURL: URL?
        var isStartingRecording = false
        var isStoppingRecording = false
        var canStartMeetingRecording = true
        let changes = PassthroughSubject<Void, Never>()
        var meetingRecordingChanges: AnyPublisher<Void, Never> { changes.eraseToAnyPublisher() }
        var languageSettings: RecordingLanguageSettings
        /// Runs during the start, which then brings no recording.
        var failure: (() -> Void)?
        /// The language of each start.
        var starts: [RecordingLanguage] = []

        init(_ languageSettings: RecordingLanguageSettings) { self.languageSettings = languageSettings }

        func startMeetingRecording(language: () -> RecordingLanguage?, cancellation: CaptureStartCancellation,
                                   automatic: Bool) async -> URL? {
            starts.append(language() ?? languageSettings.current)
            if let failure { failure(); return nil }
            if let language = language() { languageSettings.current = language }
            meetingRecordingURL = URL(fileURLWithPath: "/tmp/meeting.wav")
            return meetingRecordingURL
        }
        func stopMeetingRecording(expectedURL: URL, automatic: Bool) async { meetingRecordingURL = nil }
    }

    private var suite: String!
    private var defaults: UserDefaults!
    private var language: RecordingLanguageSettings!
    private var settings: MeetingDetectionSettings!
    private var detector: MeetingDetector!
    private var recorder: Recorder!
    private var coordinator: MeetingPromptCoordinator!
    private var time = ContinuousClock.now
    private let zoom = MeetingDetector.supportedApps[0]
    private let otherApp = MeetingDetector.supportedApps[1]
    private let lockNotifications = NotificationCenter()

    override func setUp() async throws {
        suite = "MeetingPromptLanguageTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        makeCoordinator()
        language.current = .hebrew
    }

    override func tearDown() async throws {
        coordinator.stop()
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeCoordinator(managed: ManagedSettings = .empty) {
        coordinator?.stop()
        language = RecordingLanguageSettings(defaults: defaults, managed: managed)
        settings = MeetingDetectionSettings(defaults: defaults)
        detector = MeetingDetector(endConfirmationPolls: 1)
        recorder = Recorder(language)
        coordinator = MeetingPromptCoordinator(
            detector: detector, settings: settings, actions: recorder, headless: true,
            lockNotifications: lockNotifications, sleepNotifications: NotificationCenter(),
            screenIsLocked: { false }, now: { [unowned self] in time })
        coordinator.start()
    }

    /// A call begins, and the prompt for it is up.
    private func beginCall() throws -> MeetingPromptCard {
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])
        return try XCTUnwrap(coordinator.card)
    }

    private func endCall() { detector.simulatePollForTesting(activeBundleIDs: []) }

    private func start(_ card: MeetingPromptCard) async {
        coordinator.performPrompt(id: card.prompt.id)
        await settle()
    }

    private func wait(seconds: Int) {
        for _ in 0..<seconds { coordinator.advanceCountdown(by: 1) }
    }

    private func settle() async {
        for _ in 0..<5 {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            await Task.yield()
        }
    }

    /// The current language as the next launch of Mila would read it.
    private var savedLanguage: RecordingLanguage { RecordingLanguageSettings(defaults: defaults).current }

    // MARK: - What is preselected

    func test_the_prompt_shows_the_current_language_and_doing_nothing_keeps_it() async throws {
        for current in [RecordingLanguage.hebrew, .english, try XCTUnwrap(RecordingLanguage(rawValue: "fr"))] {
            makeCoordinator()
            language.current = current
            let card = try beginCall()
            XCTAssertTrue(card.offersLanguage)
            XCTAssertEqual(card.language, current)
            await start(card)
            XCTAssertEqual(recorder.starts, [current])
            XCTAssertEqual(savedLanguage, current)
        }
    }

    /// Changed in the main window while the prompt is up and untouched: today
    /// the recording would follow it, so it still does.
    func test_an_untouched_prompt_follows_the_main_window() async throws {
        let card = try beginCall()
        var redraws = 0
        let observation = card.objectWillChange.sink { redraws += 1 }
        defer { observation.cancel() }
        language.current = .english
        XCTAssertEqual(card.language, .english)
        XCTAssertGreaterThan(redraws, 0, "the menu on screen has to change too")
        await start(card)
        XCTAssertEqual(recorder.starts, [.english])
        XCTAssertEqual(savedLanguage, .english)
    }

    // MARK: - Picking

    func test_a_picked_language_is_current_by_the_time_recording_starts_and_stays() async throws {
        let card = try beginCall()
        card.language = .english
        XCTAssertEqual(card.language, .english)
        XCTAssertEqual(language.current, .hebrew, "picking alone changes nothing")
        await start(card)
        XCTAssertEqual(recorder.starts, [.english])
        XCTAssertEqual(language.current, .english)
        XCTAssertEqual(savedLanguage, .english, "it is the last used language now")

        recorder.meetingRecordingURL = nil
        endCall()
        XCTAssertEqual(try beginCall().language, .english, "so the next call starts from it")
    }

    func test_a_picked_language_is_dropped_when_nothing_is_recorded() async throws {
        let leave: [(String, (MeetingPromptCard) -> Void)] = [
            ("Not now", { self.coordinator.declinePrompt(id: $0.prompt.id) }),
            ("no answer", { _ in self.wait(seconds: 10) }),
            ("call over", { _ in self.endCall() }),
            ("Don't show this", { self.coordinator.silenceApp(id: $0.prompt.id) })
        ]
        for automatic in [false, true] {
            for (name, action) in leave where !(automatic && name == "no answer") {
                makeCoordinator()
                settings.setMode(automatic ? .auto : .ask, forBundleID: zoom.bundleID)
                let card = try beginCall()
                XCTAssertEqual(card.prompt.automatic, automatic)
                card.language = .english
                action(card)
                await settle()
                XCTAssertNil(coordinator.card, name)
                XCTAssertEqual(language.current, .hebrew, name)
                XCTAssertEqual(savedLanguage, .hebrew, name)
                XCTAssertEqual(recorder.starts, [], name)
            }
        }
    }

    /// Mila can be busy saving the recording before this one, and saves it in
    /// the current language. So a click that can't start yet changes nothing,
    /// and the pick waits in the prompt that offers to try again.
    func test_a_start_that_isnt_possible_yet_keeps_the_pick_for_the_next_try() async throws {
        let card = try beginCall()
        card.language = .english
        recorder.canStartMeetingRecording = false
        await start(card)
        let retry = try XCTUnwrap(coordinator.card)
        XCTAssertTrue(retry.prompt.startFailed)
        XCTAssertEqual(retry.language, .english)
        XCTAssertEqual(language.current, .hebrew)

        recorder.canStartMeetingRecording = true
        await start(retry)
        XCTAssertEqual(recorder.starts, [.english])
        XCTAssertEqual(language.current, .english)
    }

    /// The microphone can fail after the click, and an automatic start is taken
    /// back when the call ends meanwhile. Nothing is recorded, so the next
    /// recording is still made in the language it would have been.
    func test_a_start_that_brings_no_recording_changes_no_language() async throws {
        for (automatic, callEnds) in [(false, false), (true, false), (true, true)] {
            let name = "automatic: \(automatic), call ends: \(callEnds)"
            makeCoordinator()
            settings.setMode(automatic ? .auto : .ask, forBundleID: zoom.bundleID)
            recorder.failure = { if callEnds { self.endCall() } }
            let card = try beginCall()
            card.language = .english
            await start(card)
            XCTAssertEqual(recorder.starts, [.english], name)
            XCTAssertEqual(language.current, .hebrew, name)
            XCTAssertEqual(savedLanguage, .hebrew, name)
            guard automatic, !callEnds else { XCTAssertNil(coordinator.card, name); continue }
            let retry = try XCTUnwrap(coordinator.card)
            XCTAssertEqual(retry.language, .english, "the pick waits for the next try")
            recorder.failure = nil
            await start(retry)
            XCTAssertEqual(recorder.starts, [.english, .english])
            XCTAssertEqual(savedLanguage, .english)
            language.current = .hebrew
        }
    }

    /// Mila is still saving another recording when the countdown ends, so this
    /// call gets a second countdown later. Nobody may be looking by then.
    func test_a_call_that_is_offered_again_later_keeps_the_pick() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        recorder.canStartMeetingRecording = false
        try beginCall().language = .english
        wait(seconds: 10)
        XCTAssertEqual(coordinator.card?.prompt.startFailed, true)
        wait(seconds: 10)
        XCTAssertNil(coordinator.card)
        XCTAssertEqual(savedLanguage, .hebrew)

        recorder.canStartMeetingRecording = true
        recorder.changes.send()
        await settle()
        let card = try XCTUnwrap(coordinator.card)
        XCTAssertTrue(card.prompt.automatic)
        XCTAssertEqual(card.language, .english)
        wait(seconds: 10)
        await settle()
        XCTAssertEqual(recorder.starts, [.english])
    }

    func test_an_automatic_start_turned_into_a_question_keeps_the_pick() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        recorder.failure = { self.settings.setMode(.ask, forBundleID: self.zoom.bundleID) }
        let card = try beginCall()
        card.language = .english
        await start(card)
        let question = try XCTUnwrap(coordinator.card)
        XCTAssertFalse(question.prompt.automatic)
        XCTAssertEqual(question.language, .english)
        XCTAssertEqual(savedLanguage, .hebrew)
    }

    /// Some apps let go of the microphone for a moment, for example between the
    /// preview and the call itself.
    func test_the_pick_is_still_there_when_the_same_call_comes_back() async throws {
        for (name, minutes, declines, expected) in [("soon", 4, false, RecordingLanguage.english),
                                                    ("later", 6, false, .hebrew),
                                                    ("after Not now", 4, true, .hebrew)] {
            makeCoordinator()
            settings.setMode(.auto, forBundleID: zoom.bundleID)
            let card = try beginCall()
            card.language = .english
            if declines { coordinator.declinePrompt(id: card.prompt.id) }
            endCall()
            time += .seconds(minutes * 60)
            XCTAssertEqual(try beginCall().language, expected, name)
            XCTAssertEqual(savedLanguage, .hebrew, name)
        }
    }

    /// The user picks a language but doesn't start, and the call goes on without
    /// Mila. After a long call, the next one is another meeting.
    func test_an_unanswered_pick_isnt_there_for_the_next_meeting() async throws {
        for (minutes, expected) in [(1, RecordingLanguage.english), (60, .hebrew)] {
            makeCoordinator()
            try beginCall().language = .english
            wait(seconds: 10)
            XCTAssertNil(coordinator.card)
            time += .seconds(minutes * 60)
            endCall()
            time += .seconds(3 * 60)
            XCTAssertEqual(try beginCall().language, expected, "after \(minutes) minutes")
            XCTAssertEqual(savedLanguage, .hebrew)
        }
    }

    func test_a_newer_choice_or_a_recording_drops_the_pick_of_a_call_that_left() async throws {
        for records in [false, true] {
            makeCoordinator()
            language.current = .hebrew
            try beginCall().language = .english
            endCall()
            if records {
                recorder.meetingRecordingURL = URL(fileURLWithPath: "/tmp/other.wav")
                recorder.changes.send()
                await settle()
                recorder.meetingRecordingURL = nil
                recorder.changes.send()
                await settle()
            } else {
                language.current = .english
                language.current = .hebrew
            }
            XCTAssertEqual(try beginCall().language, .hebrew, "records: \(records)")
        }
    }

    /// Auto's recording of one call doesn't answer the question about another.
    func test_the_pick_stays_while_another_call_is_recorded_by_itself() async throws {
        settings.setMode(.auto, forBundleID: otherApp.bundleID)
        try beginCall().language = .english
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID, otherApp.bundleID])
        XCTAssertEqual(coordinator.card?.prompt.app, otherApp)
        XCTAssertEqual(coordinator.card?.language, .hebrew)
        wait(seconds: 10)
        await settle()
        XCTAssertEqual(recorder.starts, [.hebrew])
        recorder.changes.send()
        await settle()
        XCTAssertNil(coordinator.card)

        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])
        recorder.meetingRecordingURL = nil
        recorder.changes.send()
        await settle()
        XCTAssertEqual(coordinator.card?.prompt.app, zoom)
        XCTAssertEqual(coordinator.card?.prompt.kind, .start)
        XCTAssertEqual(coordinator.card?.language, .english)
    }

    /// Nor does the language picked for that other call, although it becomes
    /// the current one. The call may also have ended for a moment meanwhile.
    func test_the_pick_stays_while_another_call_is_recorded_in_another_language() async throws {
        for callDropsOut in [false, true] {
            makeCoordinator()
            language.current = .hebrew
            settings.setMode(.auto, forBundleID: otherApp.bundleID)
            let card = try beginCall()
            card.language = .english
            card.language = .hebrew
            detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID, otherApp.bundleID])
            XCTAssertEqual(coordinator.card?.prompt.app, otherApp)
            coordinator.card?.language = .english
            if callDropsOut { detector.simulatePollForTesting(activeBundleIDs: [otherApp.bundleID]) }
            wait(seconds: 10)
            await settle()
            XCTAssertEqual(recorder.starts, [.english])
            XCTAssertEqual(language.current, .english)
            recorder.changes.send()
            await settle()

            detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID])
            recorder.meetingRecordingURL = nil
            recorder.changes.send()
            await settle()
            XCTAssertEqual(coordinator.card?.prompt.app, zoom)
            XCTAssertEqual(coordinator.card?.prompt.kind, .start)
            XCTAssertEqual(coordinator.card?.language, .hebrew, "drops out: \(callDropsOut)")

            language.current = .hebrew
            language.current = .english
            XCTAssertEqual(coordinator.card?.language, .english, "the main window still counts")
        }
    }

    func test_the_pick_is_still_there_after_the_screen_was_locked() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        try beginCall().language = .english
        lockNotifications.post(name: .init("com.apple.screenIsLocked"), object: nil)
        await settle()
        XCTAssertNil(coordinator.card)
        lockNotifications.post(name: .init("com.apple.screenIsUnlocked"), object: nil)
        await settle()
        XCTAssertEqual(coordinator.card?.prompt.automatic, false)
        XCTAssertEqual(coordinator.card?.language, .english)
        XCTAssertEqual(savedLanguage, .hebrew)
    }

    /// The user recorded the call with the Record button instead, in the
    /// language of the main window.
    func test_a_pick_is_forgotten_once_the_call_was_recorded() async throws {
        recorder.canStartMeetingRecording = false
        let card = try beginCall()
        card.language = .english
        await start(card)
        XCTAssertEqual(coordinator.card?.language, .english)
        for url in [URL(fileURLWithPath: "/tmp/other.wav"), nil] {
            recorder.meetingRecordingURL = url
            recorder.changes.send()
            await settle()
        }
        recorder.canStartMeetingRecording = true
        XCTAssertNil(coordinator.card)
        detector.meetingStarted.send(zoom)
        XCTAssertEqual(coordinator.card?.language, .hebrew)
    }

    /// The prompt can go away without an answer while its call is still to be
    /// offered: here the user turns Auto off during the countdown.
    func test_the_pick_stays_when_another_prompt_takes_over_for_the_call() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        let card = try beginCall()
        card.language = .english
        settings.setMode(.ask, forBundleID: zoom.bundleID)
        await settle()
        let question = try XCTUnwrap(coordinator.card)
        XCTAssertFalse(question === card)
        XCTAssertEqual(question.language, .english)
        XCTAssertEqual(savedLanguage, .hebrew)
    }

    func test_changing_the_pick_on_the_prompt_to_try_again_counts() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        recorder.canStartMeetingRecording = false
        try beginCall().language = .english
        wait(seconds: 10)
        coordinator.card?.language = .hebrew
        wait(seconds: 10)
        XCTAssertNil(coordinator.card)
        recorder.canStartMeetingRecording = true
        recorder.changes.send()
        await settle()
        XCTAssertEqual(coordinator.card?.prompt.automatic, true)
        XCTAssertEqual(coordinator.card?.language, .hebrew)
    }

    func test_a_later_change_in_the_main_window_wins_over_the_pick() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        recorder.canStartMeetingRecording = false
        let card = try beginCall()
        card.language = .hebrew
        language.current = .english
        XCTAssertEqual(card.language, .english, "on the prompt that is up")
        card.language = .hebrew
        wait(seconds: 20)
        XCTAssertNil(coordinator.card)
        language.current = .hebrew
        language.current = .english
        recorder.canStartMeetingRecording = true
        recorder.changes.send()
        await settle()
        XCTAssertEqual(coordinator.card?.prompt.automatic, true)
        XCTAssertEqual(coordinator.card?.language, .english, "and on the next one for that call")
    }

    // MARK: - The prompt stays while the menu is used

    private final class Menu: NSMenu {
        var closed = false
        override func cancelTracking() { closed = true }
    }

    @discardableResult
    private func setMenuOpen(_ open: Bool, titles: [String] = ["Hebrew", "English", "More languages…"]) -> Menu {
        let menu = Menu()
        // SwiftUI puts a separator before and after a picker.
        menu.addItem(.separator())
        titles.forEach { menu.addItem(withTitle: $0, action: nil, keyEquivalent: "") }
        menu.addItem(.separator())
        NotificationCenter.default.post(
            name: open ? NSMenu.didBeginTrackingNotification : NSMenu.didEndTrackingNotification, object: menu)
        return menu
    }

    /// A menu left open would set the language of a prompt that is gone.
    func test_the_open_menu_closes_with_its_prompt() throws {
        _ = try beginCall()
        var menu = setMenuOpen(true)
        XCTAssertFalse(menu.closed)
        endCall()
        XCTAssertNil(coordinator.card)
        XCTAssertTrue(menu.closed)

        let asking = try beginCall()
        menu = setMenuOpen(true)
        let other = MeetingDetector.supportedApps[1]
        settings.setMode(.auto, forBundleID: other.bundleID)
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID, other.bundleID])
        let automatic = try XCTUnwrap(coordinator.card)
        XCTAssertFalse(automatic === asking)
        XCTAssertEqual(automatic.prompt.app, other)
        XCTAssertTrue(menu.closed, "an automatic start took the place of the prompt that asks")
        XCTAssertFalse(automatic.isPaused)
    }

    /// The language of this call isn't in the menu yet.
    func test_the_prompt_waits_for_a_language_added_in_settings_and_takes_it() async throws {
        let french = try XCTUnwrap(RecordingLanguage(rawValue: "fr"))
        let card = try beginCall()
        wait(seconds: 9)
        card.addLanguage()
        XCTAssertEqual(SettingsNavigation.shared.pendingAnchor, .languages)
        XCTAssertEqual(SettingsNavigation.shared.pendingTab, .recording)
        wait(seconds: 60)
        XCTAssertTrue(coordinator.card === card)
        language.add(french)
        XCTAssertEqual(card.language, french)
        XCTAssertEqual(card.languages, [.hebrew, .english, french])
        XCTAssertFalse(card.isPaused)
        XCTAssertEqual(card.remaining, 10)
        XCTAssertEqual(language.current, .hebrew, "only this call, until it is recorded")
        await start(card)
        XCTAssertEqual(recorder.starts, [french])
    }

    /// Adding or removing one elsewhere isn't a choice for this call.
    func test_a_change_to_the_list_keeps_the_pick() throws {
        let french = try XCTUnwrap(RecordingLanguage(rawValue: "fr"))
        let card = try beginCall()
        card.language = .english
        language.add(french)
        XCTAssertEqual(card.language, .english)
        language.remove(french)
        XCTAssertEqual(card.language, .english)
    }

    func test_an_automatic_start_doesnt_wait_for_settings_for_good() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        let card = try beginCall()
        card.addLanguage()
        wait(seconds: 39)
        await settle()
        XCTAssertEqual(recorder.starts, [.hebrew])
    }

    func test_the_prompt_waits_while_the_menu_is_open() throws {
        let card = try beginCall()
        wait(seconds: 9)
        setMenuOpen(true)
        wait(seconds: 60)
        XCTAssertTrue(coordinator.card === card)
        setMenuOpen(false)
        XCTAssertFalse(card.isPaused)
        wait(seconds: 1)
        XCTAssertNil(coordinator.card, "closed without a pick, the countdown goes on where it was")
    }

    /// A pointer that rests on the card holds an automatic start for 30 seconds
    /// only. Opening and closing the menu starts them again.
    func test_using_the_menu_counts_as_using_the_card() throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        let card = try beginCall()
        card.hovering = true
        wait(seconds: 29)
        setMenuOpen(true)
        wait(seconds: 29)
        setMenuOpen(false)
        wait(seconds: 29)
        XCTAssertTrue(card.isPaused)
        XCTAssertEqual(card.remaining, 10)
    }

    /// The user opened the menu and turned back to the call. Auto still records it.
    func test_a_menu_left_open_doesnt_stop_an_automatic_start_for_good() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        _ = try beginCall()
        let menu = setMenuOpen(true)
        wait(seconds: 38)
        await settle()
        XCTAssertEqual(recorder.starts, [])
        wait(seconds: 1)
        await settle()
        XCTAssertEqual(recorder.starts, [.hebrew])
        XCTAssertTrue(menu.closed)
    }

    /// The message that a start failed is in the way of the next automatic one.
    func test_a_menu_left_open_doesnt_keep_the_message_that_a_start_failed() throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        recorder.canStartMeetingRecording = false
        _ = try beginCall()
        wait(seconds: 10)
        let menu = setMenuOpen(true)
        wait(seconds: 38)
        XCTAssertEqual(coordinator.card?.prompt.startFailed, true)
        wait(seconds: 1)
        XCTAssertNil(coordinator.card)
        XCTAssertTrue(menu.closed)
    }

    func test_another_menu_of_milas_stays_open_when_the_prompt_goes() throws {
        _ = try beginCall()
        let menu = setMenuOpen(true, titles: ["Record", "Quit Mila"])
        endCall()
        XCTAssertNil(coordinator.card)
        XCTAssertFalse(menu.closed)
    }

    func test_picking_gives_the_full_ten_seconds_again() throws {
        let card = try beginCall()
        wait(seconds: 9)
        card.language = .english
        wait(seconds: 9)
        XCTAssertTrue(coordinator.card === card)
        wait(seconds: 1)
        XCTAssertNil(coordinator.card)
    }

    // MARK: - The automatic start

    func test_picking_during_the_automatic_countdown_neither_starts_nor_cancels_it() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        let card = try beginCall()
        XCTAssertTrue(card.prompt.automatic)
        XCTAssertTrue(card.offersLanguage)
        wait(seconds: 9)
        setMenuOpen(true)
        wait(seconds: 29)
        card.language = .english
        setMenuOpen(false)
        wait(seconds: 9)
        await settle()
        XCTAssertEqual(recorder.starts, [], "not early")
        XCTAssertTrue(coordinator.card === card, "and still counting")
        wait(seconds: 1)
        await settle()
        XCTAssertEqual(recorder.starts, [.english])
        XCTAssertEqual(savedLanguage, .english)
    }

    // MARK: - Managed by an organization

    func test_a_managed_language_is_shown_and_cant_be_changed() async throws {
        makeCoordinator(managed: .init(recordingLanguage: .english))
        let card = try beginCall()
        XCTAssertTrue(card.languageIsManaged)
        XCTAssertEqual(card.language, .english)
        card.language = .hebrew
        XCTAssertEqual(card.language, .english)
        await start(card)
        XCTAssertEqual(recorder.starts, [.english])
        XCTAssertEqual(savedLanguage, .hebrew, "the user's own choice is kept for when the profile goes")
    }

    // MARK: - The stop prompt

    func test_the_stop_prompt_has_no_language_and_ignores_menus() async throws {
        for automatic in [false, true] {
            settings.setMode(automatic ? .auto : .ask, forBundleID: zoom.bundleID)
            await start(try beginCall())
            endCall()
            let card = try XCTUnwrap(coordinator.card)
            XCTAssertEqual(card.prompt.kind, .stop)
            XCTAssertEqual(card.prompt.automatic, automatic)
            XCTAssertFalse(card.offersLanguage)
            setMenuOpen(true)
            XCTAssertFalse(card.isPaused)
            setMenuOpen(false)
            await start(card)
        }
    }
}

/// A call recorded through the prompt with the real recorder and transcription
/// service, to check which language and model its audio is transcribed with.
/// Only the microphone and the engines are stubs.
@MainActor
final class MeetingPromptLanguageTranscriptionTests: XCTestCase {
    private var tempRoot: URL!
    private var store: RecordingStore!
    private var models: ModelManager!
    private var local: StubWhisperEngine!
    private var remote: LanguageRecordingRemoteEngine!
    private let suitePrefix = "MeetingPromptLanguageTranscriptionTests"

    override func setUp() async throws {
        tempRoot = TestSupport.makeTempRoot(label: suitePrefix)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        try FileManager.default.createDirectory(at: store.recordingsDirectory, withIntermediateDirectories: true)
        models = TestSupport.isolatedModelManager(modelsDirectory: tempRoot.appendingPathComponent("Models"),
                                                  label: suitePrefix)
        local = StubWhisperEngine()
        remote = LanguageRecordingRemoteEngine()
    }

    override func tearDown() async throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        for name in ["language", "meetings", "diarization", "llm", "remote", "models"] {
            UserDefaults().removePersistentDomain(forName: "\(suitePrefix).\(name)")
        }
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }

    /// The real recorder with a microphone that is a stub. Hebrew is current.
    private func makeController(configureRemote: ((RemoteTranscriptionSettings) -> Void)? = nil)
        -> (QuickActionsController, TranscriptionService) {
        let remoteSettings = TestSupport.isolatedRemoteSettings(label: suitePrefix)
        configureRemote?(remoteSettings)
        let service = TranscriptionService(
            store: store, modelManager: models,
            diarizationSettings: DiarizationSettings(defaults: .init(suiteName: "\(suitePrefix).diarization")!),
            remoteSettings: remoteSettings, engine: local, remoteEngine: remote)
        let language = RecordingLanguageSettings(defaults: UserDefaults(suiteName: "\(suitePrefix).language")!)
        language.current = .hebrew
        let session = RecordingSession()
        session.mic.bringUpOverride = { }
        session.system.bringUpOverride = { }
        let controller = QuickActionsController(
            session: session, store: store, transcription: service, languageSettings: language,
            postRecording: PostRecordingCoordinator(
                store: store, transcription: service))
        controller.microphonePermissionOverride = { true }
        return (controller, service)
    }

    /// A call begins, the user picks English in its prompt and clicks Start.
    private func startInEnglish(_ controller: QuickActionsController) throws -> MeetingPromptCoordinator {
        let detector = MeetingDetector(endConfirmationPolls: 1)
        let coordinator = MeetingPromptCoordinator(
            detector: detector,
            settings: MeetingDetectionSettings(defaults: UserDefaults(suiteName: "\(suitePrefix).meetings")!),
            actions: controller, headless: true,
            lockNotifications: NotificationCenter(), sleepNotifications: NotificationCenter(),
            screenIsLocked: { false })
        coordinator.start()
        detector.meetingStarted.send(MeetingDetector.supportedApps[0])
        let card = try XCTUnwrap(coordinator.card)
        XCTAssertEqual(card.language, controller.languageSettings.current)
        card.language = .english
        coordinator.performPrompt(id: card.prompt.id)
        return coordinator
    }

    /// `live`: whether the call is transcribed while it is recorded. If not, it
    /// all happens after Stop. Returns the saved recording.
    private func recordEnglishCall(live: Bool,
                                   configureRemote: ((RemoteTranscriptionSettings) -> Void)? = nil,
                                   duringCall: ((RecordingSession, LiveTranscriber) async throws -> Void)? = nil)
        async throws -> Recording {
        let (controller, service) = makeController(configureRemote: configureRemote)
        let session = controller.session, language = controller.languageSettings

        // What `MilaApp.wireLiveAIPipeline` does the moment capture is up.
        let transcriber = LiveTranscriber(transcription: service)
        transcriber.useVAD = true
        controller.liveTranscriber = transcriber
        let wiring = session.$state.filter { $0 == .recording }.sink { _ in
            guard live else { return }
            transcriber.start(language: language.current.rawValue)
            session.onLiveSamples = { transcriber.ingest($0) }
        }
        defer { wiring.cancel(); transcriber.stop() }

        let coordinator = try startInEnglish(controller)
        defer { coordinator.stop() }
        let recording = await waitUntil { controller.isRecording }
        XCTAssertTrue(recording)

        await session.consumeMic(try twoSeconds(of: 0.3))
        try await duringCall?(session, transcriber)
        await controller.stopRecording()
        await controller.awaitFinalizeTails()
        await service.waitForIdle()
        return try XCTUnwrap(store.recordings.first)
    }

    private func twoSeconds(of volume: Float) throws -> AVAudioPCMBuffer {
        let format = WhisperAudioFormat.pcmFloat32
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
        buffer.frameLength = 32_000
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<32_000 { samples[i] = volume * Float(sin(2 * Double.pi * 440 * Double(i) / 16_000)) }
        return buffer
    }

    /// Opening the microphone can take seconds, or fail. Meanwhile the setting
    /// is still what other work, such as importing voice memos, should use.
    func test_the_language_changes_only_when_the_recording_starts() async throws {
        struct NoMicrophone: Error {}
        for fails in [true, false] {
            let (controller, _) = makeController()
            let language = controller.languageSettings
            var changes = 0
            let observation = language.objectWillChange.sink { changes += 1 }
            defer { observation.cancel() }
            var duringBringUp: RecordingLanguage?
            controller.session.mic.bringUpOverride = {
                await MainActor.run { duringBringUp = language.current }
                if fails { throw NoMicrophone() }
            }
            let coordinator = try startInEnglish(controller)
            defer { coordinator.stop() }
            let finished = await waitUntil { duringBringUp != nil && (controller.isRecording || controller.activeJob == .none) }
            XCTAssertTrue(finished)
            XCTAssertEqual(controller.isRecording, !fails)
            XCTAssertEqual(duringBringUp, .hebrew)
            XCTAssertEqual(changes, fails ? 0 : 1, "not even for a moment")
            XCTAssertEqual(language.current, fails ? .hebrew : .english)
            if !fails { await controller.stopRecording(); await controller.awaitFinalizeTails() }
        }
    }

    /// The screen locks when capture is already up, so the recording is thrown
    /// away. The language is asked for at exactly that point.
    func test_a_lock_when_capture_is_up_changes_no_language() async throws {
        let (controller, _) = makeController()
        let locked = OSAllocatedUnfairLock(initialState: false)
        let url = await controller.startMeetingRecording(
            language: { locked.withLock { $0 = true }; return .english },
            cancellation: CaptureStartCancellation(screenIsLocked: { locked.withLock { $0 } }),
            automatic: false)
        XCTAssertTrue(locked.withLock { $0 }, "capture never came up")
        XCTAssertNil(url)
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(controller.languageSettings.current, .hebrew)
    }

    /// The user picks English in the prompt, changes their mind while the
    /// microphone is opened, and uses the main window for it. If that still says
    /// Hebrew, they have to go to English and back.
    func test_a_change_in_the_main_window_during_the_start_wins() async throws {
        for (current, changes) in [(RecordingLanguage.english, [RecordingLanguage.hebrew]),
                                   (.hebrew, [.english, .hebrew])] {
            let (controller, _) = makeController()
            let language = controller.languageSettings
            language.current = current
            controller.session.mic.bringUpOverride = {
                await MainActor.run { for change in changes { language.current = change } }
            }
            let coordinator = try startInEnglish(controller)
            defer { coordinator.stop() }
            let recording = await waitUntil { controller.isRecording }
            XCTAssertTrue(recording)
            XCTAssertEqual(language.current, .hebrew, "from \(current)")
            await controller.stopRecording()
            await controller.awaitFinalizeTails()
        }
    }

    func test_the_call_is_transcribed_in_the_picked_language_with_its_model() async throws {
        for live in [true, false] {
            store.recordings.forEach { store.delete($0) }
            await local.resetRecording()
            try TestSupport.installFakeModel(into: models, model: .openaiTurbo)
            try TestSupport.installFakeModel(into: models, model: .ivritLarge)

            let recording = try await recordEnglishCall(live: live)
            let languages = await local.transcribeCalls.map(\.language)
            let model = await local.modelAtTranscribe
            XCTAssertFalse(languages.isEmpty, "live: \(live)")
            XCTAssertEqual(Set(languages), ["en"], "live: \(live)")
            XCTAssertEqual(model, models.url(for: .openaiTurbo), "live: \(live)")
            XCTAssertEqual(recording.language, "en")
            XCTAssertEqual(recording.status, .completed)
        }
    }

    /// The model for the picked language is only loaded once the call is being
    /// recorded, which can take seconds. The live transcript then comes later,
    /// with everything that was said meanwhile.
    func test_what_is_said_while_that_languages_model_loads_is_not_lost() async throws {
        try TestSupport.installFakeModel(into: models, model: .openaiTurbo)
        try TestSupport.installFakeModel(into: models, model: .ivritLarge)
        await local.closeLoadGate()
        _ = try await recordEnglishCall(live: true) { session, transcriber in
            await session.consumeMic(try self.twoSeconds(of: 0))
            await session.consumeMic(try self.twoSeconds(of: 0.3))
            await session.consumeMic(try self.twoSeconds(of: 0))
            try await Task.sleep(nanoseconds: 200_000_000)
            let loads = await self.local.loadRequestCount
            XCTAssertEqual(loads, 1)
            XCTAssertEqual(transcriber.segments.count, 0, "the model is still loading")
            await self.local.openLoadGate()
            let caughtUp = await self.waitUntil { transcriber.segments.count == 2 }
            XCTAssertTrue(caughtUp, "\(transcriber.segments)")
            let languages = await self.local.transcribeCalls.map(\.language)
            XCTAssertEqual(languages, ["en", "en"])
        }
    }

    /// The English model isn't on this Mac. As with the main window's menu, the
    /// selected model does the work, and is told the audio is English.
    func test_without_that_languages_model_the_selected_one_is_told_the_language() async throws {
        for live in [true, false] {
            store.recordings.forEach { store.delete($0) }
            await local.resetRecording()
            try TestSupport.installFakeModel(into: models, model: .ivritLarge)

            let recording = try await recordEnglishCall(live: live)
            let languages = await local.transcribeCalls.map(\.language)
            let model = await local.modelAtTranscribe
            XCTAssertFalse(languages.isEmpty, "live: \(live)")
            XCTAssertEqual(Set(languages), ["en"], "live: \(live)")
            XCTAssertEqual(model, models.url(for: .ivritLarge), "live: \(live)")
            XCTAssertEqual(recording.language, "en")
        }
    }

    func test_a_remote_server_gets_that_languages_model() async throws {
        for live in [true, false] {
            store.recordings.forEach { store.delete($0) }
            await remote.forget()
            _ = try await recordEnglishCall(live: live) {
                $0.endpoint = "http://localhost:1/v1"
                $0.model = "hebrew-model"
                $0.englishModel = "english-model"
                $0.backend = .remote
            }
            let requests = await remote.requests
            XCTAssertFalse(requests.isEmpty, "live: \(live)")
            XCTAssertEqual(Set(requests), ["en english-model"], "live: \(live)")
            let localCalls = await local.transcribeCalls.count
            XCTAssertEqual(localCalls, 0)
        }
    }
}

/// Notes the language and model of every request; no network.
private actor LanguageRecordingRemoteEngine: RemoteTranscribing {
    private(set) var requests: [String] = []
    func forget() { requests = [] }
    func shutdown() async {}
    func transcribe(samples: [Float], language: String, config: RemoteTranscriptionConfig,
                    progress: (@Sendable (Float) -> Void)?,
                    isCancelled: (@Sendable () -> Bool)?) async throws -> [TranscriptSegment] {
        requests.append("\(language) \(config.model)")
        return [TranscriptSegment(start: 0, end: 1, text: "remote")]
    }
}

/// The menu as VoiceOver sees it, in a panel that isn't put on screen, and once
/// for real on CI.
@MainActor
final class MeetingPromptLanguageMenuTests: XCTestCase {
    private var defaults: UserDefaults!

    /// SwiftUI only describes its controls once an assistive app is around.
    private func setAssistiveAppPresent(_ present: Bool) {
        NSApplication.shared.accessibilitySetValue(present, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
    }
    override func setUp() async throws {
        setAssistiveAppPresent(true)
        defaults = UserDefaults(suiteName: "MeetingPromptLanguageMenuTests")!
        defaults.removePersistentDomain(forName: "MeetingPromptLanguageMenuTests")
    }
    override func tearDown() async throws { setAssistiveAppPresent(false) }

    private func makePanel(_ kind: MeetingPrompt.Kind = .start, automatic: Bool = false, startFailed: Bool = false,
                           managed: ManagedSettings = .empty) -> (MeetingPromptCard, MeetingPromptPanel) {
        let card = MeetingPromptCard(
            prompt: MeetingPrompt(app: MeetingDetector.supportedApps[0], kind: kind, automatic: automatic,
                                  startFailed: startFailed),
            mode: automatic ? .auto : .ask, canChangeMode: true,
            languageSettings: RecordingLanguageSettings(defaults: defaults, managed: managed))
        return (card, MeetingPromptPanel(rootView: MeetingPromptView(
            card: card, onPrimary: { XCTFail("nothing was clicked") }, onDismiss: {}, onSilenceApp: {})))
    }

    private func menu(in panel: NSPanel) -> NSObject? {
        (panel.contentView?.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
            .first { string("accessibilityIdentifier", of: $0) == "meetingPrompt.language" }
    }

    private func string(_ name: String, of element: NSObject) -> String {
        let selector = Selector((name))
        guard element.responds(to: selector) else { return "" }
        let value = element.perform(selector)?.takeUnretainedValue()
        return value as? String ?? (value as? NSAttributedString)?.string ?? ""
    }

    /// The name VoiceOver reads. SwiftUI puts a menu's in the title or in the
    /// label, depending on the macOS version.
    private func name(of element: NSObject) -> String {
        let title = string("accessibilityTitle", of: element)
        return title.isEmpty ? string("accessibilityLabel", of: element) : title
    }

    /// What the card tells VoiceOver, for a failure on a Mac that isn't at hand.
    private func description(of panel: NSPanel) -> String {
        (panel.contentView?.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }.map { element in
            ["Identifier", "Role", "Title", "Label", "Value"]
                .map { "\($0)=\(string("accessibility\($0)", of: element))" }.joined(separator: " ")
        }.joined(separator: "\n")
    }

    func test_every_start_prompt_has_the_menu_and_voiceover_can_read_it() throws {
        for (automatic, failed) in [(false, false), (true, false), (false, true)] {
            let (_, panel) = makePanel(automatic: automatic, startFailed: failed)
            let menu = try XCTUnwrap(menu(in: panel), "automatic: \(automatic), failed: \(failed)")
            XCTAssertEqual(string("accessibilityRole", of: menu), "AXMenuButton")
            XCTAssertEqual(name(of: menu), "Recording language", description(of: panel))
            XCTAssertEqual(string("accessibilityValue", of: menu), "Hebrew")
            XCTAssertEqual(menu.value(forKey: "accessibilityEnabled") as? Bool, true)
        }
    }

    func test_a_managed_language_is_shown_disabled_and_says_why() throws {
        let (_, panel) = makePanel(managed: .init(recordingLanguage: .english))
        let menu = try XCTUnwrap(menu(in: panel))
        XCTAssertEqual(string("accessibilityValue", of: menu), "English")
        XCTAssertEqual(menu.value(forKey: "accessibilityEnabled") as? Bool, false)
        let help = string("accessibilityHelp", of: menu)
        XCTAssertTrue(help.contains("managed by your organization"), help)
    }

    /// The menu that turns the prompt off for an app shows only an icon.
    func test_voiceover_finds_the_more_menu() {
        let (_, panel) = makePanel()
        let titles = (panel.contentView?.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
            .filter { string("accessibilityIdentifier", of: $0) == "meetingPrompt.chevron" }
            .map { name(of: $0) }
        XCTAssertEqual(titles, ["More options"], description(of: panel))
    }

    func test_the_stop_prompt_has_no_menu() {
        for automatic in [false, true] {
            let (_, panel) = makePanel(.stop, automatic: automatic)
            XCTAssertNil(menu(in: panel))
        }
    }

    /// The real menu, opened the way VoiceOver opens it: neither the pointer nor
    /// the keyboard is on the card, so only the open menu can hold it. Runs on CI
    /// only, with the other test that takes over the Mac (`AppSceneChurnTests`),
    /// because the menu appears on screen.
    func test_the_real_menu_lists_the_languages_and_holds_the_prompt() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MILA_APP_CHURN_E2E"] == "1",
                          "opens a menu on screen")
        let (card, panel) = makePanel()
        panel.setFrameOrigin(NSPoint(x: 100, y: 400))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        let button = try XCTUnwrap(menu(in: panel))

        var titles: [String] = []
        var expired: Bool?
        var closedByThePrompt = true
        let opened = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            // Inside the menu's own event loop, as the countdown's timer is.
            RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                MainActor.assumeIsolated {
                    titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
                    expired = (0..<60).contains { _ in card.advance(by: 1) }
                    card.closeLanguageMenu()
                }
            }
            // So that a menu the prompt doesn't close can't hang the test.
            let fallback = Timer(timeInterval: 3, repeats: false) { _ in
                MainActor.assumeIsolated {
                    guard card.openMenu != nil else { return }
                    closedByThePrompt = false
                }
                menu.cancelTracking()
            }
            RunLoop.main.add(fallback, forMode: .common)
        }
        defer { NotificationCenter.default.removeObserver(opened) }
        let pressed = (button as AnyObject).accessibilityPerformPress?()
        let deadline = Date().addingTimeInterval(10)
        while expired == nil || card.isPaused, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        XCTAssertEqual(titles, ["Hebrew", "English", "More languages…"],
                       "press: \(String(describing: pressed))\n\(description(of: panel))")
        XCTAssertEqual(expired, false, "a minute with the menu open doesn't use up the countdown")
        XCTAssertTrue(closedByThePrompt)
        XCTAssertFalse(card.isPaused, "it goes on once the menu is closed")
    }
}
