import Foundation
import AppKit
import Combine
import AVFoundation
import OSLog
import TranscriptionCore

private let dictationLog = Logger(subsystem: "io.island.whisper.IslandWhisper",
                                  category: "DictationController")

/// Press the bound hotkey to start a dictation in that language. Press the same
/// hotkey again to stop, transcribe, and paste at the cursor.
///
/// English and Hebrew each have their own global hotkey (configurable in the
/// Settings UI; defaults `⌘2` and `⌘3`). Pressing the *other* language's
/// hotkey while one is in flight is ignored — the user has to stop the active
/// one first to avoid mid-sentence language flips that produce garbage
/// transcripts.
@MainActor
final class DictationController: ObservableObject {
    enum State: Equatable { case idle, recording(HotkeyAction), transcribing(HotkeyAction) }

    @Published private(set) var state: State = .idle
    @Published private(set) var level: Float = 0
    /// The language of the *most recent* dictation, exposed so the toolbar
    /// button can label itself ("Dictate · EN" / "Dictate · HE"). Defaults
    /// to Hebrew on a fresh install to preserve the pre-rename UX.
    @Published private(set) var lastLanguage: String = "he"

    private let recorder: MicrophoneRecorder
    /// `recorder.requestAccess()`, unless a test stands in for it.
    private let requestAccessNow: @MainActor () async -> Bool
    /// `recorder.start(cancellation:)`, unless a test stands in for it.
    private let startRecorderNow: @MainActor (CaptureStartCancellation) async throws -> Void
    /// `recorder.stop()`, unless a test stands in for it.
    private let stopRecorderNow: @MainActor () async -> Void
    /// `recorderTeardownDeadline`, unless a test shortens it.
    private let teardownDeadline: TimeInterval
    /// Whether a start may raise the system Accessibility prompt. Off for a
    /// test controller, which must not put a system dialog in front of the
    /// tests that run after it.
    private let promptsForAccessibility: Bool
    private var samples: [Float] = []
    private var streamTask: Task<Void, Never>?
    /// True while `start(action:)` is between its entry and setting
    /// `state = .recording` — the two awaits in that window (mic permission,
    /// engine bring-up) are where a hotkey double-press could re-enter.
    private var isStarting = false
    /// The language of the start in flight, set while `isStarting`.
    private var startingAction: HotkeyAction?

    /// The language whose hotkey is needed to end a dictation: from the press
    /// that starts it (the state reads `.idle` until the mic is up) to the
    /// press that stops it. Removing that language would unregister the
    /// hotkey with the microphone still on.
    var capturingLanguageCode: String? {
        if case .recording(let action) = state { return action.languageCode }
        return startingAction?.languageCode
    }
    /// The start in flight's "stop bringing the microphone up" token. A
    /// sleep or screen-lock cancel (`cancelInFlight`) and a quit
    /// (`beginShutdown()`) trip it. The bring-up checks it between its slow
    /// steps and just before capture opens, and the start checks it each
    /// time it regains control. Each start mints its own and drops it on
    /// return, so one start's cancel can never reach the next. Nil while no
    /// start is in flight.
    private var startCancellation: CaptureStartCancellation?
    /// True from the moment `stopAndTranscribe` begins until it has either
    /// moved the state on to `.transcribing` or dropped out after a cancel.
    /// The state stays `.recording` while the recorder tears down, as it
    /// always has, and without this flag `toggle` would route a double-tap
    /// in that wait into a second stop. Cleared only through
    /// `finishStopping()`, which also releases a quit waiting for the stop.
    private var isStopping = false
    /// The quit's cancel, waiting for a stop that was tearing the recorder
    /// down when it arrived to save its clip (see `beginCancelInFlight`).
    /// Resumed by `finishStopping()`, once the stop's teardown wait (bounded
    /// by `recorderTeardownDeadline`) and its save are over. The save has no
    /// deadline of its own; see `beginCancelInFlight` for why none is needed.
    private var stopSettledWaiters: [CheckedContinuation<Void, Never>] = []
    /// Cancels waiting for the recorder they stopped. Such a cancel has
    /// already set `.idle`, and a press in that wait must not start a new
    /// dictation whose bring-up races the old engine's teardown on the same
    /// recorder. Bounded by `recorderTeardownDeadline`, like `isStopping`.
    private var cancelsTearingDown = 0
    /// A stop or a cancel is waiting for the recorder to tear down. Every
    /// press is ignored meanwhile (see `outcome(ofPress:state:isTearingDown:)`),
    /// and the wait is bounded by `recorderTeardownDeadline`, so this always
    /// clears.
    private var isTearingDown: Bool { isStopping || cancelsTearingDown > 0 }
    /// Set by `beginShutdown()` when Mila starts quitting, and never cleared.
    /// Presses do nothing from then on, a start in flight is abandoned, and a
    /// stop runs no final pass and pastes nothing: the quit's own cancel comes
    /// later, after the recording session's, and a stop or start that resumes
    /// in between must not go on (#437).
    private var isShuttingDown = false
    /// The first press during a quit is logged; the rest are not.
    private var loggedPressWhileQuitting = false
    /// Bumped by every `cancelInFlight` that acts. A stop compares it twice:
    ///  * across its recorder teardown — a sleep, screen-lock or quit cancel
    ///    can run in that wait (the state still reads `.recording`) and has
    ///    then already dropped the dictation, so the stop must not
    ///    transcribe, paste or touch the state;
    ///  * after its final pass — a cancel during `.transcribing` cannot stop
    ///    a whisper pass already running, but its text must not be pasted:
    ///    a synthesized ⌘V into a locked screen types into the password field.
    private var cancelGeneration = 0

