import AppKit
import XCTest
import Combine
import os
import TranscriptionCore
@testable import Mila

/// When Mila asks about a meeting, when it records one by itself, and what
/// stops it from doing so. The recorder is a stub and there is no panel, so the
/// countdown is moved by hand.
@MainActor
final class MeetingAutoRecordingTests: XCTestCase {
    private final class Recorder: MeetingRecordingActions {
        var meetingRecordingURL: URL?
        var isStartingRecording = false
        var isStoppingRecording = false
        var canStartMeetingRecording = true
        let changes = PassthroughSubject<Void, Never>()
        var meetingRecordingChanges: AnyPublisher<Void, Never> { changes.eraseToAnyPublisher() }
        let languageSettings = RecordingLanguageSettings(
            defaults: UserDefaults(suiteName: "MeetingAutoRecordingTests.language")!)
        var starts = 0
        var stops = 0
        var lastStopWasAutomatic: Bool?
        var failsToStart = false
        /// Holds a start until the test calls `finishStart`.
        var delaysStart = false
        private(set) var startIsWaiting = false
        private var waiting: CheckedContinuation<Void, Never>?

        func startMeetingRecording(language: () -> RecordingLanguage?, cancellation: CaptureStartCancellation,
                                   automatic: Bool) async -> URL? {
            starts += 1
            if delaysStart {
                isStartingRecording = true
                changes.send()
                await withCheckedContinuation { waiting = $0; startIsWaiting = true }
                isStartingRecording = false
            }
            guard !cancellation.isCancelled, !failsToStart else { return nil }
            return record("meeting")
        }

        func finishStart() {
            waiting?.resume()
            waiting = nil
        }

        /// A recording begins, whoever started it.
        @discardableResult
        func record(_ name: String) -> URL {
            let url = URL(fileURLWithPath: "/tmp/\(name)-\(UUID()).wav")
            meetingRecordingURL = url
            changes.send()
            return url
        }

        /// The recording ends without the prompt: the Record button, the menu
        /// bar, or Mila giving up on a recording it can't save.
        func endRecording() {
            meetingRecordingURL = nil
            changes.send()
        }

        func stopMeetingRecording(expectedURL: URL, automatic: Bool) async {
            guard meetingRecordingURL == expectedURL else { return }
            stops += 1
            lastStopWasAutomatic = automatic
            endRecording()
        }
    }

    private var defaults: UserDefaults!
    private var suite: String!
    private var settings: MeetingDetectionSettings!
    private var detector: MeetingDetector!
    private let lockNotifications = NotificationCenter()
    private let sleepNotifications = NotificationCenter()
    private let screenIsLocked = OSAllocatedUnfairLock(initialState: false)
    private var recorder: Recorder!
    private var coordinator: MeetingPromptCoordinator!
    private var now = ContinuousClock.now
    private var zoom: MeetingDetector.App { MeetingDetector.supportedApps[0] }
    private var teams: MeetingDetector.App { MeetingDetector.supportedApps[1] }

    override func setUp() async throws {
        suite = "MeetingAutoRecordingTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        detector = MeetingDetector(endConfirmationPolls: 2)
        recorder = Recorder()
        makeCoordinator()
    }

