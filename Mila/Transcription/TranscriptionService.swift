import Foundation
import Combine
import OSLog
import TranscriptionCore

private let serviceLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "TranscriptionService")

// MARK: - Logging privacy in this file
//
// Every line the transcription pass emits used to be a `print`, and a `print`
// is public by construction — it has no privacy annotation, and an app
// launched by launchd has its stdio captured into the unified log regardless.
// The pass is also the highest-volume producer of these lines: one set per
// recording, forever.
//
// `recording.title` is a meeting name — "Q3 board call", a client, a
// candidate's name — and it was interpolated into roughly fourteen of them.
// So the rule here, the one PR #183 settled for `RecordingStore`:
//
//   * the recording's UUID is the PUBLIC correlation key. It carries no
//     content, and it is what lets you follow one recording across the queue,
//     the run and the failure.
//   * the title, and any filename derived from it, are `.private`. Audio,
//     transcript, summary and subtitle names all come from the title via
//     `RecordingStore.freshAudioURL(suggestedName:)` / `FileTranscriber`'s
//     `safeStem`, so logging a filename logs a title.
//   * an `error`'s message is `.private` wherever the failure touched one of
//     those files, because Cocoa quotes the offending file — and its
//     containing folder — inside `localizedDescription`. `NSError.domain` and
//     `code` stay public: they are what separates "no permission" from a full
//     disk, and they name nothing.
//   * everything that is model/engine/queue state — model names, sample
//     counts, segment counts, speaker counts, durations — stays `.public`.
//     Redacting those would make a real failure undiagnosable and protect
//     nothing.
//
// (Issue #213, CWE-532.)

/// Coordinates batch transcription of recordings + one-shot transcription
/// for dictation.
///
/// Recording transcriptions go through a strict FIFO queue: only one runs at
/// a time, with `activeRecordingID` and `progress` tied to whichever job is
/// actually executing. Concurrent enqueues land in `pendingIDs` until their
/// turn, instead of fighting for the same UI state slot.
@MainActor
final class TranscriptionService: ObservableObject {
    @Published private(set) var activeRecordingID: UUID?
    @Published private(set) var pendingIDs: [UUID] = []

    /// The in-flight run the user has asked to stop ("Stop Transcribing")
    /// but that hasn't unwound yet. Usually a fraction of a second, but a
    /// stop that lands in a step nothing can interrupt — the model load (a
    /// first CoreML compile is ~13 s) — waits for it to finish. Until
    /// `activeRecordingID` clears, the UI shows "Stopping…" instead of a
    /// progress bar and a Stop button that would do nothing a second time.
    /// Cleared by `run()` once `process` has returned.
    @Published private(set) var stoppingRecordingID: UUID?

    /// Set to a recording's id while the OFFLINE speaker re-diarize pass is
    /// running for it (`rediarizeSegments`). This is NOT transcription —
    /// the transcript text is already final by this point; the pyannote
    /// subprocess is only re-clustering speaker labels. The UI uses this to
    /// show an accurate "Identifying speakers…" status instead of falsely
    /// implying the transcript is still being produced. `nil` when no
    /// re-diarize is in flight.
    @Published private(set) var diarizingRecordingID: UUID?

    /// Recording ids whose SPEAKER LABELS are not final yet, because the
    /// offline re-diarize pass for them is about to run or is running.
    ///
    /// Deliberately wider in time than `diarizingRecordingID`, and that is
    /// the entire point. `diarizingRecordingID` only lights up once
    /// `rediarizeSegments` is already executing inside
    /// `QuickActionsController.finalizeTail`'s detached task; this set is
    /// published SYNCHRONOUSLY by `finalizeTail` itself, in the same
    /// main-actor run as the `store.update` that flips the row to
    /// `.completed`. The gap between those two is the window issue #211
    /// describes: the recording already reads as finished, its labels are
    /// still the live diarizer's over-segmented ones, and a summary
    /// started in that gap sends them to the AI — silently and permanently,
    /// since nothing reconciles the CLI's answer once the good labels land.
    ///
    /// A set, not a single id, because the tail is id-keyed: the user can
    /// start a new recording while a previous one is still finalizing.
    ///
    /// In-memory on purpose. The failure mode of losing it (app relaunch, a
    /// crash mid-pass) is that nothing waits — today's behaviour — whereas a
    /// persisted flag orphaned by a crash would park every future send on
    /// that recording until the timeout.
    @Published private(set) var speakerFinalizationPendingIDs: Set<UUID> = []
    /// Recordings opened by a Stop that is still working on their transcript
    /// (#288). Transcribing one now would transcribe it twice, and a change
    /// to its transcript would be overwritten. Cleared once the transcript is
    /// final, even if its speakers are still worked out again, or the recording
    /// is queued.
    @Published private(set) var preparingTranscriptIDs: Set<UUID> = []
    @Published private(set) var progress: Double = 0
    @Published var lastError: String? {
        didSet { lastErrorTitle = Self.transcriptionErrorTitle }
    }
    /// The alert is shared: recording and importing report here too.
    private(set) var lastErrorTitle = transcriptionErrorTitle
    private static let transcriptionErrorTitle = "Couldn't transcribe"

    func report(_ message: String, title: String) {
        lastError = message
        lastErrorTitle = title
    }

    /// True while the underlying whisper engine is doing a "noticeable"
    /// first-time load — currently means a sibling `-encoder.mlmodelc`
    /// is being compiled by CoreML for this device (~13s on M-series
    /// the very first time). The engine notifies us via a callback;
    /// we bridge to `@MainActor` so SwiftUI views can gate the Record
    /// button on this state. See `HomeView`'s preparation banner.
    @Published private(set) var isPreparingModel: Bool = false

    /// Human-readable status string the engine wants the UI to show
    /// alongside the spinner ("Preparing Neural Engine…"). `nil` when
    /// not preparing or when the engine didn't supply one.
    @Published private(set) var preparationStatus: String?

    /// Audio shorter than this is treated as "no recording" — Whisper happily
    /// hallucinates confident transcripts from sub-100ms noise.
    static let minimumAudioDurationSeconds: Double = 0.3
    /// Audio whose peak sample is below this is treated as silence. The
    /// auto-gain in WhisperEngine.normalize() would otherwise amplify it
    /// to clipping levels and produce ghost transcripts.
    static let minimumAudioPeak: Float = 0.005

    /// Peak at or below which decoded audio counts as digital silence. Not
    /// exactly 0: a silent recording compressed to `.m4a` can decode with
    /// AAC residue around 1e-7, and a re-transcription of it should still
    /// say what it said the first time. Far below any real room tone
    /// (~1e-3), and ten times under the RMS `AdaptiveGainController` already
    /// treats as dead silence.
    static let digitalSilencePeak: Float = 1e-5

    /// The failure reason for audio rejected by the two thresholds above.
    /// A microphone recording long enough to judge with a digitally silent
    /// peak is not quiet speech but a microphone that sent nothing (#451);
    /// anything else keeps the general "too short or too quiet". A too-short
    /// clip of zeros keeps the general reason too — "too short" is true of
    /// it, and it is usually auto-dropped anyway. So does audio that had no
    /// microphone in it (system audio, an imported voice memo): the silent
    /// reason blames the microphone and the MacBook lid.
    nonisolated static func unusableAudioFailureReason(durationSeconds: Double, peak: Float,
                                                       source: RecordingSource) -> String {
        let recordsMicrophone = source == .microphone || source == .meeting
        if recordsMicrophone, peak <= digitalSilencePeak,
           durationSeconds >= minimumAudioDurationSeconds {
            return Recording.silentAudioFailureReason
        }
        return Recording.unusableAudioFailureReason
    }

    /// Shown when capture produced no samples at all — the microphone's
    /// problem, surfaced as the microphone's problem. See the guard in
    /// `transcribeOnceSegments`.
    static let noAudioCapturedMessage = "No audio was captured, so there was nothing to transcribe. Check System Settings ▸ Privacy & Security ▸ Microphone, and that the input selected in Settings ▸ Recording isn't muted, disconnected, or in use by another app."

    private let engine: any TranscribingEngine
    /// Decodes a recording for a batch pass. A seam so tests can stop, rename
    /// or delete the recording while it runs.
    var loadRecordingAudio: @Sendable (_ url: URL, _ isCancelled: @escaping @Sendable () -> Bool) async throws
        -> (samples: [Float], peak: Float) = AudioConvert.loadForTranscription
    private let store: RecordingStore
    private let modelManager: ModelManager
    private let diarizationSettings: DiarizationSettings

    /// User's transcription backend choice (on-device vs remote API). When the
    /// remote backend is active + configured, transcription is routed through
    /// `remoteEngine` instead of the local whisper.cpp `engine`, and the
    /// local-model install gate is skipped (a remote user may have no `.bin`
    /// downloaded at all).
    private let remoteSettings: RemoteTranscriptionSettings

    /// OpenAI-compatible remote engine. Constructed unconditionally but only
    /// exercised when `remoteSettings.isActive` — cheap to hold idle (no
    /// weights, just a URLSession). Injectable so tests can substitute an
    /// engine that fails deterministically (see `RemoteTranscribing`).
    private let remoteEngine: any RemoteTranscribing

    /// Hook fired once per recording that finished transcription
    /// successfully (status == .completed, non-empty text). MilaApp
    /// wires this to `RecordingSummarizer.summarizeIfNeeded` so every
    /// completed recording auto-generates a summary when the LLM CLI
    /// is configured — independent of whether Live AI mode was on
    /// during the recording. The hook lives here (rather than inside
    /// the summarizer subscribing to store changes) so it fires
    /// exactly once per transcription, NOT on every subsequent
    /// `store.update` that touches the same recording.
    ///
    /// The second argument is `true` when the recording already had a
    /// non-empty `summary` at the moment the transcription started —
    /// i.e. the user explicitly re-transcribed an already-finished
    /// recording. Callers use that signal to force-regenerate the
    /// summary (the old one now refers to a transcript that no longer
    /// exists). For first-time transcription it's `false`.
    var onTranscriptionCompleted: ((Recording, _ wasRetranscription: Bool) -> Void)?

    /// Hook fired for the same recordings as `onTranscriptionCompleted`, and
    /// immediately BEFORE it, carrying the `speakerNames` map the pass just
    /// cleared off the row (empty when the pass had none to clear).
    ///
    /// **Why it exists.** A pass that produced segments re-keyed every
    /// `SPEAKER_NN`, so the names bound to the old ids are dropped wholesale
    /// (see `mergePassResult`). Each of those names had folded an observation
    /// into a voice profile, and once the label is gone there is nothing left
    /// to un-name: the contribution is stranded in that profile permanently
    /// (island-io/mila#260). Whoever repairs that needs the pairs the row is
    /// about to lose, and this is the only moment they still exist —
    /// `onTranscriptionCompleted` carries the row as written, names already
    /// gone.
    ///
    /// **Ordering is the contract.** `MilaApp` wires this to
    /// `OfflineVoiceEmbedder`, whose `matchAfterPass` — driven off
    /// `onTranscriptionCompleted` — invalidates the recording's observations
    /// as its first act. The pairs must therefore arrive before that hook
    /// runs, while the observations backing them are still keyed to the old
    /// ids. Both fire from `announceCompletion`, which is the whole reason it
    /// exists as one function rather than two call sites that can drift.
    ///
    /// Nothing here is required for correctness of the pass itself: an
    /// unwired hook (tests, or a build that never installs it) leaves the
    /// behaviour exactly as it was before #260.
    var onPassClearedSpeakerNames: ((_ recordingID: UUID, _ previousNames: [String: String]) -> Void)?

    /// Auto-drop gate for accidental short+empty captures (issue #61). Wired
    /// by `MilaApp` to the user's `recordings.minDuration` threshold. Given a
    /// just-finished recording's duration + transcript, returns `true` when
    /// the clip should be dropped — i.e. it's BOTH shorter than the threshold
    /// AND has no transcript (a hotkey misfire / silence). Short clips that
    /// DID produce text, and anything at/over the threshold, return `false`
    /// (kept). `nil` — the default, used by every test that doesn't opt in —
    /// means "never drop", so transcription behaviour is unchanged unless the
    /// app explicitly wires the gate.
    var shouldAutoDropShortEmpty: ((_ duration: Double, _ transcript: String) -> Bool)?

    private var queue: [Recording] = []
    private var worker: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    private var prewarmTasks: [UUID: Task<Void, Never>] = [:]

    /// Whether the local whisper model should stay resident between uses.
    ///
    /// Live transcription needs it warm for the whole session, so
    /// `MilaApp` seeds this from `LiveAISettings.runsLivePipeline` (and keeps
    /// it true while a recording that snapshotted the live pipeline is still
    /// capturing). In batch-only mode it is false: nothing loads at launch,
    /// the first real transcription after Stop loads on demand, and the model
    /// is released once the queue drains with no other local users left.
    ///
    /// Defaults to `true` to preserve the historical warm-model behaviour for
    /// hosts and integration tests that never wire live settings. Production
    /// always seeds it explicitly, so the default does not affect the app.
    /// Set this directly at launch, before `prewarm` can run. Use
    /// `updateLocalModelRetention(_:)` for later changes: turning retention
    /// off has to release an already-warm model, which is `async`.
    var retainsLocalModel = true

    /// Local-engine users currently holding the model — the batch worker for a
    /// whole recording, one live utterance, dictation (its preload hold and its
    /// final pass), a span-recovery pass, or a prewarm load. Incremented
    /// synchronously on the main actor BEFORE the engine is touched, so an
    /// idle release can never observe zero users in the gap between a load
    /// and the transcribe that needs it, and ending one user cannot discard
    /// another.
    private var localModelUsers = 0

    /// True while this service is awaiting `engine.unload()`. `waitForIdle`
    /// includes it so a caller that awaits the queue sees the release too.
    private var isReleasingLocalModel = false
    /// Callers that asked for an idle release while one was already running.
    /// They are resumed when it finishes and then re-check, because a new
    /// user may have loaded the model during the unload.
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// Dictation holds that have not been ended yet (see
    /// `beginLocalModelHold`). Ending one removes it here first, which is what
    /// makes a second end of the same hold a no-op.
    private var activeModelHolds: Set<UUID> = []
    /// A hold's body, parked once its preload is done, until the hold ends.
    private var modelHoldWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// True while a dictation hold's preload is inside `engine.loadIfNeeded`.
    /// Every newly counted user that will call the local engine waits until it
    /// returns — at admission, or (the batch worker, whose job may be remote)
    /// at the top of `process`; see the sole-user check in
    /// `beginLocalModelHold`.
    private var isDictationPreloading = false
    /// Users waiting out `isDictationPreloading` (`waitForDictationPreload`).
    private var preloadWaiters: [CheckedContinuation<Void, Never>] = []
    /// Each hold's task — admission, preload, park, then handing the use back
    /// — until it has fully finished, ended or not. `shutdown` drains these as
    /// it drains prewarms, so a preload's load cannot outlive the teardown.
    private var modelHoldTasks: [UUID: Task<Void, Never>] = [:]

    /// The recording `process(_:)` is working on, from the moment the worker
    /// pops it until `process` returns. Wider than `activeRecordingID`, which
    /// is only published once the row has been flipped to `.running`, so a
    /// stop that arrives before that flip still finds the run. No suspension
    /// precedes the flip today — the remote engine's `configure` did, until
    /// the config went with the call (#376) — and this keeps one added later
    /// safe. See `deferTranscription(of:)`.
    private var processingID: UUID?

    /// Recordings the user asked to abandon mid-run. Held in a thread-safe
    /// box because whisper.cpp's `abort_callback` polls this from a
    /// background compute thread, while writes (`cancel(_:)`) come from
    /// `@MainActor`. Without the lock, the cross-actor read would be a
    /// data race under strict concurrency.
    private let cancellation = CancellationFlag()

