import Foundation
import Combine
import OSLog
import MilaKit

private let summarizerLog = Logger(subsystem: "io.island.whisper.IslandWhisper",
                                   category: "RecordingSummarizer")

/// Fires a one-shot LLM call against a finished recording's transcript and
/// stores the result on the `Recording.summary` field.
///
/// Three entry points:
///   * `summarizeIfNeeded(_:)` — fired by the post-transcription hook for
///     every freshly-transcribed recording. Skips work when a live summary
///     is already there.
///   * `regenerate(_:)` — explicit user action (Re-transcribe completion +
///     "Regenerate summary" context menu). Bypasses the
///     "already has summary" gate so the old summary is replaced.
///   * `backfillIfNeeded()` — called on launch and on LLM-config flip
///     (off→on). Scans the store for completed recordings missing a
///     summary and queues them through `summarizeIfNeeded` with a
///     concurrency cap so we don't melt the user's API quota.
///
/// Runs through `LLMRunner`, which looks after `$PATH`, the sandbox and
/// macOS permission prompts.
@MainActor
final class RecordingSummarizer: ObservableObject {
    private let store: RecordingStore
    private let llmSettings: LLMSettings
    private let liveAISettings: LiveAISettings

    /// The LLM invocation, behind a seam so tests don't have to spawn a
    /// real subprocess. Production wires this to `LLMRunner.run`, which
    /// shells out to the configured `claude` / `cursor-agent` CLI. Tests
    /// inject a closure that returns canned output synchronously, so the
    /// summarizer's store-write logic is exercised without depending on
    /// process spawn / exec / pipe-drain timing — the source of the
    /// residual CI flake (the assertion lands deterministically because no
    /// child process is involved). The closure receives the same arguments
    /// the summarizer would have forwarded to the CLI, so a test can still
    /// assert on the wire shape (e.g. the one-shot `-p` prompt built by
    /// `LLMTool.arguments`) by inspecting them directly instead of
    /// capturing a shell script's argv.
    ///
    /// `@MainActor` so a test stub can read/write main-actor-isolated test
    /// fixtures (e.g. capture the argv it was handed) without Sendable
    /// gymnastics — the whole summarizer already runs on the main actor.
    typealias RunLLM = @MainActor (
        _ tool: LLMTool,
        _ prompt: String,
        _ transcript: String,
        _ executablePathOverride: String?,
        _ model: String?,
        _ extraArgs: [String],
        _ timeout: TimeInterval,
        _ openAIBaseURL: String?,
        _ openAIAPIKey: String?,
        _ jsonMode: Bool,
        _ transport: OpenAITransport?
    ) async throws -> String

    private let runLLM: RunLLM

    /// The user's own name ("Your name", Settings → Speakers), for the
    /// summary prompt's `{{MY_NAME}}`. A closure so the summarizer does not
    /// hold a settings object it has no other use for.
    private let myName: @MainActor () -> String?

    /// Background work tracked per-recording so a second `summarizeIfNeeded`
    /// call for the same id (e.g. a re-transcribe trigger) doesn't spawn
    /// two overlapping CLI invocations.
    ///
    /// Published as a set so detail views can show a "Summarizing…"
    /// spinner on the summary section while a call is in flight (used by
    /// the "Regenerate summary" affordance + backfill).
    @Published private(set) var inFlightIDs: Set<UUID> = []

    /// Recordings whose last summary attempt failed, with what to tell the
    /// user on their page. Not saved: the next launch tries again.
    @Published private(set) var failures: [UUID: String] = [:]

    /// What the user typed in "Notes for the summary" during a recording. Only
    /// in memory (and in its `RecordingNote` until it is saved), and only ever
    /// used for that recording, so one meeting's agenda can't end up in the
    /// next one's summary.
    private var meetingNotes: [UUID: String] = [:]

    func setMeetingNotes(_ notes: String, for recordingID: UUID) {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        meetingNotes[recordingID] = trimmed.isEmpty ? nil : trimmed
    }

    /// Whether the pass that decides who spoke is still running for this
    /// recording. It asks for the summary itself when it is done.
    var isAwaitingSpeakers: (UUID) -> Bool = { _ in false }

    /// The calendar event of a recording, if Mila knows it without waiting.
    var cachedInvite: (Recording) -> MeetingInvite? = { _ in nil }

    /// What to ask for besides the summary: a name and a folder for the
    /// recording (`RecordingOrganizer.summaryRules`).
    var nameAndFolderRules: (Recording) -> (text: String, asksName: Bool, folders: [String])? = { _ in nil }
    /// The answer to that, with the folders from the rules, just before
    /// `onSummaryFinished`. Not called when there was none.
    var onNameAndFolder: (UUID, RecordingOrganizer.Answer, [String]) -> Void = { _, _, _ in }

    private var inFlight: [UUID: InFlightRun] = [:]

    /// One in-flight summary call, with the snapshot it was built from.
    ///
    /// The snapshot is how a completion tells whether its output is still a
    /// summary of the recording (#318). A re-transcription persisting a new
    /// transcript, a summary-language pick, a `.milashare` re-import — any of
    /// them can change the row while the call is out, and requests that
    /// arrive meanwhile hit the dedup guard. So the completion compares the
    /// LIVE row's prompt transcript (`promptTranscript(for:)`) and
    /// summary-language override against the
    /// snapshot (`completion(of:token:produced:)`): if either moved, the
    /// output is discarded and one follow-up runs from the live row. That
    /// replaces #313's language-only `replayIfSummaryLanguageChanged` rather
    /// than adding a second mechanism next to it.
    ///
    /// The snapshot is taken when the run is requested and re-taken once,
    /// before the call, only after waiting for the app's own post-pass
    /// writes (`awaitAutomaticUpdates`); hence the `var`s.
    private struct InFlightRun {
        /// Identifies THIS run, so a completion only acts on its own state:
        /// after `cancel(recordingID:)` a newer run for the same id can start
        /// while the cancelled task is still unwinding.
        let token: UUID
        let task: Task<Void, Never>
        var inputs: SummaryInputs
        var metadataTemplate: String
        var metadataFacts: String
        /// The global output language the run resolved against. The
        /// completion re-resolves the LIVE row's prompt language against
        /// this same global value: what matters is the language the prompt
        /// asks for, not the stored override — so picking English when Auto
        /// already resolved to English, or normalising an unrecognised stored
        /// code to Default, costs no call. A GLOBAL flip mid-flight with no
        /// request keeps the result, as it always has.
        var globalLanguage: LiveAISettings.OutputLanguage
        /// Starts as the run's own `force`; any `regenerate` that hits the
        /// dedup guard sets it, so the output is stored with force semantics
        /// (overwriting a summary another path stored meanwhile) and a
        /// follow-up goes through `regenerate` too.
        var force: Bool
        /// A `regenerate` arrived with exactly this run's inputs. It is
        /// served by this run rather than by a second identical call — unless
        /// the run produces no summary, in which case the request still gets
        /// its own attempt.
        var regenerateFolded = false
        /// A `regenerate` arrived whose inputs differ from this run's in a
        /// way the row snapshot does not see (the summary prompt, global
        /// output language, tool or model changed in Settings). Its output is
        /// discarded for a follow-up built from the current settings.
        var regenerateWithNewInputs = false
    }

    /// Everything a summary call is built from that could change between
    /// two requests. The API key is left out: it changes whether a call
    /// works, not what it produces.
    private struct SummaryInputs: Equatable {
        let tool: LLMTool
        let executableOverride: String?
        let model: ModelChoice
        let extraArgs: [String]
        let promptLanguageName: String
        let prompt: String
        /// What the calendar says. Not part of `completion`'s check: an event
        /// that turns up while the call is out isn't worth a second call.
        let meeting: String
        let transcript: String
        let openAIBaseURL: String
        let aboutMe: String
        let contextFilePath: String
        let extra: Extra

        /// The rules for the name and the folder. Never a difference between
        /// two requests: a new folder isn't worth a second summary.
        struct Extra: Equatable {
            let rules: String
            let asksName: Bool
            let folders: [String]
            static func == (_: Extra, _: Extra) -> Bool { true }
        }
    }

    /// How a completed call is handled — see `completion(of:token:produced:)`.
    private enum Completion {
        /// This run no longer owns the id (cancelled): store nothing, signal
        /// nothing.
        case abandoned
        /// Discard the output; the task's `defer` starts one follow-up from
        /// the live row, whose own completion signals.
        case rerun
        /// Carry on as normal with this run's state.
        case proceed(InFlightRun)
    }