    override func tearDown() async throws {
        coordinator.stop()
        recorder.finishStart()
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeCoordinator(managed: ManagedSettings = .empty) {
        coordinator?.stop()
        settings = MeetingDetectionSettings(defaults: defaults, managed: managed)
        let screenIsLocked = self.screenIsLocked
        coordinator = MeetingPromptCoordinator(
            detector: detector, settings: settings, actions: recorder, headless: true,
            lockNotifications: lockNotifications, sleepNotifications: sleepNotifications,
            screenIsLocked: { screenIsLocked.withLock { $0 } },
            now: { [unowned self] in now })
        coordinator.start()
    }

    /// Nothing recorded, nothing in progress, the settings as they are.
    private func startOver() {
        recorder = Recorder()
        detector = MeetingDetector(endConfirmationPolls: 2)
        screenIsLocked.withLock { $0 = false }
        makeCoordinator()
        settings.enabled = true
    }

    // MARK: Helpers

    private var shown: MeetingPrompt? { coordinator.card?.prompt }

    private func setMode(_ mode: MeetingDetectionSettings.AppMode, _ app: MeetingDetector.App? = nil) {
        settings.setMode(mode, forBundleID: (app ?? zoom).bundleID)
    }

    /// What the detector reports for a call that goes on through a short
    /// microphone drop: the start again, and no end.
    private func dropMicrophoneBriefly(in app: MeetingDetector.App) {
        var starts = 0
        let observation = detector.meetingStarted.sink { _ in starts += 1 }
        defer { observation.cancel() }
        detector.simulatePollForTesting(activeBundleIDs: [])
        detector.simulatePollForTesting(activeBundleIDs: [app.bundleID])
        XCTAssertEqual(starts, 1, "the detector reports the same call as started again")
    }

    private func beginCall(_ apps: MeetingDetector.App...) {
        detector.simulatePollForTesting(activeBundleIDs: Set(apps.map(\.bundleID)))
    }

    private func endCalls(leaving apps: MeetingDetector.App...) { endCalls(leaving: apps) }

    private func endCalls(leaving apps: [MeetingDetector.App]) {
        for _ in 0..<2 { detector.simulatePollForTesting(activeBundleIDs: Set(apps.map(\.bundleID))) }
    }

    /// Let the countdown of the prompt on screen run out.
    private func runOut(file: StaticString = #filePath, line: UInt = #line) {
        guard let id = shown?.id else { return XCTFail("no prompt on screen", file: file, line: line) }
        for _ in 0..<10 where shown?.id == id { coordinator.advanceCountdown(by: 1) }
        XCTAssertNotEqual(shown?.id, id, "ten seconds end the countdown", file: file, line: line)
    }

    private func click(_ action: (UUID) -> Void) throws {
        action(try XCTUnwrap(shown).id)
    }

    /// Everything already queued for the main actor has run.
    private func settle() async {
        for _ in 0..<5 {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            await Task.yield()
        }
    }

    private func setScreenLocked(_ locked: Bool) async {
        screenIsLocked.withLock { $0 = locked }
        lockNotifications.post(name: .init(locked ? "com.apple.screenIsLocked" : "com.apple.screenIsUnlocked"),
                               object: nil)
        await settle()
    }

    /// The ways a user stops seeing prompts, as macOS reports them.
    private enum Away: CaseIterable { case locked, asleep, otherSession }

    private func leave(_ way: Away) async {
        switch way {
        case .locked: await setScreenLocked(true)
        case .asleep: sleepNotifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        case .otherSession:
            screenIsLocked.withLock { $0 = true }
            sleepNotifications.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        }
        await settle()
    }

    private func comeBack(_ way: Away) async {
        switch way {
        case .locked: await setScreenLocked(false)
        case .asleep: sleepNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        case .otherSession:
            screenIsLocked.withLock { $0 = false }
            sleepNotifications.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        }
        await settle()
    }

    /// A Zoom call that Auto is recording.
    private func recordAutomatically() async throws -> URL {
        setMode(.auto)
        beginCall(zoom)
        XCTAssertEqual(shown?.automatic, true)
        runOut()
        await settle()
        return try XCTUnwrap(recorder.meetingRecordingURL)
    }

    // MARK: - Nothing records unless the user chose it

    func test_every_app_asks_until_told_otherwise_and_no_answer_records_nothing() async throws {
        for app in MeetingDetector.supportedApps {
            beginCall(app)
            let prompt = try XCTUnwrap(shown)
            XCTAssertEqual(prompt.kind, .start)
            XCTAssertFalse(prompt.automatic, "\(app.displayName) must ask")
            runOut()
            XCTAssertNil(shown)
            endCalls()
        }
        await settle()
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_clicking_start_records() async throws {
        beginCall(zoom)
        try click(coordinator.performPrompt)
        await settle()
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertNotNil(recorder.meetingRecordingURL)
    }

    func test_off_shows_nothing_at_the_start_or_the_end() {
        setMode(.off)
        beginCall(zoom)
        XCTAssertNil(shown)
        recorder.record("manual")
        endCalls()
        XCTAssertNil(shown)
    }

    func test_detection_turned_off_shows_nothing_even_in_auto() {
        setMode(.auto)
        settings.enabled = false
        beginCall(zoom)
        XCTAssertNil(shown)
    }

    func test_detection_an_administrator_turned_off_stays_off() {
        makeCoordinator(managed: .init(meetingDetectionEnabled: false))
        setMode(.auto)
        settings.enabled = true
        beginCall(zoom)
        XCTAssertNil(shown)
    }

    func test_dont_show_this_turns_the_app_off() throws {
        beginCall(zoom)
        try click(coordinator.silenceApp)
        XCTAssertNil(shown)
        XCTAssertEqual(settings.mode(forBundleID: zoom.bundleID), .off)
    }

    // MARK: - Auto: the start

    func test_auto_starts_only_when_the_countdown_is_over() async throws {
        setMode(.auto)
        beginCall(zoom)
        for _ in 0..<9 { coordinator.advanceCountdown(by: 1) }
        await settle()
        XCTAssertEqual(recorder.starts, 0, "nine seconds in, the user can still cancel")
        coordinator.advanceCountdown(by: 1)
        await settle()
        XCTAssertEqual(recorder.starts, 1)
        coordinator.advanceCountdown(by: 1)
        await settle()
        XCTAssertEqual(recorder.starts, 1)
    }

    /// Bugbot on #354: cancelling, then losing the microphone for a moment,
    /// brought up a new countdown for the same call.
    func test_a_cancelled_call_never_gets_another_countdown() async throws {
        setMode(.auto)
        beginCall(zoom)
        let cancelled = try XCTUnwrap(shown)
        coordinator.declinePrompt(id: cancelled.id)
        dropMicrophoneBriefly(in: zoom)
        XCTAssertNil(shown)
        coordinator.performPrompt(id: cancelled.id)
        await settle()
        XCTAssertEqual(recorder.starts, 0)

        endCalls()
        now += .seconds(301)
        beginCall(zoom)
        XCTAssertEqual(shown?.automatic, true, "the next call counts down again")
    }

    /// An app can let go of the microphone for longer than the detector waits,
    /// for example while the user listens by phone. That looks like a new call.
    func test_a_cancelled_call_that_comes_back_after_a_longer_gap_is_asked_about() async throws {
        setMode(.auto)
        beginCall(zoom)
        try click(coordinator.declinePrompt)
        for _ in 0..<2 {
            endCalls()
            now += .seconds(200)
            beginCall(zoom)
            XCTAssertEqual(shown?.kind, .start)
            XCTAssertEqual(shown?.automatic, false)
            try click(coordinator.declinePrompt)
        }
        await settle()
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_not_now_is_remembered_for_the_rest_of_the_call_too() throws {
        beginCall(zoom)
        try click(coordinator.declinePrompt)
        dropMicrophoneBriefly(in: zoom)
        XCTAssertNil(shown)
    }

    func test_cancelling_one_app_leaves_another_alone() throws {
        setMode(.auto)
        setMode(.auto, teams)
        beginCall(zoom)
        try click(coordinator.declinePrompt)
        beginCall(zoom, teams)
        XCTAssertEqual(shown?.app, teams)
        XCTAssertEqual(shown?.automatic, true)
    }

    /// Bugbot on #354: locking the screen left the countdown running.
    func test_locking_the_screen_ends_the_countdown() async throws {
        setMode(.auto)
        beginCall(zoom)
        let id = try XCTUnwrap(shown).id
        await setScreenLocked(true)
        XCTAssertNil(shown)
        coordinator.performPrompt(id: id)
        dropMicrophoneBriefly(in: zoom)
        XCTAssertNil(shown, "nothing comes up behind a locked screen")

        await setScreenLocked(false)
        XCTAssertEqual(shown?.automatic, false, "back again, the user is asked")
        runOut()
        await settle()
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_after_unlocking_only_calls_without_an_answer_are_asked_about() async throws {
        beginCall(zoom)
        try click(coordinator.declinePrompt)
        beginCall(zoom, teams)
        runOut()
        await setScreenLocked(true)
        await setScreenLocked(false)
        XCTAssertNil(shown)
    }

    /// macOS can deliver the lock notification after the last tick.
    func test_a_countdown_that_ends_behind_a_locked_screen_records_nothing() async {
        setMode(.auto)
        beginCall(zoom)
        screenIsLocked.withLock { $0 = true }
        runOut()
        await settle()
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_a_call_that_starts_behind_a_locked_screen_shows_nothing_until_it_is_unlocked() async {
        screenIsLocked.withLock { $0 = true }
        makeCoordinator()
        setMode(.auto)
        beginCall(zoom)
        XCTAssertNil(shown)
        await setScreenLocked(false)
        XCTAssertEqual(shown?.automatic, false)
    }

    func test_sleep_ends_the_countdown_and_nothing_starts_before_waking() async throws {
        setMode(.auto)
        beginCall(zoom)
        sleepNotifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        await settle()
        XCTAssertNil(shown)
        dropMicrophoneBriefly(in: zoom)
        XCTAssertNil(shown)
        XCTAssertEqual(recorder.starts, 0)

        sleepNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        await settle()
        XCTAssertEqual(shown?.automatic, false, "awake again, the user is asked")
        dropMicrophoneBriefly(in: zoom)
        XCTAssertEqual(shown?.automatic, false)
    }

    func test_turning_auto_off_ends_the_countdown() async throws {
        let turnOff: [() -> Void] = [{ self.setMode(.off) }, { self.settings.enabled = false }]
        for action in turnOff {
            startOver()
            setMode(.auto)
            beginCall(zoom)
            let id = try XCTUnwrap(shown).id
            action()
            XCTAssertNil(shown)
            // Even turning it straight back on doesn't bring the old one back.
            settings.enabled = true
            setMode(.auto)
            coordinator.performPrompt(id: id)
            await settle()
            XCTAssertEqual(recorder.starts, 0)
        }
    }

    func test_switching_to_ask_turns_a_countdown_into_a_question() async throws {
        setMode(.auto)
        beginCall(zoom)
        let id = try XCTUnwrap(shown).id
        setMode(.ask)
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, false)
        coordinator.performPrompt(id: id)
        runOut()
        await settle()
        XCTAssertEqual(recorder.starts, 0)

        startOver()
        let url = try await recordAutomatically()
        endCalls()
        XCTAssertEqual(shown?.automatic, true)
        setMode(.ask)
        XCTAssertEqual(shown?.kind, .stop)
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
    }

    func test_the_call_ending_ends_the_countdown() async throws {
        setMode(.auto)
        beginCall(zoom)
        let id = try XCTUnwrap(shown).id
        endCalls()
        XCTAssertNil(shown)
        coordinator.performPrompt(id: id)
        await settle()
        XCTAssertEqual(recorder.starts, 0)
    }

    /// Bugbot on #354: turning Auto off while the recording was being set up
    /// still opened the microphone.
    func test_a_start_under_way_is_cancelled_by_everything_that_ends_a_countdown() async throws {
        let cancel: [(String, () async -> Void)] = [
            ("Ask", { self.setMode(.ask) }),
            ("Off", { self.setMode(.off) }),
            ("detection off", { self.settings.enabled = false }),
            ("call over", { self.endCalls() }),
            ("screen locked", { await self.setScreenLocked(true) }),
            ("screen locked, no notification yet", { self.screenIsLocked.withLock { $0 = true } }),
            ("sleep", {
                self.sleepNotifications.post(name: NSWorkspace.willSleepNotification, object: nil)
                await self.settle()
            })
        ]
        for (name, action) in cancel {
            startOver()
            recorder.delaysStart = true
            setMode(.auto)
            beginCall(zoom)
            runOut()
            await settle()
            XCTAssertTrue(recorder.startIsWaiting, name)
            await action()
            recorder.finishStart()
            await settle()
            XCTAssertNil(recorder.meetingRecordingURL, name)
            XCTAssertNotEqual(shown?.startFailed, true, "\(name): a cancelled start is not a failed one")
            XCTAssertEqual(shown?.automatic, name == "Ask" ? false : nil, name)
            XCTAssertEqual(recorder.starts, 1, name)
        }
    }

    /// The menu bar icon and the Record button work during a countdown.
    func test_a_recording_the_user_starts_replaces_the_countdown() async throws {
        setMode(.auto)
        beginCall(zoom)
        let id = try XCTUnwrap(shown).id
        recorder.isStartingRecording = true
        recorder.changes.send()
        coordinator.performPrompt(id: id)
        await settle()
        XCTAssertNil(shown)
        let manual = recorder.record("manual")
        await settle()
        XCTAssertEqual(recorder.starts, 0)

        recorder.isStartingRecording = false
        endCalls()
        XCTAssertEqual(shown?.automatic, false, "the user started it, so Mila asks")
        XCTAssertEqual(recorder.meetingRecordingURL, manual)
    }

    /// #293: a Record click that is still opening the microphone.
    func test_no_prompt_while_a_recording_is_being_set_up() {
        recorder.isStartingRecording = true
        beginCall(zoom)
        XCTAssertNil(shown)
    }

    /// The user stopped it in the menu bar, or Mila stopped it because the
    /// audio wasn't being saved (#484). The call goes on.
    func test_a_recording_that_ended_during_the_call_is_offered_again_but_never_restarted() async throws {
        _ = try await recordAutomatically()
        recorder.endRecording()
        await settle()
        dropMicrophoneBriefly(in: zoom)
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.starts, 1)
    }

    /// The user stopped it because the talk turned private, say. Then the app
    /// lets go of the microphone for longer than the detector waits.
    func test_a_recording_that_ended_during_the_call_is_not_restarted_after_a_longer_gap() async throws {
        _ = try await recordAutomatically()
        recorder.endRecording()
        await settle()
        for _ in 0..<2 {
            endCalls()
            now += .seconds(200)
            beginCall(zoom)
            XCTAssertEqual(shown?.kind, .start)
            XCTAssertEqual(shown?.automatic, false)
            runOut()
        }
        await settle()
        XCTAssertEqual(recorder.starts, 1)
    }

    /// The call goes on while detection is off, for a minute or an hour.
    func test_turning_detection_off_and_on_never_records_a_call_the_user_refused() async throws {
        for (name, stopped) in [("cancelled", false), ("recording stopped", true)] {
            for pause in [Duration.seconds(1), .seconds(3600)] {
                startOver()
                setMode(.auto)
                beginCall(zoom)
                if stopped {
                    runOut()
                    await settle()
                    recorder.endRecording()
                } else {
                    try click(coordinator.declinePrompt)
                }
                await settle()
                let starts = recorder.starts

                settings.enabled = false
                // What the detector does when it is turned off: it forgets the call.
                detector.stop()
                now += pause
                settings.enabled = true
                beginCall(zoom)
                XCTAssertEqual(shown?.kind, .start, name)
                XCTAssertEqual(shown?.automatic, false, name)
                runOut()
                await settle()
                XCTAssertEqual(recorder.starts, starts, name)
            }
        }
    }

    /// Window titles are all there is on older macOS versions. Minimizing the
    /// Zoom window then looks like the end of the call.
    func test_with_only_window_titles_to_go_by_auto_asks() async throws {
        setMode(.auto)
        detector.simulatePollForTesting(activeBundleIDs: [zoom.bundleID], readsWindowTitles: true)
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.starts, 0)

        startOver()
        let url = try await recordAutomatically()
        for _ in 0..<2 { detector.simulatePollForTesting(activeBundleIDs: [], readsWindowTitles: true) }
        XCTAssertEqual(shown?.kind, .stop)
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
    }

    func test_when_mila_is_busy_the_countdown_ends_in_a_question() async throws {
        setMode(.auto)
        recorder.canStartMeetingRecording = false
        beginCall(zoom)
        runOut()
        let failed = try XCTUnwrap(shown)
        XCTAssertTrue(failed.startFailed)
        XCTAssertFalse(failed.automatic)

        recorder.canStartMeetingRecording = true
        coordinator.performPrompt(id: failed.id)
        await settle()
        XCTAssertNotNil(recorder.meetingRecordingURL)
    }

    /// A long import, for example.
    /// Once Mila is free it asks once more, not every ten seconds.
    func test_a_question_that_comes_back_after_mila_was_busy_can_be_ignored() async throws {
        recorder.canStartMeetingRecording = false
        beginCall(zoom)
        try click(coordinator.performPrompt)
        XCTAssertEqual(shown?.startFailed, true)
        runOut()
        recorder.canStartMeetingRecording = true
        recorder.changes.send()
        await settle()
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        XCTAssertNil(shown)
        recorder.changes.send()
        await settle()
        XCTAssertNil(shown)
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_when_mila_is_free_again_the_call_gets_its_countdown() async throws {
        setMode(.auto)
        recorder.canStartMeetingRecording = false
        beginCall(zoom)
        runOut()
        XCTAssertEqual(shown?.startFailed, true)
        runOut()
        recorder.changes.send()
        await settle()
        XCTAssertNil(shown, "still busy")

        recorder.canStartMeetingRecording = true
        recorder.changes.send()
        await settle()
        XCTAssertEqual(shown?.automatic, true)
        runOut()
        await settle()
        XCTAssertNotNil(recorder.meetingRecordingURL)
    }

    /// The message can open under a pointer the user left in that corner. It must
    /// not keep this call, or another one, from being recorded.
    func test_a_resting_pointer_doesnt_hold_the_message_that_a_start_failed() async throws {
        setMode(.auto)
        setMode(.auto, teams)
        recorder.canStartMeetingRecording = false
        beginCall(zoom)
        runOut()
        let failed = try XCTUnwrap(coordinator.card)
        XCTAssertTrue(failed.prompt.startFailed)
        failed.hovering = true
        beginCall(zoom, teams)
        recorder.canStartMeetingRecording = true
        for _ in 0..<45 where coordinator.card === failed { coordinator.advanceCountdown(by: 1) }
        XCTAssertEqual(shown?.automatic, true)
        runOut()
        await settle()
        XCTAssertNotNil(recorder.meetingRecordingURL)
    }

    func test_a_start_that_fails_says_so_and_is_not_retried() async throws {
        setMode(.auto)
        recorder.failsToStart = true
        beginCall(zoom)
        runOut()
        await settle()
        XCTAssertEqual(shown?.startFailed, true)
        runOut()
        dropMicrophoneBriefly(in: zoom)
        XCTAssertEqual(shown?.automatic, false)
        XCTAssertEqual(recorder.starts, 1)
    }

    /// Mila was too busy to draw, so the user couldn't have cancelled.
    func test_a_pause_in_delivery_doesnt_use_up_the_countdown() async {
        setMode(.auto)
        beginCall(zoom)
        coordinator.advanceCountdown(by: 60)
        await settle()
        XCTAssertNotNil(shown)
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_an_automatic_call_replaces_a_prompt_that_only_asks() {
        setMode(.auto, teams)
        beginCall(zoom)
        XCTAssertEqual(shown?.app, zoom)
        beginCall(zoom, teams)
        XCTAssertEqual(shown?.app, teams)
        XCTAssertEqual(shown?.automatic, true)
    }

    func test_the_same_call_does_not_restart_a_countdown_already_on_screen() throws {
        setMode(.auto)
        beginCall(zoom)
        let id = try XCTUnwrap(shown).id
        dropMicrophoneBriefly(in: zoom)
        XCTAssertEqual(shown?.id, id)
    }

    // MARK: - Two calls at once

    /// A Teams call that begins during Zoom's countdown.
    private func beginSecondCallDuringCountdown(_ second: MeetingDetectionSettings.AppMode = .auto) {
        setMode(.auto)
        setMode(second, teams)
        beginCall(zoom)
        beginCall(zoom, teams)
        XCTAssertEqual(shown?.app, zoom, "one prompt at a time")
        XCTAssertEqual(shown?.automatic, true)
    }

    /// Bugbot on #497: the detector reports a call once, so a second call that
    /// began during the first one's countdown was never recorded.
    func test_a_second_call_gets_its_turn_when_the_first_one_goes_away() async throws {
        let ways: [(String, () throws -> Void)] = [
            ("Cancel", { try self.click(self.coordinator.declinePrompt) }),
            ("Don't show this", { try self.click(self.coordinator.silenceApp) }),
            ("call over", { self.endCalls(leaving: self.teams) })
        ]
        for (name, goAway) in ways {
            for second in [MeetingDetectionSettings.AppMode.auto, .ask] {
                startOver()
                beginSecondCallDuringCountdown(second)
                try goAway()
                XCTAssertEqual(shown?.app, teams, name)
                XCTAssertEqual(shown?.automatic, second == .auto, name)
                XCTAssertEqual(coordinator.card?.remaining, 10, "\(name): the full countdown")
                runOut()
                await settle()
                XCTAssertEqual(recorder.starts, second == .auto ? 1 : 0, name)
            }
        }
    }

    func test_cancelling_both_calls_leaves_both_alone() async throws {
        beginSecondCallDuringCountdown()
        try click(coordinator.declinePrompt)
        XCTAssertEqual(shown?.app, teams)
        try click(coordinator.declinePrompt)
        XCTAssertNil(shown)
        beginCall()
        beginCall(zoom, teams)
        await settle()
        XCTAssertNil(shown)
        XCTAssertEqual(recorder.starts, 0)
    }

    func test_a_second_call_never_counts_down_while_the_first_is_recorded() async throws {
        beginSecondCallDuringCountdown()
        runOut()
        await settle()
        XCTAssertNotNil(recorder.meetingRecordingURL)
        XCTAssertNil(shown)
        // The recording had both calls in it. Stopping it was a decision.
        recorder.endRecording()
        await settle()
        XCTAssertNil(shown)
        XCTAssertEqual(recorder.starts, 1)
    }

    func test_a_second_call_waits_for_a_start_under_way() async throws {
        for beganDuringCountdown in [true, false] {
            startOver()
            recorder.delaysStart = true
            setMode(.auto)
            setMode(.auto, teams)
            beginCall(zoom)
            if beganDuringCountdown { beginCall(zoom, teams) }
            runOut()
            await settle()
            XCTAssertTrue(recorder.startIsWaiting)
            beginCall(zoom, teams)
            setMode(.off)
            await settle()
            XCTAssertNil(shown, "the first start is still being taken back")

            recorder.finishStart()
            await settle()
            XCTAssertEqual(shown?.app, teams)
            XCTAssertEqual(shown?.automatic, true)
            XCTAssertNil(recorder.meetingRecordingURL)
        }
    }

    /// Bugbot on #497: trying the first call again, in vain, lost the second.
    func test_a_second_call_gets_its_countdown_after_the_first_failed_to_start() async throws {
        for (retry, setsUp) in [(false, false), (true, false), (true, true)] {
            startOver()
            beginSecondCallDuringCountdown()
            recorder.failsToStart = true
            runOut()
            await settle()
            XCTAssertEqual(shown?.app, zoom)
            XCTAssertEqual(shown?.startFailed, true, "the failure is shown first")
            if retry {
                recorder.delaysStart = setsUp
                try click(coordinator.performPrompt)
                await settle()
                recorder.finishStart()
                await settle()
                XCTAssertEqual(recorder.starts, 2)
            } else {
                runOut()
            }
            XCTAssertEqual(shown?.app, teams)
            XCTAssertEqual(shown?.automatic, true)
        }
    }

    /// The user clicked Record during the countdown and it didn't work out.
    func test_a_record_click_that_fails_brings_the_countdown_back() async {
        setMode(.auto)
        beginCall(zoom)
        recorder.isStartingRecording = true
        recorder.changes.send()
        await settle()
        XCTAssertNil(shown)
        recorder.isStartingRecording = false
        recorder.changes.send()
        await settle()
        XCTAssertEqual(shown?.automatic, true)
        XCTAssertEqual(coordinator.card?.remaining, 10)
    }

    func test_a_second_call_that_ended_or_is_off_gets_no_turn() throws {
        for end in [{ self.setMode(.off, self.teams) }, { self.endCalls(leaving: self.zoom) }] {
            startOver()
            beginSecondCallDuringCountdown()
            end()
            XCTAssertEqual(shown?.app, zoom)
            try click(coordinator.declinePrompt)
            XCTAssertNil(shown)
        }
    }

    func test_two_calls_that_only_ask_are_asked_about_one_after_the_other() throws {
        beginCall(zoom)
        beginCall(zoom, teams)
        XCTAssertEqual(shown?.app, zoom)
        runOut()
        XCTAssertEqual(shown?.app, teams)
        runOut()
        XCTAssertNil(shown)
    }

    // MARK: - The end of a call

    func test_auto_stops_its_own_recording_after_a_countdown() async throws {
        _ = try await recordAutomatically()
        endCalls()
        let stop = try XCTUnwrap(shown)
        XCTAssertEqual(stop.kind, .stop)
        XCTAssertTrue(stop.automatic)
        await settle()
        XCTAssertEqual(recorder.stops, 0)
        runOut()
        coordinator.performPrompt(id: stop.id)
        await settle()
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(recorder.lastStopWasAutomatic, true)
        XCTAssertNil(recorder.meetingRecordingURL)

        // Back-to-back meetings: that call was recorded to its end.
        beginCall(zoom)
        XCTAssertEqual(shown?.automatic, true)
    }

    func test_keep_recording_keeps_it() async throws {
        let url = try await recordAutomatically()
        endCalls()
        let stop = try XCTUnwrap(shown)
        coordinator.declinePrompt(id: stop.id)
        coordinator.performPrompt(id: stop.id)
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
        // From here on it is the user's.
        beginCall(zoom)
        endCalls()
        XCTAssertEqual(shown?.automatic, false)
    }

    func test_a_recording_the_user_started_is_only_asked_about() async throws {
        setMode(.auto)
        let manual = recorder.record("manual")
        beginCall(zoom)
        XCTAssertNil(shown)
        endCalls()
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, manual, "no answer keeps it running")

        endCalls()
        beginCall(zoom)
        endCalls()
        try click(coordinator.performPrompt)
        await settle()
        XCTAssertEqual(recorder.stops, 1)
    }

    /// Stopped and started again by hand while the call goes on.
    func test_a_recording_that_replaced_the_automatic_one_is_only_asked_about() async throws {
        _ = try await recordAutomatically()
        recorder.endRecording()
        await settle()
        let manual = recorder.record("manual")
        await settle()
        endCalls()
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, manual)
    }

    func test_another_call_still_on_turns_the_stop_into_a_question() async throws {
        setMode(.auto, teams)
        _ = try await recordAutomatically()
        beginCall(zoom, teams)
        endCalls(leaving: teams)
        XCTAssertEqual(shown?.kind, .stop)
        XCTAssertEqual(shown?.automatic, false)
    }

    /// Otherwise the recording would go on for hours after everyone left.
    func test_a_recording_auto_started_is_stopped_when_the_last_call_ends() async throws {
        for turnsTeamsOff in [false, true] {
            startOver()
            setMode(.auto, teams)
            _ = try await recordAutomatically()
            beginCall(zoom, teams)
            endCalls(leaving: teams)
            XCTAssertEqual(shown?.automatic, false)
            runOut()
            if turnsTeamsOff { setMode(.off, teams) }
            endCalls()
            XCTAssertEqual(shown?.kind, .stop)
            XCTAssertEqual(shown?.app, zoom)
            XCTAssertEqual(shown?.automatic, true)
            runOut()
            await settle()
            XCTAssertNil(recorder.meetingRecordingURL)
        }
    }

    /// Teams is on Ask. Auto is recording Zoom, and must not go on with the
    /// Teams call unless the user says so.
    func test_a_call_in_an_app_on_ask_is_asked_about_after_the_automatic_recording() async throws {
        for teamsBegins in ["during the start countdown", "during the call", "during the stop countdown"] {
            startOver()
            if teamsBegins == "during the start countdown" {
                beginSecondCallDuringCountdown(.ask)
                runOut()
                await settle()
            } else {
                _ = try await recordAutomatically()
            }
            if teamsBegins == "during the call" { beginCall(zoom, teams) }
            endCalls(leaving: teamsBegins == "during the stop countdown" ? [] : [teams])
            let stop = try XCTUnwrap(shown, teamsBegins)
            XCTAssertEqual(stop.kind, .stop, teamsBegins)
            XCTAssertTrue(stop.automatic, teamsBegins)
            beginCall(teams)
            XCTAssertEqual(shown?.id, stop.id, teamsBegins)
            runOut()
            await settle()
            XCTAssertNil(recorder.meetingRecordingURL, teamsBegins)

            XCTAssertEqual(shown?.app, teams, teamsBegins)
            XCTAssertEqual(shown?.kind, .start, teamsBegins)
            XCTAssertEqual(shown?.automatic, false, teamsBegins)
            runOut()
            await settle()
            XCTAssertEqual(recorder.starts, 1, teamsBegins)
        }
    }

    /// Both apps are on Auto, and the user cancelled the Teams call.
    func test_a_cancelled_call_doesnt_keep_the_recording_of_another_going() async throws {
        setMode(.auto, teams)
        setMode(.auto)
        beginCall(teams)
        try click(coordinator.declinePrompt)
        beginCall(teams, zoom)
        runOut()
        await settle()
        XCTAssertNotNil(recorder.meetingRecordingURL)
        endCalls(leaving: teams)
        XCTAssertEqual(shown?.automatic, true)
        let id = shown?.id
        dropMicrophoneBriefly(in: teams)
        XCTAssertEqual(shown?.id, id)
        runOut()
        await settle()
        XCTAssertNil(recorder.meetingRecordingURL)
        XCTAssertNil(shown)
    }

    func test_a_call_in_a_recording_the_user_kept_isnt_asked_about_afterwards() async throws {
        _ = try await recordAutomatically()
        beginCall(zoom, teams)
        endCalls(leaving: teams)
        try click(coordinator.declinePrompt)
        recorder.endRecording()
        await settle()
        XCTAssertNil(shown)
    }

    func test_keeping_a_recording_during_another_call_keeps_it_after_that_one_too() async throws {
        setMode(.auto, teams)
        _ = try await recordAutomatically()
        beginCall(zoom, teams)
        endCalls(leaving: teams)
        try click(coordinator.declinePrompt)
        endCalls()
        XCTAssertEqual(shown?.automatic, false)
    }

    func test_an_app_that_is_off_doesnt_count_as_another_call() async throws {
        setMode(.off, teams)
        _ = try await recordAutomatically()
        beginCall(zoom, teams)
        endCalls(leaving: teams)
        XCTAssertEqual(shown?.automatic, true)
        let id = shown?.id
        dropMicrophoneBriefly(in: teams)
        XCTAssertEqual(shown?.id, id)
    }

    func test_the_end_of_another_apps_call_only_asks() async throws {
        setMode(.auto, teams)
        _ = try await recordAutomatically()
        beginCall(zoom, teams)
        endCalls(leaving: zoom)
        XCTAssertEqual(shown?.app, teams)
        XCTAssertEqual(shown?.automatic, false)
        // Then the call Mila is recording ends too: that one it handles itself.
        endCalls()
        XCTAssertEqual(shown?.app, zoom)
        XCTAssertEqual(shown?.automatic, true)
    }

    // MARK: - While the user is away

    /// A start that was due: counting down, under way, or not begun yet.
    func test_a_start_due_while_the_user_is_away_is_asked_about_afterwards() async throws {
        for way in Away.allCases {
            for due in ["countdown", "under way", "call begins later"] {
                startOver()
                setMode(.auto)
                recorder.delaysStart = true
                if due != "call begins later" { beginCall(zoom) }
                if due == "under way" {
                    runOut()
                    await settle()
                    XCTAssertTrue(recorder.startIsWaiting)
                }
                let id = shown?.id
                await leave(way)
                if due == "call begins later" { beginCall(zoom) }
                for _ in 0..<10 { coordinator.advanceCountdown(by: 1) }
                if let id { coordinator.performPrompt(id: id) }
                recorder.finishStart()
                await settle()
                XCTAssertNil(shown, "\(way), \(due)")
                XCTAssertNil(recorder.meetingRecordingURL, "\(way), \(due)")

                let starts = recorder.starts
                await comeBack(way)
                XCTAssertEqual(shown?.kind, .start, "\(way), \(due)")
                XCTAssertEqual(shown?.automatic, false, "\(way), \(due)")
                runOut()
                await settle()
                XCTAssertEqual(recorder.starts, starts, "\(way), \(due)")
            }
        }
    }

    /// A stop that was due: counting down, asked about, or the call ends while
    /// nobody is there. The stub has no lock or sleep guard of its own, so this
    /// is the coordinator's doing.
    func test_auto_never_records_on_after_the_call_while_the_user_is_away() async throws {
        for way in Away.allCases {
            for due in ["countdown", "question", "call ends later", "call ends later, by window titles"] {
                startOver()
                _ = try await recordAutomatically()
                func endCall(readsWindowTitles: Bool) {
                    for _ in 0..<2 {
                        detector.simulatePollForTesting(activeBundleIDs: [], readsWindowTitles: readsWindowTitles)
                    }
                }
                switch due {
                case "countdown", "question":
                    endCall(readsWindowTitles: due == "question")
                    XCTAssertEqual(shown?.automatic, due == "countdown")
                    await leave(way)
                default:
                    await leave(way)
                    XCTAssertNotNil(recorder.meetingRecordingURL, "\(way): the call is still on")
                    endCall(readsWindowTitles: due != "call ends later")
                }
                await settle()
                XCTAssertNil(shown, "\(way), \(due)")
                XCTAssertNil(recorder.meetingRecordingURL, "\(way), \(due)")
                XCTAssertEqual(recorder.stops, 1, "\(way), \(due)")
                XCTAssertEqual(recorder.lastStopWasAutomatic, true, "\(way), \(due)")
                await comeBack(way)
                XCTAssertNil(shown, "\(way), \(due): nothing is left to stop")
            }
        }
    }

    /// Mila stops recording when the screen is locked or the Mac sleeps. The
    /// call goes on, and the user counts on Auto for it.
    func test_a_call_auto_was_recording_is_asked_about_when_the_user_is_back() async throws {
        for way in [Away.locked, .asleep] {
            for savedBeforeTheReturn in [true, false] {
                startOver()
                _ = try await recordAutomatically()
                await leave(way)
                if savedBeforeTheReturn {
                    recorder.endRecording()
                    await settle()
                    XCTAssertNil(shown, "\(way)")
                    await comeBack(way)
                } else {
                    recorder.isStoppingRecording = true
                    await comeBack(way)
                    XCTAssertNil(shown, "\(way)")
                    recorder.isStoppingRecording = false
                    recorder.endRecording()
                    await settle()
                }
                XCTAssertEqual(shown?.kind, .start, "\(way), \(savedBeforeTheReturn)")
                XCTAssertEqual(shown?.automatic, false, "\(way), \(savedBeforeTheReturn)")
                runOut()
                await settle()
                XCTAssertEqual(recorder.starts, 1, "\(way), \(savedBeforeTheReturn)")
            }
        }

        // Another user's session doesn't stop the recording, so there is
        // nothing to ask about, not even after the user stops it by hand.
        startOver()
        let url = try await recordAutomatically()
        await leave(.otherSession)
        await comeBack(.otherSession)
        XCTAssertEqual(recorder.meetingRecordingURL, url)
        recorder.endRecording()
        await settle()
        XCTAssertNil(shown)

        // On Ask, coming back changes nothing: it was the user's recording.
        startOver()
        setMode(.ask)
        beginCall(zoom)
        try click(coordinator.performPrompt)
        await settle()
        await leave(.locked)
        recorder.endRecording()
        await settle()
        await comeBack(.locked)
        XCTAssertNil(shown)
    }

    /// The Mac wakes up to the lock screen.
    func test_waking_up_locked_is_not_being_back() async throws {
        setMode(.auto)
        beginCall(zoom)
        await leave(.locked)
        await leave(.asleep)
        await comeBack(.asleep)
        XCTAssertNil(shown)
        await comeBack(.locked)
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, false)
    }

    /// Nothing was due, so leaving and coming back changes nothing.
    func test_with_nothing_due_leaving_and_coming_back_does_nothing() async throws {
        for way in Away.allCases {
            startOver()
            setMode(.auto)
            await leave(way)
            await comeBack(way)
            XCTAssertNil(shown, "\(way): no call")

            let url = try await recordAutomatically()
            await leave(way)
            await comeBack(way)
            XCTAssertNil(shown, "\(way): the call is being recorded")
            XCTAssertEqual(recorder.meetingRecordingURL, url, "\(way)")
            endCalls()
            XCTAssertEqual(shown?.automatic, true, "\(way): and the end is handled as usual")

            startOver()
            let own = recorder.record("manual")
            beginCall(zoom)
            await leave(way)
            endCalls()
            await comeBack(way)
            XCTAssertEqual(recorder.meetingRecordingURL, own, "\(way): a recording the user started")
        }
    }

    /// Someone else is using the Mac under their own name, and macOS sends no
    /// lock notification. The microphone must not stay on after the call.
    func test_a_call_that_ends_in_another_users_session_is_stopped_without_a_prompt() async throws {
        _ = try await recordAutomatically()
        screenIsLocked.withLock { $0 = true }
        endCalls()
        XCTAssertNil(shown)
        await settle()
        XCTAssertNil(recorder.meetingRecordingURL)
        XCTAssertEqual(recorder.lastStopWasAutomatic, true)

        // The user leaves during the stop countdown.
        startOver()
        _ = try await recordAutomatically()
        endCalls()
        screenIsLocked.withLock { $0 = true }
        runOut()
        await settle()
        XCTAssertNil(recorder.meetingRecordingURL)

        // Not a recording the user started.
        startOver()
        let url = recorder.record("manual")
        beginCall(zoom)
        screenIsLocked.withLock { $0 = true }
        endCalls()
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
    }

    func test_back_from_another_users_session_the_call_is_asked_about() async throws {
        setMode(.auto)
        screenIsLocked.withLock { $0 = true }
        beginCall(zoom)
        XCTAssertNil(shown)
        screenIsLocked.withLock { $0 = false }
        sleepNotifications.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, false)
    }

