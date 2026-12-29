import Foundation
import Combine
import OSLog

private let diarLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "LiveSpeakerDiarizer")

/// Streams speaker labels during a live recording by sending 5 s WAV chunks
/// to a long-running Python daemon that computes a pyannote/wespeaker
/// embedding per chunk. Swift maintains a pool of speaker centroids and
/// assigns stable `SPEAKER_00`, `SPEAKER_01`, … labels via cosine similarity.
///
/// The daemon model:
///   * loads the bundled pyannote Pipeline once at startup (~3–5 s cold
///     start — far cheaper than spawning a fresh subprocess every tick),
///   * extracts the embedding `Inference` object (`pipeline._embedding`)
///     and skips the heavy segmentation/clustering pass,
///   * reads commands as one JSON line per request on stdin
///     (`{"cmd":"embed","wav":"/tmp/…"}`), writes one JSON line per
///     response on stdout (`{"embedding":[…256 floats…]}` or
///     `{"error":"…"}`).
///
/// If the daemon fails to start (no Python, no models, dependency missing)
/// we publish `lastError` and `intervals` stays empty — the live UI just
/// shows unlabeled text. This is the documented `isConfigured` invariant
/// from `.claude/rules/feature-gates.md`: optional features must degrade
/// to a no-op rather than crashing the recording.
@MainActor
final class LiveSpeakerDiarizer: ObservableObject {
    /// Intervals labeled by this diarizer over the lifetime of the current
    /// recording. Each maps a (start, end) absolute-seconds window to one
    /// of the stable speaker IDs (`SPEAKER_00`, …).
    @Published private(set) var intervals: [(start: Double, end: Double, speaker: String)] = []
    @Published private(set) var lastError: String?
    @Published private(set) var isReady: Bool = false
    /// Saved voices heard in this recording, by speaker ID, for the live
    /// transcript. The same rule as at Stop (`RecognisedSpeakerAssigner`): a
    /// voice counts once it matched confidently, never from a line that was
    /// only attached to it. Published when it changes, not per utterance.
    @Published private(set) var recognisedNames: [String: String] = [:]

    /// Cosine threshold above which an incoming embedding is considered
    /// the same speaker as an existing pool entry. 0.55 fits wespeaker's
    /// short-utterance embeddings — VAD emits 1-5s clips and same-
    /// speaker cosine similarity at that length typically lands in
    /// 0.5-0.7 (not 0.75-0.95 which is the long-clip range). Anything
    /// tighter splits the same person across many SPEAKER_NN IDs.
    /// Tunable in Settings.
    var similarityThreshold: Double = 0.55

    /// How many of *this* session's utterances a returning speaker's stored
    /// centroid is worth when matching — the seed anchor weight, **n₀**.
    ///
    /// `seedPool` gives each seeded entry `sampleCount = min(stored, n₀)`.
    /// `assign`'s confident-match fold is a running mean, so over *k*
    /// confident matches in one recording it telescopes exactly to
    ///
    ///     centroid_k = (n₀·c₀ + Σ eⱼ) / (n₀ + k)
    ///
    /// which makes n₀ literally the stored voice's share of the centroid the
    /// next utterance is compared against — `n₀ / (n₀ + k)`:
    ///
    /// | k  | n₀=1 | n₀=2 | **n₀=3** | n₀=6 | uncapped (40) |
    /// |----|------|------|----------|------|---------------|
    /// | 1  |  50% |  67% | **75%**  |  86% |  98% |
    /// | 3  |  25% |  40% | **50%**  |  67% |  93% |
    /// | 10 |   9% |  17% | **23%**  |  38% |  80% |
    ///
    /// Since #204 this is a **matching-only** knob: the persisted delta is
    /// `observedCentroid`/`observedCount`, which n₀ never touches, so no
    /// value here can corrupt a stored profile.
    ///
    /// **Why 3, and why it has not moved.** The arithmetic pins the ends, not
    /// the interior, and both ends are real failures:
    ///
    ///   * **n₀ = 0 is provably wrong.** `(0·c₀ + e)/1 == e` — the stored
    ///     voice would be discarded by its own first match, so seeding would
    ///     affect the first comparison of a recording and nothing after it.
    ///   * **No cap is wrong too.** A mature profile sits at
    ///     `VoiceProfile.maxSampleCount`, so within-recording adaptation
    ///     becomes arithmetically impossible. A returning speaker whose
    ///     acoustics genuinely changed (new headset, different room, a cold)
    ///     then never clears `similarityThreshold`, never gets a confident
    ///     match, so `observedCount` stays 0 and
    ///     `RecognisedSpeakerAssigner.finish` correctly refuses to auto-name
    ///     them — meaning **nothing is learned and the profile can never
    ///     adapt in a future recording either.** The profile that most needs
    ///     updating becomes the one that cannot be updated.
    ///
    /// Between those ends the failures are asymmetric, and that asymmetry —
    /// not a measurement — is what keeps n₀ small. A too-light anchor lets
    /// one noisy or false-positive match half-steal the entry, but the damage
    /// is confined to a single recording. A too-heavy anchor's damage
    /// persists across every future recording, per the bullet above. It also
    /// runs the opposite way to intuition: a heavier anchor keeps the entry
    /// further from today's acoustics, so a returning speaker's *later*
    /// utterances are more likely to fall below `createThreshold` and mint a
    /// duplicate `SPEAKER_NN` — a stronger anchor can *increase*
    /// over-segmentation.
    ///
    /// What the asymmetry does **not** do is choose between 2, 3 and 4. Every
    /// n₀ ≥ 1 is well-formed — the divisor is never zero and the fold is
    /// always a proper convex combination — so there is no degenerate value
    /// in that range and no discontinuity at the cap boundary. Picking among
    /// them is empirical, and needs multi-recording audio of the same
    /// speakers across different capture setups. The replay that would settle
    /// it now exists — `SeedAnchorSweepHarness` in the test target replays a
    /// cached corpus through this very code across n₀ × `similarityThreshold`,
    /// driven by `seedAnchorWeightOverride` below, and
    /// `docs/seed-anchor-sweep.md` is the procedure. Nobody has the corpus
    /// yet, so until someone runs it, changing 3 to another unmeasured number
    /// would only move the guess.
    ///
    /// `SeedAnchorWeightTests` pins this value and the behaviour it buys.
    static let seedAnchorWeight = 3

