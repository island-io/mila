import Foundation
import AppKit
import Combine
import OSLog
import ScreenCaptureKit
import UniformTypeIdentifiers
import AVFoundation
import TranscriptionCore

private let quickActionsLog = Logger(subsystem: "io.island.whisper.IslandWhisper",
                                     category: "QuickActionsController")

/// Single entry point used by the Home tiles + sidebar buttons.
/// Hides recording/transcription orchestration from the UI layer.
@MainActor
final class QuickActionsController: ObservableObject {
    enum ActiveJob: Equatable {
        case none
        /// A record-start path has passed its synchronous guards and is
        /// bringing capture up: `RecordingSession.start` is in flight. On a
        /// Bluetooth input that takes several seconds (two ~3 s AVFoundation
        /// format waits on macOS 27 with AirPods, #291), and until this case
        /// existed the Record button sat in its idle state for the whole
        /// window — the user could not tell the click registered, and a
        /// second click started a SECOND bring-up, because neither
        /// `RecordingSession.state` nor `MicrophoneRecorder.isRunning` flips
        /// until the first one finishes (#293).
        ///
        /// Published before the first `await` of every start path, replaced
        /// by `.recording…` / `.recordingApp…` on success and by `.none` on
        /// every failure exit. Deliberately NOT part of `isRecording`: there
        /// is no session to stop yet, so nothing may route a Stop at it.
        /// One flip per recording, so it is well inside the publish budget
        /// an App-level `@StateObject` is allowed (`AppSceneChurnTests`).
        ///
        /// The payload is the source being brought up, so the UI can say
        /// what it is waiting on. It has to come from here rather than from
        /// the Home toggles: ⌘N and the meeting prompt start a microphone
        /// capture whatever those toggles say, and the slow leg IS the
        /// microphone (#321).
        case starting(RecordingSource)
        case recordingMic
        /// Unified "Record" job — mic + optionally the entire system's
        /// audio. Replaces the old separation between Voice Memo and
        /// App Audio in the UI. `withSystemAudio` controls whether the
        /// system-audio mix is layered in (driven by the home-screen
        /// checkbox).
        case recording(withSystemAudio: Bool)
        case recordingApp(processID: pid_t?, includeMic: Bool)
        /// Held only while nothing else owns the job — an import that arrives
        /// during a recording (or a start) leaves `activeJob` alone. See
        /// `transcribeFile`.
        case importingFile(URL)
    }

    /// Upper bound on the number of distinct speakers the LIVE diarizer
    /// found below which we skip the offline re-diarize pass entirely.
    ///
    /// The offline re-diarize (`TranscriptionService.rediarizeSegments`)
    /// only exists to fix the online diarizer's tendency to OVER-segment —
    /// it labels each utterance as it streams in and can never revise, so a
    /// single narrator can end up split across 7 `SPEAKER_NN`. Global
    /// clustering on the finished WAV collapses those back down.
    ///
    /// But over-segmentation only matters when MANY speakers were minted.
    /// For a short conversation the live pass already pinned at ≤3 distinct
    /// speakers, the labels are almost certainly correct, so re-running the
    /// heavy pyannote subprocess is wasted work and delay — "when you're
    /// done, you're just done." We re-diarize only when the live count
    /// exceeds this threshold. See `shouldRediarize(liveSpeakerCount:)`.
    static let maxLiveSpeakersToSkipRediarize = 3

    @Published private(set) var activeJob: ActiveJob = .none
    @Published private(set) var availableApps: [SCRunningApplication] = []
    @Published var isAppPickerShown = false
    /// Set when system-audio capture fails because the user hasn't granted
    /// (or has a stale grant for) Screen & System Audio Recording. The
    /// ContentView observes this to show an actionable alert.
    @Published var screenRecordingPermissionMissing = false
    /// Tripped once when a recording has been running for the silence-watch
    /// window without any meaningful audio level — the most common "why is
    /// my transcript empty?" failure (muted mic, wrong device, etc.). The
    /// alert in ContentView shows once and resets when the user dismisses.
    @Published var noSoundWarningShown = false
    /// Set when microphone permission is missing — separately surfaced
    /// from `transcription.lastError` so we can show an actionable
    /// "Open Privacy Settings" alert (mirrors the screen-recording one).
    /// The most common time this trips: the bundle ID changed (e.g.
    /// IslandWhisper → Mila rename), so macOS treats this as a brand
    /// new app and the user has to re-grant access.
    @Published var microphonePermissionMissing = false

    /// Mila folder the *next* recording is filed into (nil = All Transcriptions).
    /// Always defaults to All Transcriptions on launch — the choice is
    /// per-session only and deliberately NOT persisted across launches, so a
    /// folder picked for one session never silently becomes the default for
    /// the next one. Set from the Home record controls; applied when the
    /// recording is saved in `stopRecording`.
    @Published var nextRecordingFolder: String?

    /// User-entered meeting name for the *next* recording (empty = use the
    /// auto-generated date-stamped title). Set from the Home controls and
    /// the live recording screen; applied when the recording is saved in
    /// `stopRecording`, then cleared so a name typed for one meeting never
    /// silently carries into the next one.
    @Published var nextRecordingTitle: String = ""

    /// A recording just saved without the naming sheet
    /// (`RecordingStorageSettings.skipsNamingSheet`), for the main window to
    /// open. Stays set until it does: the window may not be up yet, or have a
    /// dialog open.
    @Published private(set) var savedRecordingToOpen: UUID?

    /// Hands the recording to one window, once. Nil if it was deleted or
    /// trashed in the meantime, or if a newer one is running or starting:
    /// Home shows that.
    func takeSavedRecordingToOpen() -> UUID? {
        guard let id = savedRecordingToOpen else { return nil }
        savedRecordingToOpen = nil
        guard !isRecording, !isStartingRecording else { return nil }
        return store.recordings.contains(where: { $0.id == id && !$0.isTrashed }) ? id : nil
    }

    /// Populated when a recording was force-stopped because the Mac went
    /// to sleep (lid close on battery, low-battery sleep, etc.). Surfaced
    /// to ContentView as an alert on the next wake so the user knows why
    /// the recording ended where it did. Cleared when the user dismisses.
    @Published var sleepInterruption: SleepInterruption?

    /// Set when a recording ended, or lost audio, because it couldn't be
    /// saved. `lastError` carries the same text for the in-app alert; this one
    /// drives the floating panel, which is seen from other apps.
    @Published var recordingStopNotice: String?

    /// How often to look for a recordings drive that was gone at Stop.
    var audioReturnPollInterval: Duration = .seconds(5)

    struct SleepInterruption: Equatable {
        let recordingID: UUID
        let title: String
        let durationSeconds: Double
        let wasOnBattery: Bool
    }

    /// Holds an IOPMAssertion while a recording is active so the Mac
    /// doesn't doze off mid-meeting. Released on stop / app teardown.
    private let sleepGuard = SleepGuard()

    /// Captured at the start of `stopRecording` when the stop was forced
    /// by an impending system sleep — read by the post-stop code so the
    /// finalized recording can be surfaced in the wake-up alert.
    private var pendingSleepStopReason: SleepStopReason?

    private enum SleepStopReason {
        case willSleep
    }

    /// Why a start that was still bringing capture up was abandoned. See
    /// `abandonStartingRecording(reason:)`.
    enum StartAbandonReason: Equatable {
        /// `NSWorkspace.willSleepNotification` — lid close, sleep menu, low
        /// battery.
        case systemSleep
        /// `com.apple.screenIsLocked` — a deliberate Lock Screen.
        case screenLock
    }

    /// Set by `abandonStartingRecording(reason:)` while `activeJob` is
    /// `.starting`; read — and cleared — by the start path in flight at the
    /// first point it regains control after an `await`. Reset by
    /// `beginStarting` so a stale request can never reach the next start.
    private var pendingStartAbandonReason: StartAbandonReason?

    /// The token the start in flight hands to `session.start`, tripped by
    /// `abandonStartingRecording` alongside `pendingStartAbandonReason` so the
    /// bring-up stops short of opening capture — the microphone and its
    /// orange indicator never come on for an abandoned start (#328). Fresh for
    /// every start and dropped by `endStartingWithoutRecording`, so one
    /// start's cancel can never reach the next. A meeting start brings its
    /// own, which its caller can trip too (`startMeetingRecording`).
    private var startCancellation: CaptureStartCancellation?

    /// Whether the latest start followed a click. When Auto started it, nobody
    /// did anything in Mila just now, and an alert about it must not take the
    /// keyboard from the app the user is in (`MilaAppDelegate.blockingUIState`).
    private(set) var startFollowsClick = true

    /// Silence-watch tunables — exposed on the type so tests can override
    /// (we don't want the test suite to sleep for 10 seconds).
    var silenceWatchSeconds: TimeInterval = 10
    /// Threshold the RMS-normalised AudioMeter level must exceed at least
    /// once during the watch window to be considered "the mic is hearing
    /// something". 0.05 maps to roughly -57 dB after the meter's 60 dB
    /// normalisation — quiet enough that even a very soft "hello" trips it.
    var silenceWatchLevelThreshold: Float = 0.05

    /// Test seam for `ensureMicrophonePermission`. Production leaves this nil
    /// and asks AVFoundation. A test that drives the REAL `session.start`
    /// (through `MicrophoneRecorder.bringUpOverride`) sets it, because the
    /// hosted test bundle on a CI runner holds no microphone grant, and
    /// `AVCaptureDevice.requestAccess` there either denies or never calls
    /// back — either way the start the test is trying to observe never
    /// reaches the bring-up. Returning false still trips
    /// `microphonePermissionMissing`, so the denied path is testable too.
    var microphonePermissionOverride: (() -> Bool)?

    let session: RecordingSession
    let store: RecordingStore
    let transcription: TranscriptionService
    let languageSettings: RecordingLanguageSettings
    let postRecording: PostRecordingCoordinator

    /// Late-bound by `MilaApp` after construction so the controller can
    /// decide at stop time whether Live AI was active for the current
    /// recording. Init-time injection would create a chicken-and-egg
    /// problem because `LiveAISession` itself depends on `LLMSettings`
    /// (already constructed before `actions`) but its own state lives
    /// downstream of the controller. Optionals keep tests + the legacy
    /// dictation-only setup working without these dependencies.
    var llmSettings: LLMSettings?
    var liveAISettings: LiveAISettings?
    var liveAISession: LiveAISession?
    /// Set after init by MilaApp. When non-nil and the recording
    /// produced live segments, `stopRecording` saves the live
    /// transcript directly and skips the post-stop whisper +
    /// diarization re-run.
    var liveTranscriber: LiveTranscriber?
    /// Set after init by MilaApp. `stopRecording` awaits any pending
    /// diarizer work so the final utterance's speaker label lands
    /// before the transcript is saved.
    var liveDiarizer: LiveSpeakerDiarizer?
    /// Set after init by MilaApp. `stopRecording` closes the on-disk
    /// live-transcript sidecar with the saved recording's id so external
    /// pollers (mila-mcp) can hand off from the live feed to the stored
    /// transcript — but only once that stored transcript is final. See the
    /// ordering note in `stopRecording` at `store.add`.
    var liveSidecarWriter: LiveTranscriptSidecarWriter?

    /// Whether the recording in progress (or the one being started) runs the
    /// live pipeline — live whisper, live diarizer, Live AI. Decided ONCE per
    /// recording by `prepareLivePipeline()`, synchronously and before capture
    /// starts, from `LiveAISettings.runsLivePipeline` (hardware gate AND the
    /// user's "Transcribe while recording" setting). `wireLiveAIPipeline` and
    /// the recording UI both read this one answer instead of re-reading the
    /// settings: re-reading would let a toggle flipped mid-call swap the
    /// recording view under the user, or leave the view and the pipeline
    /// disagreeing about a recording the async state observer wired a moment
    /// after the settings changed.
    ///
    /// `beginStarting` sets it provisionally from the same settings, so
    /// nothing reads the previous recording's answer while a start waits on
    /// the permission check. A start that ends without recording leaves its
    /// provisional value behind: with no recording active or starting, the
    /// value describes the last ATTEMPTED start, and no reader consults it
    /// then (every reader gates on a recording being up or starting). Both
    /// writes happen only on a change, so this publishes at most twice per
    /// start and usually not at all, well clear of the App-level churn rule.
    @Published private(set) var recordingRunsLivePipeline = false

    /// True while `stopRecording` OWNS THE LIVE SINGLETONS
    /// (`liveTranscriber` / `liveDiarizer` / `liveAISession`): from just
    /// before `session.stop()` through the inline live-pipeline drain —
    /// flushing the transcriber tail, draining the diarizer queue,
    /// snapshotting the live state onto the saved Recording, and tearing the
    /// singletons down.
    ///
    /// It does NOT block a new recording (issue #356). A record start that
    /// lands in this window starts capturing immediately; only the hand-over
    /// of the live singletons to it waits for this flag to clear — see
    /// `isAwaitingLivePipeline` and `releaseLivePipeline()`. The one window a
    /// start IS refused in is `isStoppingRecording`, the few hundred ms it
    /// takes to close the WAV and save the row.
    ///
    /// Nor is it held across the heavy post-snapshot tail (offline
    /// re-diarize / summarize / transcode / batch enqueue) — that runs in a
    /// detached `finalizeTasks` entry.
    ///
    /// `MilaApp.wireLiveAIPipeline`'s `.idle` state handler reads this
    /// flag — when set, it skips the duplicate drain and the
    /// transcriber/diarizer `stop()` cleanup (stopRecording owns the
    /// lifecycle and will read final state + run cleanup itself). When
    /// clear, the `.idle` handler runs its own drain — covers the
    /// lock-screen / sleep / app-quit paths that don't reach
    /// `stopRecording`. Its `.recording` handler reads it too, to hold a new
    /// recording's live wiring until the drain is over, and it observes the
    /// flag clearing to do that wiring.
    ///
    /// Clearing it (true → false) is what hands the singletons on: the
    /// `didSet` runs `releaseLivePipeline()`, so every path that ends a drain
    /// — the normal one, the failed stop, the row-removed exit — releases
    /// them the same way. Only a stop that OWNS the live pipeline ever sets
    /// it; a stop of a recording still waiting for the hand-over leaves it
    /// to the drain that does (see `stopRecording`).
    @Published var isFinalizingRecording: Bool = false {
        didSet {
            if oldValue && !isFinalizingRecording { releaseLivePipeline() }
        }
    }

    /// True from the moment `stopRecording` accepts a Stop until the stopped
    /// recording's row is in the store and `activeJob` is released — i.e.
    /// across `session.stop()` (closing the WAV) and the synchronous build of
    /// the saved row. This, not `isFinalizingRecording`, is what the record
    /// start paths refuse on and what the Home button shows "Finalizing…"
    /// for: it is the only part of a stop a new recording genuinely has to
    /// wait for, because both use the one `RecordingSession` (issue #356).
    ///
    /// Also the re-entry guard for `stopRecording` itself: a second Stop
    /// (double-click, ⌘↩ plus the meeting prompt, sleep during a stop) while
    /// one is already in progress is dropped rather than saving the same
    /// capture twice. And the Pause gate: pausing a session that is being
    /// stopped would move it out from under the stop. (It is deliberately
    /// NOT `isFinalizingRecording`, which since #356 can belong to the
    /// PREVIOUS recording's drain while a new one records.)
    @Published var isStoppingRecording: Bool = false

    /// True while a recording that started during the PREVIOUS recording's
    /// live drain (`isFinalizingRecording`) is capturing but does not have the
    /// live singletons yet. Its audio is going to the WAV as normal, and the
    /// live samples are held by `MilaApp.wireLiveAIPipeline` and replayed into
    /// the transcriber once the drain releases it. Typically a second or two.
    ///
    /// Cleared synchronously by `releaseLivePipeline()`, so it is also the
    /// signal `stopRecording` decides ownership on: a recording stopped while
    /// this is still set never had the live pipeline and is stopped without
    /// touching it.
    ///
    /// `LiveAIRecordingView` shows a placeholder instead of the live panes
    /// while this is set: until the hand-over, `liveTranscriber` /
    /// `liveAISession` still hold the PREVIOUS recording's transcript and
    /// summary, which the drain is reading — showing them would present the
    /// last meeting as this one, and the rename / delete-line / notes
    /// affordances on them would edit the recording being saved.
    @Published private(set) var isAwaitingLivePipeline: Bool = false