    /// Mila was opened while someone else's session was on screen.
    func test_prompts_work_after_a_start_in_another_users_session() async {
        screenIsLocked.withLock { $0 = true }
        makeCoordinator()
        screenIsLocked.withLock { $0 = false }
        beginCall(zoom)
        XCTAssertEqual(shown?.kind, .start)

        // macOS said the screen is locked, and not that it is unlocked.
        endCalls()
        await setScreenLocked(true)
        screenIsLocked.withLock { $0 = false }
        sleepNotifications.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        await settle()
        beginCall(teams)
        XCTAssertEqual(shown?.app, teams)
    }

    /// The speech model finishes loading while the recording is saved, say. The
    /// new call isn't in that recording.
    func test_a_call_that_begins_while_a_recording_is_saved_keeps_its_turn() async throws {
        setMode(.auto)
        recorder.record("manual")
        recorder.isStoppingRecording = true
        beginCall(zoom)
        recorder.changes.send()
        await settle()
        XCTAssertNil(shown)
        recorder.isStoppingRecording = false
        recorder.endRecording()
        await settle()
        XCTAssertEqual(shown?.kind, .start)
        XCTAssertEqual(shown?.automatic, true)
    }

    func test_joining_again_keeps_recording_and_the_next_end_stops_it() async throws {
        let url = try await recordAutomatically()
        endCalls()
        let id = try XCTUnwrap(shown).id
        beginCall(zoom)
        XCTAssertNil(shown)
        coordinator.performPrompt(id: id)
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
        endCalls()
        XCTAssertEqual(shown?.kind, .stop)
        XCTAssertEqual(shown?.automatic, true)
    }

