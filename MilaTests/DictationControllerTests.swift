import XCTest
import TranscriptionCore
@testable import Mila

@MainActor
final class DictationControllerTests: XCTestCase {

    private var tempRoot: URL!
    private var store: RecordingStore!
    private var manager: ModelManager!
    private var stub: StubWhisperEngine!
    private var service: TranscriptionService!
    private var hotkeys: HotkeySettings!
    private var defaultsSuite: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = TestSupport.makeTempRoot(label: "DictationControllerTests")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: tempRoot)
        UserDefaults().removePersistentDomain(forName: "DictationControllerTests")
        defaultsSuite = UserDefaults(suiteName: "DictationControllerTests")
        manager = ModelManager(modelsDirectory: tempRoot.appendingPathComponent("Models"), defaults: defaultsSuite)
        try TestSupport.installFakeModel(into: manager, model: .ivritLarge)
        try TestSupport.installFakeModel(into: manager, model: .openaiTurbo)
        stub = StubWhisperEngine()
        service = TranscriptionService(store: store, modelManager: manager, diarizationSettings: DiarizationSettings(defaults: .init(suiteName: "DictationControllerTests.diarization")!), remoteSettings: TestSupport.isolatedRemoteSettings(label: "DictationControllerTests"), engine: stub)
        hotkeys = HotkeySettings(defaults: defaultsSuite)
    }

    override func tearDown() async throws {
        // A test that fails while a start holds the model would leave the
        // hold's task parked; shutdown ends every hold, and is idempotent.
        await service?.shutdown()
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        defaultsSuite.removePersistentDomain(forName: "DictationControllerTests")
        try await super.tearDown()
    }

    /// A controller that leaves the host app's global hotkeys and the
    /// Accessibility prompt alone, asks for the microphone through
    /// `requestMicAccess`, brings it up through `startRecorder` and tears it
    /// down through `stopRecorder`. The defaults fail the test if a start
    /// reaches the real microphone.
    private func makeController(
        requestMicAccess: (@MainActor () async -> Bool)? = nil,
        startRecorder: (@MainActor (CaptureStartCancellation) async throws -> Void)? = nil,
        stopRecorder: @escaping @MainActor () async -> Void,
        teardownDeadline: TimeInterval = 30
    ) -> (DictationController, LiveTranscriber) {
        let live = LiveTranscriber(transcription: service)
        let controller = DictationController(
            store: store,
            transcription: service,
            hotkeySettings: hotkeys,
            languageSettings: RecordingLanguageSettings(defaults: defaultsSuite),
            liveTranscriber: live,
            registersHotkeys: false,
            promptsForAccessibility: false,
            requestMicAccess: requestMicAccess ?? {
                XCTFail("a start asked for the real microphone permission")
                return false
            },
            startRecorder: startRecorder ?? { _ in
                XCTFail("a start reached the real microphone")
                throw CaptureStartCancellation.Cancelled()
            },
            stopRecorder: stopRecorder,
            teardownDeadline: teardownDeadline)
        return (controller, live)
    }

    /// Polls `condition` for up to `timeout` seconds; returns its last value.
    private func eventually(_ condition: () -> Bool, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    /// `transcribeOnce` must route Hebrew audio to the ivrit.ai model and
    /// English audio to the OpenAI turbo, even when a different model is
    /// "selected" globally. This is the dictation-language plumbing the new
    /// per-language hotkeys depend on.
    func test_transcribe_once_uses_language_specific_model() async {
        manager.setSelected(.ivritLarge)
        await stub.setDefaultCanned([
            TranscriptSegment(start: 0, end: 1, text: "hello world")
        ])
        let samples = [Float](repeating: 0.05, count: 16_000)

        _ = await service.transcribeOnce(samples: samples, language: "en")

        let loaded = await stub.loadedModel
        XCTAssertEqual(loaded?.lastPathComponent,
                       manager.url(for: .openaiTurbo).lastPathComponent,
                       "English dictation must load the OpenAI turbo model")
    }

    func test_transcribe_once_routes_hebrew_to_ivrit_model() async {
        manager.setSelected(.openaiTurbo)
        await stub.setDefaultCanned([
            TranscriptSegment(start: 0, end: 1, text: "שלום עולם")
        ])
        let samples = [Float](repeating: 0.05, count: 16_000)

        _ = await service.transcribeOnce(samples: samples, language: "he")

        let loaded = await stub.loadedModel
        XCTAssertEqual(loaded?.lastPathComponent,
                       manager.url(for: .ivritLarge).lastPathComponent,
                       "Hebrew dictation must load the ivrit.ai large-v3 model")
    }

    /// A hotkey press routes on the state AND on whether a stop or a cancel
    /// is still waiting for the recorder to tear down. The state reads
    /// `.recording` through a stop's wait, so a double-tap used to run a
    /// second stop: a second final pass over empty audio that beeped and set
    /// `.idle` under the first one (#435 review). A cancel sets `.idle`
    /// before its wait, and a start then would race the old engine's teardown
    /// on the same recorder.
    func test_a_second_press_while_the_recorder_tears_down_is_ignored() {
        let english = HotkeyAction.dictateEnglish
        func press(_ state: DictationController.State, tearingDown: Bool = false) -> DictationController.PressOutcome {
            DictationController.outcome(ofPress: english, state: state, isTearingDown: tearingDown)
        }
        XCTAssertEqual(press(.idle), .start)
        XCTAssertEqual(press(.recording(english)), .stop, "the first press of the same hotkey stops")
        XCTAssertEqual(press(.recording(english), tearingDown: true), .ignore,
                       "a press while a stop is still tearing down must not run a second stop")
        XCTAssertEqual(press(.idle, tearingDown: true), .ignore,
                       "no new dictation while a cancel waits for the recorder, though it set .idle")
        XCTAssertEqual(DictationController.outcome(ofPress: .dictateHebrew, state: .idle, isTearingDown: true),
                       .ignore, "whichever language's hotkey is pressed")
        XCTAssertEqual(press(.transcribing(english)), .ignore)
        XCTAssertEqual(press(.recording(.dictateHebrew)), .ignore,
                       "the other language's hotkey never stops a dictation")
    }

    /// Settings refuses to remove the language this reports: its hotkey is
    /// the way to stop the dictation, from the press that starts it (the state
    /// still reads `.idle`) until capture ends.
    func test_the_language_being_captured_is_reported_from_the_start_press() async {
        var controller: DictationController?
        var duringStart: String?
        let (made, _) = makeController(requestMicAccess: {
            duringStart = controller?.capturingLanguageCode
            return false
        }, stopRecorder: {})
        controller = made

        XCTAssertNil(made.capturingLanguageCode)
        await made.toggle(action: .dictateEnglish)
        XCTAssertEqual(duringStart, "en")
        XCTAssertNil(made.capturingLanguageCode, "a start that failed holds nothing")

        made.beginRecordingForTesting(.dictateHebrew)
        XCTAssertEqual(made.capturingLanguageCode, "he")
        await made.cancelInFlight()
        XCTAssertNil(made.capturingLanguageCode)
    }

    /// A sleep, screen lock or quit during capture drops the dictation, as
    /// before. During the final pass it cannot stop whisper, but it must stop
    /// the paste: a synthesized Cmd-V into a locked screen types the
    /// transcript into the password field. After a sleep or lock the
    /// dictation is still saved to History, so the text is not lost.
    func test_a_cancel_during_the_final_pass_stops_only_the_paste() {
        let english = HotkeyAction.dictateEnglish
        XCTAssertEqual(DictationController.cancelEffect(for: .idle, isStarting: false), .none)
        XCTAssertEqual(DictationController.cancelEffect(for: .idle, isStarting: true), .abandonStart,
                       "a start reads .idle until the mic is up, and must not be a no-op (#437)")
        XCTAssertEqual(DictationController.cancelEffect(for: .recording(english), isStarting: false), .dropCapture)
        XCTAssertEqual(DictationController.cancelEffect(for: .transcribing(english), isStarting: false),
                       .suppressPaste, "a cancel during the final pass must not be a no-op")

        XCTAssertEqual(DictationController.finalPassOutcome(text: "hello", cancelledDuringPass: false), .paste)
        XCTAssertEqual(DictationController.finalPassOutcome(text: "", cancelledDuringPass: false), .beep)
        XCTAssertEqual(DictationController.finalPassOutcome(text: "hello", cancelledDuringPass: true),
                       .keepWithoutPasting, "no paste after a sleep, screen lock or quit")
        XCTAssertEqual(DictationController.finalPassOutcome(text: "", cancelledDuringPass: true),
                       .keepWithoutPasting)
    }

    /// Closing the lid sends both the screen-lock and the sleep guard to
    /// `cancelInFlight`, and a quit can follow while the first cancel is
    /// still waiting for the microphone. The quit then shuts the engine down,
    /// so nothing of the dictation may still be running by the time it
    /// returns: a live pass ticking into a torn-down engine aborts the
    /// process (#435 review: a quit that gave up joining the first cancel
    /// returned before that cancel had stopped the live transcriber). A
    /// cancel therefore does everything it does to the dictation before it
    /// waits, and whatever arrives second finds `.idle` and returns at once.
    func test_a_quit_during_a_slow_cancel_finds_the_live_transcriber_stopped() async {
        let teardown = HeldTeardown()
        let (controller, live) = makeController(stopRecorder: teardown.run)
        controller.beginRecordingForTesting(.dictateEnglish)
        XCTAssertTrue(live.isRunning, "setup: the live transcriber is running")

        let sleepCancel = Task { @MainActor in await controller.cancelInFlight() }
        guard await eventually({ teardown.isRunning }) else {
            teardown.finish()
            await sleepCancel.value
            return XCTFail("setup: the cancel never reached the recorder teardown")
        }
        XCTAssertFalse(live.isRunning,
                       "the cancel stops the live transcriber before it waits for the microphone")
        XCTAssertEqual(controller.state, .idle)

        let quitReturned = Flag()
        let quit = Task { @MainActor in
            await controller.cancelInFlight()
            quitReturned.isSet = true
        }
        let returnedInTime = await eventually({ quitReturned.isSet })
        XCTAssertTrue(returnedInTime, "the quit does not wait for the first cancel's stuck teardown")
        XCTAssertFalse(teardown.didFinish, "the first cancel is still waiting for the microphone")
        XCTAssertFalse(live.isRunning, "the live transcriber is stopped when the quit returns")
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .ignore,
                       "no new dictation while the first cancel waits for the microphone")

        teardown.finish()
        await sleepCancel.value
        await quit.value
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .start,
                       "presses work again once that wait is over")
    }

    /// A cancel whose recorder teardown never returns ignores presses only
    /// until the deadline; after it they start dictations again. Leaving
    /// `cancelsTearingDown` raised on that path would make one stuck
    /// teardown ignore every press until relaunch.
    func test_presses_work_again_once_a_cancel_stops_waiting_for_a_stuck_microphone() async {
        let teardown = HeldTeardown()
        let (controller, live) = makeController(stopRecorder: teardown.run, teardownDeadline: 1)
        controller.beginRecordingForTesting(.dictateHebrew)

        let cancelReturned = Flag()
        let cancel = Task { @MainActor in
            await controller.cancelInFlight()
            cancelReturned.isSet = true
        }
        guard await eventually({ teardown.isRunning }) else {
            teardown.finish()
            await cancel.value
            return XCTFail("setup: the cancel never reached the recorder teardown")
        }
        // Pinned unconditionally, with a teardown that cannot time out, by
        // the quit test above; here only while the 1 s deadline has not
        // passed yet, so a stalled runner cannot fail it.
        if !cancelReturned.isSet {
            XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .ignore,
                           "presses are ignored while the cancel waits")
        }
        let returnedInTime = await eventually({ cancelReturned.isSet })
        XCTAssertTrue(returnedInTime, "the cancel stops waiting at the deadline")
        XCTAssertFalse(teardown.didFinish, "the teardown itself is still stuck")
        XCTAssertFalse(live.isRunning)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .start,
                       "presses start dictations again after the deadline")
        XCTAssertEqual(controller.pressOutcome(for: .dictateHebrew), .start)

        teardown.finish()
        await cancel.value
    }

    /// Quit calls `beginShutdown()` before anything else, and from then on no
    /// press starts a dictation: not even once the quit's own cancel has set
    /// `.idle` and the microphone has shut down, which is when one used to
    /// (#435 review). That dictation came after the quit's cancel, so its
    /// mic stayed open until exit.
    func test_a_press_after_quit_begins_does_not_start_a_dictation() async {
        let (controller, live) = makeController(stopRecorder: {})
        controller.beginRecordingForTesting(.dictateEnglish)

        controller.beginShutdown()
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .quitting,
                       "not even the hotkey that would stop the recording")
        await controller.cancelInFlight()
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(live.isRunning, "the quit's cancel still drops the dictation")
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .quitting)
        XCTAssertEqual(controller.pressOutcome(for: .dictateHebrew), .quitting)

        // Only press once the routing is known to do nothing: a regression
        // to `.start` would ask for the real microphone here.
        guard controller.pressOutcome(for: .dictateHebrew) == .quitting else { return }
        await controller.toggle(action: .dictateHebrew)
        XCTAssertEqual(controller.state, .idle, "the press started nothing")
        XCTAssertFalse(live.isRunning)
    }

    /// The recorder's teardown has no timeout of its own and can block on
    /// the CoreAudio HAL. A stop or cancel waits for it at most
    /// `recorderTeardownDeadline`, then carries on, so a teardown that never
    /// returns cannot leave every later press ignored until relaunch. Its
    /// completion after the deadline must change nothing: in particular it
    /// must not resume the wait a second time, which would trap.
    func test_a_teardown_that_overruns_the_deadline_is_left_behind() async {
        let teardown = HeldTeardown()
        let lateReturn = Flag()
        let started = Date()
        let inTime = await DictationController.waitAtMost(0.1, for: {
            await teardown.run()
        }, onLateReturn: { lateReturn.isSet = true })
        XCTAssertFalse(inTime, "the wait must give up at the deadline")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5,
                          "the wait must end at the deadline, not with the teardown")
        XCTAssertTrue(teardown.isRunning, "the teardown itself keeps running")

        XCTAssertFalse(lateReturn.isSet)
        teardown.finish()
        let reported = await eventually({ lateReturn.isSet })
        XCTAssertTrue(reported, "the late completion is reported, and resumes nothing")
        XCTAssertTrue(teardown.didFinish)

        let quick = Date()
        let onTime = Flag()
        let fast = await DictationController.waitAtMost(30, for: {}, onLateReturn: { onTime.isSet = true })
        XCTAssertTrue(fast, "a teardown that returns in time is reported as such")
        XCTAssertFalse(onTime.isSet, "a return in time is not a late one")
        XCTAssertLessThan(Date().timeIntervalSince(quick), 5,
                          "a teardown that returns at once must not wait for the deadline")
        XCTAssertGreaterThan(DictationController.recorderTeardownDeadline, 0)
    }

    // MARK: - Sleep, lock and quit while a start is in flight (#437)

    /// A start reads `.idle` until the microphone is up, which can take ~12 s
    /// on Bluetooth, and the sleep and lock guards skipped `.idle`: close the
    /// lid right after the hotkey, and the mic and the live transcriber came
    /// up behind the lock screen. A cancel now trips the start's token, which
    /// the bring-up checks before it opens capture, and the start returns
    /// without capturing, handing back its model hold.
    func test_a_sleep_or_lock_while_the_mic_comes_up_abandons_the_start() async {
        service.retainsLocalModel = false   // so the start takes a model hold
        let usersBefore = service.localModelUserCountForTesting
        let bringUp = HeldBringUp()
        let teardowns = Counter()
        let (controller, live) = makeController(requestMicAccess: { true },
                                                startRecorder: bringUp.run,
                                                stopRecorder: { teardowns.count += 1 })

        let press = Task { @MainActor in await controller.toggle(action: .dictateEnglish) }
        guard await eventually({ bringUp.isWaiting }) else {
            bringUp.finish()
            await press.value
            return XCTFail("setup: the start never reached the microphone bring-up")
        }
        XCTAssertEqual(controller.state, .idle, "setup: a start reads .idle until the mic is up")
        XCTAssertTrue(controller.isInFlight, "the sleep and lock guards must see a start in flight")
        XCTAssertEqual(service.localModelUserCountForTesting, usersBefore + 1,
                       "setup: the start holds the model while the mic comes up")

        await controller.cancelInFlight()
        XCTAssertEqual(bringUp.tokens.first?.isCancelled, true,
                       "the cancel reaches into the bring-up, which has not opened capture yet")
        XCTAssertFalse(controller.isInFlight,
                       "an abandoned start leaves a second guard nothing to cancel")
        // Closing the lid sends the lock guard and then the sleep guard here.
        await controller.cancelInFlight()

        bringUp.finish()
        await press.value
        XCTAssertEqual(bringUp.opened, 0, "the microphone never opened")
        XCTAssertEqual(teardowns.count, 0, "nothing came up, so there is nothing to tear down")
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(live.isRunning, "the live transcriber never started")
        XCTAssertFalse(controller.isInFlight)
        let handedBack = await eventually({ self.service.localModelUserCountForTesting == usersBefore })
        XCTAssertTrue(handedBack, "the abandoned start hands its model hold back")

        // The next start gets a token of its own: the old cancel cannot reach
        // it. Its bring-up fails on its own, so it never reaches capture.
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .start, "presses work again")
        bringUp.failure = MicrophoneError.noInputDevice
        await controller.toggle(action: .dictateEnglish)
        XCTAssertEqual(bringUp.tokens.count, 2)
        XCTAssertEqual(bringUp.tokens.last?.isCancelled, false,
                       "a new start must not inherit the abandoned start's cancel")
        XCTAssertFalse(controller.isInFlight)
    }

    /// A cancel can arrive after the bring-up's last check, and the mic then
    /// comes up anyway. The start stops it again instead of capturing behind
    /// the lock screen, and while that teardown runs no press can start a
    /// second bring-up on the same recorder.
    func test_a_mic_that_came_up_after_the_cancel_is_stopped_again() async {
        let bringUp = HeldBringUp(opensDespiteCancel: true)
        let teardown = HeldTeardown()
        let (controller, live) = makeController(requestMicAccess: { true },
                                                startRecorder: bringUp.run,
                                                stopRecorder: teardown.run)

        let press = Task { @MainActor in await controller.toggle(action: .dictateHebrew) }
        guard await eventually({ bringUp.isWaiting }) else {
            bringUp.finish()
            teardown.finish()
            await press.value
            return XCTFail("setup: the start never reached the microphone bring-up")
        }
        await controller.cancelInFlight()
        bringUp.finish()
        guard await eventually({ teardown.isRunning }) else {
            teardown.finish()
            await press.value
            return XCTFail("the start did not stop the microphone that came up after the cancel")
        }
        XCTAssertEqual(bringUp.opened, 1, "setup: the mic came up despite the cancel")
        XCTAssertEqual(controller.state, .idle, "the start never became a recording")
        XCTAssertFalse(live.isRunning, "the live transcriber never started")

        await controller.toggle(action: .dictateEnglish)
        XCTAssertEqual(bringUp.tokens.count, 1, "no second bring-up beside the teardown")

        teardown.finish()
        await press.value
        XCTAssertTrue(teardown.didFinish)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(controller.isInFlight)
    }

    /// The sleep and screen-lock guards themselves, not just the controller:
    /// both used to skip a dictation in `.idle`, which is what a start reads.
    func test_the_sleep_and_lock_guards_abandon_a_dictation_still_starting() async {
        for guardName in ["sleep", "screen lock"] {
            let bringUp = HeldBringUp()
            let (controller, live) = makeController(requestMicAccess: { true },
                                                    startRecorder: bringUp.run,
                                                    stopRecorder: {})
            let delegate = MilaAppDelegate()
            delegate.dictation = controller

            let press = Task { @MainActor in await controller.toggle(action: .dictateEnglish) }
            guard await eventually({ bringUp.isWaiting }) else {
                bringUp.finish()
                await press.value
                return XCTFail("setup (\(guardName)): the start never reached the bring-up")
            }
            if guardName == "sleep" {
                await delegate.pauseForSleep()
            } else {
                await delegate.pauseForScreenLock(reason: "test")
            }
            XCTAssertEqual(bringUp.tokens.first?.isCancelled, true,
                           "the \(guardName) guard abandons a dictation that is still starting")

            bringUp.finish()
            await press.value
            XCTAssertEqual(bringUp.opened, 0, "\(guardName): the microphone never opened")
            XCTAssertEqual(controller.state, .idle)
            XCTAssertFalse(live.isRunning)
        }
    }

    /// The screen-lock guard returned on `guard let actions` before its
    /// dictation branch, so with no quick-actions controller a lock never
    /// cancelled a dictation (#437).
    func test_the_lock_guard_cancels_a_dictation_without_a_quick_actions_controller() async {
        let teardowns = Counter()
        let (controller, live) = makeController(stopRecorder: { teardowns.count += 1 })
        controller.beginRecordingForTesting(.dictateEnglish)
        let delegate = MilaAppDelegate()
        delegate.dictation = controller
        XCTAssertNil(delegate.actions, "setup: no quick-actions controller")

        await delegate.pauseForScreenLock(reason: "test")
        XCTAssertEqual(controller.state, .idle, "the lock dropped the dictation")
        XCTAssertFalse(live.isRunning)
        // The guard returns once the microphone is torn down, and presses
        // work again.
        XCTAssertEqual(teardowns.count, 1, "the guard stopped the microphone")
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .start)
    }

    /// `start(action:)`'s first quit guard: a quit that begins while the
    /// start waits for microphone permission. No model hold, no bring-up.
    func test_a_quit_while_mic_access_is_requested_starts_nothing() async {
        service.retainsLocalModel = false   // a hold would show in the count
        let usersBefore = service.localModelUserCountForTesting
        let access = HeldAccess()
        let bringUp = HeldBringUp()
        let (controller, live) = makeController(requestMicAccess: access.run,
                                                startRecorder: bringUp.run,
                                                stopRecorder: {})

        let press = Task { @MainActor in await controller.toggle(action: .dictateHebrew) }
        guard await eventually({ access.isWaiting }) else {
            access.answer(true)
            bringUp.finish()
            await press.value
            return XCTFail("setup: the start never asked for microphone access")
        }
        controller.beginShutdown()
        access.answer(true)
        await press.value

        XCTAssertTrue(bringUp.tokens.isEmpty, "no bring-up after the quit began")
        XCTAssertEqual(service.localModelUserCountForTesting, usersBefore, "and no model hold")
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(live.isRunning)
        XCTAssertFalse(controller.isInFlight)
        XCTAssertEqual(controller.pressOutcome(for: .dictateHebrew), .quitting)
    }

    /// `start(action:)`'s second quit guard: a quit that begins while the mic
    /// is coming up. `beginShutdown()` trips the bring-up, so the mic stays
    /// off; and if it came up anyway, the start stops it.
    func test_a_quit_while_the_mic_comes_up_leaves_it_off() async {
        for opensAnyway in [false, true] {
            let bringUp = HeldBringUp(opensDespiteCancel: opensAnyway)
            let teardowns = Counter()
            let (controller, live) = makeController(requestMicAccess: { true },
                                                    startRecorder: bringUp.run,
                                                    stopRecorder: { teardowns.count += 1 })

            let press = Task { @MainActor in await controller.toggle(action: .dictateEnglish) }
            guard await eventually({ bringUp.isWaiting }) else {
                bringUp.finish()
                await press.value
                return XCTFail("setup: the start never reached the microphone bring-up")
            }
            controller.beginShutdown()
            XCTAssertEqual(bringUp.tokens.first?.isCancelled, true,
                           "the quit reaches into the bring-up, before its first await")

            bringUp.finish()
            await press.value
            XCTAssertEqual(teardowns.count, bringUp.opened,
                           "opensAnyway=\(opensAnyway): every mic that came up is stopped again")
            XCTAssertEqual(controller.state, .idle)
            XCTAssertFalse(live.isRunning, "no live transcriber calls into the service the quit shuts down")
            // The quit's own cancel follows and finds nothing to do.
            await controller.cancelInFlight()
            XCTAssertEqual(teardowns.count, bringUp.opened)
        }
    }

    /// A stop whose recorder teardown is still running when the quit begins
    /// resumes before the quit's own cancel, which waits behind the
    /// recording session's. It used to go on to a final pass that
    /// `transcription.shutdown()` then cut short; it now skips that pass and
    /// the paste, and saves the clip to History without text, as the cut-short
    /// pass always did (#437).
    func test_a_stop_that_resumes_after_the_quit_began_runs_no_final_pass() async {
        let teardown = HeldTeardown()
        let (controller, live) = makeController(stopRecorder: teardown.run)
        controller.beginRecordingForTesting(.dictateEnglish,
                                            samples: [Float](repeating: 0.05, count: 16_000))
        var states: [DictationController.State] = []
        let observation = controller.$state.sink { states.append($0) }
        defer { observation.cancel() }

        let stop = Task { @MainActor in await controller.toggle(action: .dictateEnglish) }
        guard await eventually({ teardown.isRunning }) else {
            teardown.finish()
            await stop.value
            return XCTFail("setup: the stop never reached the recorder teardown")
        }
        controller.beginShutdown()
        teardown.finish()
        await stop.value

        XCTAssertFalse(states.contains(.transcribing(.dictateEnglish)),
                       "no final pass once the quit has begun")
        XCTAssertEqual(controller.state, .idle, "the stop ended the dictation itself")
        XCTAssertFalse(live.isRunning)
        let transcribed = await stub.transcribeCalls.count
        XCTAssertEqual(transcribed, 0)
        XCTAssertEqual(store.recordings.count, 1, "the clip the user stopped is still saved")
        XCTAssertEqual(store.recordings.first?.fullText, "", "without text: there was no final pass")
        XCTAssertEqual(store.recordings.first?.source, .microphone)
        // The quit's cancel then finds nothing left to do.
        XCTAssertFalse(controller.isInFlight)
        await controller.cancelInFlight()
        XCTAssertEqual(controller.state, .idle)
    }

    /// With no meeting recording, the quit's `session.cancelAll()` returns at
    /// once, so the quit's dictation cancel usually arrives while a stop the
    /// user just made is still tearing the recorder down. It must leave the
    /// dictation to that stop, which saves the clip (dropping the capture
    /// there would throw the clip away), and it must wait for that save:
    /// the quit exits soon after its cancel returns (#437 review).
    func test_the_quit_cancel_during_a_stop_waits_for_the_stop_to_save_the_clip() async {
        let teardown = HeldTeardown()
        let (controller, live) = makeController(stopRecorder: teardown.run)
        controller.beginRecordingForTesting(.dictateHebrew,
                                            samples: [Float](repeating: 0.05, count: 16_000))

        let stop = Task { @MainActor in await controller.toggle(action: .dictateHebrew) }
        guard await eventually({ teardown.isRunning }) else {
            teardown.finish()
            await stop.value
            return XCTFail("setup: the stop never reached the recorder teardown")
        }
        controller.beginShutdown()
        XCTAssertFalse(controller.isInFlight,
                       "nothing left for a sleep or lock cancel to stop: the stop pastes nothing")

        let quitReturned = Flag()
        let quit = Task { @MainActor in
            await controller.cancelInFlight()
            quitReturned.isSet = true
        }
        // It cannot return before the teardown is released; this only gives
        // a wrong implementation the time to show it.
        let returnedEarly = await eventually({ quitReturned.isSet }, timeout: 0.3)
        XCTAssertFalse(returnedEarly, "the quit's cancel waits for the stop")
        XCTAssertFalse(live.isRunning, "the stop stopped the live transcriber before its teardown")
        XCTAssertTrue(store.recordings.isEmpty, "setup: nothing saved yet")

        teardown.finish()
        await quit.value
        XCTAssertEqual(store.recordings.count, 1,
                       "the clip the user stopped is saved by the time the quit's cancel returns")
        XCTAssertEqual(store.recordings.first?.fullText, "")
        await stop.value
        XCTAssertEqual(controller.state, .idle)
        let transcribed = await stub.transcribeCalls.count
        XCTAssertEqual(transcribed, 0, "no final pass")
    }

    /// The sleep and lock guards cancel the dictation before they stop a
    /// meeting recording, which can take seconds, and only then await the
    /// dictation's microphone teardown. That relies on
    /// `beginCancelInFlight()` doing everything to the dictation before it
    /// returns, and on the teardown running without being awaited: held
    /// until after the meeting stop, it would keep the microphone open and
    /// every press ignored for as long as that stop takes.
    func test_begin_cancel_acts_on_the_dictation_before_it_returns() async {
        // A capture: dropped by the time it returns, teardown in its task.
        let teardown = HeldTeardown()
        let (controller, live) = makeController(stopRecorder: teardown.run)
        controller.beginRecordingForTesting(.dictateEnglish)
        let teardownTask = controller.beginCancelInFlight()
        XCTAssertEqual(controller.state, .idle, "dropped before beginCancelInFlight returns")
        XCTAssertFalse(live.isRunning)
        XCTAssertNotNil(teardownTask, "the microphone teardown is left to the task")
        // Nothing awaits the task here, as a guard stopping a meeting
        // recording does not yet: the microphone goes off all the same.
        guard await eventually({ teardown.isRunning }) else {
            teardown.finish()
            await teardownTask?.value
            return XCTFail("the microphone teardown waited for its task to be awaited")
        }
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .ignore,
                       "no new dictation while that teardown runs")
        teardown.finish()
        await teardownTask?.value
        XCTAssertEqual(controller.pressOutcome(for: .dictateEnglish), .start)

        // A start: abandoned by the time it returns, nothing to wait for.
        let bringUp = HeldBringUp()
        let (starting, _) = makeController(requestMicAccess: { true },
                                           startRecorder: bringUp.run,
                                           stopRecorder: {})
        let press = Task { @MainActor in await starting.toggle(action: .dictateEnglish) }
        guard await eventually({ bringUp.isWaiting }) else {
            bringUp.finish()
            await press.value
            return XCTFail("setup: the start never reached the microphone bring-up")
        }
        XCTAssertNil(starting.beginCancelInFlight())
        XCTAssertEqual(bringUp.tokens.first?.isCancelled, true, "abandoned before it returns")
        bringUp.finish()
        await press.value
        XCTAssertEqual(bringUp.opened, 0)
    }

    /// The TranscriptionService must forward `shutdown` to the engine. This
    /// is the fix path for the on-quit `ggml_abort` crash documented in the
    /// AppDelegate — without it, libc++ destroys the metal-device vector at
    /// `exit()` time before our context is freed.
    func test_shutdown_propagates_to_engine() async {
        await service.shutdown()
        let count = await stub.shutdownCount
        XCTAssertEqual(count, 1)
    }
}