    /// Sweep hook: replaces `seedAnchorWeight` **for this instance only**.
    /// `nil` — the only value anything in the app ever leaves here — means
    /// "use the constant", so the shipped behaviour is exactly what it was.
    ///
    /// It exists because the replay protocol in #206 sweeps n₀ over
    /// {1, 2, 3, 4, 6, 8, 12, uncapped}, and the upper half of that grid is
    /// otherwise unreachable. `seedPool` applies the weight as a **ceiling**
    /// (`min(stored, n₀)`), so a harness can simulate a *lighter* anchor just
    /// by seeding a smaller `sampleCount` — but no input it can pass raises
    /// the anchor above the constant. Without this the sweep could measure
    /// only the light end, and the heavy end is the one whose failure mode is
    /// documented above and has never been observed on real audio.
    ///
    /// Pass `Int.max` for the uncapped configuration: `min(stored, .max)` is
    /// the profile's true stored count, which is precisely what deleting the
    /// `min` in `seedPool` would do.
    ///
    /// See `SeedAnchorSweepHarness` for the replay that drives this, and
    /// `docs/seed-anchor-sweep.md` for the procedure.
    var seedAnchorWeightOverride: Int?

    /// The weight `seedPool` actually applies — and the only reader of
    /// `seedAnchorWeightOverride`, so a new code path cannot pick up the raw
    /// constant and silently ignore a sweep configuration.
    ///
    /// Clamped to `>= 1`. That floor is arithmetic safety, not tidiness:
    /// `assign`'s fold divides by `Float(n + 1)`, so
    ///
    ///   * `n₀ == 0` reproduces the provably-wrong end documented above —
    ///     `(0·c₀ + e)/1 == e`, the stored voice discarded by its own first
    ///     match;
    ///   * `n₀ == -1` divides by zero, and any other negative divides by a
    ///     negative, so the fold stops being a convex combination and writes
    ///     an infinity, a NaN, or a centroid reflected through the origin.
    ///
    /// A NaN centroid is the worst of those and the reason this is a clamp
    /// rather than a comment: `cosineSimilarity` returns NaN for it, and
    /// `sim > best.sim` is false for NaN, so the entry can never be a
    /// confident match again. It stops folding, stops accruing
    /// `observedCount`, and therefore stops being auto-nameable, while
    /// remaining able to absorb short utterances through the attach branch —
    /// a silent, permanent break with no error anywhere. `VoiceProfile.unusableReason`
    /// exists to keep exactly this off disk; this keeps it out of the pool.
    ///
    /// The sweep grid therefore starts at 1, not 0. `SeedAnchorWeightTests`
    /// already pins why 0 would be wrong.
    var effectiveSeedAnchorWeight: Int {
        max(1, seedAnchorWeightOverride ?? Self.seedAnchorWeight)
    }

    private var pool: [SpeakerProfile] = []
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    /// Handles the current daemon's stdout, one line at a time. See
    /// `startStdoutReader()`.
    private var stdoutTask: Task<Void, Never>?
    /// Pending one-shot response continuations. Each `embed` command
    /// resolves the next one — daemon protocol is strictly request /
    /// response so first-in-first-out. The id lets a request's time limit
    /// tell whether it is still the one waiting.
    private var pending: [(id: Int, continuation: CheckedContinuation<EmbedResponse, Never>)] = []
    private var nextRequestID = 0

    // A daemon that is alive but stuck (inside a Metal call, say) never
    // answers, and Stop waits for the queue behind it. All three limits are
    // measured on the suspending clock: time the Mac sleeps doesn't count.

    /// Longest one embedding may take. An utterance is at most about 10 s of
    /// audio and normally embeds in well under a second. Generous, because
    /// passing it ends live labels for the rest of the recording, while a
    /// daemon that was only slow would catch up. Stop doesn't wait this long:
    /// see `stopWaitLimit`.
    var requestTimeout: Duration = .seconds(60)
    /// Longest `awaitPending()` waits for the whole queue, for a daemon that
    /// is slow but still answering.
    var stopWaitLimit: Duration = .seconds(20)
    /// How long a daemon gets to exit after SIGTERM before SIGKILL.
    var killDelay: Duration = .seconds(2)
    /// Set when this recording's daemon was shut down for being too slow, so
    /// some utterances have no label and the offline speaker pass must run.
    /// Cleared by `reset()`.
    private(set) var didTimeOut = false
    /// Tail of the chained background-diarize tasks. Each `submit(...)`
    /// chains a new Task that awaits the previous one before running
    /// `process(...)`, so the chain enforces FIFO over the daemon and
    /// `awaitPending()` can join the final tail at end-of-recording.
    private var processQueue: Task<Void, Never>?

    private struct Utterance {
        let samples: [Float]
        let start, end, sampleRate: Double
    }
    /// The daemon takes a few seconds to load. What is said until then waits
    /// here, so the first lines get a speaker too. Kept outside
    /// `processQueue`, so a Stop before the daemon is ready doesn't wait for it.
    private var early: [Utterance] = []
    /// A daemon is on its way: `early` will be used.
    private var isStarting = false

    struct SpeakerProfile {
        /// Nil for a saved voice that hasn't spoken in this recording. IDs are
        /// given in the order people speak, so the first is always "Speaker A"
        /// however many voices are saved.
        var id: String?
        /// Matching centroid: a running mean over the seeded weight (if any)
        /// plus every embedding that matched this entry during the recording.
        /// A seeded entry starts at the persisted centroid so the first
        /// utterance can't blow it away.
        var centroid: [Float]
        /// The weight behind `centroid`. Seeded entries start at a capped
        /// share of the persisted count — see `seedPool`.
        var sampleCount: Int
        /// Running mean over **only** the embeddings observed in *this*
        /// recording, and how many there were. Empty / zero for a seeded
        /// entry until it first matches.
        ///
        /// This pair exists because `centroid` / `sampleCount` cannot be
        /// persisted: both already contain the seeded profile's own weight,
        /// which is *already on disk*. Folding them back into the stored
        /// profile counts that weight twice — a seeded entry with three
        /// carried samples and one live match persisted as four new samples,
        /// so the stored count grew ~4x per recording and the centroid froze.
        /// `currentProfiles()` therefore reports this delta, never the
        /// matching pair.
        var observedCentroid: [Float]
        var observedCount: Int
        /// Name from a stored voice profile if this pool entry was seeded.
        var profileName: String?
    }