    func test_turning_auto_off_keeps_the_recording_and_gives_up_stopping_it() async throws {
        let url = try await recordAutomatically()
        setMode(.off)
        setMode(.auto)
        endCalls()
        XCTAssertEqual(shown?.automatic, false)
        runOut()
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
    }

    func test_turning_detection_off_ends_the_stop_countdown() async throws {
        let url = try await recordAutomatically()
        endCalls()
        let id = try XCTUnwrap(shown).id
        settings.enabled = false
        XCTAssertNil(shown)
        settings.enabled = true
        coordinator.performPrompt(id: id)
        await settle()
        XCTAssertEqual(recorder.meetingRecordingURL, url)
    }

    func test_the_stop_prompt_goes_away_when_the_recording_ends_elsewhere() async throws {
        recorder.record("manual")
        beginCall(zoom)
        endCalls()
        XCTAssertEqual(shown?.kind, .stop)
        recorder.endRecording()
        await settle()
        XCTAssertNil(shown)
    }

    func test_nothing_to_stop_shows_nothing() throws {
        beginCall(zoom)
        try click(coordinator.declinePrompt)
        endCalls()
        XCTAssertNil(shown)
    }

    func test_after_stop_nothing_is_shown_and_old_prompts_do_nothing() async throws {
        setMode(.auto)
        beginCall(zoom)
        let id = try XCTUnwrap(shown).id
        coordinator.stop()
        coordinator.performPrompt(id: id)
        beginCall(teams)
        await settle()
        XCTAssertNil(shown)
        XCTAssertEqual(recorder.starts, 0)
    }