    /// Whether batch transcription is cut at its silences (#465). Nil (tests
    /// that do not exercise it) means never.
    private let speechChunking: SpeechChunkingSettings?
    /// Makes the batch path's own speech detector, once. Not the live path's
    /// (`MilaApp`'s `sileroVAD`): one actor serialises its calls, so a long
    /// detection pass on a shared instance would stall the live speech gate.
    private let makeSpeechDetector: () -> (any SpeechDetecting)?
    private var speechDetector: (any SpeechDetecting)?
    private var speechDetectorLoadAttempted = false

    /// Tracks the in-flight observer registration. Held so the prewarm
    /// path can `await` it before kicking off the first `loadIfNeeded`
    /// — without that gate, an early prewarm could begin compiling the
    /// CoreML encoder before the observer is installed on the engine
    /// actor, and `isPreparingModel` would never flip to `true`. The
    /// Record button would stay enabled and the user could start a
    /// recording while the encoder was still cold (PR #32 / Bugbot #3).
    ///
    /// Lazily assigned at the end of `init` — implicitly-unwrapped so
    /// we don't need a pre-init placeholder Task.
    private var observerSetupTask: Task<Void, Never>!

    /// The `RecordingStore.permanentlyDeleted` subscription (see `init`).
    private var cancellables: Set<AnyCancellable> = []

    init(store: RecordingStore,
         modelManager: ModelManager,
         diarizationSettings: DiarizationSettings,
         remoteSettings: RemoteTranscriptionSettings? = nil,
         speechChunking: SpeechChunkingSettings? = nil,
         speechDetector: @escaping () -> (any SpeechDetecting)? = { nil },
         engine: any TranscribingEngine = WhisperEngine(),
         remoteEngine: (any RemoteTranscribing)? = nil) {
        self.store = store
        self.modelManager = modelManager
        self.diarizationSettings = diarizationSettings
        self.speechChunking = speechChunking
        self.makeSpeechDetector = speechDetector
        // Default constructed inside this @MainActor init (a default argument
        // can't, since those evaluate in a nonisolated context). Tests that
        // don't exercise the remote path simply omit it.
        self.remoteSettings = remoteSettings ?? RemoteTranscriptionSettings()
        self.engine = engine
        self.remoteEngine = remoteEngine ?? RemoteWhisperEngine()
        // Bridge the engine's preparation callback onto the main
        // actor so SwiftUI subscribers see flips through `@Published`
        // (which is itself MainActor-isolated). The closure is
        // `@Sendable` because the engine actor invokes it from its
        // own context.
        //
        // Capture the registration Task so `prewarm` (and any other
        // entry point that calls `loadIfNeeded`) can await it before
        // touching the engine. The engine actor would serialize calls
        // FIFO anyway, but Task scheduling order between this Task
        // and the prewarm Task is undefined — without the explicit
        // await in those call sites, the first CoreML compile could
        // fire before this observer landed.
        let serviceRef = self
        self.observerSetupTask = Task { [engine] in
            await engine.setPreparationObserver { [weak serviceRef] preparing, status in
                Task { @MainActor in
                    guard let serviceRef, !serviceRef.cancellation.isStopped else { return }
                    serviceRef.isPreparingModel = preparing
                    serviceRef.preparationStatus = preparing ? status : nil
                }
            }
        }
        // A recording can sit in Recently Deleted with its transcription
        // still queued or running. Every permanent delete (the context menu,
        // Empty Trash, a bulk or Delete-key delete) stops that run, as the
        // Queue's Remove does, in the same main-actor turn as the delete.
        store.permanentlyDeleted
            .sink { [weak self] ids in self?.cancelRuns(forDeleting: ids) }
            .store(in: &cancellables)
        store.trashed
            .sink { [weak self] ids in self?.stopForTrash(ids) }
            .store(in: &cancellables)
        store.restored
            .sink { [weak self] ids in self?.goOnAfterTrash(ids) }
            .store(in: &cancellables)
    }

    // MARK: - Local model lifetime

    /// Apply the preference synchronously, so rapid UI changes cannot be
    /// reordered by task scheduling. Cleanup re-checks the current preference;
    /// a queued OFF cleanup cannot overwrite a later ON decision. Callers may
    /// await the returned task when they need to observe cleanup finishing.
    @discardableResult
    func updateLocalModelRetention(_ retains: Bool) -> Task<Void, Never> {
        retainsLocalModel = retains
        return Task { [weak self] in
            guard let self else { return }
            await self.releaseLocalModelIfIdle()
        }
    }

    /// Run `body` as one local-model user. The retain is taken before any
    /// engine call, so a release triggered by some other user finishing can
    /// never land between this body's `loadIfNeeded` and its `transcribe`.
    ///
    /// `waitsForDictationPreload: false` is for a caller that may not touch
    /// the local engine at all — the batch worker, whose job can go to the
    /// remote backend — and so must not sit behind a local load it does not
    /// need. Such a caller must call `waitForDictationPreload()` itself once
    /// it knows it is local, before its first local engine call.
    private func withLocalModelUse<T>(waitsForDictationPreload: Bool = true,
                                      _ body: () async throws -> T) async rethrows -> T {
        localModelUsers += 1
        return try await continueCountedLocalModelUse(waitsForDictationPreload: waitsForDictationPreload, body)
    }

    /// The rest of `withLocalModelUse`, for a user that has ALREADY been
    /// counted in `localModelUsers`: admission, the body, then handing the use
    /// back. Exists for `beginLocalModelHold`, which has to count its user
    /// synchronously in a non-async call and run the body later in a task.
    /// Every caller must have incremented `localModelUsers` exactly once for
    /// this call; the matching decrement happens here.
    private func continueCountedLocalModelUse<T>(waitsForDictationPreload: Bool = true,
                                                 _ body: () async throws -> T) async rethrows -> T {
        // Admission waits for an in-flight release to FINISH, rather than
        // assuming the engine executor processes independent calls FIFO.
        // Counting this user first prevents another cleanup from overtaking it.
        // It also waits out a dictation preload's load (#434), so no user can
        // queue its own load + transcribe beside that load — unless the caller
        // takes that wait itself, later, only if it turns out to need the
        // local engine. The two never overlap: a release needs zero users, a
        // preload counts as one.
        while isReleasingLocalModel || (waitsForDictationPreload && isDictationPreloading) {
            if isReleasingLocalModel {
                await withCheckedContinuation { releaseWaiters.append($0) }
            } else {
                await waitForDictationPreload()
            }
        }
        do {
            let value = try await body()
            await endLocalModelUse()
            return value
        } catch {
            await endLocalModelUse()
            throw error
        }
    }

    /// Wait until no dictation preload is inside `engine.loadIfNeeded`. For a
    /// counted user only: being counted is what keeps a NEW preload from
    /// starting (a preload needs to be the sole user), so once this returns
    /// the engine is this user's to queue on.
    private func waitForDictationPreload() async {
        while isDictationPreloading {
            await withCheckedContinuation { preloadWaiters.append($0) }
        }
    }

    private func endLocalModelUse() async {
        localModelUsers = max(0, localModelUsers - 1)
        await releaseLocalModelIfIdle()
    }

    /// True when nothing is using, queueing or expecting the local model.
    ///
    /// `retainsLocalModel` keeps it warm for live transcription; selecting
    /// the remote backend releases it regardless of that preference, because
    /// nothing local is going to call the engine. Not from under a counted
    /// user, though: a batch job or a dictation's hold that began before the
    /// switch keeps the model until it ends. `queue`/`processingID` are what
    /// stop an unload BETWEEN two queued recordings (the next job must not pay
    /// a reload), and `activeRecordingID` covers the moment a stopped worker's
    /// UI slot is still being cleared.
    private func canReleaseLocalModel() -> Bool {
        if retainsLocalModel && !remoteSettings.isActive { return false }
        return localModelUsers == 0
            && !isReleasingLocalModel
            && !cancellation.isStopped
            && queue.isEmpty
            && processingID == nil
            && activeRecordingID == nil
    }