    /// Fired once per summarize attempt, after the recording's summary state
    /// is final — i.e. after a summary was generated, or synchronously when
    /// generation was skipped (disabled / not configured / already summarized
    /// / empty transcript), or when it failed. Passes the latest recording.
    ///
    /// The Obsidian exporter uses this to write a note only once the summary +
    /// action items are ready, falling back to the transcript when no summary
    /// was produced. It is NOT fired for the dedup early-return (a duplicate
    /// call while one is already in flight — the in-flight task fires instead)
    /// or when the recording is no longer in the store (whether it was
    /// deleted mid-flight or before a skipped request arrived), or was moved
    /// to Recently Deleted while a stale run was out (nothing to export;
    /// this covers the failure and empty-output paths too, not just success —
    /// a permanent delete calls `cancel(recordingID:)` through
    /// `RecordingStore.permanentlyDeleted`, and the cancelled call surfaces
    /// here as a thrown `LLMRunnerError.cancelled` / `CancellationError`).
    ///
    /// Exactly one of the branches below fires it per attempt — or hands the
    /// attempt off to a re-run (`Completion.rerun`), whose own
    /// completion fires instead — and each one returns immediately
    /// afterwards, so a single `runSummary` can never fire twice. Anything
    /// the observer does is its own problem: this is a plain
    /// synchronous call on the main actor, so an observer that throws is a
    /// programmer error, but an observer that *fails internally* (e.g. a file
    /// write that can't complete) cannot stall or corrupt summarisation —
    /// nothing downstream of the call site depends on it.
    var onSummaryFinished: ((Recording) -> Void)?

    /// Recordings the backfill scan has identified as needing a summary
    /// but hasn't started yet — held here so `maxConcurrent` is enforced
    /// across the whole batch instead of letting all candidates spawn at
    /// once.
    private var backfillQueue: [UUID] = []

    /// Runs `cancel(recordingID:)` has removed from `inFlight` whose tasks
    /// have not unwound yet, keyed by run token. Their child is still being
    /// killed (SIGTERM, grace, SIGKILL, bounded reap), so `pumpBackfill`
    /// counts them against `maxConcurrent`: otherwise another run's
    /// completion could start new CLIs while the cancelled one is still
    /// alive. Inserted by `cancel`, removed by token in the cancelled task's
    /// own `defer`. Also what `awaitInFlight` waits on for a cancelled id.
    private var cancelledRuns: [UUID: (recordingID: UUID, task: Task<Void, Never>)] = [:]

    /// Max concurrent in-flight CLI invocations the summarizer will
    /// schedule from backfill / regeneration. Starts at 2 — high enough
    /// that two recordings get summarized at app launch in parallel but
    /// low enough that a 20-recording catch-up sweep doesn't fork 20
    /// `claude -p` subprocesses on the user's machine.
    var maxConcurrent: Int = 2

    /// Whether the AI could run by itself when last checked.
    private var couldRun: Bool

    private var cancellables: Set<AnyCancellable> = []

    /// Timeout for the one-shot summary call. Reads from `LLMSettings.cliTimeout`
    /// so it follows the user's preference set in Settings → AI.
    var timeoutSeconds: TimeInterval { llmSettings.cliTimeout }

    /// How long a run waits for its context file before calling without it
    /// (`SummaryPromptContext.readContextFile`). `cliTimeout` bounds only the
    /// call itself, so without this a read stuck on a dead network share held
    /// a `maxConcurrent` slot until the run was cancelled. A `var` so tests
    /// can shorten it.
    var contextReadTimeout: TimeInterval = SummaryPromptContext.contextReadTimeout

    /// Reads the context file. Test seam: production uses
    /// `SummaryPromptContext.loadContextFile`, which a test cannot make
    /// stall the way a dead network share does.
    var loadContextFile: @Sendable (String) -> SummaryPromptContext.ContextFileState = {
        SummaryPromptContext.loadContextFile(at: $0)
    }

    /// Waits for what the app itself writes to a recording right after a
    /// transcription pass, and says whether there was anything to wait for:
    /// the voice match that names recognised speakers
    /// (`OfflineVoiceEmbedder.matchAfterPass`) and, when the summary prompt
    /// uses `{{TITLE}}` (`includingTitle`), the recording's name in the
    /// calendar (`RecordingOrganizer.nameFromCalendar`).
    ///
    /// Both start in the same turn as the summary and usually finish while
    /// its call is out. The completion compares the row's speaker-labelled
    /// transcript and prompt facts against the run's snapshot, so each of
    /// those writes made the run stale: the first result was thrown away and
    /// a second full call ran, on every such recording, delaying the
    /// Obsidian export with it. Waiting first costs seconds and one call,
    /// with the names in it. A rename the USER makes while the call is out is
    /// not waited for and still re-runs, so the summary follows it.
    ///
    /// Late-bound by `MilaApp`, which builds both writers after the
    /// summarizer. Nil: nothing to wait for.
    typealias AwaitAutomaticUpdates = @MainActor (_ recordingID: UUID, _ includingTitle: Bool) async -> Bool
    var awaitAutomaticUpdates: AwaitAutomaticUpdates?

    /// Upper bound on that wait. Past it the call goes out with the row as it
    /// is then, and a write that arrives later makes the run stale the
    /// ordinary way (one follow-up).
    var automaticUpdatesTimeout: TimeInterval = 60

    /// `runLLM` defaults to the real CLI invocation (`LLMRunner.run`).
    /// Tests pass a deterministic stub to remove the subprocess-timing
    /// dependency. The default forwards exactly the arguments
    /// `runSummary` collects so production behaviour is unchanged.
    init(store: RecordingStore,
         llmSettings: LLMSettings,
         liveAISettings: LiveAISettings,
         myName: @escaping @MainActor () -> String? = { nil },
         runLLM: @escaping RunLLM = { tool, prompt, transcript, executableOverride, model, extraArgs, timeout, openAIBaseURL, openAIAPIKey, jsonMode, transport in
             try await LLMRunner.run(
                 tool: tool,
                 prompt: prompt,
                 transcript: transcript,
                 executablePathOverride: executableOverride,
                 model: model,
                 extraArgs: extraArgs,
                 timeout: timeout,
                 openAIBaseURL: openAIBaseURL,
                 openAIAPIKey: openAIAPIKey,
                 jsonMode: jsonMode,
                 transport: transport,
                 // The summarizer has exactly one purpose, so the label is
                 // fixed here rather than threaded through the `RunLLM` seam.
                 feature: .summary
             )
         }) {
        self.store = store
        self.llmSettings = llmSettings
        self.liveAISettings = liveAISettings
        self.myName = myName
        self.runLLM = runLLM
        self.couldRun = llmSettings.runsByItself
        for (id, notes) in store.consumeRecoveredSummaryNotes() { setMeetingNotes(notes, for: id) }

        // Catch up as soon as the AI can run: just connected, turned on, or
        // back from a usage limit. The settings say they are about to change
        // before they have, so look on the next turn of the main queue.
        llmSettings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.couldRun != self.llmSettings.runsByItself else { return }
                self.couldRun.toggle()
                guard self.couldRun else { return }
                summarizerLog.log("AI can run now, scheduling backfill")
                self.backfillIfNeeded()
            }
            .store(in: &cancellables)