    /// Quitting takes a moment, and a countdown must not run out in it.
    func test_quitting_ends_a_countdown_and_a_start_under_way() async throws {
        for underWay in [false, true] {
            startOver()
            recorder.delaysStart = true
            setMode(.auto)
            beginCall(zoom)
            let id = try XCTUnwrap(shown).id
            if underWay {
                runOut()
                await settle()
                XCTAssertTrue(recorder.startIsWaiting)
            }
            let delegate = MilaAppDelegate()
            delegate.meetingPrompt = coordinator
            delegate.beginShutdown()
            XCTAssertNil(shown)
            coordinator.performPrompt(id: id)
            recorder.finishStart()
            await settle()
            XCTAssertNil(recorder.meetingRecordingURL)
            XCTAssertEqual(recorder.starts, underWay ? 1 : 0)
        }
    }

    // MARK: - "Record next time by default"

    func test_the_box_is_unticked_every_time() throws {
        for _ in 0..<2 {
            beginCall(zoom)
            let card = try XCTUnwrap(coordinator.card)
            XCTAssertTrue(card.offersRecordNextTime)
            XCTAssertFalse(card.recordNextTime)
            card.recordNextTime = true
            try click(coordinator.declinePrompt)
            endCalls()
        }
    }

    func test_ticked_and_started_switches_that_app_to_auto() async throws {
        beginCall(zoom)
        coordinator.card?.recordNextTime = true
        XCTAssertEqual(settings.mode(forBundleID: zoom.bundleID), .ask, "ticking alone changes nothing")
        try click(coordinator.performPrompt)
        await settle()
        XCTAssertEqual(MeetingDetectionSettings(defaults: defaults).mode(forBundleID: zoom.bundleID), .auto)
        XCTAssertEqual(settings.mode(forBundleID: teams.bundleID), .ask)

        // This recording was started by hand, so its end still asks.
        endCalls()
        XCTAssertEqual(shown?.kind, .stop)
        XCTAssertEqual(shown?.automatic, false)
        try click(coordinator.performPrompt)
        await settle()

        // The next call records by itself, with the countdown first.
        beginCall(zoom)
        XCTAssertEqual(shown?.automatic, true)
        XCTAssertEqual(recorder.starts, 1)
    }

    func test_started_without_the_tick_changes_nothing() throws {
        beginCall(zoom)
        try click(coordinator.performPrompt)
        XCTAssertEqual(settings.mode(forBundleID: zoom.bundleID), .ask)
    }

