import XCTest
import Combine
@testable import Mila

@MainActor
final class MenuBarControllerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var state: FakeState!
    private var controller: MenuBarController!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "MenuBarControllerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        state = FakeState()
        controller = MenuBarController(settingsDefaults: defaults)
        controller.configure(runtime: state.runtime)
    }

    override func tearDown() async throws {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    func test_start_reads_exactly_the_home_source_defaults() async {
        let first = expectation(description: "start 1")
        state.onStart = { first.fulfill() }
        controller.performRecord(stopRequested: controller.canStop)
        await fulfillment(of: [first], timeout: 2)
        await waitForActionToFinish()
        XCTAssertEqual(state.startCalls.count, 1)
        XCTAssertEqual(state.startCalls[0].microphone, true)
        XCTAssertEqual(state.startCalls[0].appAudio, true)

        defaults.set(false, forKey: MenuBarSourceSettings.microphoneKey)
        defaults.set(true, forKey: MenuBarSourceSettings.appAudioKey)
        controller.refresh()

        let second = expectation(description: "start 2")
        state.onStart = { second.fulfill() }
        controller.performRecord(stopRequested: controller.canStop)
        await fulfillment(of: [second], timeout: 2)
        await waitForActionToFinish()
        XCTAssertEqual(state.startCalls.count, 2)
        XCTAssertEqual(state.startCalls[1].microphone, false)
        XCTAssertEqual(state.startCalls[1].appAudio, true)
    }

    func test_refused_start_reveals_a_hidden_main_window() async {
        state.startBegan = false
        let started = expectation(description: "start finished")
        state.onStart = { started.fulfill() }
        controller.performRecord(stopRequested: controller.canStop)
        await fulfillment(of: [started], timeout: 2)
        await waitForActionToFinish()
        XCTAssertEqual(state.reveals, [.activating],
                       "A start that never claimed the job must not disappear silently")
    }

    func test_permission_failure_reveals_the_existing_recovery_ui() async {
        let started = expectation(description: "start finished")
        state.onStart = {
            self.state.prompt = true
            started.fulfill()
        }
        controller.performRecord(stopRequested: controller.canStop)
        await fulfillment(of: [started], timeout: 2)
        await waitForActionToFinish()
        XCTAssertEqual(state.reveals, [.activating])
        XCTAssertTrue(state.prompt, "The controller must not reset the existing error")
    }

    func test_stop_routes_for_every_capture_source_and_paused() async {
        let jobs: [QuickActionsController.ActiveJob] = [
            .recordingMic,
            .recording(withSystemAudio: false),
            .recording(withSystemAudio: true),
            .recordingApp(processID: nil, includeMic: false),
            .recordingApp(processID: pid_t(3), includeMic: true)
        ]
        for (index, job) in jobs.enumerated() {
            state.input.activeJob = job
            state.input.sessionState = index.isMultiple(of: 2) ? .recording : .paused
            controller.refresh()
            XCTAssertTrue(controller.canStop, "\(job) must offer Stop")

            let stopped = expectation(description: "stop \(job)")
            state.onStop = { stopped.fulfill() }
            controller.performRecord(stopRequested: controller.canStop)
            await fulfillment(of: [stopped], timeout: 2)
            await waitForActionToFinish()
            XCTAssertEqual(state.stopCalls, index + 1)
            XCTAssertTrue(state.startCalls.isEmpty,
                          "A capture state must never route to Start")
        }
    }

    func test_stale_stop_does_not_start_after_external_stop() async {
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        controller.refresh()
        let displayedStop = controller.canStop
        state.input.activeJob = .none
        state.input.sessionState = .idle
        controller.refresh()
        controller.performRecord(stopRequested: displayedStop)
        await Task.yield()
        XCTAssertTrue(state.startCalls.isEmpty)
        XCTAssertEqual(state.stopCalls, 0)
    }

    func test_stale_start_does_not_stop_after_external_start() async {
        let displayedStop = controller.canStop
        state.input.activeJob = .recordingApp(processID: nil, includeMic: false)
        state.input.sessionState = .recording
        controller.refresh()
        controller.performRecord(stopRequested: displayedStop)
        await Task.yield()
        XCTAssertTrue(state.startCalls.isEmpty)
        XCTAssertEqual(state.stopCalls, 0)
    }

    func test_queued_start_revalidates_before_shared_toggle() async {
        controller.performRecord(stopRequested: false)
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        await waitForActionToFinish()
        XCTAssertTrue(state.startCalls.isEmpty)
        XCTAssertEqual(state.stopCalls, 0)
    }

    func test_queued_stop_revalidates_after_external_stop() async {
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        controller.refresh()
        controller.performRecord(stopRequested: true)
        state.input.activeJob = .none
        state.input.sessionState = .idle
        await waitForActionToFinish()
        XCTAssertTrue(state.startCalls.isEmpty)
        XCTAssertEqual(state.stopCalls, 0)
    }

    func test_stop_frees_the_menu_at_the_hand_back_not_after_the_drain() async {
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        controller.refresh()

        // What `stopRecording` does: hand the job back, then drain the live
        // pipeline for as long as the server takes (issue #356).
        let (drain, endDrain) = AsyncStream<Void>.makeStream()
        let draining = expectation(description: "stop reached its drain")
        state.stopDrain = {
            self.state.input.activeJob = .none
            self.state.input.sessionState = .idle
            draining.fulfill()
            for await _ in drain {}
        }
        controller.performRecord(stopRequested: true)
        await fulfillment(of: [draining], timeout: 2)
        XCTAssertTrue(controller.isPerformingAction, "Nothing has published the hand-back yet")

        controller.refresh() // what the `activeJob` publish does
        XCTAssertFalse(controller.isPerformingAction,
                       "The live drain must not hold the menu's Start off")
        XCTAssertTrue(controller.canStart)

        // A Start during the drain goes through, and the Stop finishing
        // afterwards must not clear the Start's guard.
        let (startGate, releaseStart) = AsyncStream<Void>.makeStream()
        let started = expectation(description: "start during the drain")
        state.onStart = { started.fulfill() }
        state.startHold = { for await _ in startGate {} }
        controller.performRecord(stopRequested: false)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(state.startCalls.count, 1)

        endDrain.finish()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(controller.isPerformingAction,
                      "The earlier Stop's finish must not release the Start's guard")

        releaseStart.finish()
        await waitForActionToFinish()
        XCTAssertEqual(state.stopCalls, 1)
    }

    func test_repeated_stop_while_stopping_is_disabled() {
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.isStoppingRecording = true
        controller.refresh()
        XCTAssertFalse(controller.canStop)
        XCTAssertFalse(controller.canStart)
    }

    func test_hidden_blocking_state_is_revealed_once_per_transition() {
        state.prompt = true
        controller.refresh()
        XCTAssertEqual(state.revealCalls, 1)

        controller.refresh()
        XCTAssertEqual(state.revealCalls, 1, "A persistent error must not keep re-revealing")

        state.prompt = false
        controller.refresh()
        state.prompt = true
        controller.refresh()
        XCTAssertEqual(state.revealCalls, 2)
    }

    // MARK: - Reveal mode

    func test_background_alert_reveals_without_focus() {
        // e.g. the remote server check failing seconds into a recording.
        state.alert = true
        controller.refresh()
        XCTAssertEqual(state.reveals, [.withoutFocus])

        controller.refresh()
        XCTAssertEqual(state.reveals, [.withoutFocus], "Once per transition, like a prompt")
    }

    func test_prompt_after_a_background_alert_still_reveals_with_focus() {
        state.alert = true
        controller.refresh()
        state.prompt = true
        controller.refresh()
        XCTAssertEqual(state.reveals, [.withoutFocus, .activating],
                       "The alert already up must not swallow the prompt's own edge")
    }

    func test_alert_over_a_prompt_does_not_take_focus() {
        state.prompt = true
        controller.refresh()
        state.alert = true
        controller.refresh()
        // The window controller ignores it for a visible window; a window
        // the user closed over the prompt is shown without focus.
        XCTAssertEqual(state.reveals, [.activating, .withoutFocus])
    }

    func test_prompt_and_alert_together_reveal_once_with_focus() {
        state.prompt = true
        state.alert = true
        controller.refresh()
        XCTAssertEqual(state.reveals, [.activating])
    }

    func test_alert_raised_by_a_refused_menu_start_takes_focus() async {
        state.startBegan = false
        let started = expectation(description: "start finished")
        state.onStart = {
            self.state.alert = true
            started.fulfill()
        }
        controller.performRecord(stopRequested: controller.canStop)
        await fulfillment(of: [started], timeout: 2)
        await waitForActionToFinish()
        XCTAssertEqual(state.reveals, [.activating],
                       "The user just clicked Start: the error is the answer to it")
    }

    func test_alert_after_the_menu_start_returned_does_not_take_focus() async {
        let started = expectation(description: "start finished")
        state.onStart = { started.fulfill() }
        controller.performRecord(stopRequested: controller.canStop)
        await fulfillment(of: [started], timeout: 2)
        await waitForActionToFinish()
        XCTAssertEqual(state.reveals, [])

        // The recording is running; the server check fails later.
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        state.alert = true
        controller.refresh()
        XCTAssertEqual(state.reveals, [.withoutFocus])
    }

    func test_alert_during_a_stop_drain_does_not_take_focus() async {
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        controller.refresh()
        let (drain, endDrain) = AsyncStream<Void>.makeStream()
        let draining = expectation(description: "stop reached its drain")
        state.stopDrain = {
            self.state.input.activeJob = .none
            self.state.input.sessionState = .idle
            draining.fulfill()
            for await _ in drain {}
        }
        controller.performRecord(stopRequested: true)
        await fulfillment(of: [draining], timeout: 2)

        // The job is handed back: the drain is no longer the user's wait,
        // and an error from it is not the answer to their click.
        controller.refresh()
        XCTAssertFalse(controller.isPerformingAction)
        state.alert = true
        controller.refresh()
        XCTAssertEqual(state.reveals, [.withoutFocus])

        endDrain.finish()
        await waitForActionToFinish()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(state.stopCalls, 1)
        XCTAssertEqual(state.reveals, [.withoutFocus])
    }

    /// A recording saved without the naming sheet (#288).
    func test_an_opened_recording_takes_focus_only_for_the_menus_own_stop() async {
        let opened = PassthroughSubject<Void, Never>()
        controller.configure(runtime: state.runtime, opened: opened.eraseToAnyPublisher())
        opened.send()
        await waitForReveals(1)
        XCTAssertEqual(state.reveals, [.withoutFocus])

        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        controller.refresh()
        // As in `stopRecording`: the job is handed back and the recording
        // opened in the same turn, before the menu hears of either.
        state.stopDrain = {
            self.state.input.activeJob = .none
            self.state.input.sessionState = .idle
            opened.send()
            for _ in 0..<5 { await Task.yield() }
        }
        controller.performRecord(stopRequested: true)
        await waitForReveals(2)
        await waitForActionToFinish()
        XCTAssertEqual(state.reveals, [.withoutFocus, .activating])
    }

    func test_both_sources_off_is_explained_and_blocks_start() {
        defaults.set(false, forKey: MenuBarSourceSettings.microphoneKey)
        defaults.set(false, forKey: MenuBarSourceSettings.appAudioKey)
        controller.refresh()
        XCTAssertEqual(controller.status, .chooseSource)
        XCTAssertFalse(controller.canStart)
        XCTAssertNotNil(controller.sourceCaption)
    }

    func test_preparing_and_importing_disable_start_while_open_stays_available() async {
        state.input.isModelPreparationBlockingStart = true
        controller.refresh()
        XCTAssertEqual(controller.status, .preparing)
        XCTAssertFalse(controller.canStart)

        state.input.isModelPreparationBlockingStart = false
        state.input.activeJob = .importingFile(URL(fileURLWithPath: "/tmp/a.wav"))
        state.input.isImporting = true
        controller.refresh()
        XCTAssertEqual(controller.status, .importing)
        XCTAssertFalse(controller.canStart)

        // Open Mila has no state gate; a missing resident window reports
        // false so the menu can fall back to openWindow(id:).
        state.restoreSucceeds = false
        XCTAssertFalse(controller.openMainWindow())
        state.restoreSucceeds = true
        XCTAssertTrue(controller.openMainWindow())
        XCTAssertEqual(state.restoreCalls, 2)
    }

    private func waitForReveals(_ count: Int) async {
        for _ in 0..<100 where state.revealCalls < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitForActionToFinish() async {
        for _ in 0..<100 {
            if !controller.isPerformingAction { return }
            await Task.yield()
        }
        XCTFail("Menu-bar action did not finish")
    }

    func test_refresh_publishes_only_when_the_menu_state_changes() {
        controller.refresh()
        var publishes = 0
        let subscription = controller.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }

        // An unrelated defaults write (window-frame autosave) reaches
        // `refresh()` with nothing changed: the status item must not redraw.
        for _ in 0..<5 { controller.refresh() }
        XCTAssertEqual(publishes, 0)

        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .recording
        controller.refresh()
        XCTAssertGreaterThan(publishes, 0)
        XCTAssertEqual(controller.status, .recording)
    }

    func test_record_title_tracks_the_single_action() {
        XCTAssertEqual(controller.recordTitle, "Start Recording")
        state.input.activeJob = .recording(withSystemAudio: true)
        state.input.sessionState = .paused
        controller.refresh()
        XCTAssertEqual(controller.recordTitle, "Stop Recording")
    }
}