    /// Set by `prepareLivePipeline()` when it had to skip clearing the live
    /// transcriber + diarizer because a drain still owned them;
    /// `releaseLivePipeline()` does that clear instead.
    private var livePipelineResetDeferred = false
    /// The current recording's first words never got a speaker label: it
    /// started while the previous one was waiting for a stuck speaker helper,
    /// so its audio so far is transcribed before the new helper is ready. Kept
    /// here and not on the diarizer, whose `reset()` runs more than once per
    /// recording.
    private var openingHasNoLabels = false
    /// Set by `prepareLivePipeline(startingLiveAISession:)` — BEFORE capture
    /// is brought up — when the Live AI session start this recording needs
    /// has to wait for the drain. Decided there rather than when capture is
    /// confirmed (`claimLivePipeline`) because a bring-up can take seconds
    /// (Bluetooth, #291) and the drain can release the pipeline inside that
    /// window: the release must already know to start the session, or the
    /// live wiring would feed a session nobody started.
    private var liveAISessionStartDeferred = false
    /// The release started this recording's Live AI session while its
    /// capture was still coming up, so `claimLivePipeline` must not start it
    /// again — a second `start()` would wipe the summary and the transcript
    /// the feed loop has already sent. Reset by every `prepareLivePipeline`.
    private var liveAISessionStartedByRelease = false

    /// Late-bound by MilaApp. Called once per finished recording, **with
    /// that recording's id**, from inside the finalize drain: after
    /// `liveDiarizer.awaitPending()` (so `intervals` are final), after the
    /// recording's final state is written to the store, and before
    /// `liveDiarizer.stop()` — i.e. inside the window where the live
    /// diarizer's pool is still guaranteed to belong to this recording.
    ///
    /// Cross-recording voice recognition hangs off this. It has to be told
    /// the id: observing `isRecording` flipping false carries none, and
    /// recovering one from `store.recordings.first` is unreliable because
    /// `add` inserts at index 0 with no re-sort, so any recording added in
    /// between (a Voice Memos import, say) becomes `first`.
    ///
    /// The second argument is the speaker names the user assigned from the
    /// LIVE transcript pane while the recording ran (`LiveTranscriber.
    /// speakerNames`). They travel through this hook rather than being copied
    /// onto the row here because that copy was the bug in island-io/mila#209:
    /// a name already on the row makes `RecordingStore.setSpeakerName`
    /// no-change-guard out before it can fire `onSpeakerNamed`, the one hook
    /// that persists a voice profile — so a mid-recording label stuck to the
    /// transcript and taught the recogniser nothing, silently. There is no
    /// row to name while the recording runs (`store.add` happens in
    /// `stopRecording`), so deferring to here is what makes that single
    /// persistence trigger reachable at all. See `RecognisedSpeakerAssigner.
    /// finish(recording:liveSpeakerNames:)`.
    var onRecordingFinalized: ((_ recordingID: UUID, _ liveSpeakerNames: [String: String]) -> Void)?

    /// Called when the offline re-diarize pass has re-keyed a recording's raw
    /// `SPEAKER_NN` ids, carrying the **same** new→old mapping the names were
    /// remapped on (`SpeakerNameRemapper.dominantOldIDs`). MilaApp wires it
    /// to `ObservedVoiceSnapshots.remapSpeakerIDs`.
    ///
    /// Passing the identical mapping is the point, not an economy: it makes a
    /// new id's carried embedding come from the very fragment its name came
    /// from, so un-naming subtracts exactly what naming that fragment added.
    /// Deriving the two from different mappings is how an observation gets
    /// subtracted from a profile it was never added to.
    ///
    /// The observed embeddings have to cross this boundary on **the same**
    /// evidence as the names, or the two disagree: the names (and so the
    /// profile contributions they justified) survive while the observations
    /// that would reverse them do not, and un-naming a speaker after a
    /// re-diarize silently corrects nothing.
    var onSpeakerIDsRekeyed: ((_ recordingID: UUID, _ newToOldSpeakerIDs: [String: String]) -> Void)?

    /// Late-bound by MilaApp. When the live-transcript path saves a
    /// recording directly (skipping `transcription.enqueue` because the
    /// VAD path already produced segments), TranscriptionService's
    /// `onTranscriptionCompleted` hook never fires — so the summary
    /// trigger has to run from here instead. The enqueue path leans on
    /// the hook in TranscriptionService and doesn't touch this.
    var summarizer: RecordingSummarizer?

    /// Late-bound by MilaApp. Enforces the storage cap at record start:
    /// new recordings are blocked once the library reaches `limitBytes`.
    /// Existing / in-progress recordings are never touched.
    var storageSettings: RecordingStorageSettings?

    /// Late-bound by MilaApp. Obsidian vault destination + exporter. The
    /// live-transcript save path (below) mirrors the batch path's Obsidian
    /// wiring: mark the fresh completion pending so the summarizer's
    /// completion hook writes the note once the summary is ready.
    var obsidianSettings: ObsidianVaultSettings?
    var obsidianExporter: ObsidianExporter?

    /// Late-bound by MilaApp, which hands ownership here. Same reason as the
    /// summarizer above: the live-transcript save path never reaches
    /// `TranscriptionService.onTranscriptionCompleted`, so it marks its fresh
    /// completion for speaker-name suggestions itself (issue #348).
    var speakerNameSuggester: SpeakerNameSuggester?

    /// Active silence-watch task — cancelled when the recording stops so
    /// we never fire the warning for a recording that's already over.
    private var silenceWatchTask: Task<Void, Never>?

    /// Active record-start remote-backend probe (see `startRecording`).
    /// Single-owner: superseded when a new recording starts and cancelled
    /// when one stops, so an older probe — whose `GET /models` is still in
    /// flight against the same unchanged config (which `testConnection()`
    /// can't detect as stale) — can't land an out-of-order failure into
    /// `lastError`/`testStatus` after the user already moved on.
    private var remoteProbeTask: Task<Void, Never>?

    /// Background finalize tasks, keyed by the recording id they're
    /// finalizing. After `stopRecording` drains the live pipeline and
    /// frees the record button, the HEAVY tail of finalization — the
    /// offline re-diarize subprocess, the summarizer LLM call, the m4a
    /// transcode (or, for chunk/empty recordings, the batch
    /// transcription enqueue) — runs here so a new recording can start
    /// immediately. None of this tail touches the live singletons
    /// (`liveTranscriber` / `liveDiarizer` / `liveAISession`); it only
    /// reads the on-disk WAV + writes back to the store by id, so it's
    /// safe to overlap a fresh live recording. Mirrors
    /// `RecordingSummarizer`'s id-keyed background-task ownership model.
    private var finalizeTasks: [UUID: Task<Void, Never>] = [:]

    /// Recordings whose drive was gone at Stop, until they are finalized (or,
    /// if deleted meanwhile, until their audio is removed).
    private var waitingForAudio: Set<UUID> = []
    /// The recording whose live drain is running. Its drive can go away, and
    /// the user can delete it, before the drain ends.
    private var drainingID: UUID?
    /// The ones the user permanently deleted during that wait or drain: the
    /// delete may not have reached the file, and orphan recovery would bring
    /// it back.
    private var deletedWhileWaiting: Set<UUID> = []
    private var deletionObserver: AnyCancellable?

    /// True while a recording exists only in memory until its drive returns.
    /// Changing the storage folder would drop it.
    var isWaitingForRecordingsDrive: Bool {
        store.recordings.contains { waitingForAudio.contains($0.id) }
    }

    /// Returns true — and sets a user-facing `lastError` — when starting
    /// a new recording would exceed the configured storage cap. Called at
    /// the top of every record-start path.
    private func storageCapReached() -> Bool {
        guard let storageSettings else { return false }
        let used = store.currentUsageBytes()
        guard used >= storageSettings.limitBytes else { return false }
        let usedGB = Double(used) / 1_073_741_824.0
        transcription.lastError = String(
            format: "Storage limit reached (%.1f of %.0f GB used). Free up space or raise the limit in Settings ▸ Storage.",
            usedGB, storageSettings.limitGigabytes)
        quickActionsLog.error("recording blocked — storage cap reached (used=\(used, privacy: .public) limit=\(storageSettings.limitBytes, privacy: .public))")
        return true
    }