    private struct EmbedResponse: Decodable {
        let embedding: [Float]?
        let error: String?
    }

    /// Monotonic counter pairing each recording's daemon start with the
    /// stop() that follows it. The record-start path deliberately detaches
    /// `start()` (pyannote cold-init must not block the state observer),
    /// which used to leave a race: a fast start→stop recording could run
    /// `stop()` (no-op, nothing launched yet) BEFORE the detached start
    /// body executed — the ~1 GB torch daemon then booted *after* the
    /// recording ended and idled until some future recording's stop.
    /// Claiming a session synchronously at record-start and closing it in
    /// stop() lets the late-running start body detect it was superseded.
    private var session = 0

    /// Claim a session token synchronously BEFORE detaching the async
    /// `start(diarization:session:)` call.
    func beginSession() -> Int {
        session += 1
        isStarting = true
        return session
    }

    /// Boot the Python daemon. No-op if a daemon is already running, or
    /// if diarization is disabled / not configured. Throws nothing — any
    /// failure becomes a `lastError` so callers don't have to wrap try/
    /// catch around every recording start.
    ///
    /// `session` (from `beginSession()`) ties this start to one recording;
    /// pass nil only where start/stop can't race (tests).
    func start(diarization: DiarizationSettings, session: Int? = nil) async {
        if let session, session != self.session {
            diarLog.log("start skipped — recording already stopped before the detached start ran")
            return
        }
        guard process == nil else {
            diarLog.log("start skipped — daemon already running")
            // Kept warm for this recording: nothing has to wait for it.
            if isReady { endStart() }
            return
        }
        // Undone below when the launch goes ahead.
        var isLaunching = false
        defer { if !isLaunching { endStart() } }
        // Fresh launch: don't let a previous daemon's failure report leak
        // into this session's diagnostics (failPending deliberately keeps
        // the FIRST error it sees, so a stale one would win).
        lastError = nil
        guard diarization.isConfigured else {
            lastError = "Diarization is not configured"
            diarLog.log("NOT starting — isConfigured=false (isEnabled=\(diarization.isEnabled, privacy: .public) hasBundledRuntime=\(diarization.hasBundledRuntime, privacy: .public) bootstrap.isReady=\(diarization.bootstrap.isReady, privacy: .public))")
            return
        }
        guard let modelsPath = Bundle.main.path(forResource: "DiarizationModels", ofType: nil) else {
            lastError = "Bundled diarization models not found in app"
            diarLog.log("NOT starting — DiarizationModels not in app bundle")
            return
        }
        let pythonPath = SpeakerDiarizer.resolvePython(userConfigured: diarization.pythonPath)
        guard FileManager.default.fileExists(atPath: pythonPath) else {
            lastError = "Python not found at \(pythonPath)"
            diarLog.log("NOT starting — python not at \(pythonPath, privacy: .public)")
            return
        }
        diarLog.log("starting daemon python=\(pythonPath, privacy: .public)")

        var env = ProcessInfo.processInfo.environment
        for (k, v) in SpeakerDiarizer.pythonEnvironment() {
            env[k] = v
        }
        isLaunching = true
        await launchDaemon(executableURL: URL(fileURLWithPath: pythonPath),
                           arguments: ["-u", "-c", Self.daemonScript, modelsPath],
                           environment: env,
                           session: session)
    }

    /// The part of `start()` that runs once its checks pass. Separate so tests
    /// can run a shell script that speaks the daemon's line protocol, without
    /// the bundled Python runtime.
    func launchDaemon(executableURL: URL,
                      arguments: [String],
                      environment: [String: String] = ProcessInfo.processInfo.environment,
                      session: Int? = nil) async {
        isStarting = true
        let stdin = Self.makeDaemonStdinPipe()
        let stdout = Pipe()
        let stderr = Pipe()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            lastError = "Could not launch diarization daemon: \(error.localizedDescription)"
            endStart()
            return
        }

        self.process = process
        self.stdinPipe = stdin
        self.stdoutHandle = stdout.fileHandleForReading
        self.stderrHandle = stderr.fileHandleForReading
        startStdoutReader()
        startStderrReader()