    func test_ticked_without_starting_changes_nothing() throws {
        let leave: [() throws -> Void] = [
            { try self.click(self.coordinator.declinePrompt) }, { self.runOut() }, { self.endCalls() }
        ]
        for action in leave {
            beginCall(zoom)
            coordinator.card?.recordNextTime = true
            try action()
            XCTAssertNil(shown)
            XCTAssertEqual(settings.mode(forBundleID: zoom.bundleID), .ask)
            endCalls()
        }
    }

    func test_the_box_is_only_in_the_prompt_that_asks_to_start() async throws {
        setMode(.auto)
        beginCall(zoom)
        XCTAssertEqual(shown?.automatic, true)
        XCTAssertEqual(coordinator.card?.offersRecordNextTime, false, "automatic start")
        runOut()
        await settle()
        endCalls()
        XCTAssertEqual(shown?.automatic, true)
        XCTAssertEqual(coordinator.card?.offersRecordNextTime, false, "automatic stop")
        try click(coordinator.declinePrompt)

        setMode(.ask)
        beginCall(zoom)
        endCalls()
        XCTAssertEqual(shown?.kind, .stop)
        XCTAssertEqual(coordinator.card?.offersRecordNextTime, false, "stop?")
    }

    func test_the_box_is_not_offered_when_a_profile_would_refuse_the_change() async throws {
        makeCoordinator(managed: .init(meetingAppModesLocked: true))
        beginCall(zoom)
        let card = try XCTUnwrap(coordinator.card)
        XCTAssertFalse(card.offersRecordNextTime)
        XCTAssertFalse(card.canChangeMode, "nor is \"Don't show this\"")
        card.recordNextTime = true
        try click(coordinator.performPrompt)
        XCTAssertEqual(settings.mode(forBundleID: zoom.bundleID), .ask)
    }

    /// A profile that only forces detection on leaves the apps to the user.
    func test_the_box_stays_when_a_profile_only_turns_detection_on() {
        makeCoordinator(managed: .init(meetingDetectionEnabled: true))
        beginCall(zoom)
        XCTAssertEqual(coordinator.card?.offersRecordNextTime, true)
    }

    func test_using_the_box_keeps_the_prompt_open() throws {
        beginCall(zoom)
        let card = try XCTUnwrap(coordinator.card)
        for _ in 0..<9 { coordinator.advanceCountdown(by: 1) }
        card.recordNextTime = true
        for _ in 0..<9 { coordinator.advanceCountdown(by: 1) }
        XCTAssertNotNil(shown, "ticking gives the full ten seconds again")
        card.hovering = true
        for _ in 0..<60 { coordinator.advanceCountdown(by: 1) }
        XCTAssertNotNil(shown, "the pointer on the card holds it")
        card.hovering = false
        card.hasKeyboardFocus = true
        for _ in 0..<60 { coordinator.advanceCountdown(by: 1) }
        XCTAssertNotNil(shown, "so does the keyboard")
        card.hasKeyboardFocus = false
        coordinator.advanceCountdown(by: 1)
        XCTAssertNil(shown)
    }

    /// The prompt can open right under a pointer the user left in that corner.
    /// The same goes for the keyboard: macOS can hand it to the prompt when
    /// Mila has no other window.
    func test_a_card_nobody_touches_holds_an_automatic_countdown_only_for_a_while() async throws {
        for hold in [\MeetingPromptCard.hovering, \MeetingPromptCard.hasKeyboardFocus] {
            startOver()
            _ = try await recordAutomatically()
            endCalls()
            let card = try XCTUnwrap(coordinator.card)
            card[keyPath: hold] = true
            for _ in 0..<29 { coordinator.advanceCountdown(by: 1) }
            card.touched()
            for _ in 0..<29 { coordinator.advanceCountdown(by: 1) }
            XCTAssertEqual(card.remaining, 10, "someone is there")
            XCTAssertTrue(card.isPaused)
            coordinator.advanceCountdown(by: 1)
            XCTAssertFalse(card.isPaused)
            for _ in 0..<10 { coordinator.advanceCountdown(by: 1) }
            await settle()
            XCTAssertNil(recorder.meetingRecordingURL)
        }
    }