    init(session: RecordingSession,
         store: RecordingStore,
         transcription: TranscriptionService,
         languageSettings: RecordingLanguageSettings,
         postRecording: PostRecordingCoordinator) {
        self.session = session
        self.store = store
        self.transcription = transcription
        self.languageSettings = languageSettings
        self.postRecording = postRecording
        session.onMustStop = { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.stopRecording()
            }
        }
        deletionObserver = store.permanentlyDeleted
            .sink { [weak self] ids in
                guard let self else { return }
                self.deletedWhileWaiting.formUnion(ids.filter {
                    self.waitingForAudio.contains($0) || self.drainingID == $0
                })
            }
    }

    // MARK: - Unified Record

    /// One entry point for the big "Record" button on Home. Captures
    /// the mic, and optionally layers the entire system's audio on top
    /// when `withSystemAudio` is true. Tapping a second time stops the
    /// in-progress recording. The "include app audio" preference is
    /// held by the caller (HomeView's @AppStorage toggle) so we can
    /// stay stateless about it here.
    func toggleRecord(withSystemAudio: Bool) async {
        // Block re-entry only while `stopRecording` is closing the WAV and
        // saving the row (`isStoppingRecording`) — a tap there would either
        // stop the same capture twice or try to start on a session that is
        // still stopping.
        //
        // The previous recording's live-pipeline DRAIN does not block this
        // any more (issue #356): a start that lands in it captures
        // immediately and gets the live singletons the moment the drain
        // releases them (`isAwaitingLivePipeline`), so the drain can never
        // see the new recording reset the state it is snapshotting.
        //
        // The Record button is also `.disabled(actions.isStoppingRecording)`
        // for visual feedback, but a keyboard shortcut or AppleScript
        // can still drive this method directly — keep the guard.
        if isStoppingRecording {
            quickActionsLog.log("toggleRecord ignored — stop in progress")
            return
        }
        if case .recording = activeJob {
            await stopRecording()
        } else if case .recordingMic = activeJob {
            // Legacy state — shouldn't happen now that Home only routes
            // through this method, but covers a stale ActiveJob from an
            // in-flight session that started under an older code path.
            await stopRecording()
        } else if case .starting = activeJob {
            // The previous click is still bringing capture up. Neither a
            // second start (two concurrent bring-ups on one recorder) nor a
            // stop (there is no session to stop yet) is right, so the click
            // is dropped — the button is disabled and says "Starting…" for
            // exactly this window, but ⌘N and AppleScript reach here directly.
            quickActionsLog.log("toggleRecord ignored — recording is still starting")
        } else if activeJob == .none {
            await startRecording(withSystemAudio: withSystemAudio)
        }
    }

    /// Unified Home entry point: the main window has independent
    /// Microphone and App-audio toggles, and the (mic, app) combination
    /// selects the source:
    ///   - mic + app  → `.meeting` (mic clocked, system audio mixed in)
    ///   - mic only   → `.microphone`
    ///   - app only   → `.systemAudio` (all system audio, no mic — the
    ///     live feed is driven straight off the system-audio stream, so
    ///     there's no mic master-clock to stall on)
    ///   - neither    → no-op (the Record button is disabled in this case)
    ///
    /// App-only routes through `startAppRecording(app: nil, ...)` — the
    /// same path the old More ▸ App Audio picker used, minus the
    /// per-app selection (Home captures the whole system mix).
    func toggleRecord(microphone: Bool, appAudio: Bool) async {
        // Same gate as `toggleRecord(withSystemAudio:)`: only the stop itself
        // blocks, not the previous recording's live drain (issue #356).
        if isStoppingRecording {
            quickActionsLog.log("toggleRecord ignored — stop in progress")
            return
        }
        if isRecording {
            await stopRecording()
            return
        }
        guard activeJob == .none else {
            if case .starting = activeJob {
                // Same double-click window as in `toggleRecord(withSystemAudio:)`.
                quickActionsLog.log("toggleRecord ignored — recording is still starting")
            }
            return
        }
        guard microphone || appAudio else {
            quickActionsLog.log("toggleRecord ignored — both Microphone and App audio are off")
            return
        }
        // UI-TEST routing: when the finalize-regression E2E is driving the
        // app, the Record button tap must NOT spin up AVAudioEngine (no mic
        // on CI). Route to the fake-start seam instead; MilaApp's
        // `runFinalizeRegressionIfRequested` observes the resulting
        // `.recording` state transition and pumps the fixture WAV. Every
        // other code path (the real Stop above, the whole `stopRecording`
        // Phase A/Phase B split under test) is unchanged — only the START
        // is faked, exactly the part CI can't do for real.
        if CommandLine.arguments.contains("--ui-test-finalize-regression") {
            let url = store.freshAudioURL(suggestedName: "Recording")
            await startFakeRecordingForTesting(outputURL: url)
            return
        }
        if microphone {
            await startRecording(withSystemAudio: appAudio)
        } else {
            await startAppRecording(app: nil, includeMic: false)
        }
    }

    /// UI-TEST SEAM. Starts a recording without AVAudioEngine / the mic
    /// permission gate, so the audio-loopback E2E can drive the REAL
    /// `stopRecording` (Phase A / Phase B split) without a physical mic.
    /// Mirrors `startRecording(withSystemAudio:)`'s post-start bookkeeping
    /// — it sets `activeJob` (so `isRecording` is true and `stopRecording`
    /// builds the right title) and flips `RecordingSession.state` to
    /// `.recording` via `startFakeForTesting`, which is what
    /// `wireLiveAIPipeline` observes to wire up the live transcriber /
    /// diarizer / LLM session. The caller is responsible for pumping
    /// fixture samples into `session.onLiveSamples` and then calling
    /// `stopRecording()`.
    ///
    /// `withSystemAudio: false` so the saved recording's source is
    /// `.microphone` — the simplest path through `stopRecording`'s title /
    /// source switch and the post-stop empty-mic warning (which is a
    /// `lastError` toast, not a blocking modal, so it doesn't interfere).
    ///
    /// Guarded like the production start paths: refused only while a stop
    /// is closing the WAV (`isStoppingRecording`). A start during the prior
    /// recording's live drain is accepted and gets the live singletons when
    /// the drain releases them, exactly as a real start does (issue #356).
    ///
    /// Unlike the real starts it does not start the Live AI session — it
    /// never has — so the hand-over it requests carries no session start
    /// either.
    func startFakeRecordingForTesting(outputURL: URL) async {
        if isStoppingRecording {
            quickActionsLog.log("startFakeRecordingForTesting ignored — stop in progress")
            return
        }
        guard activeJob == .none else { return }
        prepareLivePipeline(startingLiveAISession: false)
        await session.startFakeForTesting(outputURL: outputURL)
        claimLivePipeline(startingLiveAISession: false)
        activeJob = .recording(withSystemAudio: false)
    }

    /// Per-recording live-pipeline setup that has to happen synchronously at
    /// record start, before capture flips `session.state` to `.recording`:
    ///  1. Decide `recordingRunsLivePipeline` for this recording.
    ///  2. Clear the live transcriber + diarizer of the PREVIOUS recording.
    ///     `stopRecording` reads `liveTranscriber.segments` as this
    ///     recording's live transcript, and nothing else clears them when the
    ///     live pipeline is skipped — so a recording made right after a live
    ///     one would be saved with the earlier meeting's transcript, marked
    ///     final and never batch-transcribed (and its stale speaker pool
    ///     snapshotted into voice recognition). Doing it here rather than only
    ///     in `wireLiveAIPipeline` also covers a stop that beats that async
    ///     observer. When the pipeline does run, the observer's own
    ///     `transcriber.start()` / `diarizer.reset()` repeat this harmlessly.
    private func prepareLivePipeline(startingLiveAISession: Bool) {
        // No settings object means no gate to apply: a host that never
        // injected `LiveAISettings` (the unit-test seams) gets the historical
        // behaviour — the live pipeline is whatever got wired, and Stop
        // snapshots it. `stopRecording` keys its live-state snapshot on this
        // value, so `false` here is not a harmless default: it would discard
        // the live transcript and speaker names of a recording whose pipeline
        // did run. In the app the settings are always injected.
        let runsLivePipeline = liveAISettings?.runsLivePipeline ?? true
        if recordingRunsLivePipeline != runsLivePipeline {
            recordingRunsLivePipeline = runsLivePipeline
        }
        liveAISessionStartedByRelease = false
        openingHasNoLabels = false
        // The previous recording's drain is still reading these (issue #356):
        // clearing them now would hand it an empty transcript and pool to save
        // as that recording's. `releaseLivePipeline()` clears them the moment
        // the drain is done, before this recording's live wiring runs.
        // (`recordingRunsLivePipeline` above is safe to set regardless — the
        // drain read its own copy before its first await.)
        if isFinalizingRecording {
            livePipelineResetDeferred = true
            liveAISessionStartDeferred = startingLiveAISession
            return
        }
        liveAISessionStartDeferred = false
        liveTranscriber?.reset()
        liveDiarizer?.reset()
    }

    /// Hand the live singletons to the recording whose capture just came up
    /// — now, or, when the previous recording's drain still owns them
    /// (`isFinalizingRecording`), as soon as it releases them. Called by every
    /// start path at the point its capture is confirmed up, BEFORE it
    /// publishes `activeJob = .recording…`, so the recording view never
    /// renders a frame of the previous meeting's live state as this one's.
    ///
    /// `startingLiveAISession` is whether this start path starts a fresh Live
    /// AI session for its recording (the real starts do; the UI-test fake
    /// start never has). Deferring that start is the important half: the
    /// drain still reads `liveAISession.summary` / `actionItems` for the
    /// recording it is saving, and `start()` clears both.
    private func claimLivePipeline(startingLiveAISession: Bool) {
        if isFinalizingRecording {
            // The session start (if any) was queued by `prepareLivePipeline`;
            // the release makes it.
            quickActionsLog.log("record start during the previous recording's live drain — capturing now, live pipeline follows when the drain releases it")
            isAwaitingLivePipeline = true
            return
        }
        // The drain released the pipeline while capture was still coming up,
        // and the release already started this recording's session.
        if liveAISessionStartedByRelease {
            liveAISessionStartedByRelease = false
            return
        }
        if startingLiveAISession { liveAISession?.start(languageCode: languageSettings.current.code) }
    }

    /// Runs when a drain lets go of the live singletons (the
    /// `isFinalizingRecording` `didSet`). Completes whatever a record start
    /// made during the drain had to defer — the clear and the Live AI session
    /// start `prepareLivePipeline` queued. The live WIRING (`MilaApp.wireLiveAIPipeline`) observes the flag clearing
    /// and runs after this, so it always finds the singletons cleared and the
    /// session fresh.
    ///
    /// Synchronous on purpose: nothing can observe the singletons between the
    /// drain's last read and the clear here, and `stopRecording` decides
    /// whether a recording owns the live pipeline on `isAwaitingLivePipeline`,
    /// which flips here in the same turn.
    private func releaseLivePipeline() {
        if livePipelineResetDeferred {
            livePipelineResetDeferred = false
            liveTranscriber?.reset()
            liveDiarizer?.reset()
        }
        // Started whether or not capture has been confirmed yet: a start
        // whose bring-up is still running when the drain ends is wired as
        // soon as its `.recording` is observed, and must find its session
        // fresh — `claimLivePipeline` then knows not to start it twice.
        if liveAISessionStartDeferred {
            liveAISessionStartDeferred = false
            liveAISession?.start(languageCode: languageSettings.current.code)
            liveAISessionStartedByRelease = !isAwaitingLivePipeline
        }
        isAwaitingLivePipeline = false
    }

    /// The recording that was waiting for the hand-over has ended before it
    /// got it: nothing is owed to it any more. The deferred clear stays
    /// pending — the singletons still have to be cleared for whatever records
    /// next — but the Live AI session start is dropped, so the drain's
    /// release doesn't start a session for a recording that is over.
    private func abandonLivePipelineClaim() {
        isAwaitingLivePipeline = false
        liveAISessionStartDeferred = false
    }

    /// End-of-drain disposal of the live diarizer. Normally its daemon is
    /// shut down with the recording. When a recording is waiting for the
    /// hand-over, a ready daemon is kept running and only the pool is cleared:
    /// that recording's held audio is replayed the moment it is wired, and a
    /// cold daemon (3–5 s of pyannote init) would skip every one of those
    /// utterances (`process` requires `isReady`), leaving its opening with no
    /// speaker labels. Its wiring's `start()` finds the daemon running and
    /// reuses it. Only while diarization is still configured — the
    /// "already running" path in `start()` does not re-check that.
    private func retireLiveDiarizerAfterDrain() {
        if isAwaitingLivePipeline,
           transcription.isDiarizationConfigured,
           liveDiarizer?.isReady == true {
            liveDiarizer?.reset()
        } else {
            openingHasNoLabels = isAwaitingLivePipeline && liveDiarizer?.didTimeOut == true
            liveDiarizer?.stop()
        }
    }

    /// Test seam, the pair of `startFakeRecordingForTesting`: end the fake
    /// recording WITHOUT the finalize tail — no saved `Recording`, no rename
    /// sheet, no batch transcription, summary or transcode. For tests that
    /// only need the live pipeline to have been running (`AppSceneChurnTests`
    /// drives the host app's real controller and must leave its store alone).
    ///
    /// `session.cancelAll()` takes the session straight to `.idle`, which
    /// `wireLiveAIPipeline` already treats as the sleep / lock / quit
    /// teardown: it drains and stops the live transcriber, diarizer and Live
    /// AI session itself, so nothing is left running against a recording that
    /// no longer exists.
    ///
    /// Returns only once that teardown has run: `cancelAll()` merely publishes
    /// `.idle`, and the `$state` observer then `await`s `transcribeNow()` and
    /// the diarizer drain on the same main-actor objects. Returning earlier
    /// would hand the next test a transcriber still mid-tick. The observer's
    /// last act is clearing `session.onLiveSamples`, so that is what is
    /// waited for (bounded — the observer is not installed in every host).
    func discardFakeRecordingForTesting() async {
        guard case .recording = activeJob else { return }
        abandonLivePipelineClaim()
        silenceWatchTask?.cancel()
        silenceWatchTask = nil
        remoteProbeTask?.cancel()
        remoteProbeTask = nil
        await session.cancelAll()
        activeJob = .none
        for _ in 0..<200 where session.onLiveSamples != nil {   // ≤ 10 s
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Whether a whisper model load in progress should refuse a record start.
    ///
    /// The gate exists for the LIVE pipeline: a recording started while the
    /// encoder is still compiling would feed live utterances to a model that
    /// is not ready. A recording that skips the live pipeline does not touch
    /// the model until its batch pass, which simply waits for the load. In
    /// batch-only mode the model is loaded on demand after every Stop
    /// (#393), so gating on any load would silently drop the next record start
    /// (a hotkey, a menu command, a back-to-back meeting's auto-start) for
    /// the length of every reload. `HomeView` greys the Record button on the
    /// same value.
    var modelPreparationBlocksRecordStart: Bool {
        Self.modelPreparationBlocksRecordStart(
            isPreparingModel: transcription.isPreparingModel,
            nextRecordingRunsLivePipeline: liveAISettings?.runsLivePipeline ?? true)
    }

    /// Pure form of `modelPreparationBlocksRecordStart`, for tests.
    /// `nextRecordingRunsLivePipeline` is the decision `prepareLivePipeline`
    /// will snapshot for the recording being started.
    nonisolated static func modelPreparationBlocksRecordStart(
        isPreparingModel: Bool,
        nextRecordingRunsLivePipeline: Bool
    ) -> Bool {
        isPreparingModel && nextRecordingRunsLivePipeline
    }

    /// Whether `startMeetingRecording` would be accepted right now.
    var canStartMeetingRecording: Bool {
        activeJob == .none && !isStoppingRecording && !modelPreparationBlocksRecordStart
    }

    /// Record a detected meeting: the microphone plus system audio. Unlike
    /// `toggleRecord` this never stops a recording that is already running.
    ///
    /// The caller keeps `cancellation` and trips it when the user no longer
    /// wants this start (they turned Auto off, the meeting ended). It reaches
    /// the bring-up itself, so a start cancelled in time never opens the
    /// microphone; one cancelled later is taken down before it is published
    /// as a recording. Either way there is no recording, no file and no error.
    ///
    /// `language` is asked when capture is up, which can be seconds later: what
    /// it returns becomes the current language then, and nil leaves that alone.
    ///
    /// `automatic`: the countdown started it, not a click. Returns the file
    /// being recorded, or nil when nothing was started.
    func startMeetingRecording(language: () -> RecordingLanguage? = { nil },
                               cancellation: CaptureStartCancellation, automatic: Bool) async -> URL? {
        guard canStartMeetingRecording, !cancellation.isCancelled else { return nil }
        await startRecording(withSystemAudio: true, language: language, cancellation: cancellation,
                             automatic: automatic)
        return isRecording ? session.fileURL : nil
    }

    private func startRecording(withSystemAudio: Bool, language: () -> RecordingLanguage? = { nil },
                                cancellation: CaptureStartCancellation = CaptureStartCancellation(),
                                automatic: Bool = false) async {
        // Controller-side counterpart to HomeView's
        // `.disabled(... transcription.isPreparingModel)`. The button
        // greys out during the first-time Neural Engine compile, but
        // keyboard shortcuts / menu commands / AppleScript drive this
        // method directly and would otherwise start a recording the
        // encoder can't yet transcribe — the user would speak for a
        // minute and get `segments=0` while the model finishes compiling.
        // Mirror the `isStoppingRecording` guard in `toggleRecord`.
        guard !modelPreparationBlocksRecordStart else {
            quickActionsLog.log("startRecording ignored — model still preparing (Neural Engine compile)")
            return
        }
        // Storage cap: refuse to start if the library is already full.
        if storageCapReached() { return }
        // `.meeting` mixes mic + system audio; `.microphone` is mic only.
        // The pure system-audio case (`.systemAudio`) is now reachable
        // only via the More page's "App Audio" entry — Home's Record
        // button always captures the mic so the user can talk on top
        // of whatever's playing.
        let source: RecordingSource = withSystemAudio ? .meeting : .microphone
        // From here on the click is accepted: publish `.starting` BEFORE the
        // first `await`, so the button flips the instant the user lets go of
        // it rather than whenever CoreAudio gets round to finishing (#293).
        guard beginStarting(source: source, cancellation: cancellation, automatic: automatic) else { return }
        // Every exit below that is not the success path must take `.starting`
        // back to `.none`, or the Record button and ⌘N stay on "Starting…"
        // for good. `endStartingWithoutRecording` is a no-op once `activeJob`
        // has moved on — the success path writes `.recording…` before
        // returning — so one `defer` covers the permission denial, both catch
        // arms, an abandoned start, and any early exit added later.
        defer { endStartingWithoutRecording() }
        // Pre-flight the mic auth check — if denied we want to point the
        // user at System Settings (like we do for screen recording),
        // not surface a vague "operation couldn't be completed" error
        // from deep inside AVAudioEngine.
        guard await ensureMicrophonePermission() else { return }
        // Sleep or lock can arrive while the permission prompt is up.
        if await abandonStartIfRequested(discarding: nil) { return }
        let prefix = withSystemAudio ? "Recording" : "Voice Memo"
        let url = store.freshAudioURL(suggestedName: prefix)
        // For system-audio-inclusive captures, the SystemAudioRecorder
        // also needs to know we want "everything" (no specific app).
        if withSystemAudio {
            session.selectApp(nil)
        }
        prepareLivePipeline(startingLiveAISession: true)
        do {
            try await session.start(source: source, outputURL: url,
                                    cancellation: startCancellation) {
                // The live transcription reads it when it sees `.recording`.
                if let language = language(), startCancellation?.isCancelled != true { languageSettings.current = language }
            }
            // Sleep or lock arrived during the bring-up, too late for the
            // `startCancellation` check before capture opened: capture is up
            // now and the user is gone, so take it down again rather than
            // record unattended — the same decision the guards make for an
            // active recording (#321). A cancel that arrived earlier made
            // `session.start` throw instead, and is handled in the catch.
            if await abandonStartIfRequested(discarding: url) { return }
            // Guarantee a fresh, isolated Live AI session for THIS recording
            // (new Claude session UUID + cleared summary/action items) before
            // any transcript can be fed. This is the single deterministic
            // reset point — relying on the async `.recording` state observer
            // (wireLiveAIPipeline) instead risked the transition being
            // coalesced under load, leaving the previous recording's session
            // live so its first tick `--resume`d the prior meeting →
            // cross-recording summary/action-item bleed. See LiveAISession.start().
            //
            // `claimLivePipeline` makes that start now, or — when the previous
            // recording's drain is still reading the session's summary — at
            // the moment the drain releases it (issue #356).
            claimLivePipeline(startingLiveAISession: true)
            activeJob = .recording(withSystemAudio: withSystemAudio)
            sleepGuard.preventIdleSleep(reason: "Mila is recording")
            startSilenceWatch(watching: source)
            armRemoteProbe()
        } catch SystemAudioRecorder.CaptureError.permissionDenied {
            if await abandonStartIfRequested(discarding: url) { return }
            screenRecordingPermissionMissing = true
        } catch {
            // A bring-up that failed on its own after sleep / lock had
            // already abandoned it: report the abandonment — the thing the
            // user did — rather than an error they were not there to see.
            if await abandonStartIfRequested(discarding: url) { return }
            if withSystemAudio, SystemAudioRecorder.isPermissionError(error) {
                screenRecordingPermissionMissing = true
            } else {
                transcription.lastError = "Could not start recording: \(error.localizedDescription)"
            }
        }
    }

    /// Claim `activeJob` for a record-start path by publishing `.starting`.
    /// Returns false — and starts nothing — when another job already holds it:
    /// a recording, an import, or an earlier start that is still bringing
    /// capture up.
    ///
    /// Called by every start path after its synchronous guards and BEFORE its
    /// first `await`. That ordering is the whole feature: the UI reads
    /// `activeJob`, and the first suspension is the one that can stall for
    /// seconds (`RecordingSession.start` → `MicrophoneRecorder.start`, #291).
    /// It is also the only re-entry guard the start paths have that holds
    /// during the bring-up — `RecordingSession.start`'s `state == .idle` and
    /// `MicrophoneRecorder.start`'s `!isRunning` both still pass until the
    /// bring-up has finished, so without this a second click ran a second
    /// bring-up against the same recorder (#293).
    ///
    /// `source` is what this start is about to bring up; it rides on the
    /// published state so the UI can describe the wait (see
    /// `ActiveJob.starting`).
    private func beginStarting(source: RecordingSource,
                               cancellation: CaptureStartCancellation = CaptureStartCancellation(),
                               automatic: Bool = false) -> Bool {
        guard activeJob == .none else {
            quickActionsLog.log("record start ignored — another job already owns activeJob")
            return false
        }
        pendingStartAbandonReason = nil
        startCancellation = cancellation
        startFollowsClick = !automatic
        // Provisional live decision for the recording being started.
        // `prepareLivePipeline` takes the real snapshot after the permission
        // check, which can wait on a system prompt; until then
        // `recordingRunsLivePipeline` would still hold the PREVIOUS
        // recording's answer, and MilaApp keeps or loads the local whisper
        // model on it while a start is in flight (#393). Written only on a
        // change, since `@Published` publishes on every write. The previous
        // recording's stop read its own copy before releasing `activeJob`,
        // so nothing still needs the old value.
        let provisional = liveAISettings?.runsLivePipeline ?? true
        if recordingRunsLivePipeline != provisional {
            recordingRunsLivePipeline = provisional
        }
        activeJob = .starting(source)
        return true
    }

    /// Undo `beginStarting()` on a failure exit (permission denied, bring-up
    /// threw, start abandoned). Guarded rather than a bare `activeJob = .none`
    /// so a start that lost `activeJob` to something else during its awaits
    /// does not stamp `.none` over that other job.
    private func endStartingWithoutRecording() {
        // An exit that returned without consulting the request (permission
        // denied after sleep) must not leave it lying around.
        pendingStartAbandonReason = nil
        startCancellation = nil
        if case .starting = activeJob {
            activeJob = .none
            // Nothing came up, so a Live AI session start queued for the
            // drain's release (`prepareLivePipeline`) is owed to no one.
            liveAISessionStartDeferred = false
        }
    }

    /// The check every start path runs when it regains control after an
    /// `await`: did sleep or lock abandon this start in the meantime
    /// (`abandonStartingRecording`), or did the caller of a meeting start
    /// cancel it? If not, nothing happens and this returns false. If so,
    /// whatever capture came up is torn down, the WAV the session opened is
    /// deleted, a user who clicked is told why nothing is recording — unless
    /// they cancelled it themselves — and the caller exits through its `defer`.
    ///
    /// The WAV is deleted because nothing was recorded, yet it is not
    /// guaranteed to be empty: `RecordingSession.start` has the mic stream
    /// flowing before it returns, so a few buffers can reach the file before
    /// `cancelAll` closes it — enough to clear `RecordingStore
    /// .emptyWAVByteCount` and come back after the next launch as a
    /// "Recovered recording" of nothing. `cancelAll` is a no-op while the
    /// session is still `.idle` (the bring-up threw, or never began), so the
    /// same call serves every point this is checked from.
    private func abandonStartIfRequested(discarding outputURL: URL?) async -> Bool {
        guard pendingStartAbandonReason != nil || startCancellation?.isCancelled == true else { return false }
        // The token can see the lock before the notification for it arrives.
        let foundLock = startCancellation?.foundScreenLocked == true
        let reason = pendingStartAbandonReason ?? (foundLock ? .screenLock : nil)
        pendingStartAbandonReason = nil
        await session.cancelAll()
        // A bring-up that succeeded had already published `.recording`, so
        // `wireLiveAIPipeline` wired the live pipeline and now runs its
        // `.idle` drain — asynchronously, ending in `aiSession.cancel()` and
        // `sidecarWriter.finish`. Hold `.starting` (the caller's `defer`
        // releases it) until that drain is done, or a quick next Record
        // click would start a recording whose fresh Live AI session and live
        // sidecar the old drain then tears down. The drain's last act is
        // clearing `onLiveSamples`; bounded, as in
        // `discardFakeRecordingForTesting`, because the observer is not
        // installed in every host.
        for _ in 0..<200 where session.onLiveSamples != nil {   // ≤ 10 s
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
        // Nobody waits for an automatic start. The meeting prompt asks again.
        guard let reason, startFollowsClick else {
            quickActionsLog.log("meeting record start taken back while capture was being set up")
            return true
        }
        let cause: String
        switch reason {
        case .systemSleep: cause = "the Mac went to sleep"
        case .screenLock: cause = "the screen was locked"
        }
        quickActionsLog.log("record start abandoned — \(cause, privacy: .public) while capture was being set up")
        transcription.lastError = "Recording did not start — \(cause) while capture was being set up."
        return true
    }

    // Back-compat shim so existing call sites + tests that toggle a
    // microphone-only recording keep working. The new Home routes
    // through toggleRecord(withSystemAudio:) instead; this thin wrapper
    // exists for the menu command + UI tests.
    func toggleVoiceMemo() async {
        await toggleRecord(withSystemAudio: false)
    }

    /// Returns true iff microphone access is granted (or was just granted
    /// by the user via the system prompt). Returns false and trips
    /// `microphonePermissionMissing` if denied / restricted — caller
    /// should bail. Idempotent: calling this when already authorized is
    /// a cheap no-op.
    private func ensureMicrophonePermission() async -> Bool {
        if let microphonePermissionOverride {
            let granted = microphonePermissionOverride()
            if !granted { microphonePermissionMissing = true }
            return granted
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            // First launch (or first launch on this bundle ID after a
            // rename). Trigger the OS prompt; the result determines
            // whether the recording proceeds.
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { microphonePermissionMissing = true }
            return granted
        case .denied, .restricted:
            microphonePermissionMissing = true
            return false
        @unknown default:
            microphonePermissionMissing = true
            return false
        }
    }

    /// Open System Settings → Privacy & Security → Microphone. Used by
    /// the in-app permission alert so the user can grant access in one
    /// click instead of hunting through Settings.
    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - App audio (system + optional mic)

    func presentAppPicker() async {
        await session.refreshSystemAudioApps()
        availableApps = session.system.availableApps
        isAppPickerShown = true
    }

    func startAppRecording(app: SCRunningApplication?, includeMic: Bool) async {
        isAppPickerShown = false
        // Same Neural-Engine-preparing guard as `startRecording` — the
        // app-audio entry point isn't behind the gated Home button.
        guard !modelPreparationBlocksRecordStart else {
            quickActionsLog.log("startAppRecording ignored — model still preparing (Neural Engine compile)")
            return
        }
        // Storage cap: refuse to start if the library is already full.
        if storageCapReached() { return }
        // Same stop gate as `toggleRecord`. `stopRecording` releases
        // `activeJob` to `.none` BEFORE its inline live-pipeline drain, so for
        // the length of the drain `beginStarting()` lets a start through —
        // deliberately, since issue #356. What keeps that start from
        // resetting the transcriber, diarizer and LLM session under the
        // snapshot the drain is still reading is not a refusal here but the
        // deferral in `prepareLivePipeline` / `claimLivePipeline`. Only the
        // stop itself (`isStoppingRecording`) is refused, which
        // `beginStarting` would also catch through `activeJob`; checked
        // explicitly so the log says why.
        if isStoppingRecording {
            quickActionsLog.log("startAppRecording ignored — stop in progress")
            return
        }
        // Accept the click and say so before the first `await` — see
        // `beginStarting`. This is also the first re-entry guard this path
        // has had: the app picker's "Start recording" reaches here directly,
        // and a pick made during an active job used to fall through
        // `session.start`'s silent `state == .idle` no-op and then overwrite
        // `activeJob` with a `.recordingApp` that captured nothing.
        let source: RecordingSource = includeMic ? .meeting : .systemAudio
        guard beginStarting(source: source) else { return }
        // See the matching `defer` in `startRecording`.
        defer { endStartingWithoutRecording() }
        // When the user opted into capturing their mic alongside system
        // audio, pre-flight the mic auth check too — otherwise the same
        // vague-error-after-rename trap as Voice Memo.
        if includeMic, !(await ensureMicrophonePermission()) { return }
        if await abandonStartIfRequested(discarding: nil) { return }
        session.selectApp(app)
        let titleBase = app?.applicationName ?? "System Audio"
        let url = store.freshAudioURL(suggestedName: titleBase)
        prepareLivePipeline(startingLiveAISession: true)
        do {
            try await session.start(source: source, outputURL: url,
                                    cancellation: startCancellation)
            // Sleep / lock during the bring-up — see `startRecording`.
            if await abandonStartIfRequested(discarding: url) { return }
            // Fresh, isolated per-recording Live AI session — see the matching
            // call in startRecording() for the full rationale.
            claimLivePipeline(startingLiveAISession: true)
            activeJob = .recordingApp(processID: app?.processID, includeMic: includeMic)
            sleepGuard.preventIdleSleep(reason: "Mila is recording")
            startSilenceWatch(watching: source)
            armRemoteProbe()
        } catch SystemAudioRecorder.CaptureError.permissionDenied {
            if await abandonStartIfRequested(discarding: url) { return }
            screenRecordingPermissionMissing = true
        } catch {
            if await abandonStartIfRequested(discarding: url) { return }
            if SystemAudioRecorder.isPermissionError(error) {
                screenRecordingPermissionMissing = true
            } else {
                transcription.lastError = "Could not start app recording: \(error.localizedDescription)"
            }
        }
    }

    /// Proactively verify a remote transcription backend now that capture is
    /// live. A bad key / unreachable endpoint otherwise stays invisible: the
    /// live path silently drops every utterance and the error only appears on
    /// the Stop batch pass (the user recorded a whole meeting before learning
    /// it failed). Non-blocking — recording already started and audio is being
    /// saved; this just races an error banner to the user. No-op for the local
    /// backend. Single-owner: cancel any prior probe so its (possibly stale)
    /// result can't overwrite UI state for this newer recording. Called from
    /// every record-start entry point (mic/meeting and app-audio) so no live
    /// path can fail silently. Cancelled in `stopRecording()`.
    private func armRemoteProbe() {
        remoteProbeTask?.cancel()
        remoteProbeTask = Task { [transcription] in
            // `cancel()` above is cooperative, so a just-superseded probe can
            // still get scheduled. Bail before touching `transcription` —
            // `probeRemoteBackendIfActive()`'s active-but-unconfigured branch
            // writes `lastError` synchronously, before any await/cancellation
            // check, so without this guard a stale probe could surface an
            // error for a recording the user has already moved past.
            guard !Task.isCancelled else { return }
            await transcription.probeRemoteBackendIfActive()
        }
    }

    /// Open the Screen & System Audio Recording pane in System Settings.
    /// Used by the in-app permission alert.
    func openScreenRecordingSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Stop & finalize any active recording

    /// `automatic`: a meeting's countdown ran out, nobody clicked.
    func stopRecording(automatic: Bool = false) async {
        // Nothing to stop yet: capture is still being brought up, and
        // `session.state` is still `.idle` while that runs. Letting this
        // through would be worse than a no-op — `session.stop()` returns the
        // already-assigned `fileURL` without stopping anything, and the code
        // below would then save a zero-length "recording", present the rename
        // sheet, and stamp `.none` over `.starting` seconds before the
        // bring-up completes and flips it back to `.recording`. Every UI stop
        // affordance is hidden or disabled in this window; this covers the
        // programmatic callers. The sleep / lock guards, which DO need to end
        // a start in flight, use `abandonStartingRecording` instead.
        if case .starting = activeJob {
            quickActionsLog.log("stopRecording ignored — capture is still starting")
            return
        }
        // One stop at a time. A second Stop while this one is closing the WAV
        // used to fall through to `session.stop()`, which returns the still-
        // assigned `fileURL` mid-teardown, and save the same capture twice.
        if isStoppingRecording {
            // A sleep that lands during a stop already in progress arrives
            // here via `stopBecauseOfSleep`, which set the reason before
            // calling. This call is dropped, so the reason must go with it —
            // left set, the NEXT recording's ordinary Stop would consume it,
            // suppress its rename sheet and raise a false "stopped because
            // your Mac went to sleep" alert. (The stop in progress read its
            // own reason before its first suspension.)
            pendingSleepStopReason = nil
            quickActionsLog.log("stopRecording ignored — a stop is already in progress")
            return
        }
        // Cleared where `activeJob` is released below — the point a new
        // recording may start — not by a `defer`: the live-pipeline drain
        // after that must not hold record starts off (issue #356).
        isStoppingRecording = true
        // Does this recording own the live singletons? Not if it started
        // during the PREVIOUS recording's drain and has not been handed them
        // yet (`isAwaitingLivePipeline`, cleared synchronously by the
        // release): they still hold the previous meeting, which that drain is
        // saving. Such a stop must neither wait for that drain — a slow or
        // hung one would keep the mic open on a recording the user stopped —
        // nor read or tear down what it is using. So it closes the capture
        // now and saves the row with no live transcript, which sends it to
        // the batch pass: the WAV has every sample, so nothing is lost but
        // the live preview.
        let ownsLivePipeline = !isAwaitingLivePipeline
        if !ownsLivePipeline {
            quickActionsLog.log("stopRecording — recording never received the live pipeline; stopping without it (batch transcription)")
            abandonLivePipelineClaim()
        }
        let captured = activeJob
        // Pinned at record start by `prepareLivePipeline()`. Every read of
        // the live singletons below is gated on it: when the live pipeline
        // did not run for THIS recording, nothing they hold can be this
        // recording's — at best it is empty, at worst it is a tick of the
        // previous meeting that was still in flight when `reset()` ran.
        // `reset()` and the transcriber's epoch guard are the first line of
        // defence; this is the second, so a snapshot can never promote stray
        // live text into a final transcript and skip the batch pass.
        let runsLivePipeline = ownsLivePipeline && recordingRunsLivePipeline
        // Read before the first await, like the line above: the next
        // recording's start sets it again.
        let openingHasNoLabels = self.openingHasNoLabels
        // And the live TRANSCRIPT is this recording's only if the live wiring
        // actually armed the transcriber for it. `prepareLivePipeline` resets
        // it at every record start; only `MilaApp.wireLiveAIPipeline` starts
        // it. When nothing did — the wiring was not running, as when it
        // lived on the main window's `.task` and that window was closed —
        // the transcriber holds only what a stray `runOnce` makes of
        // leftover buffer (or, before #317, a previous meeting's whole
        // transcript), and saving that as final skips the batch pass
        // the recording needs. Unarmed means no live text: the row goes to
        // the batch pass, which transcribes the WAV in full.
        let liveTranscriptIsThisRecordings = runsLivePipeline
            && (liveTranscriber?.wasStartedSinceReset ?? false)
        if runsLivePipeline && !liveTranscriptIsThisRecordings {
            quickActionsLog.error("stopRecording — the live transcriber was never started for this recording; ignoring its contents and sending the recording to batch transcription")
        }
        let durationBeforeStop = session.elapsed
        let sleepReason = pendingSleepStopReason
        pendingSleepStopReason = nil
        // Always cancel the silence-watch BEFORE the engine teardown so a
        // late-arriving "no sound" warning doesn't fire on a recording the
        // user already stopped (especially common for sub-10s recordings).
        silenceWatchTask?.cancel()
        silenceWatchTask = nil
        // Cancel any in-flight record-start remote probe for the same reason:
        // its failure result must not land after the recording is over.
        remoteProbeTask?.cancel()
        remoteProbeTask = nil
        // Release the sleep assertion as soon as the engine is shutting
        // down — keeping it past `stop()` would block idle sleep while
        // the user is just looking at the rename sheet.
        sleepGuard.allowIdleSleep()
        // Set `isFinalizingRecording = true` BEFORE `session.stop()` so
        // wireLiveAIPipeline's `.idle` handler (which fires during
        // session.stop()'s state transition) sees the flag and skips
        // its own drain + `transcriber.stop()`. Cursor flagged this in
        // PR review of 0c7ce08: setting the flag AFTER `await
        // session.stop()` left a window where `.idle` could call
        // `transcriber.stop()` mid-flight, wiping `liveTranscriber.
        // segments` before this function's inline drain reads them.
        // NOTE: `isFinalizingRecording` is deliberately NOT cleared by a
        // blanket `defer` here. It must stay `true` only for the bounded
        // live-pipeline drain below, and be cleared the instant that drain
        // + live-singleton teardown completes — so a recording started
        // during the drain gets the live pipeline before the heavy offline
        // tail (re-diarize / summarize / transcode) runs. Each early-return
        // path clears it explicitly; clearing it is what releases the
        // singletons (`releaseLivePipeline()`).
        //
        // Not set by a stop that does not own the live pipeline: the flag is
        // the PREVIOUS recording's drain's, and setting or clearing it here
        // would release the singletons under that drain.
        if ownsLivePipeline { isFinalizingRecording = true }
        guard let outputURL = await session.stop() else {
            // Same one-shot rule as the successful path: a failed stop
            // must not leave title/folder selected for the next recording.
            nextRecordingTitle = ""
            nextRecordingFolder = nil
            guard ownsLivePipeline else {
                // Nothing of the live pipeline is ours to tear down.
                activeJob = .none
                isStoppingRecording = false
                return
            }
            // Failed stop: still tear down the live pipelines since
            // wireLiveAIPipeline's `.idle` handler skipped its
            // teardown because of the flag. Without this, the
            // transcriber/diarizer keep stale state until the next
            // recording. Cursor (PRRT_kwDOSY2m-s6GOIj-) flagged it.
            liveTranscriber?.stop()
            liveDiarizer?.stop()
            // Nothing was captured, so there's no snapshot to protect —
            // shut the Live AI session down with the rest of the pipeline.
            // See the normal path for why this matters.
            liveAISession?.cancel()
            // Same reason as the normal-path clear below: the meeting is
            // over either way, so its notes must not carry into the next
            // recording.
            liveAISettings?.meetingContext = ""
            liveSidecarWriter?.finish(recordingID: nil)
            isFinalizingRecording = false
            activeJob = .none
            isStoppingRecording = false
            return
        }
        // Prefer what's actually on disk over the wall clock. For a healthy
        // recording the two agree; when they don't, the file is the truth and
        // the wall clock is a claim the user can't act on — the diagnostic
        // report that prompted this showed a 26:24 row whose audio was 24
        // seconds long, because `max()` always let the timer win. Fall back to
        // the wall clock only when the file can't be decoded at all — a
        // readable file reporting zero frames is a real answer, not a failure
        // to measure, and must not be re-inflated to the full wall clock.
        let problem = session.lastProblem
        // A full disk can leave the header unfinished; fix it before reading.
        if problem != nil { await WAVHeaderRepair.repairInBackground(at: outputURL) }
        // A drive that is gone keeps the audio: the row stays in memory until
        // it returns (`finalizeTailWhenAudioIsBack`).
        let audioIsMissing = !FileManager.default.fileExists(
            atPath: outputURL.deletingLastPathComponent().path)
        var decodedDuration = audioDuration(at: outputURL)
        // The exception to "zero frames is a real answer": audio was written,
        // so the header is still unfinished and the repair failed.
        if problem != nil, decodedDuration == 0, session.lastSavedSeconds > 0 { decodedDuration = nil }
        let capturedDuration = decodedDuration ?? 0
        let duration = decodedDuration
            ?? (problem == nil && !audioIsMissing ? durationBeforeStop : session.lastSavedSeconds)
        let (title, source, appName, appBundleID): (String, RecordingSource, String?, String?) = {
            switch captured {
            case .recordingMic:
                return (defaultTitle(prefix: "Voice Memo"), .microphone, nil, nil)
            case .recording(let withSystemAudio):
                // Unified Record: mic only when checkbox is off, or
                // mic + system mix when on. The title stays generic —
                // every recording is just "a recording" in the new UI.
                let prefix = "Recording"
                return (defaultTitle(prefix: prefix),
                        withSystemAudio ? .meeting : .microphone,
                        nil, nil)
            case .recordingApp(let pid, let includeMic):
                let capturedApp = availableApps.first(where: { $0.processID == pid })
                let app = capturedApp?.applicationName
                let prefix = app ?? "System Audio"
                // Persist the bundle ID too: it's the authoritative,
                // non-localized key `Recording.detectedMeetingApp` prefers
                // over the display name when picking a meeting-app badge.
                return (defaultTitle(prefix: prefix),
                        includeMic ? .meeting : .systemAudio,
                        app, capturedApp?.bundleIdentifier)
            default:
                return (defaultTitle(prefix: "Recording"), .microphone, nil, nil)
            }
        }()

        // A user-entered meeting name (from Home or the live recording
        // screen) overrides the auto-generated date-stamped title. Cleared
        // below once the recording is built so it doesn't carry over.
        let finalTitle = Self.resolvedRecordingTitle(userProvided: nextRecordingTitle,
                                                     defaultTitle: title)
        // Read before the clear below: the rename sheet needs to know the
        // title came from the user, so its background auto-title job doesn't
        // hand the name straight to the LLM and overwrite it.
        let titleWasUserProvided = !nextRecordingTitle
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Same one-shot rule as the title: capture, apply, then clear so
        // the next recording in this launch does not inherit the folder.
        let chosenFolder = nextRecordingFolder
        nextRecordingTitle = ""
        nextRecordingFolder = nil

        // Say why the audio is missing or short. `lastError` is one string, so
        // `stopMessage` picks the most specific explanation.
        let driveWasGone = audioIsMissing || problem == .driveUnavailable
        let stopProblem = driveWasGone ? .driveUnavailable : problem
        if let message = Self.stopMessage(problem: stopProblem,
                                          savedSeconds: session.lastSavedSeconds,
                                          source: source,
                                          micFrames: session.lastMicFrameCount,
                                          wallClock: durationBeforeStop,
                                          captured: capturedDuration) {
            quickActionsLog.error("captured \(capturedDuration, privacy: .public)s of audio for a \(durationBeforeStop, privacy: .public)s recording (source=\(source.rawValue, privacy: .public), micFrames=\(self.session.lastMicFrameCount, privacy: .public), micRebuilds=\(self.session.mic.restartCount, privacy: .public), problem=\(String(describing: stopProblem), privacy: .public))")
            // A write problem or an empty microphone recording replaces
            // whatever was there; "stopped early" doesn't replace a more
            // specific error.
            let isEmptyMicRecording = source == .microphone && session.lastMicFrameCount == 0
            if stopProblem != nil || isEmptyMicRecording || transcription.lastError == nil {
                transcription.lastError = message
            }
        }
        recordingStopNotice = stopProblem == nil ? nil : transcription.lastError

        // ---- IMMEDIATE: build a tentative Recording from whatever
        // live state is available RIGHT NOW (no awaits), add it to
        // the store, and present the rename sheet. Previously we
        // awaited transcribeNow + diarizer drain + LLM final tick
        // BEFORE presenting — that pushed the dialog appearance
        // anywhere from a few seconds to 30+ seconds after the user
        // tapped Stop, while their data was already visible in the
        // live pane. Now the dialog pops up instantly; the
        // background drain below updates the Recording (and thus
        // the sheet, which observes the store) as more data lands.
        let initialTranscriptSegments = liveTranscriptIsThisRecordings ? (liveTranscriber?.transcriptSegments ?? []) : []
        let initialSummary = (runsLivePipeline ? (liveAISession?.summary ?? "") : "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let initialItems = runsLivePipeline ? (liveAISession?.actionItems ?? []) : []
        // Use `.running` so the sheet shows the "transcribing in
        // progress" status icon while the background drain finishes
        // up. The flip to `.completed` (or `.pending` → `.enqueue`
        // path for the empty-segments fallback) happens at the end of
        // the drain task. Mirrors `useLiveTranscript` below: both VAD
        // and chunk modes produce live segments we want to preserve,
        // so the initial-status gate is segment-presence, not mode.
        let initialStatus: TranscriptionStatus = initialTranscriptSegments.isEmpty ? .pending : .running
        // `speakerNames` is deliberately NOT seeded from `liveTranscriber`
        // below, and neither is it copied onto `updated` in the drain. Both
        // copies used to exist, and between them they made mid-recording
        // speaker naming teach the recogniser nothing at all
        // (island-io/mila#209): the name was already on the row by the time
        // `onRecordingFinalized` fired, so `setSpeakerName`'s no-change guard
        // returned before firing `onSpeakerNamed` — the only hook that writes
        // a voice profile. The live map now travels through that hook instead,
        // which applies it via `setSpeakerName` and so keeps ONE persistence
        // trigger (a parallel write is what caused the double-merge fixed in
        // #204). Nothing reads the row's names in the meantime: the
        // post-record sheet renders the transcript only once the row leaves
        // `.pending`/`.running`, and the live MCP sidecar carries its own copy
        // of the map.
        let recording = Recording(
            title: finalTitle,
            duration: duration,
            source: source,
            audioFileName: outputURL.lastPathComponent,
            status: initialStatus,
            language: languageSettings.current.code,
            segments: initialTranscriptSegments,
            fullText: initialTranscriptSegments.map(\.text).joined(separator: " "),
            folder: chosenFolder,
            appName: appName,
            appBundleID: appBundleID,
            summary: initialSummary.isEmpty ? nil : initialSummary,
            actionItems: initialItems.isEmpty ? nil : initialItems
        )
        // From here, not from the end of the drain: the user can delete the
        // recording or change the storage folder while the drain runs.
        if driveWasGone { waitingForAudio.insert(recording.id) }
        if ownsLivePipeline { drainingID = recording.id }
        defer { if drainingID == recording.id { drainingID = nil } }
        store.add(recording)
        // The live sidecar is deliberately NOT closed here. `finish()`
        // publishes `completed` + `final_recording_id`, and that pair is a
        // promise to an external poller that the id it just got resolves to
        // the FINAL transcript. At this point it doesn't: `recording` holds
        // only the pre-drain snapshot, and the inline drain below is what
        // replaces its segments/fullText.
        //
        // Nothing stops a poller acting on `completed` the instant it lands,
        // so an mcp client that sees it here and immediately calls
        // get_transcript(final_recording_id) gets the INITIAL transcript and
        // stops polling — the handoff silently loses the tail of the meeting.
        // (CodeRabbit on #183.) The sidecar therefore stays in `recording`
        // — heartbeat still ticking, so a poller reads "live, nothing new"
        // rather than anything stale — and is finished at the end of the
        // drain, after `store.update`. Every exit from the drain below must
        // finish it: with the id when the row was updated, with `nil` when
        // the row is gone and there is nothing to hand off.
        // `add` already persisted the folder field, so this is NOT the common
        // path: `NextRecordingFolderPicker` only ever offers names that are
        // already in `store.folders`, and for those this branch is skipped.
        //
        // It is the reconciliation for a pick that went stale between
        // selection and Stop, which is the only way the UI can reach it: the
        // user deleted or renamed that folder in the sidebar mid-recording, so
        // `store.folders` no longer holds the name. (A caller setting
        // `nextRecordingFolder` programmatically to a brand-new name, or to one
        // differing only by case/whitespace, lands here too — `assign`
        // auto-creates and case-normalizes.)
        //
        // Do NOT drop the `assign` on the grounds that `add` already wrote
        // `folder`: it is what keeps the invariant the sidebar is built on —
        // a recording's `folder` is always a name present in `store.folders`.
        // Without it a folder deleted mid-recording leaves the new recording
        // tagged with a folder that has no row to reach it from.
        //
        // Honouring the stale pick (rather than silently unfiling) is
        // deliberate: "Save to <name>" was on screen right up to Stop, so
        // filing it there is what the user was told would happen. The folder
        // reappearing in the sidebar is the visible cost of that, and it is
        // the honest one. `RecordingFolderMenu` in the detail view is the
        // one-click undo.
        if let chosenFolder, !store.folders.contains(chosenFolder) {
            store.assign(recording, toFolder: chosenFolder)
        }
        activeJob = .none
        // The WAV is closed and the row saved: that is all a NEW recording has
        // to wait for, so the Record button frees up here — before the
        // live-pipeline drain below, not after it (issue #356). A start that
        // lands during the drain captures straight away and is handed the
        // live singletons when the drain releases them (`claimLivePipeline`).
        isStoppingRecording = false
        if sleepReason != nil {
            sleepInterruption = SleepInterruption(
                recordingID: recording.id,
                title: recording.title,
                durationSeconds: duration,
                wasOnBattery: !SleepGuard.isOnACPower()
            )
        }
        if sleepReason == nil {
            if storageSettings?.skipsNamingSheet == true {
                postRecording.autoSuggestOnly(recording, titleWasUserProvided: titleWasUserProvided)
                transcription.beginPreparingTranscript(recording.id)
                savedRecordingToOpen = recording.id
            } else {
                postRecording.present(recording, titleWasUserProvided: titleWasUserProvided,
                                      userIsActing: !automatic)
            }
        }

        // A recording that never had the live pipeline has nothing to drain,
        // no live sidecar of its own (it was never `begin`-ed, and the one on
        // disk belongs to the drain still running), and no live diarizer pool
        // to hand to voice recognition — the pool is the previous meeting's.
        // Its row was saved `.pending` with no live text above; the batch pass
        // transcribes the WAV.
        guard ownsLivePipeline else {
            let saved = store.recordings.first(where: { $0.id == recording.id }) ?? recording
            finalizeTailWhenAudioIsBack(for: saved, liveTranscriptIsAuthoritative: false,
                                        driveWasGone: driveWasGone)
            return
        }

        // ---- INLINE LIVE-PIPELINE DRAIN: finalize whatever was still
        // in-flight in the live singletons, then update the Recording in
        // the store so the sheet re-renders with final data.
        //
        // This drain — and ONLY this drain — runs INLINE (not in a
        // background Task), and `isFinalizingRecording` stays `true` for
        // exactly this window. Everything here reads or mutates the live
        // singletons (`liveTranscriber` / `liveDiarizer` / `liveAISession`),
        // which must NOT be touched by a background task, for two reasons:
        //
        //   1. Bugbot Finding #1: those singletons get reset on the NEXT
        //      recording's `start()` (epoch bump, `aiSession.start()`,
        //      `diarizer.reset()`). A background task reading them after a
        //      new recording started would snapshot the NEW recording's
        //      state and apply it to the OLD recording's id. What prevents
        //      that is the hand-over protocol keyed on
        //      `isFinalizingRecording`: a new recording may START during
        //      this drain (issue #356 — its capture is not ours to hold up),
        //      but `prepareLivePipeline` / `claimLivePipeline` defer every
        //      reset and the Live AI session start until this drain clears
        //      the flag, and `wireLiveAIPipeline` holds its live wiring for
        //      the same moment. So nothing below can see the next recording
        //      in these objects.
        //
        //   2. Bugbot Finding #3: `wireLiveAIPipeline`'s `.idle`
        //      handler also drains the same pipelines. Without
        //      explicit coordination the two paths interleave —
        //      `.idle` can call `transcriber.stop()` while we're
        //      still reading state, wiping segments out from under
        //      the snapshot.
        //
        // The HEAVY tail that follows the snapshot (offline re-diarize /
        // summarize / transcode / batch enqueue) touches none of those
        // singletons, so it's split off into a background `finalizeTasks`
        // entry (`finalizeTail`) and runs with the live pipeline already
        // handed on.
        //
        // The sheet still appears immediately: `postRecording.present`
        // above sets a `@Published` value, which SwiftUI schedules
        // for the next runloop tick. That tick happens during the
        // first `await` below (releasing the @MainActor), so the
        // sheet renders within ~16ms even though we don't return
        // from `stopRecording` for another few seconds.
        //
        // `isFinalizingRecording` was set above (before `session.stop()`)
        // so the `.idle` handler skips its own drain + cleanup. We own
        // the lifecycle in this codepath.
        // Nothing to drain when the live pipeline never ran for this
        // recording — and `transcribeNow()` would start a whisper pass over
        // whatever audio the transcriber happens to hold, which is not this
        // recording's. The same holds when the pipeline ran but the
        // transcriber was never armed for this recording
        // (`liveTranscriptIsThisRecordings`).
        if liveTranscriptIsThisRecordings {
            await liveTranscriber?.transcribeNow()
            // Utterances the live path gave up on (the remote server was
            // unreachable through the drain, or refused them): transcribe just
            // those spans of the WAV and slot the text in by time, BEFORE the
            // diarizer labels are applied so the recovered lines get speakers
            // too. Bounded: `transcribeSpans` stops at the first failure and
            // uses the short live request timeout, and it is skipped outright
            // when the drain has just found the server unreachable (#355).
            await liveTranscriber?.recoverUntranscribedAudio(from: outputURL)
        }
        if runsLivePipeline {
            await liveDiarizer?.awaitPending()
            if let diar = liveDiarizer {
                liveTranscriber?.applySpeakerLabels(diar.intervals)
            }
        }
        // The final Live-AI summary tick is deliberately NOT awaited here.
        // It used to run inline (feed the post-drain transcript, then
        // `awaitFinalTick()` the resulting `claude` call), which held the
        // Record button on "Finalizing…" for the whole summary subprocess —
        // several seconds on a real conversation — even though the transcript
        // was already complete and on screen. We now snapshot whatever the
        // rolling live summary / action items are RIGHT NOW (for instant
        // display in the post-record sheet), free the button below the
        // instant the transcript is saved, and let `finalizeTail` regenerate
        // the summary from the full transcript in the background. The saved
        // summary upgrades in place a few seconds later, queue-style.
        // See island-io/mila#86.

        // Snapshot final state. Safe to read now because `.idle`
        // handler is skipping its `transcriber.stop()` /
        // `diarizer.stop()` while `isFinalizingRecording` is true.
        let finalTranscriptSegments = liveTranscriptIsThisRecordings ? (liveTranscriber?.transcriptSegments ?? []) : []
        // Labels are missing because the helper was stuck, now or when this
        // recording started.
        let liveDiarizerTimedOut = runsLivePipeline
            && (liveDiarizer?.didTimeOut == true
                || openingHasNoLabels && finalTranscriptSegments.contains { $0.speaker == nil })
        // Snapshotted here for the same reason as the segments themselves —
        // before `liveTranscriber?.stop()` below — because it is what tells an
        // emptied live transcript apart from one that never existed. See
        // `liveTranscriptIsAuthoritative`.
        let userDeletedLiveLines = liveTranscriptIsThisRecordings && (liveTranscriber?.hasUserDeletedSegments ?? false)
        // Same snapshot rule: audio the live transcript is still missing after
        // the span pass in the drain above (#355). Saved on the row below.
        let untranscribedSpans = liveTranscriptIsThisRecordings ? (liveTranscriber?.untranscribedSpans ?? []) : []
        let finalSummary = (runsLivePipeline ? (liveAISession?.summary ?? "") : "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalItems = runsLivePipeline ? (liveAISession?.actionItems ?? []) : []
        // Whether the live pipeline ran in VAD mode (utterance-bounded
        // + speaker-diarized). Chunk mode produces segments too but
        // they lack speakers, so the batch pass still needs to run.
        // VAD runs independently of Live AI being on (the diarizer
        // sits at the recording-session level, not the LiveAISession
        // level), so the gate is `useVAD` only — not && enabled.
        // Cursor (PRRT_kwDOSY2m-s6GOIj4) caught this: gating on
        // `enabled` made VAD-with-LiveAI-off recordings unnecessarily
        // re-batch-transcribed.
        let vadActive = runsLivePipeline && (liveAISettings?.useVAD == true)
        // Meeting mode now feeds the mic+system MIX to the live
        // transcriber (RecordingSession.consumeMic clocks off the mic and
        // mixes in buffered system audio), so the live transcript is
        // COMPLETE — app-/system-side speech is in it, not just the mic.
        // That means meeting recordings can be authoritative on the same
        // terms as any other source and no longer need a forced batch
        // re-transcribe of the WAV (which was also re-summarizing on top of
        // the live AI summary). The remaining gate is `vadActive` below:
        // chunk mode still needs the batch pass for speaker labels.
        //
        // Earlier this forced batch transcription for `.meeting` because the
        // live feed was mic-only and the saved transcript would otherwise
        // drop system-side speech (Cursor PRRT_kwDOSY2m-s6GOIjm). The live
        // feed now carries the full mix, so that no longer applies.
        // Two questions, two gates:
        //
        //   1. `hasLiveSegments`: do we have something to SHOW the user
        //      in the rename sheet right now? Both VAD and chunk-mode
        //      produce segments worth displaying immediately — wiping
        //      them on save (the old `&& vadActive` gate) made the
        //      sheet briefly show text and then go blank.
        //
        //   2. `liveTranscriptIsAuthoritative`: are the saved segments
        //      the FINAL truth, or do we still need a batch pass to
        //      add speaker labels? Only the VAD path runs the
        //      diarizer (via `transcriber.onUtteranceCaptured`) —
        //      chunk mode segments lack speaker info, so we keep
        //      them visible but enqueue for batch diarization, which
        //      overwrites them when done.
        //
        // `vadActive` is `liveAISettings.useVAD` (see above) AND
        // `runsLivePipeline`: a recording that skipped the live pipeline
        // snapshots nothing above — `prepareLivePipeline` cleared the
        // transcriber at record start, and the snapshot ignores it anyway —
        // so it is never authoritative, whatever the transcriber holds.
        let hasLiveSegments = !finalTranscriptSegments.isEmpty
        // A live transcript the user EMPTIED by deleting every line is not the
        // same thing as one that was never produced, and `hasLiveSegments`
        // cannot tell them apart on its own. It exists for the second case: no
        // live text means the live path gave us nothing, so fall back to the
        // batch pass. Run that fallback after a hand-emptied transcript and the
        // batch pass re-transcribes the WAV and writes every deleted line back
        // into recordings.json, the `.txt` sidecar and the `.srt` — the
        // resurrection `bugbot-rules/deleted-data-stays-deleted.md` describes,
        // reached by the one route the UI-side gate cannot cover, because
        // emptying `segments` is itself what flips this gate. Deleting every
        // line is the strongest statement a user can make that this must not be
        // recorded, so a deliberate emptying stays authoritative and saves
        // empty. (Cursor Bugbot on #229.)
        let userEmptiedLiveTranscript = userDeletedLiveLines && !hasLiveSegments
        let liveTranscriptIsAuthoritative = (hasLiveSegments || userEmptiedLiveTranscript) && vadActive
        // Spans the transcript is still missing are only worth recording on a
        // final live transcript that has text: a non-authoritative row gets
        // the full batch pass (which covers them), and a transcript the user
        // deliberately emptied stays empty — offering to "retry" text into it
        // would undo that.
        let missingSpansToSave = (liveTranscriptIsAuthoritative && hasLiveSegments) ? untranscribedSpans : []
        if !untranscribedSpans.isEmpty {
            quickActionsLog.log("""
                live transcript still missing \(untranscribedSpans.count, privacy: .public) spans after \
                the span pass — saved on the row: \(missingSpansToSave.count, privacy: .public)
                """)
        }
        let finalFullText = finalTranscriptSegments.map(\.text).joined(separator: " ")

        guard var updated = store.recordings.first(where: { $0.id == recording.id }) else {
            // Recording was removed from the store between `add` and
            // here (e.g. user hit Cancel on the rename sheet). Nothing
            // more to update, but we still need to clean up the live
            // pipelines below before returning.
            liveTranscriber?.stop()
            retireLiveDiarizerAfterDrain()
            // The row this snapshot belonged to is gone, so there is
            // nothing left to read `summary` / `actionItems` for.
            liveAISession?.cancel()
            // Close the sidecar with NO handoff id: the recording the
            // poller would have been sent to no longer exists, so naming
            // it would hand out an id `get_transcript` can only 404 on.
            // `completed` + no id is the documented "check
            // list_recordings for the newest entry" case.
            liveSidecarWriter?.finish(recordingID: nil)
            // Third exit from a finished recording, and it needs the same
            // clear as the other two — otherwise cancelling the rename
            // sheet is enough to carry this meeting's notes into the next
            // recording. (CodeRabbit on #111.)
            liveAISettings?.meetingContext = ""
            isFinalizingRecording = false
            // The delete couldn't reach audio on a drive that was away: wait
            // for the drive and remove it then.
            if driveWasGone || deletedWhileWaiting.contains(recording.id) {
                finalizeTailWhenAudioIsBack(for: recording, liveTranscriptIsAuthoritative: false,
                                            driveWasGone: true)
            }
            return
        }
        updated.segments = finalTranscriptSegments
        // Not silently complete: the detail view says how much is missing and
        // offers "Retry missing parts" (#355).
        updated.untranscribedSpans = missingSpansToSave.isEmpty ? nil : missingSpansToSave
        // Mid-recording speaker renames from the live pane are NOT copied
        // onto the row here — see the note at `store.add` above. They are
        // handed to `onRecordingFinalized` below (still before
        // `liveTranscriber?.stop()`, so the map is intact) and applied with
        // `store.setSpeakerName`, which is what lets them persist a voice
        // profile. `finalizeTail` still remaps whatever the row ends up
        // holding if the offline re-diarize pass re-keys the speaker IDs — it
        // re-reads the row rather than using this snapshot, precisely so a
        // name assigned after this line is not lost.
        // Always preserve fullText when we have live segments — the
        // sheet should show what the user just saw on screen, even
        // for chunk mode while the batch diarization pass is still
        // pending. Batch will overwrite segments + fullText when done.
        updated.fullText = hasLiveSegments ? finalFullText : ""
        updated.summary = finalSummary.isEmpty ? nil : finalSummary
        updated.actionItems = finalItems.isEmpty ? nil : finalItems
        if userEmptiedLiveTranscript {
            // Emptying the live transcript is a DISCARD of the transcript, so
            // the artifacts DERIVED from it go with it. Both were produced by
            // the Live AI loop from text that no longer exists, and nothing
            // downstream would replace them: `RecordingSummarizer.regenerate`
            // bails on an empty `fullText` (and only ever writes `summary`,
            // never `actionItems`), and an authoritative row owes no batch
            // pass, so there is no completion hook either. Keeping them would
            // leave the transcript reading clean while the deleted words sit
            // in the `summary` field of `recordings.json` and in everything
            // that reads the row — MCP `get_transcript` included, which serves
            // summary + action items by default. (Cursor Bugbot on #229.)
            //
            // Scoped to a FULL emptying on purpose. A partial delete leaves a
            // non-empty transcript, and dropping a meeting's whole summary
            // because one line was removed would be its own data loss; that
            // case is discussed on the PR (the summary is regenerated from the
            // clean text, but `actionItems` are not).
            updated.summary = nil
            updated.actionItems = nil
        }
        updated.status = liveTranscriptIsAuthoritative ? .completed : .pending
        // `update` reports whether the `.txt` sidecar AND recordings.json
        // actually landed on disk. Both used to fail silently, so the handoff
        // could name an id whose transcript a separate process still reads as
        // the PREVIOUS text — `MilaStoreReader.transcriptText` prefers the
        // sidecar, so a suppressed write error there is indistinguishable
        // from a successful save on this side. (CodeRabbit on #183.)
        let persisted = store.update(updated)
        // NOW the handoff can be published, and only if it is honest.
        // Ordering matters — see the note at `store.add` above. So does
        // WHETHER: on a failed write we still close the sidecar (the
        // recording is over; leaving it `recording` would strand a poller on
        // a heartbeat that never ticks again) but publish NO id, which is the
        // already-documented "check list_recordings for the newest entry"
        // shape. Sending the client to a listing built from what is really on
        // disk beats sending it to an id that resolves to a stale transcript.
        if !persisted {
            quickActionsLog.error("""
                transcript persistence failed for \(updated.id, privacy: .public) — \
                closing the live sidecar without a handoff id
                """)
        }
        // The third condition on the handoff, after WHEN and WHETHER: whether
        // the transcript is FINAL. `liveTranscriptIsAuthoritative` is exactly
        // that — it is what decided `.completed` vs `.pending` above. Chunk
        // mode, the hardware-gated path and empty-live recordings all still
        // need the batch worker, so they close without an id and the handoff is
        // published later from the batch-completion hook. Publishing it here
        // pointed clients at a `.pending` row holding either unlabeled or
        // entirely empty text, while the live tool's note called it
        // authoritative. (CodeRabbit on #183.)
        liveSidecarWriter?.finish(recordingID: persisted ? updated.id : nil,
                                  transcriptIsFinal: liveTranscriptIsAuthoritative)

        // Cross-recording voice recognition gets its one shot here, with the
        // id of the recording that actually just finished. This is the only
        // point where reading the live diarizer for *this* recording is
        // sound: `awaitPending()` above means `intervals` are final, the
        // `isFinalizingRecording` window below hasn't closed so no new
        // recording can have `reset()` the pool, and `updated` is already
        // written so the speaker names it assigns won't be clobbered by the
        // snapshot above.
        //
        // Deliberately a callback with the id rather than something MilaApp
        // observes: it used to run off `.onChange(of: actions.isRecording)`,
        // which carries no id and had to guess with `store.recordings.first`
        // — and `add` inserts at index 0, so a Voice Memos import landing in
        // between made the memo "the recording that just stopped".
        //
        // It also carries the live pane's speaker names, which is what makes
        // naming a speaker mid-recording learn a voice profile at all
        // (island-io/mila#209). Read from `liveTranscriber` here — before the
        // teardown below — and applied on the far side through
        // `store.setSpeakerName`, the single persistence trigger.
        onRecordingFinalized?(recording.id,
                              runsLivePipeline ? (liveTranscriber?.speakerNames ?? [:]) : [:])
        // Those names are written into the STORED row by `setSpeakerName`, not
        // into this local copy, so re-read it. Without this the tail below
        // carries a `speakerNames`-less snapshot and its
        // `TranscriptExporter.writeSRT(for: updated, …)` would overwrite the
        // named `.srt` that `setSpeakerName` just wrote with an unnamed one.
        if let named = store.recordings.first(where: { $0.id == recording.id }) {
            updated = named
        }

        // ---- END OF THE LIVE-PIPELINE-OWNING PHASE.
        //
        // Everything above read or mutated the live singletons
        // (`liveTranscriber` / `liveDiarizer` / `liveAISession`). We've now
        // snapshotted their final state onto `updated` and written it to
        // the store, so it's safe to tear them down — and once they're
        // torn down, a NEW recording can grab them via `start()`.
        //
        // Cleanup: `.idle` handler skipped these because the flag was set.
        liveTranscriber?.stop()
        retireLiveDiarizerAfterDrain()
        // Shut the Live AI session down too — deliberately AFTER the
        // snapshot above, because `cancel()` clears `summary` /
        // `actionItems` and those are what we just saved.
        //
        // Left running, the session outlives the recording: a
        // `pendingKickTask` sleeping out the min-interval floor wakes up
        // after the meeting is over and spawns a full `claude --resume`
        // subprocess whose result lands on a Recording that was already
        // written — observed 2026-07-26: stop at 13:33:58, a tick at
        // 13:34:49. `finalizeTail` regenerates the summary from the complete
        // transcript anyway, so that call was never anything but waste.
        //
        // (There used to be a second reason: the session's per-recording
        // stable sandbox, and the `~/.claude/projects/` directory it minted,
        // were only removed by `cancel()`. Issue #181 replaced both with the
        // one shared CWD `LLMRunner.sandboxDirectory()` owns, so there is
        // nothing per-recording left to leak.)
        //
        // Not done in `wireLiveAIPipeline`'s `.idle` handler: that fires
        // during `session.stop()` above, i.e. BEFORE the snapshot, and it
        // deliberately leaves the session alone for exactly that reason.
        // This is the one place that knows the snapshot is already safe.
        liveAISession?.cancel()
        // Per-meeting background notes die with the meeting. Cleared HERE
        // (not in `LiveAISession.start()`) because a recording can begin
        // before the user has pasted anything — clearing at start would
        // wipe notes prepared for the meeting about to happen. Leaving
        // them set is what produced blended "previous call + this call"
        // summaries when the agenda lived in the persistent `prompt`
        // instead: see LiveAISettings.meetingContext.
        liveAISettings?.meetingContext = ""
        // Release the live singletons NOW. The heavy tail below (offline
        // re-diarize subprocess / summarizer LLM call / m4a transcode, or
        // the batch-transcription enqueue) touches only the on-disk WAV,
        // the store, and the already-serialized background services — never
        // the live singletons — so it's safe to run it concurrently with a
        // fresh live recording. Clearing the flag runs `releaseLivePipeline()`,
        // which hands the singletons to a recording started during this drain
        // (if any) before anything else on the main actor runs.
        isFinalizingRecording = false

        finalizeTailWhenAudioIsBack(for: updated,
                                    liveTranscriptIsAuthoritative: liveTranscriptIsAuthoritative,
                                    driveWasGone: driveWasGone,
                                    liveDiarizerTimedOut: liveDiarizerTimedOut)
    }

    /// `finalizeTail`, once the recording's audio can be read. Normally that
    /// is now. When the recordings drive was gone at Stop, wait for it, repair
    /// the unfinished header, save the row that only exists in memory, and
    /// then finalize. Quitting first is covered at the next launch by orphan
    /// recovery, which loses the row's text but not the audio.
    ///
    /// `driveWasGone` is what Stop saw. The drive can return during the live
    /// drain, before this runs; the header still needs its repair then, or
    /// the audio reads as empty and the batch pass may auto-drop it.
    ///
    /// `internal` so a test can edit the row while this waits.
    func finalizeTailWhenAudioIsBack(for recording: Recording,
                                     liveTranscriptIsAuthoritative: Bool,
                                     driveWasGone: Bool,
                                     liveDiarizerTimedOut: Bool = false) {
        // The text is final. The speaker pass still to come can take many
        // minutes, and keeps what the user changes until then.
        if liveTranscriptIsAuthoritative { transcription.endPreparingTranscript(recording.id) }
        let url = store.audioURL(for: recording)
        let folder = url.deletingLastPathComponent()
        guard driveWasGone || !FileManager.default.fileExists(atPath: folder.path) else {
            finalizeTail(for: recording, liveTranscriptIsAuthoritative: liveTranscriptIsAuthoritative,
                         liveDiarizerTimedOut: liveDiarizerTimedOut)
            return
        }
        let id = recording.id
        let transcription = self.transcription
        waitingForAudio.insert(id)
        // The row can already read `.completed`, so say now that its speaker
        // labels aren't final, as `finalizeTail` does (#211).
        if Self.willFinalizeSpeakers(
            liveTranscriptIsAuthoritative: liveTranscriptIsAuthoritative,
            liveSpeakerCount: Set(recording.segments.compactMap(\.speaker)).count,
            diarizationConfigured: transcription.isDiarizationConfigured,
            liveDiarizerTimedOut: liveDiarizerTimedOut) {
            transcription.beginSpeakerFinalization(id)
        }
        finalizeTasks[id] = Task { @MainActor [weak self] in
            var handedOver = false
            defer {
                self?.waitingForAudio.remove(id)
                self?.deletedWhileWaiting.remove(id)
                if !handedOver {
                    transcription.endSpeakerFinalization(id)
                    transcription.endPreparingTranscript(id)
                }
            }
            while !Task.isCancelled {
                guard let self else { return }
                // The folder, not the file: a file that didn't survive the
                // unplugging must not keep the row and its text unsaved.
                let folderIsBack = FileManager.default.fileExists(atPath: folder.path)
                if self.deletedWhileWaiting.contains(id) {
                    transcription.endSpeakerFinalization(id)
                    if folderIsBack {
                        try? FileManager.default.removeItem(at: url)
                        return
                    }
                } else {
                    guard self.store.recordings.contains(where: { $0.id == id }) else { return }
                    if folderIsBack {
                        await WAVHeaderRepair.repairInBackground(at: url)
                        // Read after the await, so an edit made during it is
                        // kept. Gone by now means deleted: go round again.
                        guard var repaired = self.store.recordings.first(where: { $0.id == id }) else { continue }
                        // Zero after a failed repair is not the real length.
                        if let duration = self.audioDuration(at: url), duration > 0 { repaired.duration = duration }
                        // Nothing in the trash is transcribed or sent to an
                        // LLM; `.failed` offers Transcribe after a restore.
                        let isTrashed = repaired.isTrashed
                        if isTrashed, repaired.status == .pending { repaired.status = .failed }
                        if self.store.update(repaired) {
                            guard !isTrashed else { return }
                            handedOver = true
                            self.finalizeTail(for: repaired,
                                              liveTranscriptIsAuthoritative: liveTranscriptIsAuthoritative,
                                              liveDiarizerTimedOut: liveDiarizerTimedOut,
                                              speakersWereCorrected: !Self.speakersAreUntouched(
                                                in: repaired.segments, since: recording.segments))
                            return
                        }
                    }
                }
                try? await Task.sleep(for: self.audioReturnPollInterval)
            }
        }
    }

    /// What to tell the user about audio that is missing or short after a
    /// Stop, or nil when there is nothing to say. A problem saving the audio
    /// outranks the microphone explanations, which would be wrong for it.
    nonisolated static func stopMessage(problem: RecordingProblemCause?,
                                        savedSeconds: TimeInterval,
                                        source: RecordingSource,
                                        micFrames: Int,
                                        wallClock: TimeInterval,
                                        captured: TimeInterval) -> String? {
        if let problem {
            let saved = formatDuration(savedSeconds)
            switch problem {
            case .diskFull:
                return "Not all of this recording could be saved: the disk is full or almost full. \(saved) of audio was saved. Free some space before recording again."
            case .diskNearlyFull:
                return "Mila stopped the recording because the disk is almost full. \(saved) of audio was saved. Free some space before recording again."
            case .driveUnavailable:
                return "The drive holding your recordings isn't available. The recording and its text are kept in Mila but aren't saved yet — reconnect the drive before quitting Mila. Up to \(saved) of audio was written to it."
            case .unknown:
                return "Not all of this recording could be saved: Mila couldn't write to the recording file. \(saved) of audio was saved."
            }
        }
        // A mic-only recording with no frames produces an empty WAV. Meeting
        // captures can still succeed on the system-audio leg.
        if source == .microphone, micFrames == 0 {
            return "Microphone captured no audio. Check System Settings ▸ Privacy & Security ▸ Microphone, and that the input selected in Settings ▸ Audio Input isn't muted, disconnected, or in use by another app."
        }
        // Capture that died part way through would otherwise be silent: the
        // transcript just stops early.
        if capturedAudioFellShort(source: source, wallClock: wallClock, captured: captured) {
            return "Only \(formatDuration(captured)) of audio was captured for a \(formatDuration(wallClock)) recording — capture stopped early. This usually means the input device changed or went away mid-recording (headphones unplugged, a USB mic removed, or another app taking over the device). Pinning a specific input in Settings ▸ Audio Input makes it less likely."
        }
        return nil
    }

    /// Whether the offline re-diarize pass is worth running given how many
    /// distinct speakers the LIVE diarizer already found. Re-diarization
    /// only corrects OVER-segmentation, which only happens when many
    /// speakers were minted; at or below `maxLiveSpeakersToSkipRediarize`
    /// the live labels are almost certainly already right, so we skip the
    /// heavy pyannote subprocess. `liveSpeakerCount == 0` (no labels at
    /// all) also skips — there's nothing for the offline pass to clean up.
    ///
    /// Pure + `static` so the gate is unit-testable without a real
    /// diarization subprocess (which CI can't spin up).
    static func shouldRediarize(liveSpeakerCount: Int) -> Bool {
        liveSpeakerCount > maxLiveSpeakersToSkipRediarize
    }

    /// Whether `finalizeTail` is going to re-key this recording's speaker
    /// labels — and therefore whether anything that feeds the transcript to
    /// an LLM ("Send to Claude", the background auto-title job) must wait
    /// before it can trust them. Issue #211.
    ///
    /// All three conditions matter:
    ///  * `liveTranscriptIsAuthoritative` — the batch path diarizes inside
    ///    the transcription pass and only then leaves `.pending`, so its
    ///    labels are already final when the row goes terminal.
    ///  * `diarizationConfigured` — with the feature off `rediarizeSegments`
    ///    returns immediately and nothing re-keys anything, so a user who
    ///    has it off must not pay a wait.
    ///  * `shouldRediarize` — at or below `maxLiveSpeakersToSkipRediarize`
    ///    the offline pass is skipped entirely, so a short recording pays
    ///    no wait either.
    ///
    /// Pure + `static` for the same reason `shouldRediarize` is: the gate
    /// has to be assertable without a pyannote subprocess, which CI cannot
    /// spin up.
    static func willFinalizeSpeakers(liveTranscriptIsAuthoritative: Bool,
                                     liveSpeakerCount: Int,
                                     diarizationConfigured: Bool,
                                     liveDiarizerTimedOut: Bool = false) -> Bool {
        liveTranscriptIsAuthoritative
            && diarizationConfigured
            // After a timeout some lines have no label, however few speakers
            // the live pass found.
            && (liveDiarizerTimedOut || shouldRediarize(liveSpeakerCount: liveSpeakerCount))
    }

    /// Time limit for the offline speaker pass, `nil` for none.
    ///
    /// The pass uses the same GPU as the live daemon. When that daemon has
    /// just hung, the pass can hang too, and nothing cancels the tail: the
    /// `.srt`, the summary and the audio compression would never happen. The
    /// limit is generous, for slower Macs: on an M5 Pro the pass takes about
    /// 1/26 of the recording's length (two hours: under five minutes).
    static func rediarizeTimeout(recordingSeconds: Double,
                                 liveDiarizerTimedOut: Bool) -> TimeInterval? {
        liveDiarizerTimedOut ? max(600, recordingSeconds) : nil
    }

    /// The HEAVY, live-singleton-free tail of finalization, run as a
    /// detached, id-keyed background task so the record button (freed in
    /// `stopRecording` once the live pipeline is drained) stays usable
    /// while the prior recording finishes processing.
    ///
    /// Safe to overlap a fresh live recording because it reads only the
    /// on-disk WAV and writes back to the store by recording id — it does
    /// NOT touch `liveTranscriber` / `liveDiarizer` / `liveAISession`,
    /// which the new recording owns. Whisper contention is a non-issue:
    /// the engine actor in `TranscriptionService` serializes every call
    /// (live + batch) internally, and the offline diarizer / summarizer
    /// run as their own subprocesses.
    ///
    /// `internal` (not `private`) so tests can drive the tail directly —
    /// the live-pipeline drain that precedes it in `stopRecording` needs a
    /// real audio session that CI can't spin up, but the tail itself is
    /// pure store + service work and is the part this PR decoupled.
    ///
    /// `speakersWereCorrected`: the user already changed speakers by hand, so
    /// the offline pass, which would replace them, is skipped. After a timeout
    /// it runs anyway, but only adds missing labels.
    func finalizeTail(for recording: Recording, liveTranscriptIsAuthoritative: Bool,
                      liveDiarizerTimedOut: Bool = false,
                      speakersWereCorrected: Bool = false) {
        let id = recording.id
        // Bound to a local, and captured strongly by the task below (which
        // holds `self` weakly): the `defer` there MUST be able to release the
        // speaker-finalization marker even on the paths where `self` has gone
        // away, or a waiting send is parked on a pass that can never finish.
        // The service holds no reference back here, so this is not a cycle.
        let transcription = self.transcription
        // Whether the offline pass will re-key the speakers is decided HERE,
        // synchronously, and published before this function returns — not
        // inside the task below. `stopRecording` runs from the
        // `store.update(updated)` that flips the row to `.completed` all the
        // way to this call without a single suspension point, so no other
        // main-actor work (a "Send to Claude" among it) can observe the row
        // as finished while the marker is still missing. Deciding inside the
        // task would reopen exactly the gap issue #211 describes: the row
        // already terminal, the pass not yet started, nothing to wait on.
        let liveSpeakerCount = Set(recording.segments.compactMap(\.speaker)).count
        let willRediarize = (liveDiarizerTimedOut || !speakersWereCorrected) && Self.willFinalizeSpeakers(
            liveTranscriptIsAuthoritative: liveTranscriptIsAuthoritative,
            liveSpeakerCount: liveSpeakerCount,
            diarizationConfigured: transcription.isDiarizationConfigured,
            liveDiarizerTimedOut: liveDiarizerTimedOut)
        if willRediarize { transcription.beginSpeakerFinalization(id) }
        // Replace (and cancel) any previous tail for the same id —
        // defensive; ids are unique per recording so this shouldn't
        // collide in practice.
        finalizeTasks[id]?.cancel()
        finalizeTasks[id] = Task { @MainActor [weak self] in
            defer {
                self?.finalizeTasks[id] = nil
                // Belt and braces. The marker is released explicitly below,
                // the moment the labels and the `.srt` carrying them are on
                // disk — well before the summarizer and the transcode this
                // task also runs. This catches the routes that never reach
                // that line (cancellation, an early return) so a send can
                // never be parked on a pass that will not finish. `remove`
                // is idempotent.
                transcription.endSpeakerFinalization(id)
                transcription.endPreparingTranscript(id)
            }
            guard let self else { return }
            var updated = recording
            if liveTranscriptIsAuthoritative {
                // VAD path: keep the live transcript TEXT (no re-transcription),
                // but the ONLINE diarizer over-segments speakers — it labels
                // each utterance as it streams in and can never revise, so early
                // borderline embeddings spawn extra SPEAKER_NN that never merge.
                // Re-run the OFFLINE diarizer on the finished WAV (global
                // clustering → far cleaner speaker counts) and swap in its
                // labels. Skips gracefully — keeping the live speakers — if
                // diarization isn't configured or the pass fails.
                //
                // Only re-diarize when the live pass minted MORE than
                // `maxLiveSpeakersToSkipRediarize` distinct speakers —
                // that's the over-segmentation the offline pass fixes. A
                // short conversation the live diarizer already pinned at
                // ≤3 speakers is almost certainly correct, so we finalize
                // with the live labels as-is and skip the heavy pyannote
                // subprocess (saves seconds of post-record delay).
                //
                // `willRediarize` was computed (and published as the
                // speaker-finalization marker) before this task existed, so
                // the decision a waiting send is gated on and the work
                // actually done here can never disagree.
                if willRediarize {
                    let rediarized = await self.runSpeakerPass(
                        on: updated,
                        timeout: Self.rediarizeTimeout(
                            recordingSeconds: updated.duration,
                            liveDiarizerTimedOut: liveDiarizerTimedOut))
                    // The pass can take many minutes, so go on from the row
                    // as it is now. Gone means deleted: writing the `.srt`
                    // would put its text back on disk.
                    guard let current = self.store.recordings.first(where: { $0.id == id }) else { return }
                    let relabelled = rediarized.map {
                        SpeakerNameRemapper.relabelled(current.segments, from: $0)
                    }
                    let replacement = !liveDiarizerTimedOut ? relabelled : relabelled.map {
                        SpeakerNameRemapper.keepingLabels(of: current.segments, in: $0)
                    }
                    if let replacement,
                       Self.speakersAreUntouched(in: current.segments, since: updated.segments),
                       !liveDiarizerTimedOut || !speakersWereCorrected && Self.canReplacePartialLabels(
                        of: current, with: replacement, liveSpeakerCount: liveSpeakerCount) {
                        // Names, retired names and observations all move
                        // together — see `applyRediarizedSpeakers`. Not when
                        // speakers were corrected by hand meanwhile: that wins
                        // over the pass, which knows nothing about it.
                        updated = self.applyRediarizedSpeakers(
                            replacement, replacing: current.segments, recordingID: id,
                            liveLabelsArePartial: liveDiarizerTimedOut) ?? current
                    } else if let relabelled, liveDiarizerTimedOut {
                        updated = self.fillInSpeakers(from: relabelled, recordingID: id) ?? current
                    } else {
                        updated = current
                    }
                }
                // Write the SRT sidecar, then produce the summary in the
                // background — the record button is already free while this
                // runs. `stopRecording` no longer awaits the final Live-AI
                // summary tick inline (island-io/mila#86), so the rolling
                // summary snapshotted onto the recording can be a
                // throttle-interval stale (missing the tail of the
                // conversation). For a Live-AI recording, regenerate from the
                // FULL transcript here so the saved summary is complete — this
                // faithfully replaces the removed inline tick, under the same
                // enabled + configured conditions. `summarizeIfNeeded` covers
                // the Live-AI-off case under the normal auto-summary gate.
                TranscriptExporter.writeSRT(for: updated, in: self.store.recordingsDirectory)
                // Speakers are settled and the `.srt` that carries them is on
                // disk, so release anything parked on this recording's labels
                // — a background "Send to Claude", the auto-title job — now,
                // rather than making it also sit out the summarizer LLM call
                // and the m4a transcode below, neither of which touches the
                // transcript's speakers. (Issue #211.)
                self.transcription.endSpeakerFinalization(id)
                // From here on the text goes to an LLM and to Obsidian: not
                // when the recording was moved to Recently Deleted during the
                // pass.
                if self.store.recordings.first(where: { $0.id == id })?.isTrashed == true {
                    await self.store.compressRecordingAudio(id: id)
                    return
                }
                // Mark this fresh completion pending for Obsidian export (if
                // enabled) BEFORE kicking the summarizer, since a skip fires
                // the completion hook synchronously.
                let obsidianOn = (self.obsidianSettings?.enabled == true)
                    && (self.obsidianSettings?.vaultURL != nil)
                // Likewise before the summarizer: its completion hook is what
                // runs the speaker-name suggester, and a skip fires it
                // synchronously. Speakers are final at this point. Without a
                // summarizer nothing would ever consume the mark, so run the
                // suggester directly instead.
                if self.summarizer != nil {
                    self.speakerNameSuggester?.markPending(updated.id)
                } else {
                    self.speakerNameSuggester?.suggest(recordingID: updated.id)
                }
                if self.liveAISettings?.enabled == true,
                   self.llmSettings?.isConfigured == true {
                    if obsidianOn { self.obsidianExporter?.markPending(updated.id) }
                    self.summarizer?.regenerate(updated)
                } else {
                    if obsidianOn { self.obsidianExporter?.markPending(updated.id) }
                    self.summarizer?.summarizeIfNeeded(updated)
                }
                // Shrink storage: the live transcript is authoritative and the
                // rediarize above is done reading the WAV, so transcode it to
                // m4a in the background. (The batch path does this via its own
                // completion hook in TranscriptionService.)
                await self.store.compressRecordingAudio(id: id)
            } else {
                // Chunk mode or no live segments: enqueue for batch
                // transcription. For chunk mode the batch pass overwrites
                // segments + fullText with diarized output; for the
                // empty-segments case it's the first transcription pass.
                self.transcription.enqueue(updated)
            }
        }
    }

    /// Whether every line that was there `before` is as it was.
    /// "Retry missing parts" can have added some, still without a speaker.
    private static func speakersAreUntouched(in current: [TranscriptSegment],
                                             since before: [TranscriptSegment]) -> Bool {
        let known = Set(before.map(\.id))
        return current.filter { known.contains($0.id) || $0.speaker != nil } == before
    }

    /// Whether the pass may replace the labels of a recording whose live
    /// diarizer timed out, instead of only adding the missing ones. It then does
    /// what it does for every recording with this many live speakers: join the
    /// ones that are the same person. Only if every name is still there after.
    private static func canReplacePartialLabels(of recording: Recording,
                                                with replacement: [TranscriptSegment],
                                                liveSpeakerCount: Int) -> Bool {
        let kept = SpeakerNameRemapper.remap(
            names: recording.speakerNames,
            dominantOldIDs: SpeakerNameRemapper.dominantOldIDsFromPartialLabels(
                from: recording.segments, to: replacement))
        return shouldRediarize(liveSpeakerCount: liveSpeakerCount)
            && Set(recording.speakerNames.values).isSubset(of: kept.values)
    }

    /// Add the labels the live diarizer didn't get to, and change none that
    /// are there: see `SpeakerNameRemapper.fillingIn`. Returns the row as
    /// written, or nil if the recording left the store mid-pass.
    @discardableResult
    func fillInSpeakers(from labelled: [TranscriptSegment], recordingID id: UUID) -> Recording? {
        guard var current = store.recordings.first(where: { $0.id == id }) else { return nil }
        let known = Set(current.segments.compactMap(\.speaker)).union(current.speakerNames.keys)
        current.segments = SpeakerNameRemapper.fillingIn(
            current.segments, from: labelled,
            reserved: Set(current.speakerNames.keys).union(current.speakerNameSuggestions.map(\.speaker)))
        store.update(current)
        // The live diarizer may have heard someone who has neither a line nor
        // a name. A new speaker can have that number now and must not get that
        // voice.
        onSpeakerIDsRekeyed?(id, Dictionary(uniqueKeysWithValues: known.map { ($0, $0) }))
        return current
    }

    /// Replaces the offline speaker pass in tests, which can't run pyannote,
    /// so that one can edit or delete the row while the pass is running.
    var speakerPassForTesting: ((Recording) async -> [TranscriptSegment]?)?

    private func runSpeakerPass(on recording: Recording,
                                timeout: TimeInterval?) async -> [TranscriptSegment]? {
        if let speakerPassForTesting { return await speakerPassForTesting(recording) }
        return await transcription.rediarizeSegments(
            wavURL: store.audioURL(for: recording),
            segments: recording.segments,
            recordingID: recording.id,
            timeout: timeout)
    }

    /// Land the offline re-diarize pass's re-keyed labels on the STORED row,
    /// keeping the voice-profile bookkeeping straight. Returns the row as
    /// written, or nil if the recording left the store mid-pass.
    ///
    /// The row is re-fetched rather than taken from `finalizeTail`'s local
    /// copy: the user may have renamed the recording (rename sheet), or named
    /// a speaker in the detail view, while the pass was running, so only the
    /// segments and the speaker names are written.
    ///
    /// **Three things happen, and the order is the whole point.**
    ///
    /// 1. The names follow the utterances onto the new ids
    ///    (`SpeakerNameRemapper.remap`) — the offline pass re-keys every
    ///    `SPEAKER_NN`, so a name left on its old key would label whoever
    ///    that number now denotes.
    /// 2. Every name the re-key does NOT carry over is retired through
    ///    `RecordingStore.update(_:retiringSpeakerNames:)`, which fires
    ///    `onSpeakerUnnamed` for it. That subtracts exactly what naming that
    ///    old id added: the observation backing it is still keyed to that id
    ///    at this moment. Before island-io/mila#254 nothing fired here at
    ///    all — the map was replaced wholesale, and the hooks fire only from
    ///    `setSpeakerName` and friends — so a dropped name left its
    ///    contribution in the profile with no label left to un-name.
    /// 3. Only THEN are the surviving observations re-keyed
    ///    (`onSpeakerIDsRekeyed` → `ObservedVoiceSnapshots.remapSpeakerIDs`).
    ///
    /// Step 2 strictly before step 3, because step 2 resolves through the
    /// snapshot: after the re-key `SPEAKER_00` holds a different voice, so a
    /// retire would subtract the wrong embedding — the cross-recording
    /// confusion `ObservedVoiceSnapshots` exists to prevent, reintroduced
    /// across a re-clustering boundary.
    ///
    /// All three read ONE `dominantOldIDs` mapping. That is a correctness
    /// requirement, not a saving: the name, the retire decision and the
    /// observation must agree about which old fragment each new id came from,
    /// or a contribution gets subtracted from a profile it was never added to.
    ///
    /// `internal`, and split out of `finalizeTail`, so a test can drive this
    /// sequence: `rediarizeSegments` needs a pyannote subprocess, so the
    /// ordering is otherwise unreachable from CI.
    ///
    /// `liveLabelsArePartial`: the live diarizer timed out, see
    /// `SpeakerNameRemapper.dominantOldIDsFromPartialLabels`.
    @discardableResult
    func applyRediarizedSpeakers(_ rediarized: [TranscriptSegment],
                                 replacing preRediarize: [TranscriptSegment],
                                 recordingID id: UUID,
                                 liveLabelsArePartial: Bool = false) -> Recording? {
        guard var current = store.recordings.first(where: { $0.id == id }) else { return nil }
        let namesBeforeRekey = current.speakerNames
        let newToOld = liveLabelsArePartial
            ? SpeakerNameRemapper.dominantOldIDsFromPartialLabels(from: preRediarize, to: rediarized)
            : SpeakerNameRemapper.dominantOldIDs(from: preRediarize, to: rediarized)
        current.segments = rediarized
        current.speakerNames = SpeakerNameRemapper.remap(names: namesBeforeRekey,
                                                         dominantOldIDs: newToOld)
        // Pending name suggestions are keyed to the OLD ids. They carry no
        // profile contribution, so nothing needs retiring — they are just
        // dropped rather than left pointing at whoever the number now
        // denotes. The suggester runs after this pass anyway (#348).
        current.speakerNameSuggestions = []
        store.update(current,
                     retiringSpeakerNames: SpeakerNameRemapper.retiredNames(
                        names: namesBeforeRekey, dominantOldIDs: newToOld))
        onSpeakerIDsRekeyed?(id, newToOld)
        return current
    }

    /// Await every in-flight background finalize tail. Test seam so a test
    /// can drive `finalizeTail` and then deterministically assert on the
    /// resulting store / queue state.
    func awaitFinalizeTails() async {
        for task in finalizeTasks.values {
            await task.value
        }
    }

    // MARK: - Sleep interruption

    /// Called by `MilaAppDelegate` when macOS posts `willSleepNotification`
    /// while a recording is active. We have a small budget (~1–2 s) before
    /// the system actually sleeps, so we mark the stop reason and await
    /// the normal stop pipeline. The wake-up alert is populated by
    /// `stopRecording` once the recording lands in the store.
    func stopBecauseOfSleep() async {
        guard isRecording else { return }
        pendingSleepStopReason = .willSleep
        await stopRecording()
    }

    /// The sleep / lock guards' counterpart to `stopBecauseOfSleep` and
    /// `stopRecording` for a recording that is still being STARTED. Both
    /// guards used to act only on `isRecording`, which excludes `.starting`,
    /// so a lid close or Lock Screen during the bring-up window (up to
    /// `bringUpTimeout`, ~12 s on macOS 27 with AirPods — #291) let capture
    /// come up afterwards and run unattended (#321).
    ///
    /// No-op outside `.starting`: an active recording is the guards' existing
    /// `stopRecording` path, and there is nothing to abandon otherwise.
    ///
    /// This records the request rather than ending the start here, because
    /// nothing CAN end it here: the bring-up runs on a detached CoreAudio
    /// worker behind a continuation (`MicrophoneRecorder.withTimeout`), out
    /// of reach of cooperative cancellation, and `stopRecording` is a no-op
    /// in this window by design. What it can do is trip `startCancellation`,
    /// which the bring-up checks between its slow steps and immediately
    /// before capture opens, so a start abandoned in time throws instead of
    /// turning the microphone on (#328). Either way the start path honours
    /// the request at the first point it regains control
    /// (`abandonStartIfRequested`): it tears down whatever came up and exits
    /// through its `defer`, which releases the job. Until then `activeJob`
    /// stays `.starting` — releasing it earlier would let a new start run a
    /// second bring-up on the same recorder, the exact hazard `.starting`
    /// exists to prevent (#293). The wait is bounded by `bringUpTimeout` once
    /// the machine is awake.
    func abandonStartingRecording(reason: StartAbandonReason) {
        guard case .starting = activeJob else { return }
        quickActionsLog.log("record start will be abandoned (\(String(describing: reason), privacy: .public)) — capture is still being set up")
        pendingStartAbandonReason = reason
        // Reaches into the bring-up itself: it throws rather than open
        // capture if it has not got that far yet (#328). One that already
        // has is taken down by `abandonStartIfRequested` when it returns.
        startCancellation?.cancel()
    }

    /// Called by `MilaAppDelegate` on `didWakeNotification`. No-op when
    /// `sleepInterruption` is nil (the recording wasn't ours to stop, or
    /// the user already dismissed the previous wake alert).
    func notifyDidWake() {
        // The published `sleepInterruption` is what drives the ContentView
        // alert — we just need to trigger SwiftUI to observe it. Re-assign
        // to the same value so any view binding wakes up if it was
        // already nil-checked at app suspension time.
        if let info = sleepInterruption {
            sleepInterruption = info
        }
    }

    // MARK: - Open files

    func openFiles() async {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Choose audio or video files to transcribe"
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = FileTranscriber.allowedExtensions.compactMap {
                UTType(filenameExtension: $0)
            }
        }
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            await transcribeFile(url)
        }
    }

    /// Video → SRT entry point exposed on the Home screen. Restricts the
    /// picker to common video container types so the workflow is obvious;
    /// after import the recording is enqueued for transcription as usual.
    /// Once it completes the user gets a banner with the path to the
    /// auto-saved .srt sidecar (or can use Export Subtitles… to save it
    /// somewhere else).
    func subtitleVideo() async {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Choose a video to generate subtitles for"
        if #available(macOS 11.0, *) {
            let exts = ["mp4", "mov", "m4v", "mkv", "webm"]
            panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
        }
        guard panel.runModal() == .OK, let url = panel.urls.first else { return }
        await transcribeFile(url)
        postRecording.postStatus("Transcribing \(url.lastPathComponent) — Export Subtitles will be available when it finishes.")
    }

    func transcribeFile(_ url: URL) async {
        // Storage cap applies to imports too — they copy a new audio file
        // into the library, same as a recording.
        if storageCapReached() { return }
        // An import is legitimately concurrent with a recording (⌘O during a
        // meeting, a drop onto the More page), and `activeJob` is what backs
        // `isRecording`. Claim it only when nothing else owns it, and hand
        // back only what was claimed. Assigning unconditionally — as this did
        // until #294 — let an import stamp `.importingFile` over a live
        // `.recording`, or over a `.starting` whose success then wrote
        // `.recording` back; either way the import finishing wrote `.none`
        // while the mic was hot: the UI read idle, the chip and the sleep /
        // lock guards went away, and the next Record click ran a second
        // bring-up. (Cursor Bugbot on #294.) Nothing reads `.importingFile`
        // itself; it exists to hold the job while the app is otherwise idle.
        let claimed = activeJob == .none
        if claimed { activeJob = .importingFile(url) }
        defer {
            // Release only what this import holds. A claimed import cannot
            // lose the job — every start path refuses while it is held — but
            // the check keeps the release honest if that ever changes.
            if claimed, activeJob == .importingFile(url) { activeJob = .none }
        }
        do {
            let recording = try await FileTranscriber.importFile(
                at: url,
                into: store,
                language: languageSettings.current
            )
            transcription.enqueue(recording)
        } catch {
            transcription.lastError = "Could not import \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: - Silence watch

    /// Spin up a one-shot watcher that polls the session's level for the
    /// first `silenceWatchSeconds` seconds of a recording. If the peak
    /// level we ever see stays under `silenceWatchLevelThreshold`, trip
    /// `noSoundWarningShown` so ContentView can pop an alert.
    ///
    /// We poll the published `micLevel` / `systemLevel` directly rather
    /// than tapping into the audio stream because the RecordingSession
    /// already does the heavy lifting (RMS via AudioMeter) — adding a
    /// second tap would mean duplicating that work for the watcher.
    ///
    /// "Just do it once" means once per recording session: we cancel the
    /// task as soon as the recording stops, and the warning latches
    /// `noSoundWarningShown = true` exactly once. ContentView resets the
    /// flag when the user dismisses the alert so the next recording can
    /// warn again if it's also silent.
    ///
    /// `source` tells us which channel to watch: a microphone-only memo
    /// watches `session.micLevel`; a system-audio capture watches
    /// `session.systemLevel`; a meeting watches whichever is louder so
    /// one quiet side doesn't false-positive the whole recording.
    private func startSilenceWatch(watching source: RecordingSource) {
        // The live-transcript pane is now the always-on visual
        // indicator that the mic is working — empty pane = nothing
        // being heard. The modal "microphone too quiet" alert that
        // used to compensate for the lack of feedback is fully
        // redundant and would just nag users who are listening more
        // than they're speaking (e.g. a meeting where the other side
        // is talking).
        //
        // Kept as a no-op (rather than deleted) so the call sites in
        // `startRecording` / `startAppRecording` don't need to change
        // and the static `silenceWatch(...)` helper remains available
        // for unit tests.
        _ = source
        silenceWatchTask?.cancel()
        silenceWatchTask = nil
    }

    /// Standalone watch loop. Returns true if the entire `totalSeconds`
    /// window elapsed without `levelProvider()` ever returning a value at
    /// or above `threshold`. Returns false if a level reading crossed the
    /// threshold or the task was cancelled mid-watch. Pulled out as a
    /// static helper so unit tests can drive it with a known level
    /// sequence without spinning up an audio engine.
    static func silenceWatch(totalSeconds: TimeInterval,
                             threshold: Float,
                             pollIntervalSeconds: TimeInterval = 0.05,
                             levelProvider: @escaping @Sendable @MainActor () -> Float) async -> Bool {
        let pollNs = UInt64(max(0.001, pollIntervalSeconds) * 1_000_000_000)
        let steps = max(1, Int(ceil(totalSeconds / max(0.001, pollIntervalSeconds))))
        for _ in 0..<steps {
            if Task.isCancelled { return false }
            let level = await MainActor.run(body: levelProvider)
            if level >= threshold { return false }
            try? await Task.sleep(nanoseconds: pollNs)
        }
        return !Task.isCancelled
    }

    /// Wall-clock length a recording must reach before a short-capture warning
    /// is worth showing. Below this, the gap between "time the engine was up"
    /// and "audio on disk" is dominated by bring-up and teardown latency, and
    /// warning would just be noise on every quick voice memo.
    nonisolated static let shortCaptureMinimumWallClock: TimeInterval = 30
    /// Fraction of the wall clock that must make it to disk. 0.8 tolerates
    /// normal bring-up/teardown loss and a rebuild or two, while still
    /// catching the real failure (24s of a 1584s recording = 1.5%).
    nonisolated static let shortCaptureRatio: Double = 0.8

    /// Whether a finished recording captured far less audio than the user
    /// spent recording — i.e. capture died part way through.
    ///
    /// `.systemAudio` is exempt: ScreenCaptureKit only delivers buffers while
    /// something is actually playing, so a short file there is expected rather
    /// than a fault. Mic and meeting sources both have the mic as a continuous
    /// clock, so their file length should track the wall clock closely.
    ///
    /// Pure, static and `nonisolated` so the policy can be unit tested without
    /// a recording, an audio device, or a hop to the main actor.
    nonisolated static func capturedAudioFellShort(source: RecordingSource,
                                                   wallClock: TimeInterval,
                                                   captured: TimeInterval) -> Bool {
        guard source == .microphone || source == .meeting else { return false }
        // captured == 0 is a different failure with its own, better message
        // (and its own log line) — don't double up on it here.
        guard captured > 0, wallClock >= shortCaptureMinimumWallClock else { return false }
        return captured < wallClock * shortCaptureRatio
    }

    // MARK: - Helpers

    var isRecording: Bool {
        switch activeJob {
        case .recordingMic, .recording, .recordingApp:
            return true
        default:
            return false
        }
    }

    /// True from the moment a record-start path accepts the click until
    /// capture is up (→ `isRecording`) or the start fails (→ neither). The
    /// Home Record button and the ⌘N menu command render this as
    /// "Starting…" and disable themselves. Deliberately disjoint from
    /// `isRecording`: while this is true there is no session to stop, pause,
    /// or show a chip for. See `ActiveJob.starting`.
    var isStartingRecording: Bool { startingSource != nil }

    /// The source the start in flight is bringing up; nil outside
    /// `.starting`. What the Home Record button's "Starting…" caption is
    /// derived from — not the Home toggles, which ⌘N and the meeting prompt
    /// do not consult (#321).
    var startingSource: RecordingSource? {
        if case .starting(let source) = activeJob { return source }
        return nil
    }

    var elapsed: TimeInterval { session.elapsed }
    var micLevel: Float { session.micLevel }
    var systemLevel: Float { session.systemLevel }

    /// Resolve the title a recording should be saved with: the user-entered
    /// meeting name (trimmed) when they typed one, otherwise the
    /// auto-generated date-stamped default. Pure + `static` so it's
    /// unit-testable without a real recording session.
    static func resolvedRecordingTitle(userProvided: String, defaultTitle: String) -> String {
        let trimmed = userProvided.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultTitle : trimmed
    }

    private func defaultTitle(prefix: String) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return "\(prefix) · \(f.string(from: Date()))"
    }

    /// Length of the audio actually on disk, or `nil` if the file can't be
    /// decoded at all.
    ///
    /// The optional matters: a readable WAV containing zero frames is a real
    /// answer ("we captured nothing"), and must not be confused with "we
    /// couldn't tell". Returning 0 for both let a completely empty recording
    /// fall back to the wall clock and be saved at full length — the exact
    /// lie this change set out to remove.
    private func audioDuration(at url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// True while an active recording is paused. Reads straight off the
    /// session's published state so the UI's Pause/Resume affordances stay
    /// in sync without a separate mirrored flag.
    var isPaused: Bool { session.state == .paused }

    /// Pause the active recording. While paused the session drops all
    /// incoming audio (see `RecordingSession.pause()`), so nothing said
    /// during the pause is written to the WAV or the live transcript. The
    /// VAD utterance in progress is flushed so it doesn't span the gap.
    /// No-op if not recording or already finalizing.
    ///
    /// Async because `session.pause()` writes out the system-audio tail that
    /// was parked at the pause instant. Ordering matters: that tail is
    /// pre-pause audio and reaches the transcriber through `onLiveSamples`,
    /// so the detector's pause boundary has to come after it.
    func pauseRecording() async {
        // Gated on THIS recording's stop, not on `isFinalizingRecording`:
        // since #356 that flag can belong to the previous recording's drain
        // while this one records, and must not stop it being paused.
        guard isRecording, !isStoppingRecording, !isPaused else { return }
        await session.pause()
        // Until the hand-over the transcriber is the previous recording's
        // (still draining); the pause boundary of a recording whose live
        // audio is being held is marked in the hold instead
        // (`MilaApp.wireLiveAIPipeline`).
        if !isAwaitingLivePipeline { liveTranscriber?.pauseBoundary() }
    }

    /// Resume a paused recording. Capture picks back up where it left off;
    /// the paused span is absent from the recording and excluded from the
    /// elapsed clock. No-op if not currently paused.
    func resumeRecording() {
        guard isPaused else { return }
        session.resume()
    }

    /// Toggle between paused and recording. Bound to the Pause/Resume UI
    /// controls and safe to call from a keyboard shortcut / menu.
    func togglePause() async {
        if isPaused {
            resumeRecording()
        } else {
            await pauseRecording()
        }
    }
}