/// A recorder teardown that does not return until the test says so.
@MainActor
private final class HeldTeardown {
    private(set) var isRunning = false
    private(set) var didFinish = false
    private var released = false
    private var release: CheckedContinuation<Void, Never>?

    func run() async {
        isRunning = true
        if !released {
            await withCheckedContinuation { release = $0 }
        }
        didFinish = true
    }

    /// Lets `run` return, now or (if it has not started yet) at once when it
    /// does, so a test that bails out early never leaves it parked.
    func finish() {
        released = true
        release?.resume()
        release = nil
    }
}

@MainActor
private final class Flag {
    var isSet = false
}

@MainActor
private final class Counter {
    var count = 0
}

/// A microphone bring-up that does not return until the test says so. Like
/// `MicrophoneRecorder.start(cancellation:)`, it throws
/// `CaptureStartCancellation.Cancelled` instead of opening capture when its
/// token was tripped meanwhile — unless `opensDespiteCancel`, which stands
/// for a cancel that arrived after the real bring-up's last check.
@MainActor
private final class HeldBringUp {
    /// Every token a start handed over, in order.
    private(set) var tokens: [CaptureStartCancellation] = []
    /// How many bring-ups opened capture.
    private(set) var opened = 0
    /// Thrown instead of opening capture, once released: a bring-up that
    /// fails on its own.
    var failure: Error?
    private let opensDespiteCancel: Bool
    private var released = false
    private var release: CheckedContinuation<Void, Never>?

    init(opensDespiteCancel: Bool = false) {
        self.opensDespiteCancel = opensDespiteCancel
    }

    /// A bring-up is parked, waiting for `finish()`.
    var isWaiting: Bool { release != nil }

    func run(_ token: CaptureStartCancellation) async throws {
        tokens.append(token)
        if !released {
            await withCheckedContinuation { release = $0 }
        }
        if token.isCancelled, !opensDespiteCancel { throw CaptureStartCancellation.Cancelled() }
        if let failure { throw failure }
        opened += 1
    }

    /// Lets every bring-up through from now on, including the parked one.
    func finish() {
        released = true
        release?.resume()
        release = nil
    }
}

/// A microphone permission request that waits for the test's answer.
@MainActor
private final class HeldAccess {
    private(set) var isWaiting = false
    private var given: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    func run() async -> Bool {
        isWaiting = true
        if let given { return given }
        return await withCheckedContinuation { waiter = $0 }
    }

    func answer(_ granted: Bool) {
        given = granted
        waiter?.resume(returning: granted)
        waiter = nil
    }
}