    /// Fast user switching doesn't always lock the screen it leaves.
    func test_another_users_session_on_screen_counts_as_locked() {
        let onConsole = kCGSessionOnConsoleKey as String
        XCTAssertFalse(CaptureStartCancellation.screenIsLocked(session: [onConsole: true]))
        XCTAssertFalse(CaptureStartCancellation.screenIsLocked(session: [:]))
        XCTAssertTrue(CaptureStartCancellation.screenIsLocked(session: [onConsole: false]))
        XCTAssertTrue(CaptureStartCancellation.screenIsLocked(session: [onConsole: true, "CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(CaptureStartCancellation.screenIsLocked(session: nil))
    }
}

/// The same coordinator with the real `QuickActionsController` and
/// `RecordingSession`; only the permission question and the capture hardware
/// are stubbed. This is where "the microphone never opened" can be checked.
@MainActor
final class MeetingAutoRecordingControllerTests: XCTestCase {
    private var tempRoot: URL!
    private var store: RecordingStore!
    private var manager: ModelManager!
    private var service: TranscriptionService!
    private var session: RecordingSession!
    private var settings: MeetingDetectionSettings!
    private var detector: MeetingDetector!
    private let screenLockState = OSAllocatedUnfairLock(initialState: false)
    private var now = ContinuousClock.now
    private var controller: QuickActionsController!
    private var coordinator: MeetingPromptCoordinator!
    private var defaults: UserDefaults!
    private var suite: String!
    private var zoom: MeetingDetector.App { MeetingDetector.supportedApps[0] }

    override func setUp() async throws {
        suite = "MeetingAutoRecordingControllerTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        settings = MeetingDetectionSettings(defaults: defaults)
        detector = MeetingDetector(endConfirmationPolls: 1)

        tempRoot = TestSupport.makeTempRoot(label: "MeetingAutoRecordingControllerTests")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        try FileManager.default.createDirectory(at: store.recordingsDirectory,
                                                withIntermediateDirectories: true)
        manager = TestSupport.isolatedModelManager(
            modelsDirectory: tempRoot.appendingPathComponent("Models"),
            label: "MeetingAutoRecordingControllerTests")
        try TestSupport.installFakeModel(into: manager)
        service = TranscriptionService(
            store: store,
            modelManager: manager,
            diarizationSettings: DiarizationSettings(
                defaults: .init(suiteName: "MeetingAutoRecordingControllerTests.diarization")!),
            remoteSettings: TestSupport.isolatedRemoteSettings(label: "MeetingAutoRecordingControllerTests"),
            engine: StubWhisperEngine())
        session = RecordingSession()
        controller = QuickActionsController(
            session: session,
            store: store,
            transcription: service,
            languageSettings: RecordingLanguageSettings(
                defaults: UserDefaults(suiteName: "MeetingAutoRecordingControllerTests.language")!),
            postRecording: PostRecordingCoordinator(
                store: store,
                transcription: service,
                llm: LLMSettings(defaults: UserDefaults(suiteName: "MeetingAutoRecordingControllerTests.llm")!)))
        controller.microphonePermissionOverride = { true }
        session.mic.bringUpOverride = { }
        session.system.bringUpOverride = { }

        let screenLockState = self.screenLockState
        coordinator = MeetingPromptCoordinator(
            detector: detector, settings: settings, actions: controller, headless: true,
            lockNotifications: NotificationCenter(), sleepNotifications: NotificationCenter(),
            screenIsLocked: { screenLockState.withLock { $0 } },
            now: { [unowned self] in now })
        coordinator.start()
    }

    override func tearDown() async throws {
        coordinator.stop()
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        defaults?.removePersistentDomain(forName: suite)
    }

    private func waitUntil(timeout: TimeInterval = 5,
                           _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    /// Bounded wait for a fake bring-up to have provably entered its gate —
    /// never an unbounded `await`, so a bring-up that fails to start fails the
    /// test rather than hanging it.
    private func waitForGateEntry(_ gate: MeetingStartGate,
                                  timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await gate.isEntered() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await gate.isEntered()
    }

    /// Zoom on Auto, in a call, and the countdown over or "Start now" clicked.
    private func startAutomatically(clicked: Bool = false) throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        detector.meetingStarted.send(zoom)
        let prompt = try XCTUnwrap(coordinator.card?.prompt)
        XCTAssertTrue(prompt.automatic)
        if clicked {
            coordinator.performPrompt(id: prompt.id)
        } else {
            for _ in 0..<10 { coordinator.advanceCountdown(by: 1) }
        }
    }

    /// Nothing recorded, nothing saved, nothing left behind, no error.
    private func assertNothingWasRecorded(_ message: String = "",
                                          file: StaticString = #filePath, line: UInt = #line) async {
        let finished = await waitUntil { !self.controller.isStartingRecording }
        XCTAssertTrue(finished, message, file: file, line: line)
        XCTAssertEqual(controller.activeJob, .none, message, file: file, line: line)
        XCTAssertFalse(session.mic.isRunning, message, file: file, line: line)
        XCTAssertFalse(session.system.isRunning, message, file: file, line: line)
        XCTAssertNil(session.fileURL, message, file: file, line: line)
        XCTAssertTrue(store.recordings.isEmpty, message, file: file, line: line)
        XCTAssertNil(service.lastError, message, file: file, line: line)
        XCTAssertNil(coordinator.card, message, file: file, line: line)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: store.recordingsDirectory.path)) ?? []
        XCTAssertEqual(files.filter { $0.hasSuffix(".wav") }, [], message, file: file, line: line)
    }

    private func finishTails() async {
        await controller.awaitFinalizeTails()
        await service.waitForIdle()
    }

    func test_auto_records_the_call_with_both_sides_and_stops_after_it() async throws {
        try startAutomatically()
        let recording = await waitUntil { self.controller.isRecording }
        XCTAssertTrue(recording)
        XCTAssertEqual(session.source, .meeting, "the microphone and the other side")

        detector.meetingEnded.send(zoom)
        let stop = try XCTUnwrap(coordinator.card?.prompt)
        XCTAssertTrue(stop.automatic)
        coordinator.performPrompt(id: stop.id)
        let stopped = await waitUntil { !self.controller.isRecording }
        XCTAssertTrue(stopped)
        await finishTails()
    }

    /// What makes Mila show its window when it is hidden.
    private func blockingState() -> MenuBarBlockingState {
        let configImporter = MilaConfigImporter(
            remote: TestSupport.isolatedRemoteSettings(label: "MeetingAutoRecordingControllerTests"),
            language: controller.languageSettings,
            liveAI: LiveAISettings(defaults: defaults),
            diarization: DiarizationSettings(defaults: defaults),
            meetingDetection: settings)
        return MilaAppDelegate.blockingUIState(
            actions: controller, transcription: service, postRecording: controller.postRecording,
            shareImporter: RecordingShareImporter(store: store), configImporter: configImporter, store: store)
    }

    /// The user is back in another app when the countdown runs out. The rename
    /// sheet may show Mila's window, but not take the keyboard.
    func test_the_rename_sheet_takes_the_keyboard_only_after_a_click() async throws {
        for clicked in [false, true] {
            try startAutomatically()
            let recording = await waitUntil { self.controller.isRecording && self.coordinator.card == nil }
            XCTAssertTrue(recording)
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            detector.meetingEnded.send(zoom)
            let stop = try XCTUnwrap(coordinator.card?.prompt)
            if clicked {
                coordinator.performPrompt(id: stop.id)
            } else {
                for _ in 0..<10 { coordinator.advanceCountdown(by: 1) }
            }
            let presented = await waitUntil { self.controller.postRecording.pending != nil }
            XCTAssertTrue(presented)
            XCTAssertEqual(blockingState(),
                           MenuBarBlockingState(userPrompt: clicked, backgroundAlert: !clicked))
            controller.postRecording.pending = nil
            await finishTails()
        }
    }

    /// The same for a start that lacks a permission: Auto started it while the
    /// user was typing in the call.
    func test_a_missing_permission_takes_the_keyboard_only_after_a_click() async throws {
        let problems: [(String, () -> Void, () -> Bool)] = [
            ("microphone permission", { self.controller.microphonePermissionOverride = { false } },
             { self.controller.microphonePermissionMissing }),
            ("screen recording permission", {
                self.session.system.bringUpOverride = { throw SystemAudioRecorder.CaptureError.permissionDenied }
            }, { self.controller.screenRecordingPermissionMissing })
        ]
        for (name, cause, shown) in problems {
            for click in [nil, "Start now", "Record"] {
                let clicked = click != nil
                controller.microphonePermissionOverride = { true }
                session.system.bringUpOverride = { }
                cause()
                if click == "Record" {
                    await controller.toggleRecord(withSystemAudio: true)
                } else {
                    try startAutomatically(clicked: clicked)
                }
                let happened = await waitUntil(shown)
                XCTAssertTrue(happened, name)
                XCTAssertEqual(blockingState(),
                               MenuBarBlockingState(userPrompt: clicked, backgroundAlert: !clicked), name)

                let settled = await waitUntil { !self.controller.isStartingRecording }
                XCTAssertTrue(settled, name)
                controller.microphonePermissionMissing = false
                controller.screenRecordingPermissionMissing = false
                settings.enabled = false
                settings.enabled = true
                now += .seconds(301)
            }
        }
    }

    /// The lock can be seen before macOS reports it. Someone who clicked still
    /// has to hear that nothing was recorded.
    func test_a_clicked_start_that_finds_the_screen_locked_says_so() async throws {
        let gate = MeetingStartGate()
        session.mic.bringUpOverride = { await gate.wait() }
        session.mic.bringUpTimeout = 30
        detector.meetingStarted.send(zoom)
        coordinator.performPrompt(id: try XCTUnwrap(coordinator.card?.prompt).id)
        let entered = await waitForGateEntry(gate)
        XCTAssertTrue(entered)
        screenLockState.withLock { $0 = true }
        await gate.open()
        let finished = await waitUntil { !self.controller.isStartingRecording }
        XCTAssertTrue(finished)
        XCTAssertEqual(session.mic.captureStartCount, 0)
        XCTAssertTrue(service.lastError?.contains("the screen was locked") == true)
        await finishTails()
    }

    /// Everything that takes a start back, while the microphone is being opened.
    func test_a_start_taken_back_in_time_never_opens_the_microphone() async throws {
        let takeBack: [(String, () -> Void)] = [
            ("Auto off", { self.settings.setMode(.off, forBundleID: self.zoom.bundleID) }),
            ("call over", { self.detector.meetingEnded.send(self.zoom) }),
            ("screen locked", { self.screenLockState.withLock { $0 = true } }),
            // The same, and the app's own guards were faster than the token.
            ("lock guard", {
                self.screenLockState.withLock { $0 = true }
                self.controller.abandonStartingRecording(reason: .screenLock)
            }),
            ("sleep guard", {
                self.screenLockState.withLock { $0 = true }
                self.controller.abandonStartingRecording(reason: .systemSleep)
            })
        ]
        for (name, action) in takeBack {
            screenLockState.withLock { $0 = false }
            let gate = MeetingStartGate()
            session.mic.bringUpOverride = { await gate.wait() }
            session.mic.bringUpTimeout = 30
            try startAutomatically()
            let entered = await waitForGateEntry(gate)
            XCTAssertTrue(entered, name)

            action()
            await gate.open()
            await assertNothingWasRecorded(name)
            XCTAssertEqual(session.mic.captureStartCount, 0, name)
            detector.meetingEnded.send(zoom)
            now += .seconds(301)
        }
        await finishTails()
    }

    /// The microphone is already open and the other side's audio isn't yet.
    func test_a_start_taken_back_later_closes_the_microphone_again() async throws {
        let gate = MeetingStartGate()
        session.system.bringUpOverride = { await gate.wait() }
        var systemOpened = false
        var published = false
        let observations = [
            session.system.$isRunning.sink { if $0 { systemOpened = true } },
            session.$state.sink { if $0 == .recording { published = true } }
        ]
        defer { observations.forEach { $0.cancel() } }
        try startAutomatically()
        let entered = await waitForGateEntry(gate)
        XCTAssertTrue(entered)
        XCTAssertTrue(session.mic.isRunning)

        settings.setMode(.off, forBundleID: zoom.bundleID)
        await gate.open()
        await assertNothingWasRecorded()
        XCTAssertFalse(systemOpened)
        XCTAssertFalse(published)
        await finishTails()
    }

    /// The last moment: all capture is open, and the start is taken back before
    /// it counts as a recording.
    func test_a_start_taken_back_at_the_last_moment_is_never_a_recording() async throws {
        var takenBack = false
        var published = false
        let observations = [
            session.system.$isRunning.sink { [self] in
                guard $0 else { return }
                settings.setMode(.off, forBundleID: zoom.bundleID)
                takenBack = true
            },
            session.$state.sink { if $0 == .recording { published = true } }
        ]
        defer { observations.forEach { $0.cancel() } }
        try startAutomatically()
        let reached = await waitUntil { takenBack }
        XCTAssertTrue(reached)
        await assertNothingWasRecorded()
        XCTAssertEqual(session.mic.captureStartCount, 1)
        XCTAssertFalse(published)
        await finishTails()
    }

    func test_the_record_button_works_after_a_start_was_taken_back() async throws {
        let gate = MeetingStartGate()
        session.mic.bringUpOverride = { await gate.wait() }
        session.mic.bringUpTimeout = 30
        try startAutomatically()
        let entered = await waitForGateEntry(gate)
        XCTAssertTrue(entered)
        settings.setMode(.off, forBundleID: zoom.bundleID)
        await gate.open()
        await assertNothingWasRecorded()

        session.mic.bringUpOverride = { }
        await controller.toggleRecord(withSystemAudio: false)
        XCTAssertEqual(controller.activeJob, .recording(withSystemAudio: false))
        await controller.stopRecording()
        await finishTails()
    }

    /// The menu bar icon starts and stops recordings during a call. Mila must
    /// not take the first one over, nor start another after it.
    func test_a_recording_from_the_menu_bar_stays_the_users() async throws {
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        detector.meetingStarted.send(zoom)
        XCTAssertNotNil(coordinator.card)
        await controller.toggleRecord(withSystemAudio: true)
        let dismissed = await waitUntil { self.coordinator.card == nil }
        XCTAssertTrue(dismissed)
        let url = session.fileURL

        let second = await controller.startMeetingRecording(cancellation: CaptureStartCancellation(), automatic: true)
        XCTAssertNil(second)
        XCTAssertEqual(session.fileURL, url)
        // A real recording lasts longer than one turn of the main queue.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

        await controller.toggleRecord(withSystemAudio: true)
        let stopped = await waitUntil { !self.controller.isRecording }
        XCTAssertTrue(stopped)
        detector.meetingStarted.send(zoom)
        XCTAssertEqual(coordinator.card?.prompt.automatic, false)
        await finishTails()
    }

    /// #484: Mila ends a recording it can't save. The call is still on, and
    /// starting over would fail the same way.
    func test_a_recording_mila_gave_up_on_is_not_started_again() async throws {
        try startAutomatically()
        let recording = await waitUntil { self.controller.isRecording }
        XCTAssertTrue(recording)
        session.onMustStop?(.diskFull)
        let stopped = await waitUntil { self.controller.activeJob == .none }
        XCTAssertTrue(stopped)
        await finishTails()
        detector.meetingStarted.send(zoom)
        XCTAssertEqual(coordinator.card?.prompt.automatic, false)
        XCTAssertEqual(session.mic.captureStartCount, 1)
    }

    /// Settings → Storage has its folder panel open when Auto starts, and the user
    /// picks a folder while capture is coming up.
    func test_the_recordings_folder_stays_while_auto_starts_a_recording() async throws {
        let gate = MeetingStartGate()
        session.mic.bringUpOverride = { await gate.wait() }
        try startAutomatically()
        let entered = await waitForGateEntry(gate)
        XCTAssertTrue(entered)
        XCTAssertTrue(controller.isStartingRecording)

        if !StorageSettingsTab.recordingUsesFolder(controller) {
            store.relocateRecordings(to: tempRoot.appendingPathComponent("Chosen"))
        }
        await gate.open()
        let recording = await waitUntil { self.controller.isRecording }
        XCTAssertTrue(recording)
        XCTAssertTrue(StorageSettingsTab.recordingUsesFolder(controller))
        await controller.stopRecording()
        await finishTails()

        let row = try XCTUnwrap(store.recordings.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.audioURL(for: row).path),
                      "the recording's audio is where Mila looks for it")
        XCTAssertFalse(StorageSettingsTab.recordingUsesFolder(controller))
    }