    /// How long a stop or cancel waits for `MicrophoneRecorder.stop()` to
    /// finish tearing the audio engine down. That teardown has no timeout of
    /// its own, and `engine.stop()` can block on the CoreAudio HAL queue
    /// (a Bluetooth mic mid-profile-switch). Past this, the stop carries on
    /// with the audio it already has, just as an in-time stop does (cancel
    /// check included), and presses work again. The teardown keeps running,
    /// and the mic stays open until it returns.
    static let recorderTeardownDeadline: TimeInterval = 10

    /// This dictation's claim on the local Whisper model (#434). Batch-only
    /// mode releases an idle model (#393), so without it every dictation
    /// loaded the model only once the user had finished speaking. Taken once
    /// mic access is granted, so the load overlaps with the mic coming up and
    /// the user speaking; handed to this property once capture is running,
    /// and ended exactly once — by the stop that takes it out of here (after
    /// its final transcription), or on cancel. A start that fails ends its
    /// own hold before it returns. Nil in live
    /// mode and on the remote backend (see
    /// `TranscriptionService.beginLocalModelHold`).
    private var modelHold: TranscriptionService.LocalModelHold?

    /// Live transcriber used to surface partial transcripts in the
    /// dictation overlay AND to remove the post-release transcription
    /// wait. We rely on it being the *same instance* across dictations
    /// (it's reset at the start of every press via `start(language:)`).
    private let liveTranscriber: LiveTranscriber

    /// Observation of `liveTranscriber.segments` so the overlay can show
    /// the latest tentative text without the controller having to
    /// manually push every update.
    private var liveTextObserver: AnyCancellable?

    /// The app that was frontmost when this dictation started. Captured at
    /// `start(action:)` time and re-activated at `paste(_:)` time so the
    /// synthesized ⌘V always lands in the user's intended app — never in
    /// Mila itself, even if focus shifted to us during recording
    /// (e.g. the user clicked back into the Mila window mid-take).
    private var targetApp: NSRunningApplication?

    private let store: RecordingStore
    private let transcription: TranscriptionService
    private var hotkeyBinder: DictationHotkeyBinder?
    /// Late-bound by MilaApp. Enforces the storage cap for dictation too,
    /// so a full library blocks new clips consistently with Settings copy.
    var storageSettings: RecordingStorageSettings?

    /// Every parameter after `liveTranscriber` exists for tests. A test
    /// controller must not take the host app's global hotkeys or raise the
    /// Accessibility prompt, and needs a microphone permission request, a
    /// recorder bring-up and a recorder teardown it can hold, plus a short
    /// teardown deadline.
    init(store: RecordingStore,
         transcription: TranscriptionService,
         hotkeySettings: HotkeySettings,
         languageSettings: RecordingLanguageSettings,
         liveTranscriber: LiveTranscriber,
         registersHotkeys: Bool = true,
         promptsForAccessibility: Bool = true,
         requestMicAccess: (@MainActor () async -> Bool)? = nil,
         startRecorder: (@MainActor (CaptureStartCancellation) async throws -> Void)? = nil,
         stopRecorder: (@MainActor () async -> Void)? = nil,
         teardownDeadline: TimeInterval = DictationController.recorderTeardownDeadline) {
        let recorder = MicrophoneRecorder()
        self.recorder = recorder
        self.requestAccessNow = requestMicAccess ?? { await recorder.requestAccess() }
        self.startRecorderNow = startRecorder ?? { try await recorder.start(cancellation: $0) }
        self.stopRecorderNow = stopRecorder ?? { await recorder.stop() }
        self.teardownDeadline = teardownDeadline
        self.promptsForAccessibility = promptsForAccessibility
        self.store = store
        self.transcription = transcription
        self.liveTranscriber = liveTranscriber
        guard registersHotkeys else { return }
        // One global hotkey per visible language with a binding; the binder
        // re-registers whenever either the list or a binding changes.
        hotkeyBinder = DictationHotkeyBinder(hotkeys: hotkeySettings,
                                             languages: languageSettings,
                                             registrar: HotkeyManager.shared) { [weak self] action in
            Task { await self?.toggle(action: action) }
        }
    }

    // MARK: - Public API

    /// Toggle dictation for `action`. If a different action's dictation is
    /// already in flight, this call is ignored (we don't want to interleave
    /// languages).
    func toggle(action: HotkeyAction) async {
        switch pressOutcome(for: action) {
        case .start:
            await start(action: action)
        case .stop:
            await stopAndTranscribe(action: action)
        case .ignore:
            // The beep is all the user hears, so leave the reason in the log.
            dictationLog.log("""
                press of \(action.id, privacy: .public) ignored: \
                state=\(String(describing: self.state), privacy: .public) \
                stopping=\(self.isStopping) cancelling=\(self.cancelsTearingDown)
                """)
            NSSound.beep()
        case .quitting:
            // No beep: Mila is on its way out.
            if !loggedPressWhileQuitting {
                loggedPressWhileQuitting = true
                dictationLog.log("press of \(action.id, privacy: .public) ignored: Mila is quitting")
            }
        }
    }

    /// What a press of `action`'s hotkey would do right now.
    func pressOutcome(for action: HotkeyAction) -> PressOutcome {
        if isShuttingDown { return .quitting }
        return Self.outcome(ofPress: action, state: state, isTearingDown: isTearingDown)
    }

    /// `quitting`: `beginShutdown()` has run. Every press does nothing,
    /// whatever the state.
    enum PressOutcome: Equatable { case start, stop, ignore, quitting }