        // Wait for the ready handshake before declaring success. The
        // daemon emits `{"ready":true}` on stdout once the pipeline and
        // embedding inference are loaded.
        let ready = await waitForReady(timeoutSeconds: 30)
        if let session, session != self.session {
            // stop() ran while we waited for the handshake — it already
            // terminated the daemon and reset the state; don't resurrect
            // any of it for a recording that's over.
            diarLog.log("start superseded during ready-wait — leaving stopped state alone")
            return
        }
        isReady = ready
        diarLog.log("daemon ready=\(ready, privacy: .public)")
        if !ready {
            lastError = lastError ?? "Diarization daemon did not become ready"
        }
        endStart()
    }

    /// The daemon is ready, or won't be: what waited for it is used or dropped.
    private func endStart() {
        isStarting = false
        let waited = early
        early = []
        guard isReady else { return }
        for utterance in waited { enqueue(utterance) }
    }

    /// Shut down the daemon. Idempotent. Called when a recording stops.
    func stop() {
        // Close the current session so a start() that was detached for this
        // recording but hasn't run (or is still in its ready-wait) aborts.
        session += 1
        shutDownDaemon()
    }

    /// Give up on a daemon that is too slow. Every waiting and queued request
    /// is skipped at once, and labels already assigned are kept. The next
    /// recording's `start()` launches a fresh one. Unlike `stop()` this
    /// leaves `session` alone, so a start already issued for the next
    /// recording still happens.
    private func abandonDaemon(reason: String) {
        didTimeOut = true
        lastError = "Diar daemon: \(reason)"
        diarLog.error("abandoning the daemon: \(reason, privacy: .public)")
        shutDownDaemon()
    }

    private func shutDownDaemon() {
        if let stdin = stdinPipe {
            let cmd = #"{"cmd":"shutdown"}\#n"#
            try? stdin.fileHandleForWriting.write(contentsOf: Data(cmd.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        if let process {
            process.terminate()
            forceExit(process, after: killDelay)
        }
        process = nil
        stdinPipe = nil
        // Detach the readability handlers BEFORE dropping the handles: bytes
        // still buffered in the dying daemon's stdout pipe would otherwise
        // keep arriving through the old handler and get matched against the
        // NEXT daemon's `pending` queue. Nobody drains the pipes after this,
        // which is safe only because the daemon was sent SIGTERM above: that
        // ends it even if it is blocked writing to a full one.
        stdoutHandle?.readabilityHandler = nil
        stdoutHandle = nil
        stderrHandle?.readabilityHandler = nil
        stderrHandle = nil
        // With its handler gone nothing finishes the stream this task waits
        // on, so it has to be cancelled or it would never end.
        stdoutTask?.cancel()
        stdoutTask = nil
        for request in pending {
            request.continuation.resume(returning: .init(embedding: nil, error: "stopped"))
        }
        pending.removeAll()
        isReady = false
        endStart()
    }

    private func forceExit(_ process: Process, after delay: Duration) {
        Task.detached {
            try? await Task.sleep(for: delay, clock: .suspending)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Reset the speaker pool. New recording = fresh pool — we never carry
    /// embeddings across recordings (a participant who joined last meeting
    /// might be the same person, but assigning the same SPEAKER_00 across
    /// unrelated calls is more confusing than starting fresh).
    func reset() {
        pool.removeAll()
        intervals.removeAll()
        early.removeAll()
        didTimeOut = false
        updateRecognisedNames()
    }

    /// Pre-populate the pool with known speaker voice profiles so
    /// returning speakers are auto-recognised. Call after `reset()` at
    /// recording start. An entry gets its `SPEAKER_NN` ID when that voice is
    /// first heard, and starts with a `sampleCount` capped at `effectiveSeedAnchorWeight` — the constant
    /// `seedAnchorWeight` unless a sweep overrode it — so the centroid can adapt
    /// to current-session acoustics on the first few matches — see that
    /// constant for what the cap buys and why it is 3.
    ///
    /// The cap is a **ceiling, not a floor**: a young profile with one or two
    /// stored samples seeds at its true count, so a barely-known voice
    /// anchors more weakly than a well-known one.
    ///
    /// The seeded weight goes into `sampleCount` only — the matching side.
    /// `observedCount` starts at zero because nothing has been observed in
    /// *this* recording yet, and that is the number the persistence path
    /// reads. A seeded entry that never speaks therefore contributes
    /// nothing to its stored profile, and one that speaks once contributes
    /// exactly one sample.
    func seedPool(with entries: [(id: String, name: String, centroid: [Float], sampleCount: Int)]) {
        for entry in entries {
            pool.append(SpeakerProfile(
                id: nil,
                centroid: entry.centroid,
                sampleCount: min(entry.sampleCount, effectiveSeedAnchorWeight),
                observedCentroid: [],
                observedCount: 0,
                profileName: entry.name
            ))
        }
    }

    /// Drop everything the pool holds that came off disk, for the profiles
    /// the user has just deleted (`names`), or for every seeded entry when
    /// `names` is nil.
    ///
    /// Two callers, both wired in `MilaApp.init`, both answering the same
    /// question — "the feature just stopped being allowed to do this; does
    /// the recording that is already running honour it?":
    ///
    ///   * `SpeakerProfileStore`'s deletion observer, passing the deleted
    ///     `names` (or nil for "delete everything");
    ///   * `VoiceRecognitionSettings`' **gate** observer, passing nil — the
    ///     feature ceasing to be configured revokes every seeded voice at
    ///     once, not a named subset. That covers both halves of the gate:
    ///     the user opting out, and diarization itself being switched off or
    ///     going unavailable, which is the same revocation reached from the
    ///     other side (#215).
    ///
    /// Deleting voice profiles is a privacy action, and `seedPool` gave this
    /// object its own copy of the centroids at record-start. Deleting the
    /// file therefore does not, by itself, delete the voice from a recording
    /// that is already running: the pool goes on matching against the erased
    /// centroid for the rest of it, and `RecognisedSpeakerAssigner.finish`
    /// then names the speaker and writes the profile straight back at stop —
    /// under a fresh id and this recording's own centroid, which is the same
    /// person's fingerprint to within rounding. The user is told their voice
    /// data is gone while it quietly returns. `SpeakerProfileStore`'s
    /// deletion observer calls this so the deletion lands everywhere at
    /// once, the way opting out already does.
    ///
    /// Entries are neutralised, never removed: removing one that has an id
    /// would give that id out again, and any interval already labelled with
    /// it would mean somebody else. What each entry keeps is exactly what
    /// *this recording* heard:
    ///
    ///   * `profileName` is cleared, so nothing downstream can auto-apply
    ///     the deleted name or persist under it;
    ///   * the matching pair falls back to the observed pair, dropping the
    ///     seeded weight — the deleted centroid stops steering the match
    ///     while the speaker stays coherent for the rest of the recording
    ///     from utterances the recording itself produced.
    ///
    /// A seeded entry that never matched has no observations, so it is left
    /// with an empty centroid: inert, and skipped by `assign`'s scan.
    /// In-recording diarization is not what was deleted — the stored profile
    /// is — so this deliberately keeps the former and destroys only the
    /// latter.
    func forgetSeededProfiles(named names: Set<String>? = nil) {
        for idx in pool.indices {
            guard let name = pool[idx].profileName else { continue }
            if let names, !names.contains(name) { continue }
            pool[idx].profileName = nil
            pool[idx].centroid = pool[idx].observedCentroid
            pool[idx].sampleCount = pool[idx].observedCount
        }
        updateRecognisedNames()
    }

    /// Snapshot the pool for **persistence**: for each speaker, the mean of
    /// what was observed in this recording, how many observations that was,
    /// and the voice-profile name it was seeded from (if any).
    ///
    /// Deliberately reports `observedCentroid` / `observedCount` rather than
    /// the matching `centroid` / `sampleCount`. For a seeded entry the
    /// matching pair carries weight that is already stored on disk, and
    /// folding it back in counts it twice — see `SpeakerProfile`. For a
    /// speaker minted during this recording the two pairs are identical, so
    /// nothing changes for the common case.
    ///
    /// A saved voice nobody heard is left out. One that only had lines
    /// attached to it, without a confident match, reports `observedCount == 0`;
    /// `SpeakerProfileStore.updateProfile` refuses a zero count, so it can
    /// never write a spurious update.
    func currentProfiles() -> [(id: String, observedCentroid: [Float], observedCount: Int, profileName: String?)] {
        pool.compactMap { entry in
            entry.id.map { ($0, entry.observedCentroid, entry.observedCount, entry.profileName) }
        }
    }

    /// The saved voices the pool still matches against, heard or not.
    var savedVoices: [String] { pool.compactMap(\.profileName) }

    private func updateRecognisedNames() {
        var names: [String: String] = [:]
        for entry in pool where entry.observedCount > 0 {
            if let id = entry.id, let name = entry.profileName { names[id] = name }
        }
        if names != recognisedNames { recognisedNames = names }
    }

    /// The entry's ID, given now if this is the first time it is heard.
    private func heard(_ index: Int) -> String {
        if let id = pool[index].id { return id }
        let id = String(format: "SPEAKER_%02d", pool.reduce(0) { $0 + ($1.id == nil ? 0 : 1) })
        pool[index].id = id
        return id
    }

    /// Fire-and-track variant of `process(...)`. Chains the call onto
    /// `processQueue` so the FIFO order matches the daemon's, and
    /// `awaitPending()` can join the tail. Use this from the live-
    /// recording pipeline; use `process(...)` directly only for tests.
    func submit(samples: [Float], startSeconds: Double, endSeconds: Double, sampleRate: Double = 16_000) {
        let utterance = Utterance(samples: samples, start: startSeconds, end: endSeconds, sampleRate: sampleRate)
        if isStarting, !isReady { early.append(utterance) } else { enqueue(utterance) }
    }

    private func enqueue(_ utterance: Utterance) {
        let prev = processQueue
        processQueue = Task { @MainActor [weak self] in
            await prev?.value
            await self?.process(samples: utterance.samples,
                                startSeconds: utterance.start,
                                endSeconds: utterance.end,
                                sampleRate: utterance.sampleRate)
        }
    }

    /// Wait for every queued `submit(...)` call to finish. Used at
    /// end-of-recording so the final utterance's interval lands in
    /// `intervals` before the saved transcript is read. Never waits longer
    /// than `stopWaitLimit`: past it the daemon is abandoned, which empties
    /// the queue.
    func awaitPending() async {
        guard let processQueue else { return }
        let wait = stopWaitLimit
        let limit = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait, clock: .suspending)
            guard !Task.isCancelled else { return }
            self?.abandonDaemon(reason: "speaker labels were still pending at the Stop limit")
        }
        await processQueue.value
        limit.cancel()
    }

    /// Diarize one chunk of samples covering [`startSeconds`, `endSeconds`]
    /// of the recording's timeline. Writes the slice to a temp WAV and
    /// sends the path to the daemon. Returns nothing — appends to
    /// `intervals` for the live transcriber to pick up via
    /// `applySpeakerLabels(_:)`.
    func process(samples: [Float], startSeconds: Double, endSeconds: Double, sampleRate: Double = 16_000) async {
        diarLog.log("process called: samples=\(samples.count, privacy: .public) start=\(startSeconds, privacy: .public) end=\(endSeconds, privacy: .public) isReady=\(self.isReady, privacy: .public)")
        guard isReady, !samples.isEmpty else {
            diarLog.log("process SKIPPED isReady=\(self.isReady, privacy: .public) samplesEmpty=\(samples.isEmpty, privacy: .public)")
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mila-live-diar-\(UUID().uuidString).wav")
        do {
            try writeMono16WAV(samples: samples, sampleRate: sampleRate, to: tempURL)
        } catch {
            lastError = "Could not write live diar chunk: \(error.localizedDescription)"
            return
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let payload: [String: Any] = ["cmd": "embed", "wav": tempURL.path]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let line = String(data: data, encoding: .utf8) else { return }
        let sendStart = Date()
        diarLog.log("sending embed cmd to daemon, wav=\(tempURL.path, privacy: .public)")
        let response = await sendCommand("\(line)\n")
        let elapsed = Date().timeIntervalSince(sendStart)
        diarLog.log("daemon response after \(elapsed, privacy: .public)s: embedding=\(response.embedding?.count ?? 0, privacy: .public) error=\(response.error ?? "(none)", privacy: .public)")
        guard let embedding = response.embedding, !embedding.isEmpty else {
            if let err = response.error { lastError = "Diar daemon: \(err)" }
            return
        }
        let speakerID = assign(embedding: embedding, utteranceDuration: endSeconds - startSeconds)
        intervals.append((start: startSeconds, end: endSeconds, speaker: speakerID))
        diarLog.log("interval added: \(startSeconds, privacy: .public)..\(endSeconds, privacy: .public) → \(speakerID, privacy: .public) (poolSize=\(self.pool.count, privacy: .public) totalIntervals=\(self.intervals.count, privacy: .public))")
    }

    /// Match a new embedding against the pool by cosine similarity, using a
    /// two-tier (hysteresis) policy to curb over-segmentation:
    ///
    ///   • `sim ≥ similarityThreshold` → confident match; fold the
    ///     embedding into that speaker's centroid (running mean).
    ///   • `createThreshold ≤ sim < similarityThreshold`, OR the utterance
    ///     is too short to trust as a new voice → attach to the closest
    ///     existing speaker WITHOUT updating its centroid (a marginal match
    ///     shouldn't be allowed to drift the representation).
    ///   • `sim < createThreshold` (or the pool is empty) → mint a new
    ///     speaker.
    ///
    /// Why: wespeaker cosine sim for the SAME speaker on 1-5s VAD chunks
    /// routinely dips to ~0.45-0.55, so a single hard threshold minted a
    /// fresh `SPEAKER_NN` for a big fraction of one person's sentences
    /// (observed: 7+ speakers for a single-narrator video). Requiring a
    /// clearly-dissimilar embedding — or a long-enough utterance — before
    /// creating a speaker keeps the live pool from exploding. The offline
    /// pass at stop still does the authoritative global clustering.
    func assign(embedding: [Float], utteranceDuration: Double = 2.0) -> String {
        var best: (idx: Int, sim: Double)?
        for (idx, profile) in pool.enumerated() {
            // An entry with no centroid has nothing to compare against, so
            // it cannot be anyone's best match. `cosineSimilarity` already
            // returns 0 for it, which keeps it out of the confident-match
            // branch — but not out of the borderline/short-utterance
            // *attach* branch below, which takes the best entry whatever its
            // similarity. Without this skip, a seeded entry emptied by
            // `forgetSeededProfiles` could still capture utterances into a
            // speaker whose voice the user just deleted. Unreachable
            // otherwise: `process` refuses an empty embedding, so nothing
            // else ever puts an empty centroid in the pool.
            guard !profile.centroid.isEmpty else { continue }
            let sim = cosineSimilarity(embedding, profile.centroid)
            if best == nil || sim > best!.sim {
                best = (idx, sim)
            }
        }
        let bestSim = best?.sim ?? -1.0
        let bestId = best.map { pool[$0.idx].id ?? "(a saved voice)" } ?? "(none)"
        // Floor for minting a new speaker — kept a notch below the match
        // threshold so borderline utterances attach rather than fork.
        // Clamped so a low user-set threshold can't drive it negative.
        let createThreshold = max(0.40, similarityThreshold - 0.15)
        // Short chunks give noisy embeddings; don't let them mint a new
        // speaker when we already have a pool to attach to.
        let longEnoughForNewSpeaker = utteranceDuration >= 1.0
        diarLog.log("assign: poolSize=\(self.pool.count, privacy: .public) bestMatch=\(bestId, privacy: .public) bestSim=\(bestSim, privacy: .public) threshold=\(self.similarityThreshold, privacy: .public) createThreshold=\(createThreshold, privacy: .public) dur=\(utteranceDuration, privacy: .public)")
        // A confident match must agree in *dimension* as well as in angle.
        // `cosineSimilarity` returns 0 on a count mismatch, so while the
        // threshold is positive a differently-sized centroid can never clear
        // it — but `similarityThreshold` is a plain `var` with no invariant
        // of its own (Settings clamps its slider to 0.5...0.95; nothing binds
        // a direct caller), and at a non-positive threshold that 0 would pass
        // and the fold below would index `embedding` out of bounds. The
        // mismatch itself is real, not hypothetical: `seedPool` takes
        // centroids straight off disk, so a profile written by a different
        // embedding model arrives at whatever length it was stored at.
        // Checking here keeps the fold's memory safety local instead of
        // resting on a distant clamp, and enforces exactly the outcome the
        // threshold was assumed to produce — such an entry is not a
        // confident match, so it falls through to attach-or-mint below.
        if let chosen = best,
           chosen.sim >= similarityThreshold,
           pool[chosen.idx].centroid.count == embedding.count {
            // Confident match → fold into the matching centroid (running
            // mean). The guard above makes `centroid.count` safe to index
            // `embedding` with.
            let n = pool[chosen.idx].sampleCount
            var centroid = pool[chosen.idx].centroid
            for i in 0..<centroid.count {
                centroid[i] = (centroid[i] * Float(n) + embedding[i]) / Float(n + 1)
            }
            pool[chosen.idx].centroid = centroid
            pool[chosen.idx].sampleCount = n + 1
            // The same fold over this recording's observations alone — the
            // pair that gets persisted. A seeded entry starts empty, so its
            // first match takes the embedding directly rather than averaging
            // into nothing. A non-empty `observedCentroid` was itself built
            // from embeddings that passed the dimension check above, so it is
            // the same length as `embedding` and safe to index in step.
            let observedSoFar = pool[chosen.idx].observedCount
            if observedSoFar == 0 {
                pool[chosen.idx].observedCentroid = embedding
                pool[chosen.idx].observedCount = 1
            } else {
                var observed = pool[chosen.idx].observedCentroid
                for i in 0..<observed.count {
                    observed[i] = (observed[i] * Float(observedSoFar) + embedding[i])
                        / Float(observedSoFar + 1)
                }
                pool[chosen.idx].observedCentroid = observed
                pool[chosen.idx].observedCount = observedSoFar + 1
            }
            let id = heard(chosen.idx)
            if observedSoFar == 0 { updateRecognisedNames() }
            return id
        }
        // Borderline, or too short to trust as a new voice → attach to the
        // closest existing speaker (leave its centroid untouched).
        if let chosen = best, chosen.sim >= createThreshold || !longEnoughForNewSpeaker {
            return heard(chosen.idx)
        }
        // A speaker minted during this recording has no seeded weight, so
        // the matching pair and the persisted pair are the same thing.
        pool.append(SpeakerProfile(id: nil,
                                   centroid: embedding,
                                   sampleCount: 1,
                                   observedCentroid: embedding,
                                   observedCount: 1,
                                   profileName: nil))
        return heard(pool.count - 1)
    }

    // MARK: - Daemon I/O

    /// The daemon's stdin, with SIGPIPE turned off on our write end.
    ///
    /// The daemon can be gone when we write to it: it dies at startup when
    /// the Python stack fails to import (1.9.7's bundle did, every launch), or
    /// crashes mid-recording before its stdout EOF reaches the main actor.
    /// `start()` keeps the pipe either way, and `stop()` writes `shutdown`
    /// into it. Writing to a pipe with no reader raises SIGPIPE, whose default
    /// action terminates Mila on the spot — no crash report, the window just
    /// disappears as the user presses Stop. With `F_SETNOSIGPIPE` the write
    /// fails with EPIPE instead, which `FileHandle.write(contentsOf:)` throws
    /// and both `stop()` and `sendCommand` already handle.
    ///
    /// Per-descriptor rather than `signal(SIGPIPE, SIG_IGN)`: an ignored
    /// signal is inherited across exec, and every child Mila spawns would get it.
    static func makeDaemonStdinPipe() -> Pipe {
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        return pipe
    }

    /// Test hook: adopt an already-launched process as the daemon, so a test
    /// can drive `stop()` against a daemon that has already exited without
    /// needing the bundled Python runtime `start()` requires.
    func adoptDaemonForTesting(_ process: Process, stdin: Pipe) {
        self.process = process
        self.stdinPipe = stdin
    }

    private func sendCommand(_ line: String) async -> EmbedResponse {
        guard let stdin = stdinPipe else {
            return .init(embedding: nil, error: "no daemon")
        }
        nextRequestID += 1
        let id = nextRequestID
        let wait = requestTimeout
        let limit = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait, clock: .suspending)
            guard !Task.isCancelled, let self, self.pending.contains(where: { $0.id == id }) else { return }
            self.abandonDaemon(reason: "no reply within the time limit")
        }
        defer { limit.cancel() }
        return await withCheckedContinuation { (cont: CheckedContinuation<EmbedResponse, Never>) in
            pending.append((id: id, continuation: cont))
            do {
                try stdin.fileHandleForWriting.write(contentsOf: Data(line.utf8))
            } catch {
                // The write failed (daemon likely died). The continuation
                // we just queued won't get a response from the daemon, so
                // resume it here and pop it. It must be the most recently
                // added entry since the queue is strictly FIFO.
                _ = pending.popLast()
                cont.resume(returning: .init(embedding: nil, error: error.localizedDescription))
            }
        }
    }

    private func waitForReady(timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            // The stdout reader sets isReady on the handshake line and
            // dispatches later lines to pending continuations.
            if isReady { return true }
            // Daemon died before the handshake (missing dep, bad models
            // path) or stop() ran mid-wait: bail now instead of spinning
            // the full 30s. Whatever error line the daemon printed on its
            // way down was captured into `lastError` by handleLine /
            // failPending, so start()'s `lastError ??` fallback preserves
            // the real diagnosis over the generic "did not become ready".
            guard let process, process.isRunning else { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isReady
    }

    /// Reads the daemon's stdout and handles it line by line, in order.
    ///
    /// The readability handler runs serially, off the main actor, and only
    /// feeds one stream that one main-actor task drains. It used to start a
    /// `Task` per chunk, and separate tasks have no order: on macOS 14 a reply
    /// split over two chunks could be put together backwards, and EOF could
    /// overtake the last reply (#464).
    ///
    /// The handler and the task keep `handle` alive until EOF or `stop()`,
    /// whichever comes first.
    private func startStdoutReader() {
        guard let handle = stdoutHandle else { return }
        let (chunks, feed) = AsyncStream.makeStream(of: Data.self)
        handle.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                // EOF — daemon exited. The task still gets every chunk
                // yielded before this.
                fh.readabilityHandler = nil
                feed.finish()
                return
            }
            feed.yield(data)
        }
        stdoutTask = Task { @MainActor [weak self] in
            var splitter = DaemonLineSplitter()
            for await chunk in chunks {
                // Identity gate: chunks read just before stop() detached the
                // handler can be delivered AFTER a new daemon is up. They must
                // not be matched against the new daemon's pending queue.
                guard let self, self.stdoutHandle === handle else { return }
                for line in splitter.append(chunk) { self.handleLine(line) }
            }
            // Same gate for EOF: it must not fail the NEW daemon's requests.
            guard let self, self.stdoutHandle === handle else { return }
            if let line = splitter.finish() { self.handleLine(line) }
            self.failPending(error: "daemon exited")
        }
    }

    private func handleLine(_ data: Data) {
        struct ReadyMsg: Decodable { let ready: Bool? }
        if let ready = try? JSONDecoder().decode(ReadyMsg.self, from: data), ready.ready == true {
            isReady = true
            // Now, not when `launchDaemon` notices: a line said in between
            // would get ahead of the ones that waited.
            endStart()
            return
        }
        guard !pending.isEmpty else {
            // Pre-ready line with no waiter. The daemon reports startup
            // failures as an {"error": ...} line right before exiting —
            // dropping it here left only the generic "did not become
            // ready" after a full timeout spin. Keep the real diagnosis.
            if let resp = try? JSONDecoder().decode(EmbedResponse.self, from: data),
               let error = resp.error {
                lastError = error
                diarLog.log("daemon pre-ready error: \(error, privacy: .public)")
            }
            return
        }
        let cont = pending.removeFirst().continuation
        if let resp = try? JSONDecoder().decode(EmbedResponse.self, from: data) {
            cont.resume(returning: resp)
        } else {
            cont.resume(returning: .init(embedding: nil, error: "could not parse daemon response"))
        }
    }

    private func failPending(error: String) {
        for request in pending {
            request.continuation.resume(returning: .init(embedding: nil, error: error))
        }
        pending.removeAll()
        isReady = false
        // Keep an earlier, more specific report (e.g. the daemon's own
        // {"error": ...} startup line) over this generic one.
        lastError = lastError ?? error
    }

    /// Logs the daemon's stderr. A handler, not a loop on `availableData`: the
    /// loop held a cooperative-pool thread for the whole recording (#464). It
    /// has to keep reading for as long as the daemon runs, because a full pipe
    /// (~64 KB) blocks the daemon on its next write.
    private func startStderrReader() {
        stderrHandle?.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                // EOF — a handler left in place would keep firing.
                fh.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                // Route stderr through os.Logger so we can read
                // Python progress + tracebacks via `log show`.
                // The daemon's `print(..., file=sys.stderr,
                // flush=True)` lines arrive here, including the
                // "live-diar: embed error" traceback we'd
                // otherwise miss on silent failures.
                let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    diarLog.log("daemon stderr: \(stripped, privacy: .public)")
                }
            }
        }
    }

    // MARK: - WAV writing

    private func writeMono16WAV(samples: [Float], sampleRate: Double, to url: URL) throws {
        // Minimal 32-bit float WAV writer — matches the format RecordingSession
        // uses so the daemon's soundfile.read returns the same float32 floats
        // Mila already has in memory.
        let bitsPerSample: UInt16 = 32
        let channels: UInt16 = 1
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataBytes = UInt32(samples.count * 4)
        var data = Data()
        data.append("RIFF".data(using: .ascii)!)
        data.append(UInt32(36 + dataBytes).littleEndianData)
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        data.append(UInt32(16).littleEndianData)              // fmt chunk size
        data.append(UInt16(3).littleEndianData)               // 3 = IEEE float
        data.append(channels.littleEndianData)
        data.append(UInt32(sampleRate).littleEndianData)
        data.append(byteRate.littleEndianData)
        data.append(blockAlign.littleEndianData)
        data.append(bitsPerSample.littleEndianData)
        data.append("data".data(using: .ascii)!)
        data.append(dataBytes.littleEndianData)
        let byteCount = samples.count * MemoryLayout<Float>.size
        samples.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                data.append(base.assumingMemoryBound(to: UInt8.self), count: byteCount)
            }
        }
        try data.write(to: url)
    }

    // MARK: - Daemon script

    private static let daemonScript = """
import json, sys, os, types, traceback
import numpy as np

# Same speechbrain lazy-module patch as the batch diarizer — pyannote 3.x
# triggers speechbrain stack inspection which tries to import optional
# packages and crashes if they're missing.
try:
    import speechbrain.utils.importutils as _sbiu
    _orig_ensure = _sbiu.LazyModule.ensure_module
    def _safe_ensure(self, *a, **kw):
        try:
            return _orig_ensure(self, *a, **kw)
        except ImportError:
            self.lazy_module = types.ModuleType(self.target)
            return self.lazy_module
    _sbiu.LazyModule.ensure_module = _safe_ensure
except Exception:
    pass

import torch
_orig_torch_load = torch.load
def _patched_torch_load(*args, **kwargs):
    kwargs["weights_only"] = False
    return _orig_torch_load(*args, **kwargs)
torch.load = _patched_torch_load

import soundfile as sf
from pyannote.audio import Pipeline

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\\n")
    sys.stdout.flush()

def main():
    models_dir = sys.argv[1]
    config_path = os.path.join(models_dir, "config.yaml")
    import tempfile
    with open(config_path) as f:
        config_text = f.read().replace("__MODELS_DIR__", models_dir)
    tmp = tempfile.NamedTemporaryFile(mode="w", suffix=".yaml", delete=False)
    tmp.write(config_text); tmp.close()

    try:
        print("live-diar: loading pyannote pipeline", file=sys.stderr, flush=True)
        pipeline = Pipeline.from_pretrained(tmp.name)
        if torch.backends.mps.is_available():
            pipeline.to(torch.device("mps"))
            print("live-diar: using MPS", file=sys.stderr, flush=True)
        # `_embedding` is the Inference object pyannote uses internally
        # for speaker embeddings. Public API doesn't expose it directly
        # but the attribute is stable across 3.x releases.
        embedder = getattr(pipeline, "_embedding", None)
        if embedder is None:
            emit({"error": "pipeline._embedding not available"})
            return
    finally:
        os.unlink(tmp.name)

    emit({"ready": True})
    print("live-diar: ready", file=sys.stderr, flush=True)

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            cmd = json.loads(line)
        except Exception as e:
            emit({"error": "bad json: %s" % e})
            continue
        op = cmd.get("cmd")
        if op == "shutdown":
            break
        if op != "embed":
            emit({"error": "unknown cmd %s" % op})
            continue
        wav_path = cmd.get("wav", "")
        if not wav_path or not os.path.exists(wav_path):
            emit({"error": "wav not found"})
            continue
        try:
            samples, sr = sf.read(wav_path, dtype="float32")
            if samples.ndim > 1:
                samples = samples.mean(axis=1)
            # pyannote 3.x's `pipeline._embedding` is a
            # `PretrainedSpeakerEmbedding`, NOT an `Inference` wrapper —
            # so it takes a torch.Tensor of shape
            #   (batch_size, num_channels, num_samples)
            # directly. Passing a `{"waveform": ..., "sample_rate": ...}`
            # dict (the file-input shape for `Inference`) made pyannote
            # try `.to(device)` on the dict and crash with
            # "'dict' object has no attribute 'to'" — silently swallowing
            # every embed request.
            wave = torch.from_numpy(samples).unsqueeze(0).unsqueeze(0)
            emb = embedder(wave)
            arr = emb.detach().cpu().numpy().flatten() if hasattr(emb, "detach") else np.array(emb).flatten()
            emit({"embedding": arr.tolist()})
        except Exception as e:
            tb = traceback.format_exc()
            print("live-diar: embed error %s\\n%s" % (e, tb), file=sys.stderr, flush=True)
            emit({"error": str(e)})

main()
"""
}