@MainActor
private final class FakeState {
    var input = MenuBarStatusInput()
    /// `MenuBarBlockingState.userPrompt` / `.backgroundAlert`.
    var prompt = false
    var alert = false
    var startBegan = true
    var restoreSucceeds = true
    var startCalls: [(microphone: Bool, appAudio: Bool)] = []
    var stopCalls = 0
    var reveals: [MenuBarRevealMode] = []
    var revealCalls: Int { reveals.count }
    var restoreCalls = 0
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    /// Suspends inside `start` / `stop` until it returns, to hold an action
    /// in flight the way a slow bring-up or a live drain does.
    var startHold: (() async -> Void)?
    var stopDrain: (() async -> Void)?

    var runtime: MenuBarController.Runtime {
        MenuBarController.Runtime(
            input: { self.input },
            start: { microphone, appAudio in
                self.startCalls.append((microphone, appAudio))
                self.onStart?()
                await self.startHold?()
            },
            stop: {
                self.stopCalls += 1
                self.onStop?()
                await self.stopDrain?()
            },
            startBegan: { self.startBegan },
            blockingState: {
                MenuBarBlockingState(userPrompt: self.prompt, backgroundAlert: self.alert)
            },
            revealIfHidden: { self.reveals.append($0) },
            restoreMainWindow: {
                self.restoreCalls += 1
                return self.restoreSucceeds
            }
        )
    }
}