    /// The first thing the quit does, before it awaits anything: from here
    /// on every press does nothing. Without it a press in one of the quit's
    /// suspensions after the dictation cancel started a dictation that
    /// nothing would stop, with the mic open until exit and a live
    /// transcriber calling a transcription service that is shutting down.
    /// Synchronous, so it is in effect before the quit's first await; never
    /// undone.
    ///
    /// It also trips a start that is still bringing the microphone up, so
    /// that bring-up stops short of opening capture instead of turning the
    /// mic on behind the quit. The quit does not wait for that start: if the
    /// mic came up anyway, the start begins stopping it, and the exit is the
    /// backstop when the process is gone before that teardown returns. A stop
    /// still waiting for its recorder teardown skips its final pass when it
    /// resumes (see `stopAndTranscribe`).
    func beginShutdown() {
        isShuttingDown = true
        startCancellation?.cancel()
    }

    /// Whether `cancelInFlight()` has anything to act on: a start still
    /// asking for or bringing up the microphone that nothing has abandoned
    /// yet, a capture, or a final pass whose paste must not happen. The sleep
    /// and screen-lock guards ask this, not `state != .idle`: a start reads
    /// `.idle` until the microphone is up, which can take ~12 s on Bluetooth,
    /// and a guard that skipped it let the mic and the live transcriber come
    /// up behind the lock screen (#437).
    ///
    /// False once the quit has left the dictation to a stop that is still
    /// tearing the recorder down: that stop saves the clip and pastes
    /// nothing, so a cancel has nothing to stop (the quit's own cancel only
    /// waits for it).
    var isInFlight: Bool {
        if isShuttingDown && isStopping { return false }
        return Self.cancelEffect(for: state, isStarting: hasStartToAbandon) != .none
    }

    /// A start is in flight and no sleep, lock or quit has abandoned it yet.
    /// A start already abandoned is still in flight until it returns, but a
    /// second cancel has nothing left to do to it.
    private var hasStartToAbandon: Bool {
        guard isStarting, let startCancellation else { return false }
        return !startCancellation.isCancelled
    }

    /// What a press of `action`'s hotkey does. Kept pure so the routing can
    /// be tested without a microphone.
    ///
    /// Only the language being recorded can stop it, and only once: a second
    /// press while that stop is still tearing the recorder down is ignored,
    /// like a press during `.transcribing`. Routing it to a second stop ran
    /// a second final pass over empty audio, which beeped and set `.idle`
    /// while the first pass was still running — so a later press could start
    /// a new dictation that the first stop then knocked back to `.idle`.
    ///
    /// Nor does any press act while a stop or a cancel is still waiting for
    /// the recorder to tear down, even though a cancel (or a cancel that
    /// overtook a stop) has already set `.idle`: a new engine bring-up would
    /// race the old engine's teardown on the same recorder. The press beeps.
    /// The wait is bounded (`recorderTeardownDeadline`), so presses always
    /// work again within that time. Past the deadline a new bring-up can
    /// overlap a teardown that is still stuck; when both are blocked on the
    /// same device, that start fails at the recorder's own bring-up timeout
    /// and beeps, which beats ignoring presses until relaunch. The recorder
    /// runs its bring-up on a dedicated thread (#436), so a timed-out
    /// bring-up leaves only that thread blocked on the device, not a thread
    /// of the cooperative pool the rest of the app runs on.
    static func outcome(ofPress action: HotkeyAction,
                        state: State,
                        isTearingDown: Bool) -> PressOutcome {
        switch state {
        case .idle where isTearingDown:
            return .ignore
        case .idle:
            return .start
        case .recording(let active) where active == action && !isTearingDown:
            return .stop
        case .recording, .transcribing:
            return .ignore
        }
    }

    enum CancelEffect: Equatable {
        /// Nothing in flight.
        case none
        /// A start is still asking for the microphone or bringing it up; the
        /// state reads `.idle` until it is up. Trip the start's token, so
        /// the bring-up stops short of opening capture, and let the start
        /// tear down whatever came up anyway when it regains control.
        case abandonStart
        /// Capture is running: stop it and drop what it captured.
        case dropCapture
        /// The final pass is already running: let it finish but do not paste
        /// its text. The dictation is still saved to History (on quit the
        /// service's shutdown ends the pass early, so that row has no text,
        /// as before).
        case suppressPaste
    }

    /// What `cancelInFlight` does in `state`, with or without a start in
    /// flight. Kept pure so it can be tested without a microphone: a sleep or
    /// screen lock during `.transcribing` used to do nothing, and the pass
    /// then pasted into the locked screen; during a start it did nothing
    /// either, and the mic came up behind the lock screen (#437).
    static func cancelEffect(for state: State, isStarting: Bool) -> CancelEffect {
        switch state {
        case .idle: return isStarting ? .abandonStart : .none
        case .recording: return .dropCapture
        case .transcribing: return .suppressPaste
        }
    }

    enum FinalPassOutcome: Equatable { case paste, beep, keepWithoutPasting }

    /// What a stop does with its final pass's `text`. A cancel that arrived
    /// during the pass (sleep, screen lock, quit) means no paste; the stop
    /// still saves the dictation to History, and beeps if the screen is not
    /// locked, as for any dictation that pasted nothing.
    static func finalPassOutcome(text: String, cancelledDuringPass: Bool) -> FinalPassOutcome {
        if cancelledDuringPass { return .keepWithoutPasting }
        return text.isEmpty ? .beep : .paste
    }