    /// Hand the model's memory back when it is genuinely idle. Safe to call
    /// at any time; a no-op while any local user, queued job, live-retention
    /// request or remote-backend switch still needs the engine.
    ///
    /// New users join the release barrier before touching the engine. Users
    /// that already began are counted and keep this guard closed, so safety
    /// does not depend on actor inbox ordering or a non-suspending unload.
    private func releaseLocalModelIfIdle() async {
        // Never enqueue a second unload that could straddle a fresh load.
        // Wait for the running one, then re-evaluate: a new user may have
        // loaded the model while it was in flight, in which case it must be
        // released again once that user is done.
        if isReleasingLocalModel {
            await withCheckedContinuation { releaseWaiters.append($0) }
            await releaseLocalModelIfIdle()
            return
        }
        guard canReleaseLocalModel() else { return }
        isReleasingLocalModel = true
        await engine.unload()
        isReleasingLocalModel = false
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    #if DEBUG
    /// Local-model users counted right now. Test-only: lets a test prove a
    /// prewarm got past its first check and is queued at the release barrier.
    var localModelUserCountForTesting: Int { localModelUsers }

    /// Wait for the prewarms tracked when this is called (a prewarm started
    /// later is not included). Test-only.
    func waitForPrewarmsForTesting() async {
        for warm in Array(prewarmTasks.values) { await warm.value }
    }
    #endif

    // MARK: - Prewarm

    /// Pre-load the user's default model on the engine actor. Called
    /// once at app launch so the first-ever CoreML compile (~13s on
    /// M-series) happens BEFORE the user taps Record. Without this,
    /// pressing Record during the compile window produces a recording
    /// that yields `segments=0` because the encoder isn't ready yet.
    ///
    /// Failures are silent — the actual transcription path will retry
    /// `loadIfNeeded` and surface any real error there. Best-effort.
    ///
    /// `language` defaults to the user's persisted recording language;
    /// callers pass in their `RecordingLanguageSettings.current` so we
    /// pick the model the next recording is most likely to want.
    func prewarm(language: String) {
        guard !cancellation.isStopped else { return }
        // Batch-only mode must not hold whisper's weights (or trigger the
        // first CoreML compile) at launch. The first real transcription after
        // Stop loads on demand instead.
        guard retainsLocalModel, !remoteSettings.isActive else {
            serviceLog.log("""
                prewarm: skipping for lang=\(language, privacy: .public) — \
                retains=\(self.retainsLocalModel) remote=\(self.remoteSettings.isActive)
                """)
            return
        }
        guard let model = modelManager.model(for: language),
              modelManager.isInstalled(model) else {
            serviceLog.log("prewarm: skipping — no installed model for lang=\(language, privacy: .public)")
            return
        }
        let modelURL = modelManager.url(for: model)
        let displayName = model.displayName
        // Capture as non-optional — `observerSetupTask` is implicitly
        // unwrapped on the property but force-imports here would
        // re-promote it to Optional inside the closure.
        let observerTask: Task<Void, Never> = observerSetupTask
        serviceLog.log("prewarm: kicking off load for \(displayName, privacy: .public)")
        let warmID = UUID()
        prewarmTasks[warmID] = Task { [weak self, engine, cancellation] in
            defer { self?.prewarmTasks[warmID] = nil }
            // Bugbot #3: ensure the preparation observer is registered
            // BEFORE the first CoreML compile starts — otherwise the
            // engine fires the "preparing" callback into a nil
            // observer, `isPreparingModel` never flips to true, and the
            // Record button stays enabled while the encoder is still
            // cold. The Task in `init` serializes through the same
            // engine actor, but await ordering between two independent
            // Tasks is undefined, so we make it explicit here.
            await observerTask.value
            guard let self else { return }
            guard !cancellation.isStopped, !Task.isCancelled,
                  self.retainsLocalModel, !self.remoteSettings.isActive else {
                serviceLog.log("""
                    prewarm: skipping \(displayName, privacy: .public) before the load — \
                    stopped=\(cancellation.isStopped) cancelled=\(Task.isCancelled) \
                    retains=\(self.retainsLocalModel) remote=\(self.remoteSettings.isActive)
                    """)
                return
            }
            // Stay a counted local user for the load so a retention flip
            // during the (possibly ~13s) CoreML compile cannot unload under it.
            await self.withLocalModelUse {
                // Admission can wait for an in-flight release to finish, so
                // check again before committing to a load that can take
                // ~13 s: a shutdown, or retention switched back off, while
                // this waited means nobody wants the model any more.
                guard !cancellation.isStopped, !Task.isCancelled,
                      self.retainsLocalModel, !self.remoteSettings.isActive else {
                    serviceLog.log("""
                        prewarm: skipping \(displayName, privacy: .public) after waiting on a release — \
                        stopped=\(cancellation.isStopped) cancelled=\(Task.isCancelled) \
                        retains=\(self.retainsLocalModel) remote=\(self.remoteSettings.isActive)
                        """)
                    return
                }
                do {
                    try await engine.loadIfNeeded(modelURL: modelURL, displayName: displayName)
                    serviceLog.log("prewarm: completed for \(displayName, privacy: .public)")
                } catch {
                    // Silent — the real transcription call will retry and
                    // can surface any error through its own path.
                    // The model name and the whisper error are app/model state,
                    // not user content — no recording is involved in a prewarm.
                    serviceLog.error("""
                        prewarm: failed for \(displayName, privacy: .public) \
                        (will retry on first use): \(error.localizedDescription, privacy: .public)
                        """)
                }
            }
        }
    }

    // MARK: - Dictation model hold (#434)

    /// A dictation's claim on the local model, from the moment its capture
    /// starts until its final one-shot pass has run. Opaque on purpose: only
    /// `beginLocalModelHold` makes one, and `endLocalModelHold` ends it.
    struct LocalModelHold: Equatable {
        fileprivate let id: UUID
    }

    /// Start loading the model a dictation in `language` will need, and keep
    /// it loaded until `endLocalModelHold` is called with the returned hold.
    ///
    /// **Why.** Dictation transcribes once, on the second hotkey press. In
    /// batch-only mode nothing keeps the model resident (#393), so without
    /// this every dictation paid the whole load — seconds for a large model —
    /// AFTER the user had stopped speaking, and released it straight away.
    /// Holding from the start overlaps the load with the mic coming up and
    /// the user speaking, and the hold keeps the model in place for the live
    /// overlay's ticks and the final pass. Ending the hold is what still
    /// releases it in batch-only mode: the model is resident while a dictation
    /// runs, not whenever a dictation hotkey is configured.
    ///
    /// **Lifetime.** The hold is one ordinary local-model user. It is counted
    /// HERE, synchronously, exactly as `withLocalModelUse` counts before its
    /// first suspension, so from this call on no idle release can start; one
    /// already in flight is waited out by the same admission every other user
    /// goes through (`continueCountedLocalModelUse`) before the preload
    /// touches the engine. The use is handed back only once the hold has been
    /// ended AND the preload's load has returned, so ending a hold mid-load
    /// can never put an unload beside that load. `shutdown` ends every hold.
    ///
    /// The preload itself runs only while the hold is the sole local user;
    /// with a batch job (or any other user) mid-flight or queued it is
    /// skipped and the final pass loads on demand, and while it loads no
    /// other user is admitted, so a dictation start can never swap the model
    /// out between another user's load and its transcribe. The model is
    /// resolved again when the preload runs. See the comment at the check.
    ///
    /// Returns nil — and takes nothing — when there is nothing to preload or
    /// nothing to change: live retention (`retainsLocalModel`) already keeps
    /// the model warm and must behave exactly as before, the remote backend
    /// never touches the local engine, the service is shutting down, or the
    /// language has no installed model (the final pass would skip too).
    ///
    /// The caller must end every non-nil hold exactly once; a second end of
    /// the same hold is a no-op, so it cannot take another user's count.
    func beginLocalModelHold(language: String) -> LocalModelHold? {
        guard !cancellation.isStopped else { return nil }
        guard !retainsLocalModel, !remoteSettings.isActive else {
            serviceLog.log("""
                dictation hold: none for lang=\(language, privacy: .public) — \
                retains=\(self.retainsLocalModel) remote=\(self.remoteSettings.isActive)
                """)
            return nil
        }
        // The same resolution and install gate as the local branch of
        // `transcribeLiveSegments`, so the preload warms exactly the model the
        // final pass will ask for — and nothing when that pass would skip.
        guard let model = modelManager.model(for: language),
              modelManager.isInstalled(model) else {
            serviceLog.log("dictation hold: none — no installed model for lang=\(language, privacy: .public)")
            return nil
        }
        let observerTask: Task<Void, Never> = observerSetupTask
        let id = UUID()
        localModelUsers += 1
        activeModelHolds.insert(id)
        // No model name here: the preload resolves it again when it runs.
        serviceLog.log("dictation hold: taken for lang=\(language, privacy: .public)")
        // Weak, as in `prewarm`: a hold whose task has not run yet must not be
        // what keeps a released service alive. Once running, the task holds
        // the service until the hold ends, which `shutdown` guarantees.
        modelHoldTasks[id] = Task { [weak self, engine, cancellation] in
            // Bugbot #3: the preparation observer must be installed before
            // the first `loadIfNeeded` — see `init`.
            await observerTask.value
            guard let self else { return }
            await self.continueCountedLocalModelUse {
                // Admission may have waited out a release. Re-check before a
                // load that can take seconds: a hold ended in the meantime (a
                // cancelled or failed start), a shutdown, live retention
                // switched on (live mode loads on demand, as before) or the
                // remote backend selected all mean nobody needs this load.
                //
                // And preload only while this hold is the ONLY local user.
                // The engine keeps one context, and a user's `loadIfNeeded`
                // and `transcribe` are two engine calls: another model's load
                // queued between them swaps the context, so a batch job could
                // be transcribed by the dictation's model. That race predates
                // this hold — the dictation's own final pass can hit it — but
                // a preload must not add a second trigger. When anyone else
                // is mid-flight, the final pass loads on demand as before,
                // and the hold still keeps whatever is loaded from being
                // released when they finish. A queued job whose worker has
                // not counted itself yet is treated the same way (the
                // `queue`/`processingID` test `canReleaseLocalModel` uses):
                // it would load its own model straight after the preload.
                //
                // The check alone would leave a gap: a user counted just after
                // it could still get its load onto the engine's queue ahead of
                // the preload's, which the executor's priority order allows.
                // So `isDictationPreloading` is raised in the same turn as the
                // check and holds every newly counted user that will call the
                // local engine until the preload's load has returned.
                //
                // The model is resolved again here, as late as possible, so a
                // download that finished or a model changed in Settings while
                // admission waited is what gets warmed.
                let current = self.modelManager.model(for: language)
                    .flatMap { self.modelManager.isInstalled($0) ? $0 : nil }
                if let current, self.activeModelHolds.contains(id), !cancellation.isStopped,
                   !self.retainsLocalModel, !self.remoteSettings.isActive,
                   self.localModelUsers == 1, self.queue.isEmpty, self.processingID == nil {
                    let modelURL = self.modelManager.url(for: current)
                    let displayName = current.displayName
                    self.isDictationPreloading = true
                    do {
                        try await engine.loadIfNeeded(modelURL: modelURL, displayName: displayName)
                        serviceLog.log("dictation hold: preloaded \(displayName, privacy: .public)")
                    } catch {
                        // Best-effort, like prewarm: the final pass retries
                        // the load and reports a failure through its own path.
                        serviceLog.error("""
                            dictation hold: preload failed for \(displayName, privacy: .public) \
                            (the final pass will retry): \(error.localizedDescription, privacy: .public)
                            """)
                    }
                    self.isDictationPreloading = false
                    let admitted = self.preloadWaiters
                    self.preloadWaiters.removeAll()
                    admitted.forEach { $0.resume() }
                } else {
                    serviceLog.log("""
                        dictation hold: skipping the preload for lang=\(language, privacy: .public) \
                        (\(current?.displayName ?? "no installed model", privacy: .public)) — \
                        held=\(self.activeModelHolds.contains(id)) \
                        stopped=\(cancellation.isStopped) retains=\(self.retainsLocalModel) \
                        remote=\(self.remoteSettings.isActive) users=\(self.localModelUsers, privacy: .public) \
                        queued=\(self.queue.count, privacy: .public) processing=\(self.processingID != nil)
                        """)
                }
                await self.waitForModelHoldToEnd(id)
            }
            self.modelHoldTasks[id] = nil
        }
        return LocalModelHold(id: id)
    }

    /// End `hold`: the dictation's final pass has run, or it was cancelled,
    /// failed to start, or is being torn down. Once the hold's preload has
    /// returned, its use is handed back, which releases the model in
    /// batch-only mode if nothing else is using it.
    ///
    /// Idempotent: ending a hold that already ended does nothing. Returns the
    /// hold's task while it is still winding down, so a caller (tests) can
    /// await the release; nil once it has finished.
    @discardableResult
    func endLocalModelHold(_ hold: LocalModelHold) -> Task<Void, Never>? {
        if activeModelHolds.remove(hold.id) != nil {
            modelHoldWaiters.removeValue(forKey: hold.id)?.resume()
        }
        return modelHoldTasks[hold.id]
    }

    /// Park a hold's body until `endLocalModelHold` ends it. Returns at once
    /// for a hold that already ended — including one ended before its task
    /// first ran.
    private func waitForModelHoldToEnd(_ id: UUID) async {
        guard activeModelHolds.contains(id) else { return }
        await withCheckedContinuation { modelHoldWaiters[id] = $0 }
    }

    /// A hold has been ended but its task has not finished handing the model
    /// back yet. `waitForIdle` waits this out, as it waits out a release.
    private var isModelHoldWindingDown: Bool {
        modelHoldTasks.keys.contains { !activeModelHolds.contains($0) }
    }

    // MARK: - Public API

    /// IDs enqueued as a manual re-transcribe. Consumed by `process` to make
    /// the issue-#61 auto-drop gate an *explicit* first-transcription check
    /// rather than one inferred from an empty transcript — a recording that
    /// previously failed empty also has empty `fullText`, so inference alone
    /// could hard-delete it (plus its audio) on a deliberate retry.
    private var retranscriptionIDs: Set<UUID> = []

    /// Recordings whose first transcription was stopped because they were
    /// moved to the trash. It goes on if they come back.
    private var stoppedForTrash: Set<UUID> = []

    /// Enqueue a recording for transcription. Returns immediately.
    /// Calls don't overlap — the queue drains FIFO on a single background task.
    /// Idempotent: re-enqueuing the active or already-queued recording is a no-op.
    /// `isRetranscription` marks a deliberate re-run of an existing recording so
    /// the auto-drop gate never discards it (see `retranscriptionIDs`).
    func enqueue(_ recording: Recording, isRetranscription: Bool = false) {
        guard !cancellation.isStopped else {
            // Leave a trace: the row stays pending for the next launch's
            // recovery sweep, and without this line a "not transcribed until
            // I relaunched" report has nothing in the log to correlate.
            serviceLog.log("""
                queue: refused \(recording.id.uuidString.prefix(8), privacy: .public) \
                (\(recording.title, privacy: .private)) — service is shutting down
                """)
            return
        }
        // `processingID` covers the moment between the worker popping the job
        // and publishing `activeRecordingID`, which would otherwise let the
        // same recording be queued behind its own in-flight run. A run the
        // user is STOPPING is the one exception: it is unwinding, not
        // running, and a Transcribe click in that "Stopping…" window means
        // "run it again once it has". So it IS queued behind the in-flight
        // run — the worker pops it after `run()` has cleared that run's stop
        // flag. Refusing it silently, as this used to, left the row
        // `.pending` and unqueued until a second click.
        let inFlight = activeRecordingID == recording.id || processingID == recording.id
        if inFlight, stoppingRecordingID != recording.id { return }
        if queue.contains(where: { $0.id == recording.id }) { return }
        if isRetranscription { retranscriptionIDs.insert(recording.id) }
        queue.append(recording)
        publishPending()
        startWorkerIfNeeded()
        serviceLog.log("""
            queue: enqueued \(recording.id.uuidString.prefix(8), privacy: .public) \
            (\(recording.title, privacy: .private)), \
            queue depth: \(self.queue.count, privacy: .public)
            """)
    }

    /// Queued for or inside a transcription pass, or about to be, so the
    /// recording can't be processed again now.
    func isBusy(_ id: UUID) -> Bool {
        activeRecordingID == id || pendingIDs.contains(id) || preparingTranscriptIDs.contains(id)
            // An "End Conversation Here" audio cut is still running: a run
            // now would read the full audio and write the removed lines back
            // (#357). The store refuses it as well.
            || store.audioTrimPendingIDs.contains(id)
    }

    /// Makes the transcript, the summary and the name again, in `language` or
    /// the recording's own.
    ///
    /// Asks `isBusy` before the store changes: `enqueue` ignores a recording
    /// that is already in line, but its status and language would be
    /// overwritten. And it goes through the store, which hands back the live
    /// recording: the audio may have been compressed under a new name since
    /// the view that asks was drawn.
    func reprocess(_ id: UUID, in language: RecordingLanguage? = nil, withAI: Bool) {
        guard !isBusy(id),
              let prepared = store.prepareForReprocessing(id: id, language: language?.rawValue, withAI: withAI)
        else { return }
        enqueue(prepared, isRetranscription: true)
    }

    /// Wait until the worker has fully drained the queue and gone idle.
    /// Used by tests to assert post-conditions deterministically.
    ///
    /// The loop exits the instant the queue drains, so a healthy run
    /// returns in milliseconds; `timeout` only caps a stuck run. It was
    /// 30s, which under the heavy `build-and-test` runner's load was too
    /// short — the background transcribe Task could be starved past 30s,
    /// so `waitForIdle` returned WHILE STILL BUSY and the caller asserted
    /// on stale state (flaked
    /// `test_changing_recording_language_routes_to_other_model_on_reenqueue`
    /// et al.). 90s gives the scheduler ample slack without affecting the
    /// common case; genuine deadlocks are still bounded by the CI
    /// per-test execution-time allowance.
    func waitForIdle(timeout: TimeInterval = 90) async {
        let deadline = Date().addingTimeInterval(timeout)
        // `worker`/`isReleasingLocalModel` carry the tail the queue state
        // alone can't see: the worker has popped its last job but is still
        // writing the result or handing the model back. An ENDED dictation
        // hold is the same kind of tail; one still in force is not waited
        // for — it lasts as long as its dictation, not as long as any work.
        while Date() < deadline {
            if worker == nil,
               !isReleasingLocalModel,
               !isModelHoldWindingDown,
               activeRecordingID == nil,
               queue.isEmpty { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Number of recordings ahead of `recording` in the queue.
    /// `nil` if the recording is not pending.
    func queuePosition(of recording: Recording) -> Int? {
        queue.firstIndex(where: { $0.id == recording.id })
    }

    /// One-shot transcription of an array of mono Float32 samples (16kHz).
    /// Used by dictation. Bypasses the queue — the engine actor still
    /// serializes work internally so this just waits its turn.
    ///
    /// The model is chosen based on `language`: Hebrew goes to ivrit.ai,
    /// English (and anything else) goes to the OpenAI turbo. If the
    /// language-best model isn't installed yet (download still in flight),
    /// we fall back to whatever's selected so the user gets *some* transcript.
    ///
    /// `audioCtx` is forwarded to the engine — see
    /// `TranscribingEngine.transcribe` for semantics. Defaults to `0`
    /// (= whisper default 1500 ctx) because the dictation path is the
    /// historical caller of this method and dictation has NOT been
    /// validated against audio_ctx truncation. Callers that want the
    /// VAD-tuned formula must pass `nil` explicitly.
    func transcribeOnce(samples: [Float], language: String, audioCtx: Int32? = 0) async -> String {
        let segs = await transcribeOnceSegments(samples: samples, language: language, audioCtx: audioCtx)
        return segs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Same as `transcribeOnce`, but returns whisper's timed segments
    /// instead of a concatenated string. Used by `LiveTranscriber` so it
    /// can keep per-segment timing through the live loop (required for
    /// rendering one line per utterance and for matching speakers to
    /// segments by time).
    ///
    /// The speech chunks to transcribe for a batch pass, or nil to transcribe
    /// the whole recording as before: the setting is off for this language, the
    /// detector is missing, or it found no speech (#465).
    ///
    /// Detection takes seconds on a long recording, and the engine is shared
    /// with live transcription and dictation, which may have loaded their own
    /// model meanwhile. So the pass's model is loaded again before returning
    /// (a no-op when it is still the one resident).
    private func speechChunksIfEnabled(for samples: [Float],
                                       language: String,
                                       recordingID: UUID,
                                       model: WhisperModel?) async throws -> [SpeechSpan]? {
        guard speechChunking?.isEnabled(for: language) == true else { return nil }
        let chunks = await detectSpeechChunks(in: samples)
        if cancellation.contains(recordingID) { throw CancellationError() }
        if let model {
            try await engine.loadIfNeeded(modelURL: modelManager.url(for: model),
                                          displayName: model.displayName)
        }
        return chunks
    }

    private func detectSpeechChunks(in samples: [Float]) async -> [SpeechSpan]? {
        if !speechDetectorLoadAttempted {
            speechDetectorLoadAttempted = true
            speechDetector = makeSpeechDetector()
            if speechDetector == nil {
                serviceLog.error("speech chunking is on but the speech detector failed to load — transcribing the whole recording")
            }
        }
        guard let detector = speechDetector else { return nil }
        let started = ContinuousClock.now
        let chunks = await SpeechChunking.chunks(for: samples, detector: detector)
        let seconds = Double((ContinuousClock.now - started).components.seconds)
        let total = Double(samples.count) / Double(WhisperAudioFormat.sampleRate)
        if let chunks {
            let sent = chunks.reduce(0) { $0 + $1.end - $1.start }
            serviceLog.log("""
                speech chunking: \(chunks.count, privacy: .public) chunks, \
                \(Int(sent), privacy: .public)s of \(Int(total), privacy: .public)s to transcribe, \
                detection \(Int(seconds), privacy: .public)s
                """)
        } else {
            serviceLog.log("speech chunking: no speech found or detection failed — transcribing the whole recording")
        }
        return chunks
    }

    /// `audioCtx` is forwarded to the engine — see
    /// `TranscribingEngine.transcribe` for semantics. Callers MUST be
    /// explicit:
    ///   * `LiveTranscriber` (VAD-bounded short utterances) → `nil`.
    ///   * Dictation (full-press audio) → `0`.
    ///   * Batch worker → never goes through here (calls `engine.transcribe`
    ///     directly with `0`).
    /// There is no default — the wrong choice silently degrades transcription
    /// quality on one path or the other, so make every call site declare its
    /// intent.
    /// Proactively verify a remote transcription backend at recording start so
    /// a bad API key or unreachable endpoint surfaces IMMEDIATELY — as the
    /// global "Transcription error" alert — instead of silently emptying the
    /// live transcript for the whole recording and only erroring on the Stop
    /// batch pass. No-op for the on-device backend.
    ///
    /// Reuses `RemoteTranscriptionSettings.testConnection()` (a cheap
    /// `GET /models`), which also refreshes the Settings status pill, then
    /// mirrors a failure into `lastError`. Non-fatal: recording proceeds and
    /// audio is saved regardless — this only gets the user a fast, actionable
    /// error rather than a mystery blank pane.
    func probeRemoteBackendIfActive() async {
        guard !cancellation.isStopped, remoteSettings.isActive else { return }
        guard remoteSettings.isConfigured else {
            lastError = "Mila is set to transcribe on a server, but the server isn't set up. Add its address and key in Settings → Recording."
            return
        }
        await remoteSettings.testConnection()
        // Drop a superseded/cancelled probe: the caller cancels this task when
        // the recording stops or a newer recording starts, so a late, out-of-
        // order failure can't overwrite UI state for a recording the user has
        // already moved past.
        if cancellation.isStopped || Task.isCancelled { return }
        if case .failed(let message) = remoteSettings.testStatus {
            lastError = "Remote transcription server check failed: \(message) Your audio is still being recorded — fix the server's address or key in Settings → Recording, then re-transcribe."
        }
    }

    func transcribeOnceSegments(samples: [Float], language: String, audioCtx: Int32?) async -> [TranscriptSegment] {
        switch await transcribeLiveSegments(samples: samples, language: language, audioCtx: audioCtx) {
        case .transcribed(let segments):
            return segments
        case .skipped, .failed:
            return []
        case .connectionUnavailable(let message):
            // A one-shot caller (dictation) has nothing to retry with — the
            // audio it handed over is gone once this returns — so a lost
            // connection is still a failure the user has to hear about here.
            // Only `LiveTranscriber`, which keeps the audio and retries, goes
            // through `transcribeLiveSegments` directly and skips the alert.
            if lastError == nil {
                lastError = "Live transcription failed: \(message)"
            }
            return []
        }
    }

    /// What one live-path transcription attempt came to. See
    /// `transcribeLiveSegments`.
    enum LiveTranscriptionOutcome {
        /// The backend answered. Empty when it heard no speech. For the
        /// remote backend this is also proof that the server is reachable.
        case transcribed([TranscriptSegment])
        /// There was nothing to transcribe, or nobody wants the result: the
        /// service is shutting down, the call was cancelled, or the capture
        /// was silent. Not a gap in the transcript.
        case skipped
        /// Transcription SHOULD have happened and did not, and sending the
        /// same audio straight back would not help: the server refused the
        /// request (bad key, bad model, a non-retryable HTTP error), the
        /// backend is not configured, or the local model is missing / threw.
        /// Remote refusals are reported through `lastError`. The live
        /// transcriber records the audio as a gap so it can be retried at
        /// finalize (#355).
        case failed
        /// The remote server could not be REACHED, or said it is temporarily
        /// unavailable (`isTransientRemoteFailure`). Nothing is wrong with the
        /// audio or the configuration, and the same request should succeed
        /// once the server is back. NOT reported through `lastError`: a short
        /// Wi-Fi drop mid-meeting used to pop a blocking "Transcription error"
        /// alert while the recording carried on fine underneath it (#355).
        /// The associated value is the error's user-facing text.
        case connectionUnavailable(String)
    }

    /// Whether `error` means "try again shortly" rather than "this request is
    /// wrong".
    ///
    /// Two families:
    ///  * transport failures where no HTTP response came back at all — no
    ///    network, the connection dropped or timed out, the host could not be
    ///    resolved or connected to, the TLS handshake failed (a captive portal
    ///    or a network switch mid-handshake), cellular data not allowed;
    ///  * an answer that itself says "temporarily": 408, 502, 503, 504, and a
    ///    429 rate limit — but NOT OpenAI's `insufficient_quota` 429, which no
    ///    amount of waiting fixes.
    ///
    /// Everything else the server answered stays a hard, visible error: 401,
    /// 403, 404, 400, 500 (a self-hosted server's "Failed to decode audio",
    /// #147), an unparseable body, an empty result, a missing configuration.
    /// A mistyped host (`cannotFindHost`) is indistinguishable from DNS being
    /// down, so it counts as transient here; the record-start probe
    /// (`probeRemoteBackendIfActive`) is what reports a host that never
    /// resolves.
    nonisolated static func isTransientRemoteFailure(_ error: Error) -> Bool {
        if let remote = error as? RemoteWhisperEngine.RemoteError {
            guard case .http(let status, let body) = remote else { return false }
            switch status {
            case 408, 502, 503, 504:
                return true
            case 429:
                return !body.contains("insufficient_quota")
            default:
                return false
            }
        }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet,
             .networkConnectionLost,
             .timedOut,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .secureConnectionFailed,
             .cannotLoadFromNetwork,
             .resourceUnavailable,
             .dataNotAllowed,
             .internationalRoamingOff,
             .callIsActive:
            return true
        default:
            return false
        }
    }

    /// Per-request idle timeout for a short clip: twice the audio's length,
    /// at least 30 s, never more than the whole-recording hour. A live
    /// utterance (≤ ~30 s, padded to 5 s) gets 30–60 s instead of the hour a
    /// whole-recording upload needs — that hour is what let one stalled
    /// connection hold the live queue and Stop's drain (#355).
    nonisolated static func shortClipRequestTimeout(sampleCount: Int) -> TimeInterval {
        let seconds = Double(sampleCount) / Double(WhisperAudioFormat.sampleRate)
        return min(RemoteWhisperEngine.wholeRecordingTimeout, max(30, seconds * 2))
    }

    /// The live transcriber's entry point: the same routing as
    /// `transcribeOnceSegments`, but a remote connectivity failure comes back
    /// as `.connectionUnavailable` instead of an alert, so the caller can keep
    /// the audio and retry it once the connection is back (#355). Hard
    /// failures are surfaced through `lastError` exactly as before.
    func transcribeLiveSegments(samples: [Float], language: String, audioCtx: Int32?) async -> LiveTranscriptionOutcome {
        guard !cancellation.isStopped else { return .skipped }
        // Nothing was captured: don't hand it to any backend. The remote one
        // uploads a header-only file and gets back `HTTP 500: Failed to decode
        // audio.`, which the user reads as "the transcription server is down"
        // — a diagnosis they can neither confirm nor act on, when the real
        // problem is on this machine. Say what actually happened instead.
        // The local backend fails the same way, just more quietly. (issue #147)
        if AudioSignal.isSilent(samples) {
            serviceLog.error("transcribeOnceSegments: REFUSING to transcribe \(samples.count, privacy: .public) samples with no signal — capture produced nothing")
            if lastError == nil {
                lastError = Self.noAudioCapturedMessage
            }
            return .skipped
        }
        // Remote backend: route dictation/live utterances to the configured
        // endpoint too, so the user's "global backend" choice holds for every
        // path. Misconfiguration degrades to an empty result (same contract as
        // a missing local model) rather than throwing into the live loop.
        if remoteSettings.isActive {
            guard remoteSettings.isConfigured,
                  let config = remoteSettings.currentConfig(for: language) else {
                serviceLog.log("transcribeOnceSegments: SKIP — remote backend active but not configured")
                return .failed
            }
            do {
                // The clip's own config goes with the call: the engine also
                // serves batch passes, possibly in another language and so
                // to another model id (see `RemoteTranscribing`, #376).
                let segs = try await remoteEngine.transcribe(
                    samples: samples,
                    language: language,
                    config: config,
                    requestTimeout: Self.shortClipRequestTimeout(sampleCount: samples.count),
                    isCancelled: { [cancellation] in cancellation.isStopped })
                guard !cancellation.isStopped else { return .skipped }
                return .transcribed(segs)
            } catch {
                if cancellation.isStopped || error is CancellationError { return .skipped }
                // Log at .error: a remote failure (401/transport/server) repeats
                // on every utterance for the whole recording and silently empties
                // the live pane. Error level so it's visible in `log show`
                // WITHOUT --debug and stands out from the debug firehose.
                // `logMessage(for:)`, not `localizedDescription`: this is the
                // same "someone else's bytes are already inside the string"
                // shape as `LLMRunnerError.nonZeroExit` and
                // `SpeakerDiarizer.Error.diarizationFailed`, just over HTTP.
                // `RemoteWhisperEngine.RemoteError.http` embeds up to 200
                // characters of the endpoint's raw response body, and the
                // comment above says this line repeats on every utterance —
                // so a 401 wrote a fragment of the user's API key into the log
                // once per utterance, all recording long. The status code and
                // a byte count survive; `lastError` below keeps the full text
                // for the banner. (Issue #213, CWE-532.)
                serviceLog.error("""
                    transcribeOnceSegments(remote): FAILED \
                    transient=\(Self.isTransientRemoteFailure(error), privacy: .public) \
                    error=\(RemoteWhisperEngine.RemoteError.logMessage(for: error), privacy: .public)
                    """)
                // The server could not be reached, or is temporarily
                // unavailable — not a configuration problem. Hand it back to
                // the caller instead of the blocking alert: the live
                // transcriber keeps the audio and retries it, and shows a
                // non-blocking banner meanwhile (#355).
                if Self.isTransientRemoteFailure(error) {
                    return .connectionUnavailable(error.localizedDescription)
                }
                // Surface the failure instead of returning a silently-empty
                // result that's indistinguishable from "no speech". Set once
                // (only when nothing is already showing) so a per-utterance
                // failure loop doesn't churn the alert every few seconds — the
                // record-start probe (`probeRemoteBackendIfActive`) is the
                // primary, up-front surfacing; this is the mid-recording backstop.
                if lastError == nil {
                    lastError = "Live transcription failed: \(error.localizedDescription)"
                }
                return .failed
            }
        }
        let candidate = modelManager.model(for: language)
        guard let model = candidate,
              modelManager.isInstalled(model) else {
            serviceLog.log("transcribeOnceSegments: SKIP — model not installed for lang=\(language, privacy: .public) candidate=\(candidate?.name ?? "nil", privacy: .public) installed=\(self.modelManager.installed, privacy: .public)")
            return .failed
        }
        let modelURL = modelManager.url(for: model)
        let startedAt = Date()
        serviceLog.log("transcribeOnceSegments: loading model=\(model.name, privacy: .public) at \(modelURL.path, privacy: .public)")
        // One local user from the load through the transcribe. Without this
        // retain, an idle release kicked off by another caller could free the
        // context in the suspension between `loadIfNeeded` and `transcribe`.
        return await withLocalModelUse {
            // Bugbot #3: make sure the preparation observer is installed
            // before `loadIfNeeded` — see `init` for the race.
            await observerSetupTask.value
            guard !cancellation.isStopped else { return .skipped }
            do {
                try await engine.loadIfNeeded(modelURL: modelURL,
                                              displayName: model.displayName)
                guard !cancellation.isStopped else { return .skipped }
                let segs = try await engine.transcribe(samples: samples,
                                                       language: language,
                                                       audioCtx: audioCtx,
                                                       progress: nil,
                                                       isCancelled: { [cancellation] in cancellation.isStopped })
                guard !cancellation.isStopped else { return .skipped }
                serviceLog.log("transcribeOnceSegments: model=\(model.name, privacy: .public) lang=\(language, privacy: .public) samples=\(samples.count, privacy: .public) elapsed=\(Date().timeIntervalSince(startedAt), privacy: .public)s segs=\(segs.count, privacy: .public)")
                return .transcribed(segs)
            } catch {
                if cancellation.isStopped || error is CancellationError { return .skipped }
                serviceLog.error("transcribeOnceSegments: FAILED model=\(model.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                return .failed
            }
        }
    }


    // MARK: - Untranscribed spans (#355)

    /// What `transcribeSpans` came back with: the recovered segments, in
    /// absolute recording time, unlabelled and with trimmed text; and the
    /// spans that are still missing.
    struct SpanTranscription {
        var segments: [TranscriptSegment]
        var unresolved: [UntranscribedSpan]
        /// Whether the BACKEND failed for at least one span (unreachable or
        /// refused). False when every unresolved span was only unreadable
        /// audio — no server problem to report.
        var backendFailed = false
    }

    /// Transcribe ONLY `spans` of the audio at `audioURL` — the utterances the
    /// live path gave up on — through the same backend routing as the live
    /// path. Used at finalize (`LiveTranscriber.recoverUntranscribedAudio`)
    /// and by "Retry missing parts" (`retryUntranscribedSpans`); the
    /// whole-WAV batch pass would re-key every speaker and drop the user's
    /// names, and re-transcribe lines the user deleted.
    ///
    /// A span is resolved only when the backend actually ANSWERED for its
    /// audio — an empty answer for real audio is silence, and fine. A slice
    /// that cannot be read, reads empty or reads as digital silence is a
    /// mismatch between the span and the file, not proof there was nothing
    /// said, so it stays unresolved (and visible) rather than being dropped.
    ///
    /// The first span the server cannot be REACHED for ends the attempt:
    /// every remaining span is returned unresolved without its own upload, so
    /// an outage costs one request timeout, not one per span. A refusal is
    /// per span (a 500 on one slice says nothing about the next), so it keeps
    /// that span and moves on — otherwise "Retry missing parts" would hit the
    /// same bad span first, forever, and never reach the others.
    func transcribeSpans(_ spans: [UntranscribedSpan],
                         audioURL: URL,
                         language: String) async -> SpanTranscription {
        // One model retain for the WHOLE span batch. Each span is its own
        // local use (via `transcribeLiveSegments`), but without this outer
        // user a release could unload between spans — a reload per utterance
        // — and, worse, a gap where an idle release and the next span's load
        // could interleave. This outer use never calls the engine itself, and
        // on the remote backend nothing here does, so it does not wait out a
        // dictation preload (#434); a local span's own use in
        // `transcribeLiveSegments` waits at admission instead.
        return await withLocalModelUse(waitsForDictationPreload: false) {
            await transcribeSpansHoldingModel(spans, audioURL: audioURL, language: language)
        }
    }

    private func transcribeSpansHoldingModel(_ spans: [UntranscribedSpan],
                                             audioURL: URL,
                                             language: String) async -> SpanTranscription {
        var recovered: [TranscriptSegment] = []
        var unresolved: [UntranscribedSpan] = []
        var gaveUp = false
        var backendFailed = false
        for span in spans {
            if gaveUp || cancellation.isStopped || !span.isRetryable {
                unresolved.append(span)
                continue
            }
            let samples: [Float]
            do {
                samples = try AudioConvert.loadAsWhisperSamples(url: audioURL, from: span.start, to: span.end)
            } catch {
                let ns = error as NSError
                serviceLog.error("""
                    transcribeSpans: could not read span \(span.start, privacy: .public)–\(span.end, privacy: .public)s \
                    [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)]
                    """)
                // A file that isn't there (its drive is away) can come back,
                // so that span stays retryable.
                let isAway = !FileManager.default.fileExists(atPath: audioURL.path)
                unresolved.append(isAway ? span : UntranscribedSpan(start: span.start, end: span.end, unreadable: true))
                continue
            }
            // Nothing on disk for this span, or nothing audible in it. The
            // live path only ever records spans of audio it heard, so this is
            // the file and the span disagreeing — keep the gap visible rather
            // than declaring it resolved. Not sent: the silence guard in
            // `transcribeLiveSegments` would raise the "no audio was
            // captured" alert for what is a perfectly good recording.
            if samples.isEmpty || AudioSignal.isSilent(samples) {
                serviceLog.error("""
                    transcribeSpans: span \(span.start, privacy: .public)–\(span.end, privacy: .public)s \
                    read \(samples.count, privacy: .public) samples with no signal — kept as missing
                    """)
                // Permanent: re-reading the same file gives the same answer,
                // so it stays visible but is never retried.
                unresolved.append(UntranscribedSpan(start: span.start, end: span.end, unreadable: true))
                continue
            }
            let duration = Double(samples.count) / Double(WhisperAudioFormat.sampleRate)
            let outcome = await transcribeLiveSegments(
                samples: LiveTranscriber.paddedUtterance(samples),
                language: language, audioCtx: nil)
            switch outcome {
            case .transcribed(let segs):
                for seg in segs {
                    let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Same rules as the live VAD path: drop text hallucinated
                    // into the padding, clamp the end to the real audio.
                    guard !text.isEmpty, seg.start < duration else { continue }
                    recovered.append(TranscriptSegment(start: span.start + seg.start,
                                                       end: span.start + min(seg.end, duration),
                                                       text: text))
                }
            case .skipped:
                unresolved.append(span)
            case .failed:
                unresolved.append(span)
                backendFailed = true
            case .connectionUnavailable:
                unresolved.append(span)
                backendFailed = true
                gaveUp = true
            }
        }
        serviceLog.log("""
            transcribeSpans: \(spans.count, privacy: .public) spans → \
            \(recovered.count, privacy: .public) segments, \(unresolved.count, privacy: .public) still missing \
            gaveUp=\(gaveUp, privacy: .public)
            """)
        return SpanTranscription(segments: recovered, unresolved: unresolved,
                                 backendFailed: backendFailed)
    }

    /// `incoming` merged into `existing` by start time. Ties keep `existing`
    /// first, so the result is deterministic.
    nonisolated static func insertedInTimeOrder<T>(_ incoming: [T],
                                                   into existing: [T],
                                                   start: (T) -> Double) -> [T] {
        guard !incoming.isEmpty else { return existing }
        return (existing + incoming).enumerated()
            .sorted { (start($0.element), $0.offset) < (start($1.element), $1.offset) }
            .map(\.element)
    }

    /// Recordings whose "Retry missing parts" is running. Changes only on a
    /// user action, so it is safe on this App-level object.
    @Published private(set) var spanRetryIDs: Set<UUID> = []

    /// "Retry missing parts": transcribe the recording's `untranscribedSpans`
    /// from its audio and insert what comes back into the transcript in time
    /// order, keeping every existing line, speaker label and name. Spans that
    /// still fail stay on the row. Does nothing while a full pass for the
    /// recording is queued or running — that pass replaces the transcript
    /// (and clears the spans) anyway.
    func retryUntranscribedSpans(of recordingID: UUID) async {
        guard !spanRetryIDs.contains(recordingID),
              !isQueuedOrActive(recordingID),
              let row = store.recordings.first(where: { $0.id == recordingID }),
              let spans = row.untranscribedSpans, spans.contains(where: \.isRetryable) else { return }
        spanRetryIDs.insert(recordingID)
        defer { spanRetryIDs.remove(recordingID) }
        let audioURL = store.audioURL(for: row)
        let result = await transcribeSpans(spans,
                                           audioURL: audioURL,
                                           language: row.transcriptLanguage)
        // Re-read: the user kept working while the uploads ran. Apply only if
        // the row still has the same gaps — a full pass that ran meanwhile
        // already replaced the whole transcript.
        guard var live = store.recordings.first(where: { $0.id == recordingID }),
              live.untranscribedSpans == spans,
              !isQueuedOrActive(recordingID) else { return }
        let recovered = result.segments
        if !recovered.isEmpty {
            live.segments = Self.insertedInTimeOrder(recovered, into: live.segments) { $0.start }
            live.fullText = live.segments
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        live.untranscribedSpans = result.unresolved.isEmpty ? nil : result.unresolved
        store.update(live)
        if !recovered.isEmpty, !live.isTrashed {
            TranscriptExporter.writeSRT(for: live, in: store.recordingsDirectory)
        }
        // A user-initiated retry that recovered nothing because of the SERVER
        // must say so. Unreadable audio is not a server problem: it is now
        // marked on the span and shown in the note instead.
        if result.backendFailed, recovered.isEmpty, lastError == nil {
            lastError = "Couldn't transcribe the missing parts — the transcription server is still unreachable or refused them. They're kept on the recording; try again later."
        } else if recovered.isEmpty, lastError == nil,
                  !FileManager.default.fileExists(atPath: audioURL.path) {
            lastError = "Couldn't transcribe the missing parts — the recording's audio file isn't available. If it's on an external drive, reconnect it and try again."
        }
    }

    // MARK: - Speaker finalization marker (issue #211)

    /// Whether the offline speaker pipeline is enabled AND ready to run.
    ///
    /// A read-only passthrough to `DiarizationSettings.isConfigured`, which
    /// this service already owns privately. Exposed so
    /// `QuickActionsController.finalizeTail` can decide whether the offline
    /// pass is going to happen *before* it spawns the tail — without the
    /// controller growing a second reference to the same settings object,
    /// and without anything downstream having to guess. Users with
    /// diarization off never publish a marker, so nothing waits for them.
    var isDiarizationConfigured: Bool { diarizationSettings.isConfigured }

    /// Publish "the speaker labels for `recordingID` are not final yet".
    ///
    /// Called by `QuickActionsController.finalizeTail` before it spawns the
    /// detached tail, so there is no instant in which the row reads
    /// `.completed` with no marker while the offline pass is still to come.
    func beginSpeakerFinalization(_ recordingID: UUID) {
        speakerFinalizationPendingIDs.insert(recordingID)
    }

    /// Release the marker. Idempotent: the tail clears it the moment the
    /// labels (and the `.srt` that carries them) are written, and again from
    /// its `defer`, so a cancelled or failed tail cannot strand a send.
    func endSpeakerFinalization(_ recordingID: UUID) {
        speakerFinalizationPendingIDs.remove(recordingID)
    }

    func beginPreparingTranscript(_ recordingID: UUID) {
        preparingTranscriptIDs.insert(recordingID)
    }

    func endPreparingTranscript(_ recordingID: UUID) {
        guard preparingTranscriptIDs.contains(recordingID) else { return }
        preparingTranscriptIDs.remove(recordingID)
    }

    /// True while the recording still holds the live transcript that Stop is
    /// about to replace. It can miss the last words and the speaker names, so
    /// it is not shown, exported or sent.
    func hasUnfinishedTranscript(_ recording: Recording) -> Bool {
        recording.status == .running && preparingTranscriptIDs.contains(recording.id)
    }

    /// True while `recordingID`'s speaker labels may still be re-keyed by the
    /// offline pass. Callers that feed a transcript to an LLM wait on this.
    func isAwaitingSpeakerFinalization(_ recordingID: UUID) -> Bool {
        speakerFinalizationPendingIDs.contains(recordingID)
    }

    /// Re-run the OFFLINE speaker diarizer on an already-transcribed
    /// recording's WAV and return its segments with refreshed speaker
    /// labels — WITHOUT re-running whisper. Used by the live/authoritative
    /// stop path (meeting mode) to replace the online diarizer's
    /// over-segmented labels with the offline pipeline's global clustering,
    /// which produces far cleaner speaker counts.
    ///
    /// Returns nil (so the caller keeps the existing live speakers) when
    /// diarization isn't configured, there are no segments, the offline pass
    /// yields no turns, or it throws. The whole pass runs off-main inside
    /// `SpeakerDiarizer.diarize`.
    ///
    /// Pass `recordingID` so the UI can show an accurate "Identifying
    /// speakers…" status (via `diarizingRecordingID`) for exactly the
    /// recording being re-diarized — the transcript text is already final
    /// here, so calling this "Transcribing" would mislead.
    ///
    /// `timeout` bounds the pass, in seconds; past it the live speakers are
    /// kept, as for any other failure.
    func rediarizeSegments(wavURL: URL, segments: [TranscriptSegment], recordingID: UUID? = nil,
                           timeout: TimeInterval? = nil) async -> [TranscriptSegment]? {
        guard !cancellation.isStopped, diarizationSettings.isConfigured, !segments.isEmpty else { return nil }
        diarizingRecordingID = recordingID
        defer { diarizingRecordingID = nil }
        do {
            let turns = try await SpeakerDiarizer.diarize(wavURL: wavURL,
                                                          pythonPath: diarizationSettings.pythonPath,
                                                          timeout: timeout)
            guard !cancellation.isStopped, !turns.isEmpty else { return nil }
            var enriched = segments
            for i in enriched.indices {
                enriched[i].speaker = SpeakerDiarizer.assignSpeaker(
                    segmentStart: enriched[i].start,
                    segmentEnd: enriched[i].end,
                    turns: turns)
            }
            let normalized = Self.normalizeSpeakerLabels(in: enriched)
            let distinct = Set(normalized.compactMap(\.speaker)).count
            serviceLog.log("rediarizeSegments: offline pass labeled \(normalized.count, privacy: .public) segments with \(distinct, privacy: .public) speakers (was \(Set(segments.compactMap(\.speaker)).count, privacy: .public) live)")
            return normalized
        } catch {
            // Same subprocess-output leak as the batch diarization path:
            // `SpeakerDiarizer.Error.diarizationFailed` carries the Python
            // stderr, which prints the title-derived WAV path. (Issue #213.)
            serviceLog.log("""
                rediarizeSegments: failed (keeping live speakers): \
                \(SpeakerDiarizer.Error.logMessage(for: error), privacy: .public)
                """)
            return nil
        }
    }

    /// Free engine resources synchronously. Called from the AppDelegate at
    /// shutdown so the ggml-metal device tear-down happens before libc++
    /// global destructors run (which is what triggered SIGABRT on quit).
    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        // Close admission before yielding. Keep persisted pending/running rows
        // and audio intact so the existing launch recovery sweep can retry them.
        cancellation.stopAll()
        worker?.cancel() // also cancels the structured diarization subprocess
        queue.removeAll()
        retranscriptionIDs.removeAll()
        publishPending()
        isPreparingModel = false
        preparationStatus = nil
        let warming = Array(prewarmTasks.values)
        warming.forEach { $0.cancel() }
        // End every dictation hold, whoever owns it: a parked hold would
        // otherwise never finish, and the drain below waits for each one.
        // Its owner's own end later is a no-op. A hold whose task has not
        // started yet skips its preload (`activeModelHolds` is checked first).
        // Users parked behind a preload still loading (at admission, or a
        // local batch job at the top of `process`) are let in when its load
        // returns, and then see the stop and skip.
        let holding = Array(modelHoldTasks.values)
        for id in activeModelHolds {
            modelHoldWaiters.removeValue(forKey: id)?.resume()
        }
        activeModelHolds.removeAll()
        let task = Task { [remoteEngine, engine] in
            await remoteEngine.shutdown()
            // Drain already-started prewarms and dictation preloads before
            // freeing local resources; otherwise a late model load could
            // recreate them after teardown.
            for warm in warming { await warm.value }
            for hold in holding { await hold.value }
            await engine.shutdown()
        }
        shutdownTask = task
        await task.value
    }

    /// Abandon the transcription of `recordingID`. If it's still in the queue
    /// it's dropped; if it's the active job, the engine's abort_callback
    /// trips on the next poll and `whisper_full` unwinds in ~100ms instead
    /// of running to the end (and the diarization subprocess is terminated —
    /// see `withPolledCancellation`). Idempotent — repeated calls are a no-op.
    ///
    /// An id that is neither queued nor active is flagged ahead of time, so a
    /// run enqueued after the cancel — the save dialog's Discard can land
    /// while `stopRecording` is still finalizing — is skipped. A QUEUED id is
    /// not flagged: dropping it is the whole cancel, and a flag nothing
    /// consumes would silently swallow the recording's next Transcribe (e.g.
    /// after restoring it from Recently Deleted).
    ///
    /// We do NOT delete the recording from the store here. The caller (the
    /// rename-sheet's Cancel button) is the one that decides whether to
    /// discard the audio or keep it — keeping that policy out of the service
    /// means the service stays composable for other potential cancel paths.
    func cancel(recordingID: UUID) {
        if queue.contains(where: { $0.id == recordingID }) {
            queue.removeAll { $0.id == recordingID }
            retranscriptionIDs.remove(recordingID)
            publishPending()
            return
        }
        cancellation.insert(recordingID)
    }

    /// Stop every run for recordings deleted for good, dropped from the
    /// queue or aborted mid-pass, as the Queue's Remove does, so whisper and
    /// the diarizer don't go on working on audio that is gone. Called for
    /// every `RecordingStore.permanentlyDeleted` (see `init`); a caller that
    /// cancels first (Remove, the save dialog's Discard) makes this a no-op.
    ///
    /// Unlike `cancel(recordingID:)`, an id with nothing queued or running is
    /// left alone rather than flagged ahead of time: nothing would consume
    /// the flag, and a `.milashare` re-import brings the same id back
    /// (`RecordingStore.upsertImported`), whose first Transcribe it would
    /// swallow.
    func cancelRuns(forDeleting ids: some Sequence<UUID>) {
        for id in ids where isQueuedOrActive(id) {
            cancel(recordingID: id)
        }
    }

    /// "Stop Transcribing": the user wants this recording's transcription
    /// off the CPU now and will start it again later. Stops the run — drops
    /// it from the queue, or aborts it mid-pass, diarization subprocess
    /// included — and parks the recording via
    /// `RecordingStore.markTranscriptionDeferred`, which keeps it in the
    /// library. Starting it again is the ordinary Transcribe action
    /// (`prepareForRetranscription` + `enqueue`).
    ///
    /// Returns false, and changes nothing, when the recording is neither
    /// queued nor being processed. Two reasons that matters:
    ///  * Unlike `cancel`, this never flags an id ahead of time. A flag with
    ///    no run to consume it outlives the click and silently swallows the
    ///    user's NEXT Transcribe (`process` skips a flagged id) — fatal for an
    ///    action whose whole point is "transcribe it later".
    ///  * A row that is `.pending` but not yet enqueued is still being
    ///    finalized (`QuickActionsController.stopRecording` enqueues it at the
    ///    end), and that finalize would overwrite a deferral written now. The
    ///    UI only offers Stop while `isQueuedOrActive` is true.
    @discardableResult
    func deferTranscription(of recordingID: UUID) -> Bool {
        guard !stopRuns(of: [recordingID]).isEmpty else { return false }
        store.markTranscriptionDeferred(recordingID)
        return true
    }

    /// Returns the ones that were in line or running.
    private func stopRuns(of ids: [UUID]) -> [UUID] {
        let wanted = Set(ids)
        // Never started: dropping it from the queue is the whole stop.
        var stopped = Set(queue.map(\.id)).intersection(wanted)
        if !stopped.isEmpty {
            queue.removeAll { stopped.contains($0.id) }
            retranscriptionIDs.subtract(stopped)
            publishPending()
        }
        if let id = processingID, wanted.contains(id), !stopped.contains(id) {
            // Mid-pass. whisper polls the flag through its abort callback and
            // the diarization step polls it through `withPolledCancellation`;
            // `process` then unwinds without writing a status, and `run()`
            // clears the flag once it has.
            cancellation.insert(id)
            stoppingRecordingID = id
            stopped.insert(id)
        }
        for id in stopped {
            serviceLog.log("deferred \(id.uuidString.prefix(8), privacy: .public) — stopped by the user to transcribe later")
        }
        return Array(stopped)
    }

    /// Moving a recording to the trash stops its transcription as "Later"
    /// does, so nothing is worked on that the user threw away and the
    /// recording is usable when it is restored.
    private func stopForTrash(_ ids: [UUID]) {
        let stopped = stopRuns(of: ids)
        noteStoppedForTrash(store.markTranscriptionsDeferred(stopped, savesNow: false))
    }

    /// `settled` are the rows the trash settled. One the user had put off is
    /// not among them, even while its run is still stopping.
    private func noteStoppedForTrash(_ settled: [UUID]) {
        let settled = Set(settled)
        // Processing a recording again was undone, and stays so.
        stoppedForTrash.formUnion(store.recordings.filter { settled.contains($0.id) && $0.isTranscriptionDeferred }.map(\.id))
    }

    /// Undo, or Restore: a recording that was still waiting for its transcript
    /// goes back in line.
    private func goOnAfterTrash(_ ids: [UUID]) {
        let stopped = stoppedForTrash.intersection(ids)
        guard !stopped.isEmpty else { return }
        stoppedForTrash.subtract(stopped)
        let waiting = store.recordings.filter {
            stopped.contains($0.id) && $0.isTranscriptionDeferred && (!isBusy($0.id) || stoppingRecordingID == $0.id)
        }
        for prepared in store.prepareForRetranscription(ids: waiting.map(\.id)) {
            enqueue(prepared, isRetranscription: true)
        }
    }

    /// Whether the recording is in the queue or being transcribed right now,
    /// and not already stopping — i.e. whether Stop Transcribing has anything
    /// left to do. The UI keys that control on this rather than on the row's
    /// status: a `.pending` row that is still being finalized has no run yet.
    ///
    /// `processingID` counts as active: between the worker popping a job and
    /// `activeRecordingID` being published, `deferTranscription` already
    /// finds the run, so the control is offered there too. A row that is
    /// queued AGAIN while its previous run is still stopping (Transcribe clicked during
    /// "Stopping…", see `enqueue`) is simply queued: the new run is what the
    /// control would stop.
    func isQueuedOrActive(_ recordingID: UUID) -> Bool {
        if pendingIDs.contains(recordingID) { return true }
        return (activeRecordingID == recordingID || processingID == recordingID)
            && stoppingRecordingID != recordingID
    }

    // MARK: - Worker

    private func startWorkerIfNeeded() {
        guard !cancellation.isStopped, worker == nil else { return }
        worker = Task { [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        while !cancellation.isStopped, !Task.isCancelled, let next = popNext() {
            processingID = next.id
            // Hold the local model for the whole job (load + transcribe +
            // diarization). Ending it is what may release an idle model, and
            // the queue check inside `canReleaseLocalModel` keeps a queued
            // next job from paying a reload. A dictation preload is waited out
            // at the top of `process`, by a local job only: a job sent to the
            // remote backend must not sit behind a local load it never uses.
            await withLocalModelUse(waitsForDictationPreload: false) {
                await process(next)
            }
            processingID = nil
            if stoppingRecordingID == next.id { stoppingRecordingID = nil }
            // A stop that landed during this run belongs to this run, and the
            // run is over. Most exits already consumed it; this catches the
            // rest, so a flag can never outlive its run and swallow the
            // recording's next Transcribe.
            cancellation.remove(next.id)
        }
        // The queue is drained and no job owns the engine. Hand a batch-only
        // session's weights back now; with live retention on this is a no-op.
        // `worker` clears first so an enqueue that lands during the unload
        // starts a fresh worker, which joins the release barrier before loading.
        worker = nil
        await releaseLocalModelIfIdle()
    }

    private func popNext() -> Recording? {
        guard !queue.isEmpty else { return nil }
        let next = queue.removeFirst()
        publishPending()
        return next
    }

    private func publishPending() {
        pendingIDs = queue.map(\.id)
    }

    /// Decode `recording`'s audio off the main actor. The file can be renamed
    /// while the load waits to run, so a missing one is looked up again, once.
    private func loadAudio(of recording: Recording,
                           isCancelled: @escaping @Sendable () -> Bool) async throws
        -> (samples: [Float], peak: Float, url: URL) {
        var url = store.audioURL(for: recording)
        var audio: (samples: [Float], peak: Float)
        do {
            audio = try await loadRecordingAudio(url, isCancelled)
        } catch {
            guard !(error is CancellationError),
                  let current = movedAudioURL(of: recording.id, from: url) else { throw error }
            url = current
            audio = try await loadRecordingAudio(url, isCancelled)
        }
        TalkRange.silence(recording.visuals?.talks ?? [], in: &audio.samples)
        return (audio.samples, audio.peak, url)
    }

    /// Where the recording's audio is now, if it is no longer at `url`.
    private func movedAudioURL(of id: UUID, from url: URL) -> URL? {
        guard !FileManager.default.fileExists(atPath: url.path),
              let live = store.recordings.first(where: { $0.id == id }) else { return nil }
        let current = store.audioURL(for: live)
        return current == url ? nil : current
    }

    private func process(_ recording: Recording) async {
        // Admission let this job past a dictation preload because it might go
        // to the remote backend (see `run`). A local one waits it out here,
        // before its snapshot and its `.running` flip, so the row reads
        // queued meanwhile and a Stop in that wait is caught just below
        // (#434). Nothing suspends between this check and the backend choice
        // further down, so the job that skips the wait is the job that goes
        // remote; and being counted keeps a new preload from starting after it.
        if !remoteSettings.isActive {
            await waitForDictationPreload()
        }
        guard !cancellation.isStopped else { return }
        // The user may have hit Cancel between enqueue and now. Don't spin up
        // the model just to throw the result away.
        if cancellation.contains(recording.id) {
            serviceLog.log("""
                skipped \(recording.id.uuidString.prefix(8), privacy: .public) \
                (\(recording.title, privacy: .private)): cancelled before processing
                """)
            cancellation.remove(recording.id)
            return
        }

        // Re-fetch from the store BEFORE resolving backend/model/audio so every
        // downstream choice uses the same live recording snapshot. The enqueued
        // `recording` can be stale: a re-transcribe-in-other-language switches
        // the store's `language` (via `prepareForRetranscription`) after the
        // snapshot was captured, and the previous pass's compression may have
        // renamed the audio. Picking the model from the stale `recording.language`
        // while transcribing with `working.language` (below) could load/persist
        // the wrong model for the language actually transcribed.
        // (The recording may also have been edited or soft-deleted in the gap.)
        //
        // NOTE: this snapshot goes stale again the moment the pass starts — the
        // user keeps editing the row while we transcribe. From here on it is a
        // local scratch buffer for the pass's own output and is NEVER written
        // back to the store as-is; every write goes through `mergePassResult`,
        // which re-reads the live row and applies just the pass-owned fields.
        var working = store.recordings.first(where: { $0.id == recording.id }) ?? recording
        // Whether this is the recording's FIRST transcription — the only case
        // the issue-#61 auto-drop gate may discard a recording. A manual
        // re-transcribe must NEVER be dropped even if it comes back empty
        // (that would delete an existing recording + its audio). Use the
        // explicit `enqueue(isRetranscription:)` flag (consumed here), AND
        // require an empty prior `fullText`, so neither a UI retry of a
        // previously-failed-empty recording nor a recovered re-run is dropped.
        // Captured before `fullText` is overwritten below. See issue #61 review.
        let wasRetranscribeEnqueue = retranscriptionIDs.remove(recording.id) != nil
        let isFirstTranscription = !wasRetranscribeEnqueue
            && working.fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if working.isTrashed {
            serviceLog.log("""
                skipped \(working.id.uuidString.prefix(8), privacy: .public) \
                (\(working.title, privacy: .private)): deleted before processing
                """)
            // Trashed before it was in line, while Stop was still saving it.
            noteStoppedForTrash(store.markTranscriptionsDeferred([working.id]))
            return
        }

        // Resolve the backend up front. Remote skips the local-model gate
        // entirely (a remote-only user may never have downloaded a `.bin`);
        // local keeps the existing "is the model installed yet?" guards.
        let useRemote = remoteSettings.isActive
        // One read for the pass: it decides both whether pyannote runs below
        // and what the remote engine does with a diarizing model's labels
        // (`offlineDiarization`), and those two must agree.
        let shouldDiarize = diarizationSettings.isConfigured
        let localModel: WhisperModel?
        let modelDisplayName: String
        // The config this pass's remote requests go out with, handed to the
        // engine with the call (see `RemoteTranscribing`, #376).
        let remoteConfig: RemoteTranscriptionConfig?
        if useRemote {
            // Language-routed: a server whose primary model is Hebrew-only (the
            // ivrit.ai finetune) needs the English model id for English audio,
            // or the transcript comes back with Hebrew words spliced in.
            guard remoteSettings.isConfigured,
                  var config = remoteSettings.currentConfig(for: working.language) else {
                let reason = "Mila is set to transcribe on a server, but the server isn't set up. Add its address and key in Settings → Recording."
                lastError = reason
                markFailed(recording, reason: reason)
                return
            }
            // What the engine does with a diarizing model's labels when a
            // long recording goes out in pieces depends on whether pyannote
            // will label it below (#376).
            config.offlineDiarization = shouldDiarize
            remoteConfig = config
            localModel = nil
            // Label from the captured config, not remoteSettings — a Settings
            // edit mid-run must not change what's persisted to this
            // recording's modelName.
            modelDisplayName = "Remote · \(config.model)"
        } else {
            guard let model = modelManager.model(for: working.language) else {
                lastError = "No model selected."
                markFailed(recording, reason: "The speech model isn't on this Mac. Download it in Settings → Recording, under Advanced.")
                return
            }
            guard modelManager.isInstalled(model) else {
                // "Still downloading" is only true while the model is on its
                // way in. Once deletion sticks (#263), a model the user
                // deleted is never coming back on its own, so that message
                // would promise a wait that never ends and would hide the one
                // recovery there is (#264).
                let declined = modelManager.isDeclined(model)
                let reason = declined
                    ? "\(model.displayName) was deleted. Download it again in Settings → Recording, under Advanced."
                    : "Whisper model is still downloading. Try again once it's ready."
                lastError = reason
                serviceLog.log("skipped: model \(model.name, privacy: .public) not installed yet (declined=\(declined, privacy: .public))")
                markFailed(recording, reason: reason)
                return
            }
            localModel = model
            remoteConfig = nil
            modelDisplayName = model.displayName
        }
        let localEngine = engine
        let passRemoteEngine = remoteEngine

        // Snapshot pre-run summary state so the completion hook can tell
        // the summarizer "this was a re-transcription, force-regenerate."
        // We intentionally do NOT clear `summary` here — leaving the old
        // value visible during the re-run is less jarring than blanking
        // it for the ~30-60s the model takes; the post-completion
        // regenerate path replaces it atomically when the new transcript
        // is in hand. See PR body for the UX rationale.
        let hadSummaryBeforeRun = !(working.summary ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty

        // Flip the LIVE row to `.running` rather than writing the whole snapshot
        // back. See `mergePassResult`.
        // (`working` is deliberately NOT re-seeded from the result: the pass must
        // keep transcribing the `language` it just resolved a model for.)
        // A stop that arrived before this point must win: once
        // the row reads `.running`, nothing would ever move it again (the
        // cancelled pass writes no status by design). Checked right before
        // the write, with no suspension in between, so it can't be missed.
        if cancellation.contains(recording.id) {
            serviceLog.log("""
                skipped \(recording.id.uuidString.prefix(8), privacy: .public) \
                (\(working.title, privacy: .private)): cancelled while preparing
                """)
            cancellation.remove(recording.id)
            return
        }
        working.status = .running
        working.modelName = modelDisplayName
        mergePassResult(id: recording.id) {
            $0.status = working.status
            $0.modelName = working.modelName
            // A pass is starting, so an earlier "stopped, transcribe later"
            // — or an earlier failure's reason (#376) — no longer describes
            // this row.
            $0.transcriptionDeferredAt = nil
            $0.transcriptionFailureReason = nil
        }

        let recordingID = recording.id
        activeRecordingID = recordingID
        progress = 0

        defer {
            // Only clear UI state if it still belongs to *us*. Defensive — with
            // a serial queue there's no overlap, but we want to be safe in
            // case a future change reintroduces it.
            if activeRecordingID == recordingID {
                activeRecordingID = nil
                progress = 0
            }
        }

        serviceLog.log("""
            begin \(recordingID.uuidString.prefix(8), privacy: .public) \
            (\(working.title, privacy: .private))
            """)

        // Bugbot #3: make sure the preparation observer is installed
        // before `loadIfNeeded` — see `init` for the race.
        await observerSetupTask.value
        guard !cancellation.isStopped else { return }

        // Polled between audio chunks while loading, and by whisper.cpp's
        // abort_callback between every compute step. Reads against the
        // lock-protected flag set so the cross-thread access is sound.
        let isCancelled: @Sendable () -> Bool = { [cancellation] in
            cancellation.contains(recordingID)
        }

        do {
            // Resolve the audio URL from the freshly re-fetched `working`
            // record, NOT the stale `recording` snapshot captured at enqueue
            // time. A re-run ("Re-process in …") enqueues
            // a snapshot still pointing at the original `.wav`, but the previous
            // pass's background compression may have since renamed that file to
            // `.m4a` and deleted the `.wav`. Reading the stale `.wav` path would
            // then throw "file not found", failing the re-transcribe and leaving
            // the old transcript in place. `working` always reflects the current
            // on-disk name. (Paired with the compress/re-transcribe guard in
            // `RecordingStore.compressRecordingAudio`.)
            let (samples, peak, loadedURL) = try await loadAudio(of: working, isCancelled: isCancelled)
            // The load suspends, so the user has had time to act. A stop must
            // not go on to load the model, nor reach the too-short branch
            // below, which writes `.failed` and can auto-drop the recording
            // outright. A recording deleted meanwhile is left deleted.
            guard !cancellation.isStopped else { return }
            if cancellation.contains(recordingID) { throw CancellationError() }
            guard store.recordings.contains(where: { $0.id == recordingID }) else { return }
            let durationSeconds = Double(samples.count) / Double(WhisperAudioFormat.sampleRate)
            // The audio FILENAME is title-derived (`freshAudioURL`), so it is
            // `.private`; the sample count, duration and peak are the numbers
            // that make a silent-capture report diagnosable and stay public.
            serviceLog.log("""
                loaded \(samples.count, privacy: .public) samples \
                (\(String(format: "%.2f", durationSeconds), privacy: .public)s, \
                peak=\(String(format: "%.4f", peak), privacy: .public)) \
                for \(recordingID.uuidString.prefix(8), privacy: .public) \
                from \(loadedURL.lastPathComponent, privacy: .private)
                """)

            // Reject essentially-silent / extremely-short audio BEFORE handing
            // it to Whisper. Otherwise the auto-gain step would amplify mic
            // noise to clipping levels and Whisper would hallucinate a
            // confident-looking transcript — that's the "every empty
            // recording got the same Hebrew test phrase" bug.
            if durationSeconds < Self.minimumAudioDurationSeconds || peak < Self.minimumAudioPeak {
                // Exact digital silence is not "too quiet": the microphone
                // sent nothing at all — almost always a MacBook recorded with
                // its lid closed (#451) — and the reason should say so.
                let rowReason = Self.unusableAudioFailureReason(
                    durationSeconds: durationSeconds, peak: peak, source: working.source)
                // Silently mark the recording failed instead of popping a
                // modal alert. Queue-driven transcription runs in the
                // background (post-record, crash recovery on launch,
                // re-transcribe button) — at none of those moments does
                // the user want a popup interrupting them. The .failed
                // status in the list is enough self-serve signal; the
                // detail view shows "No transcript yet" + a Transcribe
                // button if the user wants to retry on a noisier mic.
                serviceLog.log("""
                    rejecting \(recordingID.uuidString.prefix(8), privacy: .public) \
                    (\(working.title, privacy: .private)) — too short or too quiet \
                    to be real speech
                    """)
                // The exception to "silently": a re-run of a recording that
                // already has a transcript must not swap it for nothing. It is
                // undone as a failed re-run is undone, and reported the same
                // way — through `lastError`, as the catch below reports a
                // re-run that threw — since the user asked for it and would
                // otherwise see an unchanged transcript with no explanation.
                if settleUnusableRerun(
                    id: recordingID,
                    alert: rowReason == Recording.silentAudioFailureReason
                        ? "Re-process skipped: the recording is completely silent. The earlier transcript was kept."
                        : "Re-process skipped: the audio is too short or too quiet to transcribe. The earlier transcript was kept.",
                    rowReason: rowReason
                ) { return }
                working.status = .failed
                working.fullText = ""
                working.segments = []
                // Auto-drop accidental short+empty captures (issue #61) before
                // we persist the .failed row: a sub-threshold clip with no
                // transcribable audio is pure list spam. A long-but-silent clip
                // is over the threshold, so the gate keeps it as .failed.
                if autoDropIfShortAndEmpty(working, duration: durationSeconds, transcript: "", isFirstTranscription: isFirstTranscription) { return }
                // Merge onto the live row rather than writing the snapshot
                // back (see `mergePassResult`). This branch produced no
                // transcript, so the only fields the pass owns here are the
                // status and the (emptied) transcript output.
                mergePassResult(id: recording.id) {
                    $0.status = working.status
                    $0.fullText = working.fullText
                    $0.segments = working.segments
                    $0.transcriptionFailureReason = rowReason
                }
                return
            }

            // Local backend needs the whisper weights loaded (and the CoreML
            // encoder compiled) before transcribing. The remote engine has no
            // weights to load. Loaded after the decode, not before: a
            // dictation in another language during the decode would swap the
            // model out from under this pass.
            if let localModel {
                try await engine.loadIfNeeded(modelURL: modelManager.url(for: localModel),
                                              displayName: localModel.displayName)
            }
            guard !cancellation.isStopped else { return }
            // The model load can take a while (the first CoreML compile is
            // ~13 s) and is not itself interruptible. A stop that arrived
            // during it must not go on to start whisper and pyannote.
            if cancellation.contains(recordingID) { throw CancellationError() }
            // The file can have moved during those waits.
            let audioURL = movedAudioURL(of: recordingID, from: loadedURL) ?? loadedURL

            // Run diarization (Python subprocess) concurrently with whisper
            // transcription (in-process via ggml). They use independent
            // compute paths (Python/MPS vs whisper.cpp/Metal) and both read
            // from the same WAV file, so parallelism is safe and saves time.
            let diarPythonPath = diarizationSettings.pythonPath

            async let diarizeTask: [SpeakerTurn] = {
                guard shouldDiarize else { return [] }
                serviceLog.log("running speaker diarization…")
                do {
                    // whisper sees a stop through its abort callback; the
                    // pyannote subprocess only dies on Swift task cancellation
                    // (`SpeakerDiarizer.runPython`). Bridge the two, or a
                    // stopped pass keeps pyannote — the heavier half — running
                    // to the end of the file, with the serial queue stalled
                    // behind it.
                    let turns = try await Self.withPolledCancellation(
                        isCancelled: { [cancellation] in cancellation.contains(recordingID) }
                    ) {
                        try await SpeakerDiarizer.diarize(
                            wavURL: audioURL,
                            pythonPath: diarPythonPath
                        )
                    }
                    let speakerCount = Set(turns.map(\.speaker)).count
                    serviceLog.log("""
                        diarization found \(speakerCount, privacy: .public) speakers \
                        across \(turns.count, privacy: .public) turns
                        """)
                    return turns
                } catch is CancellationError {
                    // The pass was stopped, the queue is shutting down, or
                    // transcription threw and leaving the scope cancelled this
                    // child (see below).
                    serviceLog.log("speaker diarization cancelled")
                    return []
                } catch {
                    // `SpeakerDiarizer.Error.diarizationFailed` wraps the
                    // Python subprocess's stderr verbatim, and that stderr
                    // prints the WAV path it was handed — a title-derived
                    // filename. `logMessage(for:)` keeps the failure and drops
                    // the bytes. (Issue #213.)
                    serviceLog.error("""
                        diarization failed (continuing without speakers): \
                        \(SpeakerDiarizer.Error.logMessage(for: error), privacy: .public)
                        """)
                    return []
                }
            }()

            // Per-run coalescer: whisper fires its progress callback many
            // times/sec from a background compute thread. Funnelling each tick
            // through its own `Task { @MainActor }` flooded the main actor (one
            // @Published mutation + full re-render per tick) and applied values
            // out of order. The coalescer bounds outstanding work to a single
            // pending main-actor flush and keeps `progress` monotonic. Local to
            // this run so there's no cross-recording state to reset.
            let progressCoalescer = ProgressCoalescer()

            let onProgress: @Sendable (Float) -> Void = { [weak self, progressCoalescer] p in
                // Cheap, lock-guarded, no allocation on the hot path.
                // Only schedule a main-actor flush when one isn't already
                // pending — that's what caps the flood.
                guard progressCoalescer.offer(Double(p)) else { return }
                Task { @MainActor [weak self, progressCoalescer] in
                    let latest = progressCoalescer.flush()
                    guard let self, self.activeRecordingID == recordingID else { return }
                    self.progress = latest
                }
            }
            // Called directly, not as a second `async let`: an `async let`
            // captures `samples` by copying the reference, so the engine's
            // in-place auto-gain would copy the whole recording again (#403).
            // `consume` hands the only reference to the engine instead;
            // diarization still runs concurrently as the child task above.
            //
            // Transcription is awaited first, so a transcription that FAILS is
            // reported the moment it fails (#376): awaiting diarization first
            // held a remote refusal that came back in seconds until pyannote
            // had finished the whole file — minutes to hours on a long
            // recording, with the row reading "running" and 0 segments all
            // along. A throw here leaves the scope with `diarizeTask`
            // un-awaited, which cancels it, and `SpeakerDiarizer.runPython`
            // terminates the subprocess on cancellation. A pass that succeeds
            // still waits for diarization exactly as before.
            let segments: [TranscriptSegment]
            if let remoteConfig {
                // The pass's own config goes with the call (#376).
                segments = try await passRemoteEngine.transcribe(
                    samples: consume samples,
                    language: working.language,
                    config: remoteConfig,
                    progress: onProgress,
                    isCancelled: isCancelled)
            } else if let chunks = try await speechChunksIfEnabled(
                for: samples, language: working.language, recordingID: recordingID, model: localModel) {
                // One engine call for the whole recording, so another caller's
                // model load cannot land between two chunks (#465). The engine
                // is held until the pass ends, as it is for a single
                // `whisper_full` call today. A load can still land between the
                // reload in `speechChunksIfEnabled` and this call; the batch
                // path has the same gap after its first `loadIfNeeded`.
                segments = try await localEngine.transcribe(
                    samples: consume samples,
                    chunks: chunks,
                    language: working.language,
                    progress: onProgress,
                    isCancelled: isCancelled)
            } else {
                segments = try await localEngine.transcribe(
                    samples: consume samples,
                    language: working.language,
                    // Batch path: imported files / post-record full-WAV
                    // transcription. We don't have a labelled fixture set
                    // for this distribution (variable length, mic, noise
                    // profile), so opt out of the live-VAD-tuned audio_ctx
                    // truncation and use whisper's default 1500-token
                    // context. This is a deliberate fix from PR #32 review:
                    // applying the formula here regressed WER on the CI
                    // e2e short-clip case (en_numbers_and_dates 5.17s,
                    // 0.29 → 0.36 on ggml-tiny).
                    audioCtx: 0,
                    progress: onProgress,
                    isCancelled: isCancelled)
            }
            let speakerTurns = await diarizeTask

            // Cover the narrow window where transcription completed BEFORE the
            // user hit Cancel (so the abort_callback never tripped) but the
            // coordinator is about to delete the recording. Don't write a
            // `.completed` row to a recording that's already gone.
            if cancellation.contains(recordingID) {
                serviceLog.log("""
                    cancelled post-run \(recordingID.uuidString.prefix(8), privacy: .public) \
                    (\(working.title, privacy: .private))
                    """)
                cancellation.remove(recordingID)
                return
            }

            var enrichedSegments = segments
            // A server-side diarizer (`gpt-4o-transcribe-diarize`, whose
            // `diarized_json` segments already carry speakers) has done this
            // job already, on the whole file, and its labels are the ones the
            // transcript's own turn boundaries were cut on. The local pyannote
            // pass ran concurrently with transcription, so we cannot know in
            // advance whether it will be needed — but overwriting labels the
            // transcript already has would re-cluster the same audio worse
            // and, because the offline pass has its own segment boundaries,
            // silently misalign the result. Server labels win. (issue #180)
            if Self.hasSpeakerLabels(segments) {
                let distinct = Set(segments.compactMap(\.speaker)).count
                serviceLog.log("""
                    keeping the \(distinct, privacy: .public) server-side speaker labels \
                    — not overwriting them with the offline pass
                    """)
            } else if !speakerTurns.isEmpty {
                for i in enrichedSegments.indices {
                    enrichedSegments[i].speaker = SpeakerDiarizer.assignSpeaker(
                        segmentStart: enrichedSegments[i].start,
                        segmentEnd: enrichedSegments[i].end,
                        turns: speakerTurns
                    )
                }
                // Normalize speaker labels to be sequential by first
                // appearance. Pyannote's clustering can yield gaps
                // (SPEAKER_00 then SPEAKER_02) when intermediate
                // clusters are merged away — which then shows up as
                // "Speaker A" + "Speaker C" with no B. Friendlier to
                // re-key everything as 00, 01, 02… in transcript order.
                enrichedSegments = Self.normalizeSpeakerLabels(in: enrichedSegments)
                let labeled = enrichedSegments.compactMap(\.speaker).count
                let distinct = Set(enrichedSegments.compactMap(\.speaker)).count
                serviceLog.log("""
                    applied speaker labels — \(labeled, privacy: .public)/\
                    \(enrichedSegments.count, privacy: .public) segments labeled, \
                    \(distinct, privacy: .public) distinct speakers
                    """)
            } else {
                serviceLog.log("""
                    NO speaker labels — shouldDiarize=\(shouldDiarize, privacy: .public), \
                    speakerTurns.count=0. Either diarization is not configured, returned \
                    no turns, or the pyannote subprocess failed (see the diarization \
                    failure line above).
                    """)
            }

            let text = enrichedSegments.map(\.text)
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            serviceLog.log("""
                done \(recordingID.uuidString.prefix(8), privacy: .public) \
                (\(working.title, privacy: .private)) -> \
                \(enrichedSegments.count, privacy: .public) segments, \
                \(text.count, privacy: .public) chars
                """)

            // A re-run that came back with no text keeps the transcript it
            // was meant to replace — an empty result is not a better one.
            // Checked before anything is written or announced: the restored
            // row may read `.completed`, and the completion work below (SRT,
            // summary regeneration, compression) belongs to a new transcript.
            if text.isEmpty, settleUnusableRerun(
                id: recordingID,
                alert: "Re-process produced no text. The earlier transcript was kept.",
                rowReason: Self.noSpeechReason
            ) { return }

            working.segments = enrichedSegments
            // The batch pass minted fresh speaker IDs (new clustering, new
            // segment boundaries) with no alignment to the old ones, so any
            // user-assigned names are now keyed to meaningless IDs — clear
            // them rather than mislabel a different voice. Only explicit
            // re-transcribes of a renamed recording hit this in practice.
            working.speakerNames = [:]
            working.fullText = text
            // Never shorter than the audio this pass just decoded: a
            // transcript ends at the last words, and a quiet tail (or, for a
            // remote recording sent in pieces, a last piece with no words in
            // it, #376) must not cut the recording's length — playback, seek
            // and the list all read it.
            if let lastEnd = enrichedSegments.last?.end, lastEnd > 0 {
                working.duration = max(lastEnd, durationSeconds)
            }
            working.status = text.isEmpty ? .failed : .completed
            // Auto-drop accidental short+empty captures (issue #61): a clip
            // that came back with NO transcript AND is under the user's
            // minimum-duration threshold is a hotkey misfire / silence — drop
            // it instead of leaving a .failed row cluttering the list. The gate
            // keeps any clip that produced text (even a short one) and anything
            // at/over the threshold, so this only ever removes worthless rows.
            if autoDropIfShortAndEmpty(working, duration: durationSeconds, transcript: text, isFirstTranscription: isFirstTranscription) { return }
            // Merge the pass output onto the LIVE row instead of writing the
            // snapshot captured minutes ago back over it — see
            // `mergePassResult` for the full field-ownership table. `nil` means
            // the row is gone (hard-deleted / trash emptied / just auto-dropped
            // above); there is nothing to write and nothing to follow up on.
            //
            // What the LIVE row's `speakerNames` held at the instant the
            // clear below dropped them — captured inside the merge closure so
            // it is provably the same row that was written, not a re-read that
            // could have moved. Each pair had folded an observation into a
            // voice profile; announcing them is what lets
            // `OfflineVoiceEmbedder` re-attach the label to that contribution
            // instead of leaving it stranded (island-io/mila#260). Stays empty
            // for a pass that cleared nothing.
            var clearedSpeakerNames: [String: String] = [:]
            guard let persisted = mergePassResult(id: recording.id, {
                $0.status = working.status
                $0.segments = working.segments
                $0.fullText = working.fullText
                $0.duration = working.duration
                $0.modelName = working.modelName
                $0.transcriptionFailureReason = working.status == .failed
                    ? Self.noSpeechReason : nil
                // A full pass transcribed the whole audio, so no part of it
                // is missing any more (#355).
                $0.untranscribedSpans = nil
                // Only a pass that actually produced segments owns this. Such a
                // pass re-keyed every SPEAKER_NN, so names bound to the old IDs
                // would now label a different voice — hence the reset above. A
                // pass that came back EMPTY minted no IDs and owns nothing here,
                // so the user's speaker names must survive it untouched (they're
                // hand-typed work, and the next successful pass re-keys anyway).
                if !enrichedSegments.isEmpty {
                    clearedSpeakerNames = $0.speakerNames
                    $0.speakerNames = working.speakerNames
                    // Pending name suggestions are keyed by the same old IDs
                    // and would now point at a different voice. Unlike the
                    // names they fold nothing into a profile, so they are
                    // simply dropped; the post-pass suggester asks again.
                    $0.speakerNameSuggestions = []
                }
            }) else {
                serviceLog.log("""
                    \(recordingID.uuidString.prefix(8), privacy: .public) \
                    (\(working.title, privacy: .private)) vanished from the store \
                    mid-pass — result discarded, row not recreated
                    """)
                return
            }
            if persisted.status == .completed {
                if persisted.isTrashed {
                    // The user sent this to Recently Deleted mid-pass. It keeps
                    // its transcript (so a restore isn't empty) but gets none of
                    // the *user-facing* completion work: no stray `.srt` sidecar
                    // on disk, and no summarizer/LLM spend on something the user
                    // just threw away.
                    serviceLog.log("""
                        \(persisted.id.uuidString.prefix(8), privacy: .public) \
                        (\(persisted.title, privacy: .private)) was moved to Recently \
                        Deleted mid-pass — transcript saved, skipping SRT + summary
                        """)
                } else {
                    TranscriptExporter.writeSRT(for: persisted, in: store.recordingsDirectory)
                    announceCompletion(persisted,
                                       clearedSpeakerNames: clearedSpeakerNames,
                                       wasRetranscription: Self.isRetranscription(
                                           hadSummaryBeforeRun: hadSummaryBeforeRun,
                                           persisted: persisted))
                }
                // Shrink storage: transcode the WAV to m4a now that
                // transcription + diarization are done reading it. Runs in
                // the background so it doesn't hold up the queue; playback
                // and re-transcribe read m4a natively, re-diarize decodes
                // it. No-op on already-compressed (imported) audio. Trashed
                // recordings get this too — their audio sits on disk until the
                // trash is emptied, and a restore shouldn't come back
                // uncompressed.
                let compressID = persisted.id
                Task { await store.compressRecordingAudio(id: compressID) }
            }
        } catch is CancellationError {
            // The user hit Cancel mid-run. The save dialog's coordinator is
            // also going to hard-delete the recording from the store — don't
            // race with that by writing a `.failed` status, and don't surface
            // a scary error banner for what was a user-initiated action.
            serviceLog.log("""
                cancelled mid-run \(recordingID.uuidString.prefix(8), privacy: .public) \
                (\(working.title, privacy: .private))
                """)
            cancellation.remove(recording.id)
        } catch {
            guard !cancellation.isStopped else { return }
            // A run the user stopped can still fail for an unrelated reason
            // before it notices the stop — the model load, the remote upload's
            // response. It was stopped all the same: its status was settled
            // when the user stopped it (`markTranscriptionDeferred`), so
            // writing `.failed` here would undo that (demoting a re-run's
            // intact transcript), and an error banner would report a failure
            // of something the user chose to stop.
            if cancellation.contains(recordingID) {
                let ns = error as NSError
                serviceLog.log("""
                    cancelled mid-run \(recordingID.uuidString.prefix(8), privacy: .public) \
                    (\(working.title, privacy: .private)); it then failed \
                    [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)] — not reported
                    """)
                cancellation.remove(recordingID)
                return
            }
            // Deleted while the pass was running: its missing file is no
            // failure to report.
            guard store.recordings.contains(where: { $0.id == recordingID }) else { return }
            // The pass reads the recording's own audio and writes its
            // transcript, both under the (possibly user-chosen) recordings
            // directory with title-derived names — so a Cocoa error here
            // quotes a title, or the folder holding it. Domain + code stay
            // public: they separate "file missing" from "no permission" from
            // a decode failure, and name nothing.
            let ns = error as NSError
            serviceLog.error("""
                error for \(recordingID.uuidString.prefix(8), privacy: .public) \
                (\(working.title, privacy: .private)) \
                [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)]: \
                \(error.localizedDescription, privacy: .private)
                """)
            // A remote refusal has a log-safe form that keeps what the line
            // above has to hide — the HTTP status — without the server's
            // bytes (`RemoteError.logDescription`, #213). Without it a failed
            // Voice Memo upload left no trace a user could send us (#376).
            if let remoteError = error as? RemoteWhisperEngine.RemoteError {
                serviceLog.error("""
                    remote transcription of \(recordingID.uuidString.prefix(8), privacy: .public) \
                    failed: \(remoteError.logDescription, privacy: .public)
                    """)
            }
            // A failed pass produced no transcript, so `status` is the ONLY
            // field it owns here — in particular it must not overwrite
            // `speakerNames`/`segments`, which it never re-keyed. Merging onto
            // the live row also means a rename/re-file/soft-delete the user
            // made while the pass was failing survives (see `mergePassResult`).
            // A failed re-run is undone as a stop undoes it — the earlier
            // transcript is still there, with its own status, language and
            // model — and reported through `lastError` below
            // (`Recording.settleFailedPass`). A pass that leaves the row
            // `.failed` also keeps the reason on it (#376): `lastError` is
            // one alert, and a background pass (a Voice Memo import, the
            // launch recovery) usually raises it with nobody looking.
            let reason = store.hasAudioFile(working)
                ? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                : Recording.missingAudioFailureReason
            settleFailedPass(id: recording.id, reason: reason)
            report(reason, title: "Couldn't transcribe \u{201C}\(working.title)\u{201D}")
        }
    }

    /// Whether `segments` already carry speaker labels — i.e. whoever produced
    /// them diarized them too. True for a `diarized_json` response from a
    /// remote diarization model; false for every local whisper.cpp result and
    /// for `verbose_json`/`json`, which have no speaker field at all.
    static func hasSpeakerLabels(_ segments: [TranscriptSegment]) -> Bool {
        segments.contains { $0.speaker?.isEmpty == false }
    }

    /// Run `operation`, cancelling it — as Swift task cancellation — once
    /// `isCancelled` reports true. The bridge between this service's polled
    /// stop flag and work that only listens for task cancellation, chiefly the
    /// pyannote subprocess (`SpeakerDiarizer.runPython` terminates it from its
    /// cancellation handler). Same shape as `RemoteWhisperEngine`'s upload
    /// watchdog, but structured: cancelling the CALLER (e.g. the `async let`
    /// being torn down) reaches `operation` too.
    ///
    /// Throws `CancellationError` when the flag stopped it; otherwise returns
    /// or throws whatever `operation` did. A stop is noticed within one
    /// `interval`.
    nonisolated static func withPolledCancellation<T: Sendable>(
        every interval: Duration = .milliseconds(200),
        isCancelled: @escaping @Sendable () -> Bool,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                // Throws out of the sleep once `operation` has finished and
                // the group cancels this child — that error is discarded.
                while !isCancelled() {
                    try await Task.sleep(for: interval)
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            // Whichever child finishes first decides: `operation`'s value, or
            // the watchdog's CancellationError (which cancels `operation` and
            // waits for it to wind down before rethrowing).
            guard let first = try await group.next(), let value = first else {
                throw CancellationError()
            }
            return value
        }
    }

    /// Re-key speaker labels in transcript order so the SET of labels
    /// is contiguous `SPEAKER_00`, `SPEAKER_01`, … with no gaps. The
    /// diarizer can return `{SPEAKER_00, SPEAKER_02}` when an
    /// intermediate cluster got merged by the clustering pipeline —
    /// without this the UI would show "Speaker A, Speaker C" with no
    /// B in between, which is confusing.
    ///
    /// First-appearance order is preferred over alphabetical so the
    /// person who spoke first is always `SPEAKER_00`.
    static func normalizeSpeakerLabels(in segments: [TranscriptSegment]) -> [TranscriptSegment] {
        // Implementation lives in `SpeakerLabels` so the remote engine — which
        // has to re-key a server-side diarizer's labels and is not on the main
        // actor — can share it instead of duplicating it.
        SpeakerLabels.normalized(in: segments)
    }

    /// Settle a re-transcription that produced no usable text — its audio
    /// was rejected as too short or too quiet, or whisper returned nothing —
    /// by undoing it exactly as a failed re-run is undone
    /// (`Recording.settleFailedPass`): the earlier transcript, segments and
    /// speaker names stay, and the status, language and model that describe
    /// them come back. `alert` is reported through `lastError`; `rowReason`
    /// is kept on a row restored to `.failed`.
    ///
    /// Returns false, changing nothing, unless the LIVE row is a re-run in
    /// flight whose earlier transcript is still there
    /// (`isRetranscriptionInFlight` + `hasTranscript`, the same test the
    /// restore applies — asked of the restore itself, on a copy, so the
    /// predicate lives in one place). A first transcription, or a re-run of a
    /// row with no transcript to keep, then goes on to the caller's ordinary
    /// empty-result handling. The check and the write share one main-actor
    /// turn. A row the user sent to Recently Deleted mid-pass is settled the
    /// same way but raises no alert, as a finished pass skips its user-facing
    /// completion work for one.
    private func settleUnusableRerun(id: UUID, alert: String, rowReason: String) -> Bool {
        guard var probe = store.recordings.first(where: { $0.id == id }),
              probe.restoreRetranscriptionPriorState() else { return false }
        serviceLog.log("""
            \(id.uuidString.prefix(8), privacy: .public) re-run produced no usable \
            text — keeping the earlier transcript
            """)
        // A reason goes on the row too: a re-run of a draft that had already
        // failed is restored to `.failed`, and has to keep saying why once
        // the alert is gone (a row restored to `.completed` keeps none). The
        // row's own wording, not the alert's: the alert reports what this
        // re-run did, the row says what is wrong with the recording, and the
        // header shows it after "Transcription failed:".
        settleFailedPass(id: id, reason: rowReason)
        if !probe.isTrashed { lastError = alert }
        return true
    }

    private func settleFailedPass(id: UUID, reason: String?) {
        mergePassResult(id: id) { $0.settleFailedPass(reason: reason) }
        store.rerunEndedWithoutTranscript.send(id)
    }

    private func markFailed(_ recording: Recording, reason: String) {
        settleFailedPass(id: recording.id, reason: reason)
    }

    /// Kept on a row whose pass finished without a single word.
    static let noSpeechReason = "No speech was recognized in the audio."

    /// Whether the completion hook must force-regenerate the summary. True
    /// when the row had a summary when the pass started — and ALSO when it
    /// has one now, at completion: a summary stored while the pass ran (the
    /// row's first summary, still in flight when this re-transcription was
    /// queued) was built from the transcript this pass just replaced.
    /// `summarizeIfNeeded` would skip such a row as "already summarized" and
    /// leave the old transcript's summary showing as current (#318).
    static func isRetranscription(hadSummaryBeforeRun: Bool, persisted: Recording) -> Bool {
        hadSummaryBeforeRun
            || !(persisted.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Tell the app a pass finished: the names it cleared first, the
    /// completion second.
    ///
    /// **One function so the order cannot drift.** `MilaApp` wires
    /// `onTranscriptionCompleted` to `OfflineVoiceEmbedder.matchAfterPass`,
    /// which invalidates the recording's observed embeddings as its first act
    /// — so the pairs `onPassClearedSpeakerNames` carries have to arrive
    /// while those observations are still keyed to the ids the names were
    /// attached to. Swapping these two lines does not fail loudly: the carry
    /// is simply missed and every named speaker's profile contribution is
    /// stranded again, silently, which is island-io/mila#260. Both hooks run
    /// synchronously, so nothing interleaves between them.
    ///
    /// `TranscriptionServiceSpeakerCarryTests` pins the order and the payload
    /// through a real pass.
    func announceCompletion(_ persisted: Recording,
                            clearedSpeakerNames: [String: String],
                            wasRetranscription: Bool) {
        onPassClearedSpeakerNames?(persisted.id, clearedSpeakerNames)
        onTranscriptionCompleted?(persisted, wasRetranscription)
    }

    /// Persist the result of a transcription pass by merging it onto the row
    /// that is in the store **right now**, instead of writing back the snapshot
    /// captured when the pass started.
    ///
    /// **Why.** A batch pass runs for as long as the audio takes — minutes on a
    /// long meeting — and every non-live recording goes through it
    /// (`QuickActionsController.finalizeTail` enqueues them). Throughout that
    /// window the user can rename the recording, drop it into a folder, rename
    /// speakers, or send it to Recently Deleted from the sidebar. The old
    /// `store.update(working)` wrote the stale snapshot over the live row and
    /// silently reverted all of it (issue #152). This is the same discipline the live
    /// finalize tail already applies ("we update only the segments rather than
    /// clobbering the row", `QuickActionsController`).
    ///
    /// **Field ownership.** `apply` receives the LIVE row and must set ONLY
    /// pass-owned fields. Anything a future change adds to `Recording` needs to
    /// be classified into one of these buckets:
    ///
    /// * **Pass-owned** — the transcription output and the metadata describing
    ///   the run that produced it: `status`, `segments`, `fullText`,
    ///   `duration`, `modelName`, and `speakerNames`. `speakerNames` is
    ///   pass-owned *only for a pass that produced segments*, because such a
    ///   pass re-keys every `SPEAKER_NN` and names assigned against the old IDs
    ///   would then label the wrong voice. A failed/rejected pass must leave it
    ///   alone.
    /// * **User-owned** — never written here; the live row always wins:
    ///   `title`, `folder`, `deletedAt`, `summary`, `actionItems`,
    ///   `summaryLanguage` (the summary-language override is about what the
    ///   user wants the summary written in, not what the transcript is in, so
    ///   a re-transcription in the other language keeps it).
    /// * **Store-owned** — identity and provenance, also never written here:
    ///   `id`, `createdAt`, `source`, `audioFileName`, `appName`,
    ///   `voiceMemoUniqueID`, `voiceMemoFolderUUID`. (`audioFileName` in
    ///   particular: the post-completion compression renames the file, and
    ///   restoring the snapshot's name would point the row at a deleted `.wav`.)
    /// * `language` is deliberately **not** pass-owned. The pass only *reads*
    ///   it; `RecordingStore.prepareForRetranscription` is the writer, so an
    ///   in-flight language switch must not be rolled back by an older pass.
    ///
    /// **Deleted rows.** Returns `nil` — writing nothing — when the recording
    /// is gone from the store entirely: hard-deleted from the sidebar, or
    /// swept by Empty Trash. We never re-`add` it; resurrecting a row the user
    /// deleted is the failure mode this whole helper exists to prevent. (The
    /// `autoDropIfShortAndEmpty` gate that runs immediately before the
    /// completion write also removes the row, so the merge can never fight it
    /// — but its callers early-return on `true`, so that case never reaches
    /// here. The `nil` branch is the backstop if that ever changes.)
    /// A **soft**-deleted row is still written: its
    /// `deletedAt` is user-owned, so it stays in Recently Deleted, but the
    /// merge moves it out of `.running` into a terminal status (otherwise it
    /// would sit in the queue UI as "Transcribing" forever) and keeps the
    /// transcript around in case the user restores it.
    @discardableResult
    private func mergePassResult(id: UUID, _ apply: (inout Recording) -> Void) -> Recording? {
        guard var live = store.recordings.first(where: { $0.id == id }) else { return nil }
        apply(&live)
        // A pass that settled the row ended the re-run, so what the row looked
        // like before it (`Recording.retranscriptionPriorState`) is no longer
        // anything a stop could restore — a stop needs a `.pending`/`.running`
        // row. Cleared here, where every pass result goes through, rather than
        // at each of the four terminal writes. The `.running` write at the
        // start of a pass leaves it alone: the user may still stop that run.
        if live.status == .completed || live.status == .failed {
            live.retranscriptionPriorState = nil
        }
        store.update(live)
        return live
    }

    /// Permanently delete `recording` when the auto-drop gate flags it as an
    /// accidental short+empty capture (issue #61). Returns `true` if it
    /// dropped it (the caller should then early-return without persisting a
    /// `.failed`/`.completed` row). We hard-delete rather than soft-delete:
    /// these clips have no transcript and no audio worth keeping, so routing
    /// them through Recently Deleted would just leave orphaned audio on disk
    /// for the grace period. No-op when the gate isn't wired (tests) or the
    /// recording has real content / is long enough to keep.
    private func autoDropIfShortAndEmpty(_ recording: Recording, duration: Double, transcript: String, isFirstTranscription: Bool) -> Bool {
        // Only auto-drop a recording's FIRST transcription. A manual
        // re-transcribe of an existing recording that comes back empty must
        // NOT be deleted — that would destroy content the user already had.
        guard isFirstTranscription else { return false }
        // Nor one the user has just sent to Recently Deleted (possible while
        // the pass waits on the load): they may mean to restore it.
        guard store.recordings.first(where: { $0.id == recording.id })?.isTrashed != true else { return false }
        // Only auto-drop accidental *local mic captures* (mic recordings +
        // dictation hotkey misfires — both `.microphone`). Never Voice Memos,
        // imported files (`.systemAudio`), or meeting captures: those aren't
        // accidental and/or their source audio wasn't captured in Mila, so
        // permanently deleting them would be data loss (issue #61 review).
        guard recording.source == .microphone else { return false }
        // No audio read from a recording that has a length: its header
        // couldn't be repaired. Nothing is known about what was said in it.
        guard duration > 0 || recording.duration <= 0 else { return false }
        // Use the freshly-decoded audio duration, NOT `recording.duration`
        // alone, which can be stale (crash-recovered rows are seeded with 0)
        // and would let a long-but-silent clip slip under the threshold. A
        // row that is longer than its file reads wins: a WAV header that
        // couldn't be repaired hides audio that is still there.
        guard shouldAutoDropShortEmpty?(max(duration, recording.duration), transcript) == true else { return false }
        serviceLog.log("""
            auto-dropping \(recording.id.uuidString.prefix(8), privacy: .public) \
            (\(recording.title, privacy: .private)) — \
            \(String(format: "%.2f", duration), privacy: .public)s + empty transcript \
            (issue #61)
            """)
        store.permanentlyDelete(recording)
        return true
    }
}

/// Coalesces high-frequency progress callbacks (fired from whisper.cpp's
/// background compute thread) into at most one pending main-actor update, and
/// keeps the reported value monotonic.
///
/// The previous code spawned a fresh `Task { @MainActor }` per whisper tick — an
/// unbounded flood of main-actor hops, each mutating `@Published progress` and
/// re-rendering every observing view. Worse, independent `Task`s have no
/// ordering guarantee, so a late-running earlier value could clobber a later
/// one, freezing the bar short of 100%. This bounds outstanding work to one
/// flush and applies `max`, so progress only ever moves forward.
///
/// `offer` runs on the compute thread and returns `true` when the caller should
/// schedule a main-actor flush (none pending). `flush` runs on the main actor,
/// returns the latest value, and clears the pending flag.
final class ProgressCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Double = 0
    private var scheduled = false

    func offer(_ value: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        latest = max(latest, value)
        if scheduled { return false }
        scheduled = true
        return true
    }

    func flush() -> Double {
        lock.lock(); defer { lock.unlock() }
        scheduled = false
        return latest
    }
}

/// Thread-safe Set<UUID> for cancelled recording IDs.
///
/// Writes happen on `@MainActor` (`TranscriptionService.cancel(_:)`); reads
/// happen synchronously on whisper.cpp's compute thread (the `abort_callback`
/// it polls every step). The lock is the simplest shape that lets both sides
/// share state without strict-concurrency violations.
final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<UUID> = []
    private var stopped = false

    var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    func stopAll() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
    }

    func insert(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        ids.insert(id)
    }

    func remove(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        ids.remove(id)
    }

    func contains(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped || ids.contains(id)
    }
}