/// Cuts the daemon's stdout into lines. Works on bytes, not text: a chunk can
/// end inside a multi-byte character, and the byte 0x0A never occurs in one.
struct DaemonLineSplitter {
    /// The start of a line whose newline has not arrived yet.
    private var partial = Data()

    /// The lines `chunk` completes, in order, without their newlines.
    mutating func append(_ chunk: Data) -> [Data] {
        partial.append(chunk)
        var lines: [Data] = []
        while let newline = partial.firstIndex(of: 0x0a) {
            lines.append(Data(partial[..<newline]))
            partial.removeSubrange(...newline)
        }
        return lines
    }

    /// Call at EOF: the last line, if the daemon exited without ending it.
    mutating func finish() -> Data? {
        defer { partial.removeAll() }
        return partial.isEmpty ? nil : partial
    }
}

/// Cosine similarity between two equal-length vectors. Returns 0 for
/// zero-length / mismatched inputs so the caller still gets a Double back
/// without having to guard.
func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var dot: Double = 0, normA: Double = 0, normB: Double = 0
    for i in 0..<a.count {
        dot += Double(a[i]) * Double(b[i])
        normA += Double(a[i]) * Double(a[i])
        normB += Double(b[i]) * Double(b[i])
    }
    let denom = (normA.squareRoot() * normB.squareRoot())
    return denom == 0 ? 0 : dot / denom
}

private extension UInt16 {
    var littleEndianData: Data {
        withUnsafeBytes(of: self.littleEndian) { Data($0) }
    }
}

private extension UInt32 {
    var littleEndianData: Data {
        withUnsafeBytes(of: self.littleEndian) { Data($0) }
    }
}