    /// #484 again: with no room on the disk the start is refused.
    func test_no_room_to_record_is_reported_in_the_prompt() async throws {
        session.freeSpaceReader = { _ in 0 }
        try startAutomatically()
        let reported = await waitUntil { self.coordinator.card?.prompt.startFailed == true }
        XCTAssertTrue(reported)
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(session.mic.captureStartCount, 0)
        XCTAssertNotNil(service.lastError)
    }

    func test_no_meeting_start_while_a_recording_is_being_stopped() async {
        controller.isStoppingRecording = true
        XCTAssertFalse(controller.canStartMeetingRecording)
        let url = await controller.startMeetingRecording(cancellation: CaptureStartCancellation(), automatic: true)
        XCTAssertNil(url)
        XCTAssertEqual(controller.activeJob, .none)
        controller.isStoppingRecording = false
    }

    /// The previous recording is still being saved, so this call isn't in it.
    func test_a_call_that_begins_while_a_recording_is_saved_gets_its_countdown() async throws {
        await controller.toggleRecord(withSystemAudio: true)
        XCTAssertTrue(controller.isRecording)
        settings.setMode(.auto, forBundleID: zoom.bundleID)
        var began = false
        let observation = session.$state.sink { [self] in
            guard !began, $0 != .recording, controller.isStoppingRecording else { return }
            began = true
            detector.meetingStarted.send(zoom)
        }
        defer { observation.cancel() }
        await controller.stopRecording()
        XCTAssertTrue(began, "setup: the call begins during the stop")
        let offered = await waitUntil { self.coordinator.card?.prompt.automatic == true }
        XCTAssertTrue(offered)
        await finishTails()
    }

    /// The previous recording's transcript can still be finishing (#356).
    func test_a_call_right_after_another_recording_still_records() async throws {
        controller.isFinalizingRecording = true
        try startAutomatically()
        let recording = await waitUntil { self.controller.isRecording }
        XCTAssertTrue(recording)
        controller.isFinalizingRecording = false
        await controller.stopRecording()
        await finishTails()
    }
}

/// The prompt as VoiceOver and the keyboard see it, in a panel that is never put
/// on screen.
@MainActor
final class MeetingPromptViewTests: XCTestCase {
    private struct Element {
        let object: NSObject
        private func string(_ name: String) -> String {
            let selector = Selector((name))
            guard object.responds(to: selector) else { return "" }
            return object.perform(selector)?.takeUnretainedValue() as? String ?? ""
        }
        var identifier: String { string("accessibilityIdentifier") }
        var role: String { string("accessibilityRole") }
        var label: String { string("accessibilityLabel") }
        var help: String { string("accessibilityHelp") }
        func press() { _ = object.perform(Selector(("accessibilityPerformPress"))) }
    }

    private let zoom = MeetingDetector.supportedApps[0]
    private var pressed: [String] = []

    /// SwiftUI only describes its controls once an assistive app is around.
    private func setAssistiveAppPresent(_ present: Bool) {
        NSApplication.shared.accessibilitySetValue(present, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
    }
    override func setUp() async throws { setAssistiveAppPresent(true) }
    override func tearDown() async throws { setAssistiveAppPresent(false) }

    private func makePanel(_ kind: MeetingPrompt.Kind, automatic: Bool,
                           app: MeetingDetector.App? = nil) -> (MeetingPromptCard, MeetingPromptPanel) {
        let card = MeetingPromptCard(prompt: MeetingPrompt(app: app ?? zoom, kind: kind, automatic: automatic),
                                     mode: automatic ? .auto : .ask, canChangeMode: true,
                                     languageSettings: RecordingLanguageSettings(
                                        defaults: UserDefaults(suiteName: "MeetingPromptViewTests.language")!))
        return (card, MeetingPromptPanel(rootView: MeetingPromptView(
            card: card,
            onPrimary: { [self] in pressed.append("primary") },
            onDismiss: { [self] in pressed.append("dismiss") },
            onSilenceApp: { [self] in pressed.append("silence") })))
    }

    private func elements(in panel: NSPanel) -> [Element] {
        (panel.contentView?.accessibilityChildren() ?? []).compactMap { ($0 as? NSObject).map(Element.init) }
    }

    func test_the_box_is_a_checkbox_that_says_what_it_does() throws {
        let (card, panel) = makePanel(.start, automatic: false)
        let box = try XCTUnwrap(elements(in: panel).first { $0.identifier == "meetingPrompt.recordNextTime" })
        XCTAssertEqual(box.role, "AXCheckBox")
        XCTAssertEqual(box.label, "Record next time by default")
        XCTAssertTrue(box.help.contains("your next Zoom meeting"), box.help)
        XCTAssertTrue(box.help.contains("10-second countdown you can cancel"), box.help)
        XCTAssertTrue(box.help.contains("Settings → Meetings"), box.help)
        XCTAssertFalse(box.help.contains("browser"))

        XCTAssertFalse(card.recordNextTime)
        box.press()
        XCTAssertTrue(card.recordNextTime)
        XCTAssertEqual(pressed, [], "ticking answers nothing yet")
    }

    /// Mila can't tell a Google Meet call from another call in the browser.
    func test_for_google_meet_the_box_mentions_other_browser_calls() throws {
        let meet = try XCTUnwrap(MeetingDetector.supportedApps.first { $0.bundleID == "meet.google.com" })
        let (_, panel) = makePanel(.start, automatic: false, app: meet)
        let box = try XCTUnwrap(elements(in: panel).first { $0.identifier == "meetingPrompt.recordNextTime" })
        XCTAssertTrue(box.help.contains("your next Google Meet meeting"), box.help)
        XCTAssertTrue(box.help.contains("other calls in your browser"), box.help)
    }

    /// Nor a huddle from a voice message recorded in Slack.
    func test_for_slack_the_box_mentions_voice_and_video_messages() throws {
        let slack = try XCTUnwrap(MeetingDetector.supportedApps.first { $0.bundleID == "com.tinyspeck.slackmacgap" })
        let (_, panel) = makePanel(.start, automatic: false, app: slack)
        let box = try XCTUnwrap(elements(in: panel).first { $0.identifier == "meetingPrompt.recordNextTime" })
        XCTAssertTrue(box.help.contains("your next Slack Huddle meeting"), box.help)
        XCTAssertTrue(box.help.contains("voice and video messages"), box.help)
    }

    /// AppKit gives no clicks and no keys to other windows while a file panel or
    /// an alert of Mila's is open, unless they say so. The countdown goes on.
    func test_the_countdown_can_be_cancelled_while_a_file_panel_is_open() {
        for kind in [MeetingPrompt.Kind.start, .stop] {
            XCTAssertTrue(makePanel(kind, automatic: true).1.worksWhenModal)
        }
    }

    func test_the_other_prompts_have_their_buttons_and_no_box() {
        for (kind, automatic) in [(MeetingPrompt.Kind.start, true), (.stop, true), (.stop, false)] {
            let (_, panel) = makePanel(kind, automatic: automatic)
            let shown = elements(in: panel)
            let prefix = kind == .start ? "meetingPrompt" : "meetingStopPrompt"
            XCTAssertTrue(shown.contains { $0.identifier == "\(prefix).primary" })
            XCTAssertTrue(shown.contains { $0.identifier == "\(prefix).dismiss" })
            XCTAssertFalse(shown.contains { $0.role == "AXCheckBox" }, "\(kind), automatic: \(automatic)")
        }
    }

    func test_the_keyboard_can_reach_the_panel_and_escape_declines() throws {
        let (_, panel) = makePanel(.start, automatic: true)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertTrue(panel.collectionBehavior.contains(.participatesInCycle))
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(panel.performKeyEquivalent(with: escape))
        XCTAssertEqual(pressed, ["dismiss"])
    }

    func test_a_key_press_shows_that_someone_is_there() throws {
        let (card, panel) = makePanel(.start, automatic: true)
        card.hasKeyboardFocus = true
        for _ in 0..<30 { _ = card.advance(by: 1) }
        XCTAssertFalse(card.isPaused)
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)))
        XCTAssertTrue(card.isPaused)
    }
}

/// Holds a fake bring-up open until the test opens it, and says when the
/// bring-up has reached it, so a test acts while capture is provably waiting.
private actor MeetingStartGate {
    private var opened = false
    private var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func isEntered() -> Bool { entered }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