    /// Wait for `operation`, but for at most `seconds`. Returns true when it
    /// finished in time. On a timeout the operation keeps running; its late
    /// completion resumes nothing, so whatever follows it in the caller has
    /// already moved on, and runs `onLateReturn` instead. Used to bound
    /// `MicrophoneRecorder.stop()`.
    static func waitAtMost(_ seconds: TimeInterval,
                           for operation: @escaping @MainActor () async -> Void,
                           onLateReturn: (@MainActor () -> Void)? = nil) async -> Bool {
        let race = DeadlineRace()
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            race.timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                race.finish(inTime: false)
            }
            Task { @MainActor in
                await operation()
                if !race.finish(inTime: true) { onLateReturn?() }
            }
        }
    }

    /// Stop the recorder, waiting at most `teardownDeadline`
    /// (`recorderTeardownDeadline` outside tests).
    private func stopRecorder(for reason: String) async {
        let started = Date()
        let deadline = teardownDeadline
        let inTime = await Self.waitAtMost(deadline, for: { [stopRecorderNow] in
            await stopRecorderNow()
        }, onLateReturn: {
            // Nothing waits for it any more, so log how long the mic stayed open.
            dictationLog.log("""
                dictation \(reason, privacy: .public): the microphone finished shutting down \
                after \(Int(Date().timeIntervalSince(started)), privacy: .public) s
                """)
        })
        if !inTime {
            dictationLog.error("""
                dictation \(reason, privacy: .public): the microphone had not finished shutting down \
                after \(Int(deadline), privacy: .public) s; carrying on without it
                """)
        }
    }

    /// Stop any in-flight dictation immediately: sleep, screen lock and quit.
    /// A start still bringing the microphone up is abandoned; during capture
    /// the dictation is dropped; during its final pass only the paste is
    /// (see `CancelEffect`).
    ///
    /// Everything a cancel does to the dictation happens before its first
    /// await (`dropCapture()` is synchronous), and what it then waits for is
    /// only the recorder's teardown (or, for the quit's cancel during a stop,
    /// that stop: see `beginCancelInFlight`). So a second cancel — closing the lid
    /// sends both the screen-lock and the sleep guard here — or a quit that
    /// arrives during that wait finds `.idle` and returns at once, with the
    /// live transcriber already stopped: no new live pass can start on the
    /// engine that the quit shuts down next. Presses are ignored during the
    /// wait, which is bounded by `recorderTeardownDeadline`.
    ///
    /// Abandoning a start does not wait at all. Nothing can end the start
    /// from here: its bring-up runs off the main actor and may be stuck in
    /// CoreAudio. The start honours the abandon the next time it regains
    /// control, and presses meet its `isStarting` guard until it returns.
    /// This mirrors `QuickActionsController.abandonStartingRecording` (#321).
    func cancelInFlight() async {
        await beginCancelInFlight()?.value
    }

    /// `cancelInFlight()` split at its first await, for the sleep and lock
    /// guards, which also stop a meeting recording and must not let that
    /// wait delay this: everything the cancel does to the dictation happens
    /// before this returns, synchronously (#437).
    ///
    /// The returned task is what is left, already running: the recorder's
    /// teardown, or the quit's wait for a stop (nil when there is nothing to
    /// wait for). Awaiting it is up to the caller. It starts at once on
    /// purpose. The teardown runs off the main actor, so it does not hold up
    /// a meeting stop the guard runs meanwhile; held back until after that
    /// stop, it would keep the microphone open, and every press ignored, for
    /// as long as the meeting's live drain takes, past the
    /// `recorderTeardownDeadline` that bounds that wait (#437 review).
    @discardableResult
    func beginCancelInFlight() -> Task<Void, Never>? {
        if isShuttingDown && isStopping {
            // The quit's cancel, while a stop the user made is still tearing
            // the recorder down. That stop has already stopped the live
            // transcriber, and when it resumes it sees the quit, skips the
            // final pass and the paste, and saves the clip without text (see
            // `stopAndTranscribe`). Dropping the capture here would throw
            // that clip away, and a second recorder stop would return at once
            // anyway: the first one already took the recorder down. The quit
            // waits for the stop instead, so it does not exit before the clip
            // is saved.
            //
            // How long that is: the stop's teardown wait, bounded by
            // `recorderTeardownDeadline`, then the save. The save
            // (`persistDictation`: the WAV and `store.add`) has no deadline,
            // but it has no suspension point either: it runs in one
            // main-actor turn, and the quit runs on the main actor too, so a
            // slow disk holds the quit up for exactly as long whether or not
            // it waits here. A timeout on this wait could not fire before the
            // save returns; it could only make the quit exit before a stop
            // that has not resumed yet saves its clip. If the save ever gains
            // an await (moves off the main actor), give this wait its own
            // bound then.
            dictationLog.log("dictation quit during a stop: waiting for the stop to save the clip without a final pass")
            return Task { @MainActor [self] in await stopSettled() }
        }
        // A second cancel (the lid close's sleep after its lock) finds the
        // start already abandoned, and `.none`.
        switch Self.cancelEffect(for: state, isStarting: hasStartToAbandon) {
        case .none:
            return nil
        case .abandonStart:
            startCancellation?.cancel()
            dictationLog.log("dictation start in flight will be abandoned: it has not opened capture yet")
            return nil
        case .suppressPaste:
            cancelGeneration += 1
            dictationLog.log("dictation cancelled during its final pass: its text will not be pasted")
            return nil
        case .dropCapture:
            // Bumped before the first await, so a stop already waiting for
            // its own teardown sees this cancel when it resumes.
            cancelGeneration += 1
            // Counted before `.idle` lets a press through, and released only
            // by the teardown task, which always runs to the end.
            cancelsTearingDown += 1
            dropCapture()
            return Task { @MainActor [self] in
                await stopRecorder(for: "cancel")
                cancelsTearingDown -= 1
            }
        }
    }

    /// Returns once no stop is tearing the recorder down or saving its clip.
    private func stopSettled() async {
        guard isStopping else { return }
        await withCheckedContinuation { stopSettledWaiters.append($0) }
    }

    /// The end of a stop's teardown phase, on every path out of it.
    private func finishStopping() {
        isStopping = false
        let waiters = stopSettledWaiters
        stopSettledWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Everything a cancel does to a dictation in capture. Not `async`, so
    /// no other main-actor work can run between its first line and its last.
    private func dropCapture() {
        streamTask?.cancel(); streamTask = nil
        stopLiveTranscription()
        samples.removeAll(keepingCapacity: true)
        targetApp = nil
        // Nothing will be transcribed: let batch-only mode release the model.
        endModelHold()
        DictationOverlayWindow.shared.hide()
        state = .idle
        level = 0
    }

    /// The live transcriber only feeds the overlay's partial text. Every
    /// stop and cancel ends it before its first await, so no live pass
    /// starts after that point — nor after a quit's `transcription.shutdown()`.
    /// Audio still arriving from the recorder is only buffered by a stopped
    /// transcriber, which never passes it to the engine.
    private func stopLiveTranscription() {
        liveTextObserver?.cancel()
        liveTextObserver = nil
        _ = liveTranscriber.stop()
    }

    /// End this dictation's model hold, if it has one. Safe to call more than
    /// once: the property is cleared first, and the service ignores a hold
    /// that already ended.
    private func endModelHold() {
        guard let hold = modelHold else { return }
        modelHold = nil
        transcription.endLocalModelHold(hold)
    }

    #if DEBUG
    /// Tests only: leave the controller as a successful `start(action:)`
    /// does — `.recording(action)` with the live transcriber running —
    /// without a microphone, with `samples` already captured.
    func beginRecordingForTesting(_ action: HotkeyAction, samples: [Float] = []) {
        self.samples = samples
        state = .recording(action)
        liveTranscriber.start(language: action.languageCode)
    }
    #endif

    // MARK: - Recording

    /// Why a start must not go on. The raw value is the cause in the start's
    /// log lines, which also say how far the start had got.
    private enum StartAbort: String {
        case quitting = "Mila began quitting"
        case sleepOrLock = "the Mac went to sleep or the screen locked"
    }

    /// Asked each time a start regains control after an await. Quitting is
    /// checked first: `beginShutdown()` trips the token too.
    private func startAbort(_ cancellation: CaptureStartCancellation) -> StartAbort? {
        if isShuttingDown { return .quitting }
        if cancellation.isCancelled { return .sleepOrLock }
        return nil
    }

    /// The beep for a dictation that ended without what the user expected
    /// (no start, no paste), unless nobody is there to hear it: the screen
    /// is locked, or Mila is quitting.
    private func beepUnlessUnattended() {
        if !Self.isScreenLocked && !isShuttingDown { NSSound.beep() }
    }

    /// A bring-up failure, named publicly for the log: the bridged code of a
    /// Swift enum with payloads does not follow declaration order, so
    /// "MicrophoneError 0" alone misleads. The device name stays in the
    /// error's private description.
    private static func bringUpFailureKind(_ error: Error) -> String {
        switch error as? MicrophoneError {
        case .noInputDevice?: return "no input device"
        case .bringUpTimedOut(_, let timeout)?: return "bring-up timed out after \(timeout) s"
        case .tapInstallFailed?: return "input tap refused"
        case nil:
            let ns = error as NSError
            return "\(ns.domain) \(ns.code)"
        }
    }

    private func start(action: HotkeyAction) async {
        // Re-entrancy guard: `state` only becomes .recording AFTER the two
        // awaits below (mic permission + engine bring-up), so a nervous
        // double-tap of the hotkey inside that window saw .idle twice and
        // ran two overlapping starts — the second streamTask overwrote the
        // first without cancelling it and the recorder was restarted
        // mid-flight. Set synchronously, so the second entry bails.
        guard !isStarting else {
            dictationLog.log("press of \(action.id, privacy: .public) ignored: a start is already in progress")
            NSSound.beep()
            return
        }
        isStarting = true
        startingAction = action
        // This start's own token (see `startCancellation`). Kept in a local
        // as well, so every check below reads this start's token.
        let cancellation = CaptureStartCancellation()
        startCancellation = cancellation
        defer {
            isStarting = false
            startingAction = nil
            startCancellation = nil
        }

        // Storage cap: a full library blocks new dictation clips too
        // (consistent with Settings copy). A beep is the right-sized signal
        // for the hotkey flow — rare edge, and the user can free space.
        if let storageSettings, store.currentUsageBytes() >= storageSettings.limitBytes {
            dictationLog.log("dictation not started: the recordings folder is at its storage limit")
            NSSound.beep()
            return
        }
        // Snapshot the user's frontmost app FIRST, before we touch any UI or
        // the audio engine. Even though our overlay is a non-activating
        // panel, the user might click into Mila mid-take, and we
        // need to know where to put the result regardless.
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != myPID {
            targetApp = frontmost
        } else {
            targetApp = nil
        }

        // Trigger the AX permission prompt on first dictation if we're not
        // trusted yet. This pops the system dialog + adds us to the
        // Accessibility list. macOS requires a relaunch after the user
        // toggles us on for trust to actually apply, so the first dictation
        // after install will still hit the missing-permission fallback path.
        if promptsForAccessibility, !AccessibilityPermission.isTrusted() {
            AccessibilityPermission.requestPromptIfNeeded()
        }

        let granted = await requestAccessNow()
        // A sleep, screen lock or quit during the permission prompt: no
        // preload, no mic. Checked before the answer. The beep tells a user
        // who unlocked and then clicked Allow that this press started
        // nothing; behind a lock or during a quit it is skipped.
        if let abort = startAbort(cancellation) {
            dictationLog.log("dictation not started: \(abort.rawValue, privacy: .public) while microphone access was being requested")
            targetApp = nil
            beepUnlessUnattended()
            return
        }
        guard granted else {
            dictationLog.log("dictation not started: microphone access was not granted")
            targetApp = nil
            NSSound.beep()
            return
        }

        // Start loading the model the final pass will use now, so the load
        // overlaps with the mic coming up and the user speaking instead of
        // following the second press (#434). After the permission check, not
        // before it: on a first dictation the system prompt can stay up for a
        // long time, and a denial would throw the whole load away. Once access
        // is granted that check returns at once, so nothing is lost here.
        // This call owns the hold until capture is running; every return
        // before that point ends it, so a failed start cannot strand it.
        let hold = transcription.beginLocalModelHold(language: action.languageCode)
        var holdHandedOff = false
        defer {
            if !holdHandedOff, let hold { transcription.endLocalModelHold(hold) }
        }

        samples.removeAll(keepingCapacity: true)
        do {
            try await startRecorderNow(cancellation)
        } catch {
            // A bring-up that honoured the token throws
            // `CaptureStartCancellation.Cancelled`. One that failed on its own
            // while a sleep, lock or quit abandoned it still has its failure
            // logged (a #291 timeout is what diagnoses a stuck Bluetooth
            // device), but it ends like any abandoned start.
            if let abort = startAbort(cancellation) {
                if error is CaptureStartCancellation.Cancelled {
                    dictationLog.log("dictation not started: \(abort.rawValue, privacy: .public) while the microphone was coming up")
                } else {
                    dictationLog.error("""
                        dictation not started: \(abort.rawValue, privacy: .public) while the microphone was \
                        coming up, and the bring-up failed (\(Self.bringUpFailureKind(error), privacy: .public)): \
                        \(error.localizedDescription, privacy: .private)
                        """)
                }
                targetApp = nil
                beepUnlessUnattended()
                return
            }
            dictationLog.error("""
                dictation not started: mic bring-up failed (\(Self.bringUpFailureKind(error), privacy: .public)): \
                \(error.localizedDescription, privacy: .private)
                """)
            targetApp = nil
            NSSound.beep()
            return
        }
        // The token was tripped after the bring-up's last check, so the mic
        // came up anyway. Stop it rather than capture behind a lock screen,
        // through a sleep or into a quit. `isStarting` stays set until this
        // returns, so no press can start a new bring-up beside the teardown,
        // which is bounded by `recorderTeardownDeadline`. The model hold
        // ends in the `defer`.
        if let abort = startAbort(cancellation) {
            dictationLog.log("dictation not started: \(abort.rawValue, privacy: .public) as the microphone came up; stopping it")
            targetApp = nil
            beepUnlessUnattended()
            await stopRecorder(for: "start abandoned")
            return
        }
        // At most one hold per controller. Every end path clears the previous
        // dictation's before going idle, so this only guards against a future
        // path that forgets to — ending the old one rather than leaking it.
        endModelHold()
        modelHold = hold
        holdHandedOff = true
        state = .recording(action)
        lastLanguage = action.languageCode
        DictationOverlayWindow.shared.show()
        DictationOverlayWindow.shared.setLanguage(action.languageCode)

        // Start the live transcriber so the overlay shows partial text
        // and the user doesn't wait for a one-shot pass on release.
        liveTranscriber.start(language: action.languageCode)
        liveTextObserver = liveTranscriber.$segments
            .receive(on: DispatchQueue.main)
            .sink { segments in
                let text = segments
                    .map(\.text)
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                DictationOverlayWindow.shared.updateLiveText(text)
            }

        streamTask = Task { [weak self] in
            guard let self else { return }
            for await buffer in self.recorder.audioStream {
                let chunk = AudioConvert.samples(from: buffer)
                let lvl = AudioMeter.level(from: buffer)
                await MainActor.run {
                    // A cancel (`dropCapture()`) cancels this task before
                    // the recorder has stopped, and a buffer already handed
                    // to it must not refill `samples` or the level after the
                    // cleanup. Checked on the main actor, where the cancel
                    // runs. A stop cancels this task only after its
                    // teardown wait and its final pass reads `samples` in
                    // that same turn, so a buffer this drops was never part
                    // of that pass.
                    guard !Task.isCancelled else { return }
                    self.samples.append(contentsOf: chunk)
                    self.level = lvl
                    DictationOverlayWindow.shared.updateLevel(lvl)
                    self.liveTranscriber.ingest(chunk[0..<chunk.count])
                }
            }
        }
    }

    private func stopAndTranscribe(action: HotkeyAction) async {
        // Mark the stop and take this dictation's model hold BEFORE the first
        // await. The state reads `.recording` until the recorder has torn
        // down, and `isStopping` is what turns a double-tap in that window
        // away instead of running a second stop. The hold moves into a local
        // so this stop ends exactly the hold it took, whatever `modelHold`
        // carries by the time it does.
        isStopping = true
        let generation = cancelGeneration
        let hold = modelHold
        modelHold = nil
        stopLiveTranscription()
        // Bounded: a teardown stuck on the CoreAudio HAL must not leave this
        // stop waiting for good. `MicrophoneRecorder.stop()` finishes the
        // audio stream before the part that can block, so nothing is yielded
        // after that point, timeout or not.
        await stopRecorder(for: "stop")
        guard generation == cancelGeneration, !isShuttingDown else {
            // A sleep, screen-lock or quit cancel ran during the teardown and
            // has already dropped this dictation: emptied the capture, hidden
            // the overlay and set `.idle`. Hand back only this stop's own hold
            // and leave everything else as the cancel left it — no final pass
            // over the leftovers, no "no audio" error, and above all no paste.
            if let hold { transcription.endLocalModelHold(hold) }
            // Cleared only once the clip below is saved: a quit's cancel
            // waits for that (`stopSettled()`). The save runs without
            // suspending, so nothing else on the main actor runs before it
            // returns either.
            defer { finishStopping() }
            if generation == cancelGeneration {
                // Mila began quitting during the teardown. The quit's cancel
                // has either not run yet (it waits behind the recording
                // session's) or is waiting for this stop (see
                // `beginCancelInFlight`). Skip the final pass, which would
                // only run into `transcription.shutdown()`, and the paste.
                // But keep the clip: the user stopped this dictation. It is
                // saved without text, as a pass the quit cut short saved it,
                // before any await and after `dropCapture()` has set `.idle`
                // (#437).
                let captured = samples
                dropCapture()
                if captured.isEmpty {
                    dictationLog.log("dictation stop resumed after Mila began quitting: no audio to save")
                } else {
                    dictationLog.log("dictation stop resumed after Mila began quitting: saving the clip without a final pass")
                }
                await persistDictation(samples: captured, text: "", action: action)
            }
            return
        }
        streamTask?.cancel(); streamTask = nil
        state = .transcribing(action)
        finishStopping()
        DictationOverlayWindow.shared.setBusy(true)

        let captured = samples
        samples.removeAll(keepingCapacity: true)

        // ALWAYS do a final one-shot pass over the full captured audio.
        // We tried using `LiveTranscriber.formattedTranscript` as the
        // authoritative paste text, but that's a snapshot of the
        // sliding-window state — it only contains the last ~20 seconds
        // of audio because earlier windows aged out. A 60-second
        // dictation pasted as the last ~20 seconds. The live transcriber
        // stays around purely for the overlay's "watch your words
        // appear" UX; the FINAL text comes from one whisper pass over
        // every sample we captured.
        //
        // `audioCtx: 0` opts out of WhisperEngine's live-VAD-tuned
        // audio_ctx truncation. Dictation clips are hotkey-bounded
        // (sub-second to a few seconds) and we don't have a labelled
        // fixture set for that distribution — the CI e2e sweep on
        // ggml-tiny showed short-clip WER regressions under truncation
        // (en_numbers_and_dates 5.17s, 0.29 → 0.36). Use whisper's
        // default 1500-token (= 30s) context to preserve baseline
        // quality for dictation.
        let text = await transcription.transcribeOnce(samples: captured,
                                                      language: action.languageCode,
                                                      audioCtx: 0)
        // The final pass has run, so this dictation no longer needs the
        // model: batch-only mode releases it once nothing else is using it.
        if let hold { transcription.endLocalModelHold(hold) }

        DictationOverlayWindow.shared.hide()
        state = .idle
        level = 0

        // A sleep, screen lock or quit during the pass cannot stop it, but it
        // does stop the paste: ⌘V into a locked screen types the transcript
        // into the password field. A quit counts from `beginShutdown()`, not
        // from its cancel, which comes later.
        let cancelledDuringPass = generation != cancelGeneration || isShuttingDown
        switch Self.finalPassOutcome(text: text, cancelledDuringPass: cancelledDuringPass) {
        case .paste:
            paste(text)
        case .beep:
            NSSound.beep()
        case .keepWithoutPasting:
            // The beep is the only sign that nothing was pasted: after a
            // sleep without a screen lock the user is back at the app they
            // dictated into, and the text is only in History. On a locked
            // screen nobody is there to hear it, and after a quit Mila is on
            // its way out.
            targetApp = nil
            beepUnlessUnattended()
            dictationLog.log("dictation finished after a sleep, screen lock or quit: not pasted")
        }

        await persistDictation(samples: captured, text: text, action: action)
    }

    // MARK: - Persistence

    /// Save the dictation as a Recording so it shows up under History → Dictations.
    private func persistDictation(samples: [Float],
                                  text: String,
                                  action: HotkeyAction) async {
        guard !samples.isEmpty else { return }
        let url = store.freshAudioURL(suggestedName: "Dictation")
        do {
            let format = WhisperAudioFormat.pcmFloat32
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            if let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                             frameCapacity: AVAudioFrameCount(samples.count)) {
                buffer.frameLength = AVAudioFrameCount(samples.count)
                if let channel = buffer.floatChannelData?[0] {
                    samples.withUnsafeBufferPointer { src in
                        channel.update(from: src.baseAddress!, count: samples.count)
                    }
                }
                try file.write(from: buffer)
            }
        } catch {
            // `url` is `store.freshAudioURL(...)` — inside the recordings
            // directory, which is the folder the user chose in Settings →
            // Storage. Cocoa quotes the file AND its containing folder in
            // `localizedDescription` ("…in the folder “Acme Corp Client X”"),
            // so the message leaks that choice even though the filename
            // itself is the fixed "Dictation" stem. Domain + code stay public:
            // "no permission" (NSCocoaErrorDomain 513) versus a full disk
            // versus a missing directory is the entire diagnostic, and neither
            // names a path. (Issue #213, CWE-532.)
            let ns = error as NSError
            dictationLog.error("""
                dictation save failed \
                [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)]: \
                \(error.localizedDescription, privacy: .private)
                """)
            return
        }
        let title = "Dictation · \(Self.titleFormatter.string(from: Date()))"
        let recording = Recording(
            title: title,
            duration: Double(samples.count) / WhisperAudioFormat.sampleRate,
            source: .microphone,
            audioFileName: url.lastPathComponent,
            status: text.isEmpty ? .failed : .completed,
            language: action.languageCode,
            segments: text.isEmpty ? [] : [.init(start: 0, end: 0, text: text)],
            fullText: text
        )
        store.add(recording)
    }

    private static let titleFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    // MARK: - Paste

    private func paste(_ text: String) {
        let pasteboard = NSPasteboard.general

        // Without Accessibility trust, CGEvent.post is silently dropped by
        // macOS — the user would see "I dictated, nothing happened" with no
        // explanation. Surface a one-shot alert and leave the text on the
        // clipboard so they can paste manually with ⌘V.
        guard AccessibilityPermission.isTrusted() else {
            // The same rule as `pasteUnlessLocked`: a locked screen gets no
            // transcript on its clipboard (and no alert promising one). The
            // text is in History.
            guard !Self.isScreenLocked else {
                dictationLog.log("dictation not copied to the clipboard: the screen is locked")
                targetApp = nil
                return
            }
            // Do NOT restore the prior clipboard contents — the transcript
            // is the user's only path to the dictated text right now.
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            AccessibilityPermission.notifyMissing()
            targetApp = nil
            return
        }

        // Re-activate the user's intended app so the synthesized ⌘V lands
        // there instead of in Mila itself. If the captured target
        // is gone (quit during recording) we fall through and the paste
        // hits whatever app is currently frontmost — best effort.
        let captured = targetApp
        targetApp = nil
        if let target = captured, !target.isTerminated, !target.isActive {
            target.activate()
        }

        // Give the OS ~120ms to actually move focus to the target app
        // before posting the keystrokes; otherwise the synthesized events
        // can race the activation and land in the previously-frontmost
        // window instead.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) {
            // The state is `.idle` by now, so a screen lock in this delay
            // cancels nothing: `pasteUnlessLocked` checks the lock itself.
            guard let priorContents = Self.pasteUnlessLocked(
                text, into: pasteboard,
                isScreenLocked: { Self.isScreenLocked },
                typeCommandV: { Self.postCommandV() }) else {
                dictationLog.log("dictation paste skipped: the screen locked before it was typed")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if !priorContents.isEmpty {
                    Self.restorePasteboard(pasteboard, from: priorContents)
                }
            }
        }
    }

    // MARK: - Pasteboard snapshot/restore

    /// Full-fidelity pasteboard snapshot: every item with every type it
    /// carries. The old `string(forType: .string)`-only snapshot destroyed
    /// any non-text clipboard content — copy a screenshot, dictate a
    /// caption, and the screenshot was gone forever (the restore step was
    /// skipped entirely because the string snapshot came back nil).
    ///
    /// Static + pasteboard-parameterized so tests can exercise the round
    /// trip against a private named pasteboard instead of the user's real
    /// clipboard.
    static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var entry: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                // Lazily-promised types can resolve to nil; skip those
                // rather than fail the whole snapshot.
                if let data = item.data(forType: type) {
                    entry[type] = data
                }
            }
            return entry
        }
    }

    static func restorePasteboard(_ pasteboard: NSPasteboard,
                                  from snapshot: [[NSPasteboard.PasteboardType: Data]]) {
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = snapshot.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }

    /// The paste's last step, after the activation delay: unless the screen
    /// is locked, put `text` on `pasteboard` and type ⌘V. Returns the earlier
    /// clipboard to restore, or nil when the paste was skipped — and then
    /// the clipboard was not touched, exactly like a lock during the final
    /// pass (`.keepWithoutPasting`): the text is left to History, and no
    /// transcript sits on a locked Mac's clipboard to sync elsewhere.
    ///
    /// The snapshot comes BEFORE the lock check: reading changes nothing,
    /// and resolving another app's promised data can take a while, which
    /// must not sit between the check and the keystrokes. What follows the
    /// check is only the write and ⌘V; a lock in that moment is a gap no
    /// API closes.
    static func pasteUnlessLocked(_ text: String,
                                  into pasteboard: NSPasteboard,
                                  isScreenLocked: @MainActor () -> Bool,
                                  typeCommandV: @MainActor () -> Void) -> [[NSPasteboard.PasteboardType: Data]]? {
        let priorContents = snapshotPasteboard(pasteboard)
        guard !isScreenLocked() else { return nil }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        typeCommandV()
        return priorContents
    }

    /// Whether the login window's lock screen is up. The session dictionary
    /// carries `CGSSessionScreenIsLocked` only while it is; a missing key or
    /// dictionary reads as unlocked, so this can only ever skip a paste.
    private static var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    /// Synthesize a Cmd+V at the HID event-tap level. Requires the process
    /// to be Accessibility-trusted; the caller is responsible for that
    /// check (see `AccessibilityPermission.isTrusted()`).
    private static func postCommandV() {
        let src = CGEventSource(stateID: .hidSystemState)
        let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: true)
        let vDown   = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true)
        let vUp     = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false)
        let cmdUp   = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: false)
        // Some apps inspect the event flags rather than the global modifier
        // state. Setting the Command flag on every event in the sequence is
        // the most defensive thing we can do.
        cmdDown?.flags = .maskCommand
        vDown?.flags   = .maskCommand
        vUp?.flags     = .maskCommand
        cmdUp?.flags   = .maskCommand
        cmdDown?.post(tap: .cghidEventTap)
        vDown?.post(tap: .cghidEventTap)
        vUp?.post(tap: .cghidEventTap)
        cmdUp?.post(tap: .cghidEventTap)
    }
}

/// One-shot resume for `DictationController.waitAtMost`: whichever of the
/// operation and the timer finishes first resumes the waiter, and the other
/// finds nothing left to resume. Main-actor only, so no lock is needed.
@MainActor
private final class DeadlineRace {
    var continuation: CheckedContinuation<Bool, Never>?
    var timer: Task<Void, Never>?

    /// Returns whether this call resumed the waiter.
    @discardableResult
    func finish(inTime: Bool) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(returning: inTime)
        return true
    }
}