        // Permanent delete (single row, or emptying Recently Deleted) cancels
        // that row's summary call. Wired here rather than at each delete call
        // site so no path can forget it: every permanent removal goes through
        // `RecordingStore.permanentlyDelete` / `emptyTrash`, and both emit.
        // Synchronous on the main actor, like the store mutation itself, so
        // the cancel happens in the same turn as the delete.
        store.permanentlyDeleted
            .sink { [weak self] ids in
                guard let self else { return }
                for id in ids { self.cancel(recordingID: id) }
            }
            .store(in: &cancellables)
    }

    // MARK: - Predicates

    /// Returns true iff `recording` needs (and can get) a one-shot summary
    /// under the normal (non-force) gate.
    /// Public so callers + tests can ask the same question we ask
    /// internally without re-deriving the predicate.
    func shouldSummarize(_ recording: Recording) -> Bool {
        guard llmSettings.runsByItself, !llmSettings.isFromBefore(recording) else { return false }
        let transcript = recording.fullText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if transcript.isEmpty { return false }
        let existing = (recording.summary ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !existing.isEmpty { return false }
        return true
    }

    /// True while a summary CLI call is in flight for `recordingID`.
    /// Used by the detail view to show a "Summarizing…" spinner on the
    /// summary section.
    func isSummarizing(_ recordingID: UUID) -> Bool {
        inFlightIDs.contains(recordingID)
    }

    /// Await the in-flight summary task for `recordingID`, if one is running.
    /// Returns immediately when nothing is in flight (already finished, or
    /// never started). Test seam: lets tests wait on the REAL completion
    /// signal — the underlying `Task` finishing — instead of polling the
    /// store on a timer. Polling is inherently racy under CI contention (the
    /// subprocess spawn + pipe drain can slip past a fixed window); awaiting
    /// the task itself is deterministic. The task clears its own `inFlight`
    /// entry in a `defer`, so by the time this returns the store write (if any)
    /// has already happened — including a follow-up's: a stale run starts its
    /// follow-up from that same `defer`, so this keeps awaiting until no run
    /// is left for the id.
    ///
    /// A run `cancel(recordingID:)` took out of `inFlight` is awaited too,
    /// until its task has unwound — otherwise a permanent delete would make
    /// this return before the cancelled call had even started, and a test
    /// asserting "nothing was stored / exported" would pass vacuously.
    func awaitInFlight(_ recordingID: UUID) async {
        while true {
            if let run = inFlight[recordingID] {
                await run.task.value
            } else if let cancelled = cancelledRuns.values.first(where: { $0.recordingID == recordingID }) {
                await cancelled.task.value
            } else {
                return
            }
        }
    }

    // MARK: - Public API

    /// A pass over the audio ended. A summary of the transcript from before is
    /// written again.
    func transcriptFinished(_ recording: Recording, wasRetranscription: Bool) {
        // "Re-process": the user asked, so this doesn't depend on what Mila
        // may do by itself.
        let isRedo = recording.pendingOrganizing?.isRedo == true && llmSettings.isConfigured
        guard wasRetranscription || isRedo else { return summarizeIfNeeded(recording) }
        guard isRedo || llmSettings.runsByItself && !llmSettings.isFromBefore(recording) else { return skip(recording) }
        regenerate(recording)
    }

    /// Kick off a background summary for `recording` if the gate above
    /// allows. Returns immediately — the caller doesn't await the LLM.
    /// Idempotent: a second call while one is in flight is a no-op so a
    /// re-enqueue from the transcription path can't double-bill. If the
    /// transcript changed meanwhile, the in-flight run's completion notices
    /// and re-runs (`InFlightRun`).
    func summarizeIfNeeded(_ recording: Recording) {
        // Gate on the same live row `runSummary` builds from, not on
        // whatever copy the caller holds.
        let recording = latestRecording(recording.id, fallback: recording)
        guard shouldSummarize(recording) else {
            logSkip(recording, force: false)
            skip(recording)
            return
        }
        runSummary(for: recording, force: false)
    }

    /// No summary will be generated — signal completion now so a pending
    /// Obsidian export falls back to the transcript.
    private func skip(_ recording: Recording) {
        // The name and folder it still wanted were for the AI that was there
        // then. Asking for them would send the transcript to this one.
        if llmSettings.isConfigured, llmSettings.isFromBefore(recording) {
            store.setPendingOrganizing(for: recording.id) { $0 = nil }
        }
        signalSkipped(recording.id)
    }

    /// Force-regenerate a summary for `recording`, bypassing the
    /// "already has a summary" gate. Used by:
    ///   * `TranscriptionService`'s onTranscriptionCompleted callback
    ///     when the completed recording was a re-transcription (the old
    ///     summary refers to the now-replaced transcript).
    ///   * The "Regenerate summary" context-menu action.
    ///
    /// Still respects the two hard requirements: LLM must be configured,
    /// transcript must be non-empty. Returns immediately. A call while this
    /// recording's run is in flight is not dropped: that run's output is
    /// stored with force semantics, and if the transcript or language moved
    /// meanwhile it is discarded for a follow-up regenerate from the live row
    /// (`InFlightRun`).
    func regenerate(_ recording: Recording) {
        // Gate on the same live row `runSummary` builds from, not on
        // whatever copy the caller holds.
        let recording = latestRecording(recording.id, fallback: recording)
        guard llmSettings.isConfigured else {
            summarizerLog.log("regenerate \(self.shortID(recording.id), privacy: .public): skipped — LLM not configured")
            signalSkipped(recording.id)
            return
        }
        let transcript = recording.fullText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            summarizerLog.log("regenerate \(self.shortID(recording.id), privacy: .public): skipped — transcript empty")
            signalSkipped(recording.id)
            return
        }
        runSummary(for: recording, force: true)
    }

    /// The "Summary language" menu's one entry point (`SummaryLanguageMenu`,
    /// via every host's `onPick`): persist `language` as the per-recording
    /// override on the LIVE row and regenerate from that row — never from
    /// the `Recording` the menu captured, which can be a stale snapshot (see
    /// `RecordingStore.setSummaryLanguage`).
    ///
    /// A pick that matches what is already in force is a no-op: nothing is
    /// written and no LLM call starts. The menu shows a ✓ on that entry, so
    /// re-picking it reads as "leave it", and the explicit re-run is
    /// "Regenerate summary", one entry up. Before this lived here each of
    /// the three hosts had its own copy of the glue, and every copy
    /// regenerated unconditionally (review of #308).
    ///
    /// Two comparisons, because the stored string and the language in force
    /// can disagree: an unrecognised persisted code (`"fr"`, hand-edited or
    /// from a newer app) resolves to Default through
    /// `summaryLanguageOverride`, which is what the ✓ reflects. The RAW
    /// value decides whether to write — so picking Default on such a row
    /// cleans the junk out of recordings.json instead of leaving it there
    /// forever — and the TYPED override decides whether to regenerate, so
    /// that clean-up does not cost an LLM call for a summary that would come
    /// back in the same language.
    ///
    /// Picking the stored language again counts when the summary isn't written
    /// in it: the first try failed, or Mila was closed before it was done. The
    /// other way round, picking the language the summary is in after such a try
    /// only takes the choice back.
    func setSummaryLanguage(_ language: RecordingLanguage?, for recordingID: UUID) {
        guard let live = liveRecording(recordingID) else { return }
        let code = language?.rawValue
        let isWriting = isSummarizing(recordingID)
        let isTicked = SummaryLanguageChoice.shown(for: live, global: liveAISettings.outputLanguage) == SummaryLanguageChoice(language)
        if live.summaryLanguage == code, !isWriting, !isTicked { return regenerate(live) }
        guard live.summaryLanguage != code else {
            summarizerLog.log("summary language \(self.shortID(recordingID), privacy: .public): unchanged — nothing to do")
            return
        }
        guard let updated = store.setSummaryLanguage(code, recordingID: recordingID) else { return }
        guard live.summaryLanguageOverride != language else {
            summarizerLog.log("summary language \(self.shortID(recordingID), privacy: .public): normalised an unrecognised code — language in force unchanged, not regenerating")
            return
        }
        guard isWriting || !isTicked else {
            // The try that failed is taken back with the choice.
            failures[recordingID] = nil
            summarizerLog.log("summary language \(self.shortID(recordingID), privacy: .public): the summary is already in it, not regenerating")
            return
        }
        regenerate(updated)
    }

    /// Scan the store for completed recordings missing a summary, then
    /// process them newest-first with at most `maxConcurrent` in-flight
    /// CLI invocations. No-op when the LLM CLI isn't configured (the
    /// constructor's `$tool` subscriber re-runs the scan once that
    /// changes).
    ///
    /// Idempotent: re-runs are safe — recordings already in flight are
    /// skipped by `runSummary`'s own dedup check.
    func backfillIfNeeded() {
        guard llmSettings.runsByItself else {
            summarizerLog.log("backfill: skipped, the AI is not connected or on hold")
            return
        }
        // Newest-first: scan in the same order RecordingStore keeps its
        // array (createdAt descending) so the recording the user just
        // made gets attention before the months-old archive.
        let candidates: [Recording] = store.recordings.filter { rec in
            guard rec.status == .completed else { return false }
            guard !rec.isTrashed, !llmSettings.isFromBefore(rec), !isAwaitingSpeakers(rec.id) else { return false }
            let transcript = rec.fullText
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { return false }
            let existing = (rec.summary ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return existing.isEmpty
        }
        guard !candidates.isEmpty else {
            summarizerLog.log("backfill: nothing to do")
            return
        }
        summarizerLog.log("backfill: \(candidates.count, privacy: .public) candidate(s) queued (concurrency=\(self.maxConcurrent, privacy: .public))")
        // Append rather than replace so a config-flip-triggered re-scan
        // that runs while a previous backfill is still draining doesn't
        // drop in-progress IDs. The dedup guard inside `runSummary`
        // covers duplicate enqueues.
        for rec in candidates {
            if !backfillQueue.contains(rec.id),
               !inFlight.keys.contains(rec.id) {
                backfillQueue.append(rec.id)
            }
        }
        pumpBackfill()
    }

    /// Cancel any summary work for `recordingID`: drop it from the backfill
    /// queue and cancel its in-flight call. Called for every permanent
    /// delete via `RecordingStore.permanentlyDeleted` (see `init`), so a
    /// deleted recording does not spend a CLI call on output that has
    /// nowhere to go.
    ///
    /// Cancelling the task is what stops the child: `LLMRunner.run` bridges
    /// task cancellation to SIGTERM, escalating to SIGKILL after a short
    /// grace, with every wait bounded. The slot is handed on once that child
    /// is gone, not before: the cancelled task's `defer` runs
    /// `pumpBackfill()` when the call unwinds, so the next queued recording
    /// starts then, and `maxConcurrent` keeps counting processes that are
    /// really running rather than ones still being killed.
    ///
    /// NOT called when a recording is moved to Recently Deleted. That is
    /// reversible, and nothing re-queues a restored recording's summary
    /// until the next launch's backfill, so cancelling (or dropping it from
    /// the queue) would leave a restored row without one; letting the call
    /// happen costs only the call the recording was already owed. Emptying
    /// the bin cancels whatever is still running or queued.
    func cancel(recordingID: UUID) {
        backfillQueue.removeAll { $0 == recordingID }
        meetingNotes[recordingID] = nil
        failures[recordingID] = nil
        if let run = inFlight.removeValue(forKey: recordingID) {
            run.task.cancel()
            inFlightIDs.remove(recordingID)
            // Still holds its slot until its task unwinds (see
            // `cancelledRuns`); the task's `defer` gives it back.
            cancelledRuns[run.token] = (recordingID, run.task)
        }
    }

    // MARK: - Internals

    /// Drain `backfillQueue` up to the concurrency cap. Re-invoked from
    /// each task's `defer` so as soon as one finishes the next one can
    /// start.
    private func pumpBackfill() {
        while inFlight.count + cancelledRuns.count < maxConcurrent, !backfillQueue.isEmpty {
            let id = backfillQueue.removeFirst()
            guard let rec = store.recordings.first(where: { $0.id == id }) else {
                continue
            }
            // Re-check the gate — the recording may have been trashed,
            // re-transcribed, or summarized via another code path
            // between scan time and now.
            guard shouldSummarize(rec), !isAwaitingSpeakers(id) else { continue }
            runSummary(for: rec, force: false)
        }
    }

    /// Common path used by `summarizeIfNeeded` and `regenerate`.
    /// `force` controls whether an already-present summary is overwritten
    /// when the CLI returns.
    private func runSummary(for recording: Recording, force: Bool) {
        // Built from the LIVE row when there is one: callers hand over
        // whatever copy they hold, and the completion compares against the
        // live row, so a copy that differs from the store would make every
        // run look stale from the start.
        //
        // A row that is no longer in the store gets no call at all. A
        // request can arrive after a permanent delete with the caller's
        // stale copy (a post-recording step still finishing after a
        // discard, a regenerate racing the delete), and the delete's
        // `permanentlyDeleted` cancel has already fired, so nothing would
        // ever cancel a call started now: it would hold a slot for the
        // whole `cliTimeout` for output with nowhere to go (#334). No
        // signal either, as for any deleted row.
        guard var live = liveRecording(recording.id) else {
            summarizerLog.log("skipped \(self.shortID(recording.id), privacy: .public): recording is gone")
            return
        }
        // The calendar was still being read when a short recording stopped,
        // or the recording is from before Mila looked.
        if live.meetingInvite == nil, live.pendingOrganizing != nil,
           let invite = cachedInvite(live), let noted = store.setMeetingInvite(invite, recordingID: live.id) {
            live = noted
        }
        let recording = live
        let id = recording.id
        // Dedup: a second request while one is in flight never starts a
        // second overlapping call, so a re-enqueue can't double-bill. It is
        // not lost either: the completion re-runs if the row's transcript or
        // language moved meanwhile, and a `regenerate` is either served by
        // the running call (same inputs) or gets a follow-up (new inputs).
        if var run = inFlight[id] {
            if force {
                if run.inputs.contextFilePath.isEmpty, run.inputs == summaryInputs(for: recording, asksName: run.inputs.extra.asksName) {
                    run.regenerateFolded = true
                    summarizerLog.log("\(self.shortID(id), privacy: .public): already in flight — regenerate folded into it")
                } else {
                    run.regenerateWithNewInputs = true
                    summarizerLog.log("\(self.shortID(id), privacy: .public): already in flight — regenerate with new inputs, re-running after it")
                }
                run.force = true
                inFlight[id] = run
            } else {
                summarizerLog.log("\(self.shortID(id), privacy: .public): skipped — already in flight")
            }
            return
        }
        let globalLanguage = liveAISettings.outputLanguage
        let inputs = summaryInputs(for: recording)
        let metadataTemplate = liveAISettings.summaryPrompt
        let metadataFacts = SummaryPromptContext.resolveVariables(
            in: metadataTemplate, recording: Self.described(recording, asksName: inputs.extra.asksName), myName: myName())
        let hasLanguageOverride = recording.summaryLanguage != nil
        let timeout = timeoutSeconds
        let contextTimeout = contextReadTimeout
        let loadContext = loadContextFile
        // OpenAI-compatible config captured up front so the detached call
        // doesn't depend on `self` (mirrors tool/prompt/etc. above). Summary
        // is free-text, so `jsonMode` is false; `transport` stays nil so the
        // production `URLSession` default applies.
        let openAIAPIKey = llmSettings.openAIAPIKey
        let startedAt = Date()
        // Captured strongly: the runner closure holds no reference to
        // `self`, so this can't create a retain cycle, and capturing it
        // here means the call below doesn't depend on `self` still being
        // alive when the LLM returns.
        let runLLM = self.runLLM
        let llm = llmSettings

        inFlightIDs.insert(id)
        failures[id] = nil
        let token = UUID()
        // `language` is the resolved keyword ("Hebrew"/"English"), never user
        // text, so it is safe as a `.public` field — and it is what makes a
        // "why is this summary in the wrong language" report diagnosable.
        summarizerLog.log("started \(self.shortID(id), privacy: .public) transcript=\(inputs.transcript.count, privacy: .public)c force=\(force, privacy: .public) language=\(inputs.promptLanguageName, privacy: .public) override=\(hasLanguageOverride, privacy: .public)")

        let task = Task { @MainActor [weak self] in
            // Set by whichever outcome below got `.rerun`; acted on in the
            // `defer`.
            var followUp = false
            defer {
                // `return` cannot transfer control out of a defer body in
                // Swift, so an `if let self` block is what we want here
                // rather than an early-return guard. If the summarizer
                // has already deinit'd, there's nothing to clean up —
                // the dictionary and the publisher set went with it.
                if let self {
                    // Only this run's own state: after `cancel` a newer run
                    // may own the id.
                    if let run = self.inFlight[id], run.token == token {
                        self.inFlight[id] = nil
                        self.inFlightIDs.remove(id)
                        // Started HERE, synchronously, once `inFlight` is
                        // clear and BEFORE the backfill pump: the follow-up
                        // takes the slot this run just freed instead of
                        // starting on top of a backfill candidate that took
                        // it, so `maxConcurrent` holds. Re-read now, so it
                        // summarizes the row as of completion. Non-force
                        // follow-ups go back through the normal gate
                        // (auto-summary may have been switched off). A row
                        // that is gone, or in Recently Deleted, gets no LLM
                        // call and no signal — the same as a row trashed
                        // mid-pass gets no completion work from
                        // `TranscriptionService` (no export of a recording
                        // the user threw away).
                        if followUp, let live = self.liveRecording(id), !live.isTrashed {
                            if run.force {
                                self.regenerate(live)
                            } else {
                                self.summarizeIfNeeded(live)
                            }
                        }
                    }
                    // Cancelled: this run's slot was held for it in
                    // `cancelledRuns` until now. (A no-op for a run that
                    // was never cancelled.)
                    self.cancelledRuns[token] = nil
                    // After each completion, try to pull the next
                    // queued backfill candidate in.
                    self.pumpBackfill()
                }
            }
            do {
                // The app's own post-pass writes (a voice match naming
                // speakers, a name) go in before the call is built,
                // rather than arriving mid-call and costing a second one.
                // See `awaitAutomaticUpdates`.
                var callInputs = inputs
                if let self, let settled = await self.settleAutomaticUpdates(id: id, token: token) {
                    callInputs = settled
                }
                try Task.checkCancellation()
                // Routed through the injected `runLLM` seam (defaults to
                // `LLMRunner.run`) so tests can return canned output without
                // spawning a real CLI subprocess.
                // A file on a disconnected/slow volume must not freeze the
                // recording controls. Never read it in summaryInputs, which
                // is also used synchronously by the dedup guard. Bounded: a
                // read that has not answered within `contextTimeout` comes
                // back `.unavailable` and the call goes out without it.
                let context = await SummaryPromptContext.readContextFile(at: callInputs.contextFilePath,
                                                                        timeout: contextTimeout,
                                                                        load: loadContext)
                try Task.checkCancellation()
                if let context, context != .notSet, context.text == nil {
                    // A keyword, never the path or the file's text.
                    summarizerLog.log("\(self?.shortID(id) ?? "?", privacy: .public): context file not used (\(context.logName, privacy: .public)) — summarizing without it")
                }
                let request = [callInputs.meeting, callInputs.prompt, callInputs.extra.rules]
                    .filter { !$0.isEmpty }.joined(separator: "\n\n")
                let prompt = SummaryPromptContext.prompt(request, withContext: SummaryPromptContext.background(
                    aboutMe: callInputs.aboutMe, file: context?.text))
                let sent = callInputs
                let raw = try await llm.withModel(sent.model) { model in
                    try await runLLM(
                        sent.tool,
                        prompt,
                        sent.transcript,
                        sent.executableOverride,
                        model,
                        sent.extraArgs,
                        timeout,
                        sent.openAIBaseURL,
                        openAIAPIKey,
                        false,
                        nil
                    )
                }
                self?.llmSettings.noteSuccess()
                // Split the CLI output into the plain-text summary and the
                // action-items list. `parseSummaryAndItems` handles the
                // sentinel format the prompt asks for, tolerates a model
                // that returned a JSON envelope instead, and — crucially —
                // never surfaces a raw `{...}` blob as the summary when the
                // model emits malformed JSON (unescaped quotes / newlines in
                // a long summary value, which broke the object decode).
                let (body, nameAndFolder) = sent.extra.rules.isEmpty ? (raw, nil) : RecordingOrganizer.Answer.take(from: raw)
                let (summaryText, parsedItems, origin) = Self.parseSummaryAndItems(from: body)
                guard !summaryText.isEmpty else {
                    // `origin` distinguishes "the CLI printed nothing" from
                    // "the CLI printed a JSON object we could not read a
                    // summary out of" — two very different diagnoses that
                    // used to log identically. It is a fixed keyword, never
                    // the model's text: summary output is derived from the
                    // transcript and is user content, so it must not reach a
                    // `.public` log field (`bugbot-rules/no-user-content-in-logs.md`).
                    summarizerLog.log("skipped \(self?.shortID(id) ?? "?", privacy: .public): no summary parsed origin=\(origin.rawValue, privacy: .public) output=\(raw.count, privacy: .public)c")
                    guard let self else { return }
                    switch self.completion(of: id, token: token, produced: false) {
                    case .abandoned: return
                    case .rerun: followUp = true; return
                    case .proceed: break
                    }
                    self.failures[id] = "The AI sent an answer Mila couldn't read."
                    if let nameAndFolder { self.onNameAndFolder(id, nameAndFolder, sent.extra.folders) }
                    // No summary came back — let a pending export fall back to
                    // the transcript rather than waiting forever. Skip the
                    // signal entirely if the recording went away mid-flight.
                    if let current = self.liveRecording(id) {
                        self.onSummaryFinished?(current)
                    }
                    return
                }
                // The recording may have been deleted between enqueue
                // and now. Re-fetch so we never write a summary to a
                // ghost row.
                guard let self else { return }
                guard var current = self.store.recordings.first(where: { $0.id == id }) else {
                    summarizerLog.log("skipped \(self.shortID(id), privacy: .public): recording is gone")
                    // Deleted mid-flight — nothing to export, so no signal.
                    return
                }
                // Checked before the "a summary is already there" skip below,
                // and before storing: output built from a snapshot that is no
                // longer the row's transcript or language must not be shown
                // as current even briefly, nor survive a failed follow-up.
                let run: InFlightRun
                switch self.completion(of: id, token: token, produced: true) {
                case .abandoned: return
                case .rerun: followUp = true; return
                case .proceed(let owned): run = owned
                }
                if let nameAndFolder { self.onNameAndFolder(id, nameAndFolder, sent.extra.folders) }
                let existing = (current.summary ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // `run.force` includes a `regenerate` folded into this run.
                if !run.force, !existing.isEmpty {
                    summarizerLog.log("skipped \(self.shortID(id), privacy: .public): a summary landed mid-flight")
                    // A summary is present (just from another path) — the
                    // recording is ready to export.
                    self.onSummaryFinished?(current)
                    return
                }
                current.summary = summaryText
                // Replace the recording's action items with the fresh
                // full-transcript set whenever the model returned any — but
                // never at the cost of an item the user DICTATED out loud.
                // An empty list is treated as "keep what's there" so a
                // glitchy empty response can't wipe the rolling live snapshot
                // a Live-AI recording already captured at stop.
                if !parsedItems.isEmpty {
                    current.actionItems = Self.merged(fresh: parsedItems,
                                                      keepingDictatedFrom: current.actionItems ?? [])
                }
                self.store.update(current)
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                summarizerLog.log("succeeded \(self.shortID(id), privacy: .public) origin=\(origin.rawValue, privacy: .public) length=\(summaryText.count, privacy: .public) items=\(current.actionItems?.count ?? 0, privacy: .public) elapsed=\(elapsedMs, privacy: .public)ms")
                self.onSummaryFinished?(current)
            } catch {
                // `logMessage(for:)`, not `localizedDescription`: this catches
                // whatever `LLMRunner.run` threw, and
                // `LLMRunnerError.nonZeroExit.errorDescription` embeds the
                // CLI's stderr verbatim — which for a summary run is the
                // composed prompt, i.e. the meeting transcript. (Issue #193.)
                summarizerLog.error("""
                    failed \(self?.shortID(id) ?? "?", privacy: .public): \
                    \(LLMRunnerError.logMessage(for: error), privacy: .public)
                    """)
                guard let self else { return }
                // A row that changed while this call was out gets its re-run
                // whatever became of the call — a timeout at the wrong moment
                // must not leave a new transcript or a persisted language
                // override never honoured. A `cancel` (permanent delete)
                // arrives here as a CancellationError and is `.abandoned`.
                switch self.completion(of: id, token: token, produced: false) {
                case .abandoned: return
                case .rerun: followUp = true; return
                case .proceed: break
                }
                self.llmSettings.noteFailure(error)
                self.failures[id] = AIConnector.problem(for: error).message(for: self.llmSettings.tool)
                // Failed generation — signal so a pending export can still
                // write the transcript fallback. The store lookup is what
                // stops a deleted recording being filed.
                if let current = self.liveRecording(id) {
                    self.onSummaryFinished?(current)
                }
            }
        }
        inFlight[id] = InFlightRun(token: token,
                                   task: task,
                                   inputs: inputs,
                                   metadataTemplate: metadataTemplate,
                                   metadataFacts: metadataFacts,
                                   globalLanguage: globalLanguage,
                                   force: force)
    }

    /// Wait, bounded by `automaticUpdatesTimeout`, for `awaitAutomaticUpdates`.
    /// When it waited for anything, re-take this run's snapshot from the live
    /// row, so the call carries what those writes put there and the
    /// completion does not read them as the row having moved on. Returns the
    /// inputs to call with, or nil to keep the request-time snapshot: nothing
    /// was pending, the run was cancelled or replaced, or the row is gone.
    private func settleAutomaticUpdates(id: UUID, token: UUID) async -> SummaryInputs? {
        guard let settle = awaitAutomaticUpdates else { return nil }
        let includingTitle = liveAISettings.summaryPrompt.contains("{{TITLE}}")
        let bound = automaticUpdatesTimeout
        switch await BoundedWait.result(within: bound, { await settle(id, includingTitle) }) {
        case nil, .finished(false):
            return nil
        case .finished(true):
            break
        case .timedOut:
            summarizerLog.log("\(self.shortID(id), privacy: .public): automatic naming still running after \(bound, privacy: .public)s — summarizing the row as it is")
        }
        guard var run = inFlight[id], run.token == token, let live = liveRecording(id) else { return nil }
        let refreshed = summaryInputs(for: live)
        run.inputs = refreshed
        run.metadataTemplate = liveAISettings.summaryPrompt
        run.metadataFacts = SummaryPromptContext.resolveVariables(
            in: run.metadataTemplate, recording: Self.described(live, asksName: refreshed.extra.asksName), myName: myName())
        run.globalLanguage = liveAISettings.outputLanguage
        // A `regenerate` that arrived during the wait asked for the current
        // row under the current settings, which is what this snapshot is.
        run.regenerateWithNewInputs = false
        inFlight[id] = run
        summarizerLog.log("\(self.shortID(id), privacy: .public): automatic updates settled — transcript=\(refreshed.transcript.count, privacy: .public)c")
        return refreshed
    }

    /// Everything `runSummary` builds a call from, resolved now. Also used
    /// to decide whether a `regenerate` hitting the dedup guard asks for the
    /// same call as the one in flight.
    ///
    /// `asksName`: whether the call asks for a name too, where that was
    /// decided before.
    private func summaryInputs(for recording: Recording, asksName: Bool? = nil) -> SummaryInputs {
        let rules = nameAndFolderRules(recording)
        let asksName = asksName ?? rules?.asksName ?? false
        let tool = llmSettings.tool
        let executableOverride = llmSettings.executablePath.isEmpty
            ? nil
            : llmSettings.executablePath
        let model = llmSettings.modelChoice(for: .summary, liveAI: liveAISettings)
        // Per-recording override first, then the global setting (with Auto
        // resolved against the transcript text). Resolved ONCE per run; a
        // pick while the call is out is caught by the completion.
        let promptLanguageName = Self.promptLanguageName(for: recording,
                                                         global: liveAISettings.outputLanguage)
        // The user's prompt with this recording's facts filled in, behind
        // the optional context file. Both are resolved per run: the file is
        // re-read each time, so an edit to it reaches the next summary, and
        // either one changing makes a `regenerate` a different call.
        let facts = SummaryPromptContext.resolveVariables(
            in: liveAISettings.summaryPrompt
                .replacingOccurrences(of: "{{LANGUAGE}}", with: promptLanguageName),
            recording: Self.described(recording, asksName: asksName),
            myName: myName())
        let basePrompt = facts
        // Wrap the user's plain-text summary prompt so the one-shot call
        // also returns action items. Restores the summary + action-items
        // pair the pre-#87 inline final Live-AI tick used to produce. See
        // `promptWithActionItems`: the summary stays PLAIN TEXT and only a
        // compact item array is JSON, so a long multi-line Hebrew summary
        // full of quotes can't corrupt the parse.
        let prompt = AIAnswer.prompt(
            Self.promptWithActionItems(base: basePrompt, language: promptLanguageName),
            withNotes: meetingNotes[recording.id] ?? "")
        return SummaryInputs(tool: tool,
                             executableOverride: executableOverride,
                             model: model,
                             extraArgs: llmSettings.extraArgsTokens,
                             promptLanguageName: promptLanguageName,
                             prompt: prompt,
                             meeting: recording.meetingInvite?.facts() ?? "",
                             transcript: Self.promptTranscript(for: recording),
                             openAIBaseURL: llmSettings.openAIBaseURL,
                             aboutMe: llmSettings.aboutMe,
                             contextFilePath: llmSettings.summaryContextFile,
                             extra: .init(rules: rules?.text ?? "", asksName: asksName, folders: rules?.folders ?? []))
    }

    /// The recording as `{{TITLE}}` sees it. While the AI is choosing the
    /// name in the same answer, that is the one to use, whatever the
    /// recording is called when the answer arrives.
    private static func described(_ recording: Recording, asksName: Bool) -> Recording {
        guard asksName else { return recording }
        var recording = recording
        recording.title = "(the name you choose for this recording below)"
        return recording
    }

    /// The transcript a summary call is built from: one line per speaker
    /// turn, prefixed with the speaker's display name when the recording was
    /// diarized. Same rendering the Send action and the MCP server use
    /// (`TranscriptFormatter.plainText`), so the summary can attribute a
    /// decision or a task to the person who said it. `fullText` alone is the
    /// plain join with no labels, which left the model writing "the main
    /// speaker" for a recording whose speakers were all named.
    ///
    /// Falls back to `fullText` for a recording with no speaker labels, and
    /// when the labelled rendering comes out empty (segments that carry a
    /// speaker but no text), so the "is there anything to summarize" gates,
    /// which read `fullText`, never disagree with what is sent.
    ///
    /// The staleness check in `completion(of:token:produced:)` compares this
    /// same rendering, so renaming a speaker while a call is out counts as
    /// the row having moved on: the follow-up carries the new name.
    static func promptTranscript(for recording: Recording) -> String {
        let labelled = TranscriptFormatter.plainText(segments: recording.segments,
                                                     fallback: recording.fullText,
                                                     names: recording.speakerNames)
        return labelled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? recording.fullText
            : labelled
    }

    /// Decide what a completed call (`token`) does with its output. Called
    /// from every completion outcome, not just success — a re-transcription,
    /// a language pick or an explicit regenerate gets its re-run regardless
    /// of what became of the call it interrupted.
    ///
    /// `.rerun` when the row moved on (its transcript, or the language its
    /// prompt resolves to, differs from the run's snapshot), when a `regenerate` asked
    /// for different inputs, or when a folded-in `regenerate` would
    /// otherwise end with nothing (`produced == false`). A STALE run on a
    /// row in Recently Deleted still discards, so a stale summary cannot
    /// come back on restore, but gets no follow-up and no signal. (A run
    /// that is not stale treats a trashed row as it always has.) A row that
    /// is gone proceeds, and the callers' own lookups keep it unsignalled.
    ///
    /// Several requests during one run therefore cost one follow-up, built
    /// from the row as of completion; it can only chain if something changes
    /// again while IT is out. A GLOBAL setting flip mid-flight with no
    /// request keeps the result, as it always has.
    private func completion(of id: UUID, token: UUID, produced: Bool) -> Completion {
        guard let run = inFlight[id], run.token == token else {
            summarizerLog.log("discarded \(self.shortID(id), privacy: .public): run was cancelled")
            return .abandoned
        }
        guard let live = liveRecording(id) else { return .proceed(run) }
        let reason: String
        let liveLanguage = Self.promptLanguageName(for: live, global: run.globalLanguage)
        if Self.promptTranscript(for: live) != run.inputs.transcript
            || liveLanguage != run.inputs.promptLanguageName
            || SummaryPromptContext.resolveVariables(in: run.metadataTemplate,
                                                       recording: Self.described(live, asksName: run.inputs.extra.asksName),
                                                       myName: myName()) != run.metadataFacts {
            reason = "transcript, metadata or summary language changed mid-flight"
        } else if run.regenerateWithNewInputs {
            reason = "regenerate with new inputs requested mid-flight"
        } else if run.regenerateFolded, !produced {
            reason = "folded-in regenerate produced no summary"
        } else {
            return .proceed(run)
        }
        summarizerLog.log("discarded \(self.shortID(id), privacy: .public): \(reason, privacy: .public) — re-running from the live row")
        return .rerun
    }

    /// Log why a `summarizeIfNeeded` call was rejected. Split out so the
    /// reason ends up in OSLog (and Console.app) with the same
    /// "skipped <id>: <reason>" shape backfill uses.
    private func logSkip(_ recording: Recording, force: Bool) {
        let id = recording.id
        if !llmSettings.runsByItself {
            summarizerLog.log("skipped \(self.shortID(id), privacy: .public): the AI is not connected or on hold")
            return
        }
        if llmSettings.isFromBefore(recording) {
            summarizerLog.log("skipped \(self.shortID(id), privacy: .public): from before the AI was connected")
            return
        }
        let transcript = recording.fullText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if transcript.isEmpty {
            summarizerLog.log("skipped \(self.shortID(id), privacy: .public): transcript empty")
            return
        }
        let existing = (recording.summary ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !force, !existing.isEmpty {
            summarizerLog.log("skipped \(self.shortID(id), privacy: .public): already summarized")
            return
        }
    }

    private func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }

    /// Marker the one-shot prompt asks the model to place between the
    /// plain-text summary and the JSON action-items array. Keeping the
    /// summary OUTSIDE any JSON is deliberate: LLMs routinely emit long,
    /// multi-line summaries with unescaped quotes/newlines, which makes an
    /// enclosing JSON object un-decodable. Only the compact item array — far
    /// less prone to stray quotes — needs to be valid JSON.
    static let actionItemsSentinel = "###ACTION_ITEMS###"

    /// The language name the one-shot prompt is written for: the recording's
    /// own `summaryLanguageOverride` when the user set one, otherwise the
    /// global `LiveAISettings.outputLanguage` — with `.auto` resolved against
    /// the transcript text here rather than passed to the model as "match the
    /// transcript", because Claude / cursor-agent obey a concrete "Output in
    /// Hebrew" far more reliably than an introspective instruction.
    ///
    /// Pure and static so a test can pin the resolution order without a
    /// store or a runner. Returns the exact token substituted for
    /// `{{LANGUAGE}}` and appended by `promptWithActionItems`.
    static func promptLanguageName(for recording: Recording,
                                   global: LiveAISettings.OutputLanguage) -> String {
        promptLanguage(for: recording, global: global).displayName
    }

    static func promptLanguage(for recording: Recording,
                               global: LiveAISettings.OutputLanguage) -> RecordingLanguage {
        if let override = recording.summaryLanguageOverride { return override }
        if let language = global.language { return language }
        // Between Hebrew and English the text decides, because people forget
        // the menu. Whisper writes any other language only when it was chosen.
        if let spoken = RecordingLanguage.known(recording.transcriptLanguage),
           spoken != .hebrew, spoken != .english { return spoken }
        return recording.fullText.isPredominantlyHebrew ? .hebrew : .english
    }

    /// The one line that always carries the output language to the model.
    /// `summaryPrompt`'s `{{LANGUAGE}}` slot is the user's to edit — and a
    /// user who edited it out used to get a silent no-op from the Output
    /// language setting (and would from the per-recording override too). So
    /// the language is stated here as well, in the part of the request Mila
    /// owns, and it names the action items explicitly because the base prompt
    /// never mentions them.
    static func languageDirective(_ language: String) -> String {
        "Write the summary and every action item in \(language)."
    }

    /// Wrap the user's plain-text summary prompt so the one-shot call also
    /// returns action items, WITHOUT embedding the summary in JSON. The
    /// user's `summaryPrompt` still drives the summary's content and style
    /// (including its `{{LANGUAGE}}` directive); this only appends the
    /// output-format + action-item contract and the language directive.
    /// Building the request here rather than baking it into the persisted
    /// `summaryPrompt` means a user's customised prompt keeps working and no
    /// persisted-default migration is needed.
    static func promptWithActionItems(base: String, language: String) -> String {
        """
        \(base)

        After the summary, list the action items. Format your ENTIRE response \
        exactly like this — the plain-text summary first, then the marker on \
        its own line, then a JSON array:

        <the summary as plain text>
        \(actionItemsSentinel)
        [{"id": "stable-slug", "text": "...", "source": "inferred"}]

        Write the summary as plain text — do NOT wrap it in JSON or quotes. \
        Output the marker \(actionItemsSentinel) verbatim on its own line, then \
        ONLY the JSON array. An action item is a concrete \
        task someone committed to do (with or without a deadline) or an \
        explicit follow-up or request. When someone says a task directly to \
        the app, for example "Mila, remind me to call Dana" or "מילה, תוסיפי \
        משימה", set its "source" to "voice_command". If there are none, output \
        an empty array: []

        \(languageDirective(language))
        """
    }

    /// Split raw CLI output into `(summary, items, origin)`, where `origin`
    /// names the branch that produced it so the tolerant paths are loggable.
    ///
    /// Resolution order, most-trusted first:
    ///   1. Sentinel format (what `promptWithActionItems` asks for): plain
    ///      summary before `actionItemsSentinel`, JSON array after it.
    ///   2. A JSON envelope `{"summary":...,"items":[...]}` the model may have
    ///      returned out of habit — decoded via `AIAnswer.parseEnvelope`.
    ///   3. Malformed JSON that LOOKS like an envelope (the failure the user
    ///      hit: unescaped quotes broke the object decode) — bare, inside
    ///      ```` ```json ```` fences, or behind a one-line label, since
    ///      `parseEnvelope` accepts all three. Salvage the summary text so a
    ///      raw `{...}` blob is never shown, and keep any items the lenient
    ///      array parse recovered.
    ///   4. Plain prose — the whole output is the summary, no items.
    ///
    /// A JSON object that reaches step 3 and yields nothing readable returns
    /// an EMPTY summary rather than the blob — see `unreadableEnvelope`.
    static func parseSummaryAndItems(
        from raw: String
    ) -> (summary: String, items: [ActionItem], origin: SummaryParseOrigin) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sentinel = trimmed.range(of: actionItemsSentinel) {
            var summary = String(trimmed[..<sentinel.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let after = String(trimmed[sentinel.upperBound...])
            let items = AIAnswer.parseActionItems(from: after)
            // The other way around: the summary comes last.
            if summary.isEmpty, let array = AIAnswer.findFirstJSONArray(in: after) {
                let rest = after[array.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                // Never as raw JSON, like any other answer.
                if rest.contains(where: \.isLetter) { summary = parseSummaryAndItems(from: rest).summary }
            }
            return (summary, items, .sentinel)
        }
        // No sentinel — the model returned a JSON envelope (or prose).
        let parsed = AIAnswer.parseEnvelope(from: trimmed)
        if !parsed.summary.isEmpty {
            return (parsed.summary, parsed.items, .envelope)
        }
        // Object decode produced no summary. If the output still IS an
        // envelope — bare, fenced, or behind a label — salvage the summary
        // value rather than surfacing the blob.
        if let envelope = Self.envelopeBody(in: trimmed) {
            let salvaged = Self.salvageSummaryValue(from: envelope)
            if !salvaged.isEmpty {
                return (salvaged, parsed.items, .salvagedEnvelope)
            }
            // A JSON object we cannot read a summary out of at all (no
            // `"summary"` key, or an empty one). Storing it verbatim is the
            // exact bug this fix exists to remove, and doing so is
            // self-perpetuating: a stored blob satisfies `shouldSummarize`'s
            // "already has a summary" gate, so the recording would never be
            // retried and the blob would be what the detail view, the Obsidian
            // note and the MCP surface all report forever. Report NO summary
            // instead — logged with this origin at the call site, exported as
            // the transcript fallback, and still picked up by the next
            // `backfillIfNeeded` sweep. That is the same treatment empty CLI
            // output has always had (`test_summarize_drops_empty_output`), so
            // it is an established shape rather than a new one. Items the
            // lenient array parse recovered are still returned.
            return ("", parsed.items, .unreadableEnvelope)
        }
        // Genuine prose. Items stay empty: every shape from which the lenient
        // parse can actually recover an items array is an envelope, and those
        // now route through the branch above instead of falling to here.
        return (trimmed, [], .plain)
    }

    /// The envelope-shaped payload inside the wrappers
    /// `AIAnswer.parseEnvelope` accepts — a ```` ```json ```` fence, or a
    /// one-line "Here is the JSON:" label — or nil when the output is prose
    /// that merely CONTAINS a brace.
    ///
    /// Why this exists: the salvage and `unreadableEnvelope` branches were
    /// gated on `trimmed.hasPrefix("{")`, but `parseEnvelope` does not require
    /// its object to be at position 0 — it plucks the first balanced block out
    /// of the string (`findFirstJSONStructure`) precisely because "the CLI
    /// occasionally wraps output in prose or ```json fences". A fenced or
    /// prefixed BROKEN envelope therefore failed the object decode *and* the
    /// prefix test and landed in `.plain`, which stores the raw blob as the
    /// summary — the exact bug this fix exists to remove, and the
    /// self-perpetuating one, since a stored blob satisfies
    /// `shouldSummarize`'s "already has a summary" gate and is never retried.
    /// Fences are the single most likely shape for an LLM to emit, so the
    /// promise held only for the tidiest case.
    ///
    /// Unwrapping is an OPTIMISTIC normalisation, judged separately from the
    /// envelope/prose decision, and it must never be able to make the parse
    /// worse than not having attempted it. So: if a fence is confidently
    /// identifiable and what it wraps is envelope-shaped, that is the payload;
    /// otherwise the ORIGINAL text is judged on its own merits. An
    /// unrecognised wrapper — an over-long label, quoted material rather than
    /// a wrapper, or a shape nobody enumerated — costs nothing beyond the
    /// failed attempt.
    ///
    /// The reverse is NOT symmetric, which is the trap this went through
    /// twice: unwrapping too eagerly is not free. A candidate that is
    /// object-shaped but carries no `"summary"` gets BLANKED as
    /// `unreadableEnvelope`, so substituting a quoted config snippet for a
    /// real prose summary destroys it. Hence `unfencedBody` still refuses the
    /// cases where the block is plainly quoted material.
    ///
    /// The first cut of this stripped the fence *before* the shape test and
    /// returned nil when the wrapper looked wrong, which re-broke the very
    /// case it was added for: a malformed envelope whose summary TEXT mentions
    /// ```` ``` ```` (a meeting that discussed code) was hijacked by the fence
    /// branch and aborted, though its leading `{` alone should have been
    /// enough to salvage it.
    nonisolated static func envelopeBody(in trimmed: String) -> String? {
        if let unwrapped = Self.unfencedBody(in: trimmed),
           let body = Self.objectPayload(in: unwrapped) {
            return body
        }
        return Self.objectPayload(in: trimmed)
    }

    /// The contents of a ``` / ```json fenced block. Nil means only "no
    /// wrapper I can be confident about" — NOT "not an envelope"; the caller
    /// falls back to the unmodified text, never to a failed parse.
    nonisolated private static func unfencedBody(in trimmed: String) -> String? {
        guard let opening = Self.lineLeadingFence(in: trimmed, from: trimmed.startIndex)
        else { return nil }
        // Only a short label may precede the fence. Without this, a long prose
        // summary that quotes a fenced JSON object would have that object
        // substituted for it and then be blanked — losing a good summary,
        // which is worse than showing a blob.
        guard trimmed[..<opening.lowerBound].count <= 80 else { return nil }
        let afterOpening = trimmed[opening.upperBound...]
        // Drop the info string (`json`) up to the end of the fence line.
        var inner = afterOpening
        if let newline = afterOpening.firstIndex(of: "\n") {
            inner = afterOpening[afterOpening.index(after: newline)...]
        }
        if let closing = Self.lineLeadingFence(in: trimmed, from: inner.startIndex) {
            // Content after the closer means the block is material QUOTED
            // INSIDE a larger prose summary, not a wrapper around the whole
            // output. Taking the block would substitute a config snippet for
            // the summary and then blank it, discarding the real prose either
            // side. So this stays a veto, and the caller judges the original.
            guard trimmed[closing.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            inner = trimmed[inner.startIndex..<closing.lowerBound]
        }
        // A MISSING closer, by contrast, is not a veto: the model simply
        // stopped early, there is no trailing prose to lose, and what follows
        // the opener is still the best candidate.
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The next ```` ``` ```` that BEGINS A LINE, at or after `from`.
    ///
    /// A fence delimits a block only at the start of a line. Backticks in the
    /// middle of one are content — a summary quoting `` `code` `` — and must
    /// neither open a block nor close one. Matching them anywhere let an inner
    /// run masquerade as the closer, which truncated the candidate mid-value
    /// and produced a short, plausible-looking WRONG summary: worse than the
    /// blob, because nothing about it looks broken.
    nonisolated private static func lineLeadingFence(
        in text: String, from start: String.Index
    ) -> Range<String.Index>? {
        var searchStart = start
        while let candidate = text.range(of: "```", range: searchStart..<text.endIndex) {
            if candidate.lowerBound == text.startIndex
                || text[text.index(before: candidate.lowerBound)] == "\n" {
                return candidate
            }
            searchStart = candidate.upperBound
        }
        return nil
    }

    /// The envelope-shaped payload in `text`, or nil when this is prose that
    /// merely MENTIONS a brace block. This nil IS the envelope/prose
    /// discriminator `parseSummaryAndItems` needs, which is why it cannot
    /// simply fail open: accepting everything would route every plain-prose
    /// summary into the salvage branch and blank it.
    ///
    /// Deliberately not "contains a `{`": a real summary can quote braces, and
    /// blanking a GOOD summary is a worse outcome than showing a blob. The
    /// object must be what the text IS, not something it mentions.
    nonisolated private static func objectPayload(in text: String) -> String? {
        // A leading `{` is accepted without the balanced-block check, because
        // the malformed input this path exists for can defeat the depth
        // counter (an odd number of unescaped quotes leaves `inString`
        // inverted) while `salvageSummaryValue` reads the summary fine.
        if text.hasPrefix("{") { return text }
        guard let range = AIAnswer.findFirstJSONStructure(
            in: text, opening: "{", closing: "}"
        ) else { return nil }
        guard text[..<range.lowerBound].count <= 80,
              text[range.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return String(text[range])
    }

    /// Which branch of `parseSummaryAndItems` produced the result. Logged so
    /// the tolerant paths are VISIBLE — a model that quietly ignores the
    /// output contract on every call should be diagnosable from Console
    /// instead of hiding behind a summary that looks fine.
    ///
    /// A fixed keyword, deliberately: the model's output is derived from the
    /// user's transcript and is user content, so it must never reach a
    /// `.public` log field (`bugbot-rules/no-user-content-in-logs.md`). This
    /// records WHICH SHAPE arrived, never what it said.
    enum SummaryParseOrigin: String {
        /// The sentinel format `promptWithActionItems` asks for.
        case sentinel
        /// A decodable `{"summary":…,"items":[…]}` envelope.
        case envelope
        /// A broken envelope whose summary value was recovered textually.
        case salvagedEnvelope = "salvaged-envelope"
        /// Plain prose — the whole output is the summary.
        case plain
        /// A JSON object with no readable summary. Yields no summary at all.
        case unreadableEnvelope = "unreadable-envelope"
    }

    /// Fold the fresh full-transcript items into what the recording already
    /// has, keeping every item the user DICTATED (`source == .voiceCommand`,
    /// i.e. "Mila, action item: …") ahead of the model's inferred set.
    ///
    /// Why this is not a plain replace: for a Live-AI recording,
    /// `QuickActionsController` snapshots the live list — voice-command items
    /// included — onto the recording at stop and then immediately calls
    /// `regenerate`. The one-shot prompt is not shown the existing list and
    /// only ever asks for `source: "inferred"`, so a wholesale replace would
    /// trade an item the user said out loud for the model's guess at it, or
    /// lose it entirely. `ActionItem.source` is also mirrored all the way out
    /// to the MCP surface precisely so a client can tell a spoken commitment
    /// from an inferred one (see `MilaKit.StoredRecording.ActionItem.source`),
    /// which is the answer this would have degraded.
    ///
    /// Fresh items are deduped by id and by normalised text — the model
    /// re-derives a dictated task from the transcript under a new id, and it
    /// also duplicates ids outright, which the live path already guards
    /// against.
    static func merged(fresh: [ActionItem],
                       keepingDictatedFrom existing: [ActionItem]) -> [ActionItem] {
        let dictated = existing.filter { $0.source == .voiceCommand }
        var seenIDs = Set(dictated.map(\.id))
        var seenTexts = Set(dictated.map { Self.dedupKey($0.text) })
        var result = dictated
        // What the user ticked off stays ticked when the summary is written
        // again. Matched by text: ids can be reused for something else.
        let done = Set(existing.filter { $0.isDone == true }.map { Self.dedupKey($0.text) })
        for var item in fresh {
            let textKey = Self.dedupKey(item.text)
            guard !seenIDs.contains(item.id), !seenTexts.contains(textKey) else { continue }
            seenIDs.insert(item.id)
            seenTexts.insert(textKey)
            if done.contains(textKey) { item.isDone = true }
            result.append(item)
        }
        return result
    }

    /// Normalised form used only to spot "the model re-emitted this dictated
    /// item under a different id": trimmed, case-folded, inner whitespace
    /// collapsed. Never persisted or displayed.
    private static func dedupKey(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Best-effort extraction of the `"summary"` value from a JSON string the
    /// decoder rejected (typically because the value itself contains
    /// unescaped `"`). Anchors on the structural `"items"` key that follows
    /// the summary value, so quotes INSIDE the summary don't cut it short,
    /// then un-escapes the common JSON escapes so `\n` renders as newlines.
    static func salvageSummaryValue(from json: String) -> String {
        guard let keyRange = json.range(of: "\"summary\"") else { return "" }
        let afterKey = json[keyRange.upperBound...]
        guard let colon = afterKey.firstIndex(of: ":") else { return "" }
        let afterColon = afterKey[afterKey.index(after: colon)...]
        guard let openQuote = afterColon.firstIndex(of: "\"") else { return "" }
        let valueStart = afterColon.index(after: openQuote)
        let rest = afterColon[valueStart...]
        let endIdx: Substring.Index
        // Find the `"items"` KEY, then walk back to the last quote before it:
        // that quote is the summary value's terminator whatever separates the
        // two. Matching the separator literally (`", "items"` / `","items"`)
        // only covered compact output — a pretty-printed malformed envelope
        // (`",\n  "items"`, which is what a CLI emitting multi-line JSON
        // produces) fell through to `lastIndex(of:)` and dragged the entire
        // items array into the summary, i.e. exactly the scaffolding leak
        // this function exists to prevent.
        if let itemsKey = rest.range(of: "\"items\"") {
            let head = rest[..<itemsKey.lowerBound]
            endIdx = head.lastIndex(of: "\"") ?? itemsKey.lowerBound
        } else if let lastQuote = rest.lastIndex(of: "\"") {
            endIdx = lastQuote
        } else {
            endIdx = rest.endIndex
        }
        let value = String(rest[..<endIdx])
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\/", with: "/")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The freshest copy of a recording from the store, or `fallback` when
    /// it's no longer there. Used to GATE a request on the live row; never
    /// to signal with, since the fallback can describe a row that has been
    /// deleted (see `signalSkipped`).
    private func latestRecording(_ id: UUID, fallback: Recording) -> Recording {
        store.recordings.first(where: { $0.id == id }) ?? fallback
    }

    /// Signal `onSummaryFinished` for a request that was skipped without a
    /// call, with the LIVE row, and not at all when the row is gone. The
    /// skip paths used to fall back to the caller's copy, so a request
    /// arriving after a permanent delete (a post-recording step finishing
    /// after a discard) signalled a recording that no longer exists, and
    /// only the Obsidian exporter's discard tombstone kept that from filing
    /// a note for it. The asynchronous completion paths already refused a
    /// row that is gone; this is the same rule for the synchronous ones.
    private func signalSkipped(_ id: UUID) {
        guard let live = liveRecording(id) else {
            summarizerLog.log("skipped \(self.shortID(id), privacy: .public): recording is gone — not signalled")
            return
        }
        onSummaryFinished?(live)
    }

    /// The recording as the store currently holds it, or nil when it's gone.
    /// Used by the ASYNCHRONOUS completion paths, where a delete can land
    /// between enqueue and completion: firing with the stale enqueue-time copy
    /// would let an observer act on a row the user just deleted.
    private func liveRecording(_ id: UUID) -> Recording? {
        store.recordings.first(where: { $0.id == id })
    }
}
