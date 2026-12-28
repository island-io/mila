import Foundation
import AVFoundation
import Combine
import OSLog
import ScreenCaptureKit
import TranscriptionCore

private let recLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "RecordingSession")

/// Orchestrates microphone + system audio capture into a single mono 16kHz WAV file.
@MainActor
final class RecordingSession: ObservableObject {
    enum State { case idle, recording, paused, stopping }
    @Published private(set) var state: State = .idle

    /// The live readouts — elapsed clock and the two level meters — on their
    /// own `ObservableObject`, deliberately NOT `@Published` here.
    ///
    /// They change at audio-buffer cadence: `micLevel` per mic tap buffer
    /// (~12 Hz), `systemLevel` per ScreenCaptureKit buffer (up to ~50 Hz),
    /// `elapsed` at 5 Hz. When they were `@Published` on this object every
    /// one of those ticks re-published `RecordingSession` — and this object
    /// is a `@StateObject` on `MilaApp`, so each publish re-evaluated the
    /// App's `body` and re-diffed the whole scene: the window root view, the
    /// sidebar outline view, even the main menu. A `sample` of a recording
    /// put 81% of main-thread time inside that SwiftUI update, i.e. 60–75%
    /// CPU for the recording alone, on the remote backend with nothing local
    /// to transcribe (#280).
    ///
    /// Views that show the clock or a meter observe `meters` directly (it is
    /// injected as its own environment object). The passthroughs below keep
    /// the synchronous readers — the silence watchdog, `stopRecording`'s
    /// duration snapshot, the tests — working unchanged; reading them does
    /// not subscribe to anything.
    let meters = RecordingMeters()
    var elapsed: TimeInterval { meters.elapsed }
    var micLevel: Float { meters.micLevel }
    var systemLevel: Float { meters.systemLevel }

    let mic = MicrophoneRecorder()
    let system = SystemAudioRecorder()

    private(set) var source: RecordingSource = .microphone
    /// Mic frames captured by the most recent recording, snapshotted at
    /// `stop()` before the engine is torn down. 0 for a mic/meeting recording
    /// means the microphone produced nothing — read by the caller to surface
    /// an actionable message instead of a silent "failed" recording.
    private(set) var lastMicFrameCount: Int = 0
    /// True only for a UI-test session started via `startFakeForTesting`.
    /// Read by `stop()` so it doesn't snapshot a 0 mic-frame count (the fake
    /// session never starts the real mic) — otherwise `stopRecording` would
    /// trip its empty-mic `lastError` alert and pop a blocking modal over
    /// the UI test.
    private var isFakeForTesting = false
    /// Path of the WAV currently being written. `nil` while idle. The live
    /// streaming consumers (LiveSpeakerDiarizer) read partial frames out of
    /// this file while we're still appending to it — safe because
    /// `AVAudioFile` writes the WAV header on construction and frames are
    /// appended without rewriting earlier bytes.
    private(set) var fileURL: URL?
    private var audioFile: RecordingAudioWriter?
    private var startTime: Date?
    /// Wall-clock instant the current pause began. `nil` unless
    /// `state == .paused`. Used to accumulate `totalPaused` on resume so
    /// `elapsed` never counts paused time.
    private var pausedAt: Date?
    /// Total wall-clock time spent paused so far this session. Subtracted
    /// from the raw `now - startTime` so `elapsed` reflects only the audio
    /// that actually made it into the WAV (paused spans are dropped by the
    /// capture-gate in `consumeMic` / `consumeSystem`), keeping `elapsed`
    /// aligned with both the on-disk duration and the live segment
    /// timestamps.
    private var totalPaused: TimeInterval = 0
    /// Monotonic id for the current capture, bumped by `start()` /
    /// `startFakeForTesting()` and by nothing else — in particular NOT by
    /// `pause()` / `resume()`.
    ///
    /// Exists so a `$state` observer can tell "a brand-new recording began"
    /// from "the same recording came back from a pause" WITHOUT having to
    /// see every intermediate state. That distinction can't be made by
    /// remembering the previously-observed state: `@Published` drops values
    /// published while its `.values` async consumer has no outstanding
    /// demand, so a quick pause→resume (a double-tap on the Pause button, or
    /// a hotkey pressed twice) can surface to the observer as a bare second
    /// `.recording` with the `.paused` in between never delivered. Treating
    /// that as a new recording re-runs live-pipeline setup and
    /// `transcriber.start()` wipes `segments` / `fullText` — the whole
    /// transcript the user has been reading.
    private(set) var captureEpoch: Int = 0
    /// Watches the mic leg for a dead microphone — exact digital silence, the
    /// closed-MacBook-lid signature (#451). Per buffer, so it is plain state,
    /// not `@Published`: only its verdict flipping reaches `meters`.
    private var micSilenceWatch = DigitalSilenceWatch()
    /// The MacBook lid state, read once when the microphone goes silent.
    /// A seam so tests don't depend on the machine they run on.
    var lidClosedProvider: () -> Bool? = LidState.isClosed
    // MARK: Saving the audio

    /// Called at most once per recording when it can't usefully go on: writes
    /// have failed for `failureStopSeconds` of audio, or the disk is nearly
    /// full. The owner stops the recording the normal way.
    var onMustStop: ((RecordingProblemCause) -> Void)?
    /// Free bytes on the volume holding a folder; a seam for tests.
    var freeSpaceReader: @Sendable (URL) -> Int64? = { DiskSpace.availableBytes(at: $0) }
    /// Why the most recent recording wasn't all saved, snapshotted at
    /// `stop()`; nil when it was.
    private(set) var lastProblem: RecordingProblemCause?
    /// Seconds of audio the most recent recording got onto disk.
    private(set) var lastSavedSeconds: TimeInterval = 0
    /// The last diagnosis in flight, so tests can wait for it.
    private(set) var problemTask: Task<Void, Never>?
    private static let failureStopSeconds: TimeInterval = 5
    private static let spaceCheckInterval: Duration = .seconds(30)
    /// Audio lost to failed writes since the last one that succeeded.
    private var failedSeconds: TimeInterval = 0
    private var savedSeconds: TimeInterval = 0
    private var failureCause: RecordingProblemCause = .unknown
    /// Why audio was lost earlier in this recording, when writes failed and
    /// then worked again.
    private var recoveredCause: RecordingProblemCause?
    private var isLowOnSpace = false
    /// Why this recording was asked to stop, once it has been.
    private var stopCause: RecordingProblemCause?
    private var spaceTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var micTask: Task<Void, Never>?
    private var systemTask: Task<Void, Never>?

    /// Jitter buffer for system audio in meeting mode. The mic is the
    /// master clock (it delivers continuously at 16kHz); each mic chunk in
    /// `consumeMic` pulls an equal span of system audio out of here and
    /// mixes the two. ScreenCaptureKit only delivers system buffers while
    /// sound is actually playing, so this drains to empty during quiet
    /// stretches — the mix just falls back to mic-only for that span, which
    /// is why the live feed never starves the way the old mic/system
    /// pairing did.
    private var pendingSystem: [Float] = []
    /// Cap on the system jitter buffer (~30s @ 16kHz). Generous so normal SCK
    /// bursts / clock skew just *delay* app audio (the mic clock catches back
    /// up) instead of losing it; only a genuinely stuck mic clock reaches the
    /// cap, and `consumeSystem` logs when it trims so the loss isn't silent.
    private let maxPendingSystem = Int(WhisperAudioFormat.sampleRate) * 30
    /// Count of overflow flushes this recording — used to throttle the
    /// overflow log line (a stall arrives as thousands of ~320-sample SCK
    /// buffers; logging each one buried a diagnostic bundle in ~3k
    /// identical lines).
    private var overflowFlushesSinceStart = 0
    private let writeQueue = DispatchQueue(label: "io.island.mila.recording-write")

    /// Fired with each post-mix sample chunk so the live transcriber
    /// (and any other realtime consumer) can stream during recording.
    /// We deliberately don't also retain a full-recording PCM buffer
    /// here — `LiveTranscriber` keeps its own rolling window, and the
    /// authoritative on-disk copy is the WAV we write per-chunk via
    /// `writer`. (Earlier versions kept a duplicate `liveSamples`
    /// array that was never read; removed in PR #20 after Bugbot
    /// flagged the second full-length in-memory copy.)
    var onLiveSamples: ((ArraySlice<Float>) -> Void)?

    func refreshSystemAudioApps() async {
        await system.refreshShareableContent()
    }

    func selectApp(_ app: SCRunningApplication?) {
        system.selectedApp = app
    }

    /// Thrown when `start`'s caller-supplied `isStillValid` predicate turns
    /// false during the async bring-up (e.g. a per-app prompt was revoked or
    /// superseded while the permission or engine handshake was in flight).
    /// The partial session has already been torn down by the time this
    /// reaches the caller, so it is not a user-visible failure.
    struct StartCancelled: Error {}
    private var startInFlight = false

    /// Start capture. `isStillValid` is re-checked after every await that can
    /// span a user decision (mic permission, mic engine start, system-audio
    /// start) and immediately before `.recording` is published; when it
    /// returns false the partial session is torn down through the existing
    /// failure teardown and `StartCancelled` is thrown, so no recording is
    /// published for a superseded prompt. Manual callers keep the default
    /// always-true predicate and observe identical behavior.
    ///
    /// `cancellation` is handed to each capture leg's bring-up, which throws
    /// `CaptureStartCancellation.Cancelled` rather than open capture once it
    /// is tripped; the partial-bring-up teardown below then runs as for any
    /// other failure (#328). Both arguments are defaulted, so a manual start
    /// that passes neither behaves exactly as it did before.
    func start(source: RecordingSource, outputURL: URL,
               isStillValid: () -> Bool = { true },
               cancellation: CaptureStartCancellation? = nil) async throws {
        guard state == .idle else { return }
        guard !startInFlight, isStillValid() else { throw StartCancelled() }
        startInFlight = true
        defer { startInFlight = false }
        // Refuse before anything is opened: a recording that can't be saved
        // must not look like one that is.
        let freeBytes = await readFreeBytes(for: outputURL)
        guard isStillValid() else { throw StartCancelled() }
        if let freeBytes, freeBytes < DiskSpace.minimumBytes {
            recLog.error("start refused — only \(freeBytes, privacy: .public) bytes free")
            throw NotEnoughSpaceToRecord()
        }
        guard state == .idle else { return }
        resetSaveState()
        let fileAlreadyExisted = FileManager.default.fileExists(atPath: outputURL.path)
        var partialOutput: URL?
        self.source = source
        self.fileURL = outputURL
        self.writesSinceStart = 0
        self.systemBuffersSinceStart = 0
        self.overflowFlushesSinceStart = 0
        self.isFakeForTesting = false
        // Never inherit a stale system-audio tail from the previous
        // recording: a `consumeSystem` call that was already dequeued when
        // the last stop() ran its flush can append to `pendingSystem`
        // after the flush, and stop() doesn't clear the buffer.
        pendingSystem.removeAll(keepingCapacity: false)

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
            self.audioFile = try AVAudioFile(forWriting: outputURL, settings: settings,
                                             commonFormat: .pcmFormatFloat32, interleaved: false)
            if !fileAlreadyExisted { partialOutput = outputURL }

            if source == .microphone || source == .meeting {
                _ = await mic.requestAccess()
                if !isStillValid() {
                    throw StartCancelled()
                }
                try await mic.start(cancellation: cancellation)
                if !isStillValid() {
                    throw StartCancelled()
                }
                micTask = Task { [weak self] in
                    guard let self else { return }
                    for await buf in self.mic.audioStream {
                        await self.consumeMic(buf)
                    }
                }
            }

            if source == .systemAudio || source == .meeting {
                try await system.start(cancellation: cancellation)
                if !isStillValid() {
                    throw StartCancelled()
                }
                systemTask = Task { [weak self] in
                    guard let self else { return }
                    for await buf in self.system.audioStream {
                        await self.consumeSystem(buf)
                    }
                }
            }
        } catch {
            // A partial bring-up must not leak. Without this teardown, a
            // meeting-mode start whose system leg throws (typically Screen
            // Recording permission denied) left the mic engine hot and the
            // WAV file open, appending mic audio indefinitely — and since
            // `state` is still .idle, `cancelAll()` refused to clean it up.
            // `AVAudioFile(forWriting: outputURL, …)` is inside this `do`, so
            // the failure being reported can be "couldn't create the recording
            // file" — and `outputURL` is `freshAudioURL`, a title-derived name
            // inside the user's chosen recordings folder, both of which Cocoa
            // quotes in `localizedDescription`. The far more common failure
            // here (Screen Recording permission denied) is fully described by
            // the source + domain + code, which stay public. (Issue #213.)
            await teardownPartialStart(removing: partialOutput)
            if error is StartCancelled { throw error }
            let ns = error as NSError
            if error is CaptureStartCancellation.Cancelled {
                // Deliberate (sleep / lock during Starting…, #328), not a
                // bring-up failure — keep it out of the error-level lines a
                // diagnostic report is triaged by.
                recLog.log("start(\(source.rawValue, privacy: .public)) cancelled before capture opened — tearing down partial session")
                throw error
            }
            recLog.error("""
                start(\(source.rawValue, privacy: .public)) failed mid-bring-up \
                — tearing down partial session \
                [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)]: \
                \(error.localizedDescription, privacy: .private)
                """)
            throw error
        }

        // Final validity gate before this attempt publishes `.recording`. The
        // per-leg checks above already cover the awaited bring-up; this closes
        // the window between the last one and the state flip, so a consent
        // revocation that landed after the final leg still tears the partial
        // session down instead of being announced as a live recording.
        if !isStillValid() {
            await teardownPartialStart(removing: partialOutput)
            throw StartCancelled()
        }

        startTime = Date()
        pausedAt = nil
        totalPaused = 0
        resetMicSilence()
        captureEpoch += 1
        state = .recording
        startElapsedTimer()
        applyFreeBytes(freeBytes)
        startSpaceWatch()
    }

    /// Tear down whatever a failed or cancelled `start` had already brought
    /// up. Shared by the error path and the `isStillValid` cancellation path:
    /// cancels the consumer tasks, stops both engines, and drops the
    /// WAV created for the failed attempt. The session is still idle, so its
    /// consumers have never written audio to this file.
    private func teardownPartialStart(removing partialOutput: URL?) async {
        micTask?.cancel(); micTask = nil
        systemTask?.cancel(); systemTask = nil
        await mic.stop()
        await system.stop()
        audioFile = nil
        fileURL = nil
        pendingSystem.removeAll(keepingCapacity: false)
        if let partialOutput { try? FileManager.default.removeItem(at: partialOutput) }
    }

    /// Drives the `elapsed` clock while a session is active. Kept running
    /// across pauses (`state == .paused`) but only advances the published
    /// value while `.recording`, so a pause freezes the timer instead of
    /// letting it jump forward by the paused span on resume.
    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while let self, self.state == .recording || self.state == .paused {
                if self.state == .recording, let start = self.startTime {
                    self.meters.elapsed = Self.elapsed(now: Date(), startTime: start,
                                                       totalPaused: self.totalPaused)
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Pure elapsed-time computation: raw wall clock since `startTime`
    /// minus the time already spent paused. Factored out so the
    /// pause-accounting math is unit-testable without an audio engine.
    static func elapsed(now: Date, startTime: Date, totalPaused: TimeInterval) -> TimeInterval {
        max(0, now.timeIntervalSince(startTime) - totalPaused)
    }

    /// Suspend capture without tearing down the engine. While paused,
    /// `consumeMic` / `consumeSystem` drop every incoming buffer, so nothing
    /// is written to the WAV or forwarded to the live transcriber — the
    /// paused span is genuinely absent from the recording.
    ///
    /// The mic / system-audio engines keep RUNNING (we just discard their
    /// output) rather than stopping. Two reasons:
    ///
    ///  1. It avoids a fresh-engine-per-resume bring-up, which is the
    ///     fragile part of capture (see `MicrophoneRecorder`'s notes on
    ///     CoreAudio stalling for seconds on a wireless mic profile switch).
    ///  2. It keeps `MicrophoneRecorder`'s stall watchdog honest. That
    ///     watchdog rebuilds the engine when `MicFrameStats.frames` stops
    ///     growing — but that counter is incremented **inside the audio tap**,
    ///     upstream of the paused gate below, so it keeps advancing for the
    ///     whole pause and the watchdog never sees a flatline. Stopping the
    ///     engine here, or gating the tap instead of gating downstream, would
    ///     make a pause look exactly like a dead input device and hand the
    ///     watchdog a rebuild it must not perform.
    ///
    /// The watchdog is deliberately left ARMED across a pause: if the input
    /// device really does die while paused, we want it repaired before the
    /// user resumes, not four seconds after.
    func pause() async {
        guard state == .recording else { return }
        pausedAt = Date()
        // Flip the gate FIRST so nothing else lands in `pendingSystem` while
        // the flush below awaits.
        state = .paused
        // Meeting mode parks system audio here for the mic clock to consume.
        // Whatever is parked at the pause instant is audio the other side
        // already produced BEFORE the pause, so write it out (system-only, at
        // full scale — exactly what `stop()` does with the same tail) instead
        // of discarding it. Discarding is normally a sub-100ms loss, but the
        // buffer holds up to 30s when the mic clock is stalled (display
        // sleep/wake), and losing half a minute of the other side of a meeting
        // to a Pause tap is not a trade the user agreed to.
        await flushPendingSystemTail()
        // The meters are driven from `consumeMic` / `consumeSystem`, which
        // stop running now — without this they'd sit frozen at their last
        // pre-pause reading and read as "still listening".
        meters.micLevel = 0
        meters.systemLevel = 0
        // Nothing is listening to the microphone while paused, so nothing
        // can say it is still dead — and a run of zeros must not be counted
        // across the gap. A dead mic is noticed again 5 s after resuming.
        resetMicSilence(keepingTotal: true)
        recLog.log("pause: source=\(self.source.rawValue, privacy: .public) elapsed=\(self.elapsed, privacy: .public)")
    }

    /// Resume a paused session. Accumulates the just-finished pause into
    /// `totalPaused` so `elapsed` skips it, and clears any system audio that
    /// slipped in while paused before capture resumes.
    func resume() {
        guard state == .paused else { return }
        if let pausedAt {
            totalPaused += Date().timeIntervalSince(pausedAt)
        }
        pausedAt = nil
        // `consumeSystem` checks the state gate and then awaits before
        // appending, so a buffer that passed the gate just as `pause()` ran
        // can still land in the buffer afterwards. Anything sitting here now
        // is therefore either that straggler or a leftover the pause flush
        // raced — either way it predates the gap, and mixing it into the
        // post-resume audio would glue the two sides of the pause together
        // with the gap collapsed out. Drop it.
        pendingSystem.removeAll(keepingCapacity: false)
        state = .recording
        recLog.log("resume: source=\(self.source.rawValue, privacy: .public) totalPaused=\(self.totalPaused, privacy: .public)")
    }

    /// UI-test seam: flip state to .recording without spinning up
    /// AVAudioEngine. The caller (a launch-arg-driven injection task
    /// in `MilaApp.init`) is responsible for pushing samples into
    /// `onLiveSamples` to drive the rest of the pipeline. Avoids
    /// depending on a real microphone (or a CI-flaky virtual loopback
    /// like BlackHole) for the audio-capture E2E.
    ///
    /// Stop is the same as the real flow: caller invokes `stop()` and
    /// gets back the (possibly nil) outputURL.
    func startFakeForTesting(outputURL: URL) async {
        guard state == .idle else { return }
        self.source = .microphone
        self.fileURL = outputURL
        self.writesSinceStart = 0
        self.isFakeForTesting = true
        resetSaveState()
        // Skip AVAudioFile setup — the test injects samples directly
        // into onLiveSamples; nothing should be writing to disk.
        startTime = Date()
        pausedAt = nil
        totalPaused = 0
        resetMicSilence()
        captureEpoch += 1
        state = .recording
        startElapsedTimer()
        startSpaceWatch()
    }

    /// Test seam: give a fake session somewhere to write.
    func setWriterForTesting(_ writer: RecordingAudioWriter) {
        audioFile = writer
    }

    func stop() async -> URL? {
        guard state == .recording || state == .paused else { return fileURL }
        state = .stopping
        // Snapshot the mic frame count BEFORE teardown so the caller can tell
        // a genuinely-empty mic session apart from a normal one. A fake
        // UI-test session never started the real mic, so report a non-zero
        // sentinel to keep `stopRecording` from tripping its empty-mic alert.
        let micFrames = isFakeForTesting ? 1 : mic.capturedFrameCount
        lastMicFrameCount = micFrames
        await mic.stop()
        await system.stop()
        micTask?.cancel(); micTask = nil
        systemTask?.cancel(); systemTask = nil
        timerTask?.cancel(); timerTask = nil
        spaceTask?.cancel(); spaceTask = nil

        await flushPendingSystemTail()
        lastSavedSeconds = savedSeconds
        lastProblem = nil
        if failedSeconds > 0, let url = fileURL {
            lastProblem = await diagnose(url)
        } else {
            // The last write worked, so the drive is there after all.
            let cause = stopCause ?? recoveredCause
            lastProblem = cause == .driveUnavailable ? .unknown : cause
        }
        recLog.log("stop: source=\(self.source.rawValue, privacy: .public) micFrames=\(micFrames, privacy: .public) systemBuffers=\(self.systemBuffersSinceStart, privacy: .public) writes=\(self.writesSinceStart, privacy: .public)")
        if (source == .microphone || source == .meeting) && micFrames == 0 {
            recLog.error("recording stopped with 0 microphone frames (source=\(self.source.rawValue, privacy: .public)) — dead/muted input device, wrong input selected, or failed format conversion")
        }
        if micSilenceWatch.totalSilentSeconds > 0 {
            let silent = String(format: "%.1f", micSilenceWatch.totalSilentSeconds)
            recLog.log("stop: the microphone delivered \(silent, privacy: .public)s of exact digital silence")
        }
        // SCK delivers buffers even for silence, so a session with an app-audio
        // leg that saw none never received app audio at all. In meeting mode
        // `writes` is driven by the mic clock and looks normal regardless.
        if (source == .systemAudio || source == .meeting) && systemBuffersSinceStart == 0 && !isFakeForTesting {
            recLog.error("recording stopped with 0 system-audio buffers (source=\(self.source.rawValue, privacy: .public)) — the app-audio leg delivered nothing")
        }
        let url = fileURL
        audioFile = nil
        fileURL = nil
        startTime = nil
        pausedAt = nil
        totalPaused = 0
        meters.elapsed = 0
        resetMicSilence()
        resetSaveState()
        isFakeForTesting = false
        state = .idle
        return url
    }

    /// Tear down any active capture without trying to flush a final WAV.
    /// Used by the AppDelegate at terminate time so we hand the user's mic
    /// and screen-recording grants back to macOS instead of leaving them
    /// pinned by a half-running session.
    func cancelAll() async {
        guard state != .idle else { return }
        await mic.stop()
        await system.stop()
        micTask?.cancel(); micTask = nil
        systemTask?.cancel(); systemTask = nil
        timerTask?.cancel(); timerTask = nil
        spaceTask?.cancel(); spaceTask = nil
        audioFile = nil
        resetSaveState()
        fileURL = nil
        startTime = nil
        pausedAt = nil
        totalPaused = 0
        meters.elapsed = 0
        resetMicSilence()
        isFakeForTesting = false
        pendingSystem.removeAll(keepingCapacity: false)
        state = .idle
    }

    // MARK: - Audio that isn't being saved

    /// Warn when the disk is getting full and stop while there is still room
    /// to save. An unreadable value changes nothing.
    func checkFreeSpace() async {
        guard state == .recording || state == .paused, let url = fileURL else { return }
        let epoch = captureEpoch
        let free = await readFreeBytes(for: url)
        guard epoch == captureEpoch, state == .recording || state == .paused else { return }
        applyFreeBytes(free)
    }

    private func startSpaceWatch() {
        spaceTask?.cancel()
        spaceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.spaceCheckInterval)
                guard !Task.isCancelled else { return }
                await self?.checkFreeSpace()
            }
        }
    }

    private func applyFreeBytes(_ free: Int64?) {
        guard let free else { return }
        isLowOnSpace = free < DiskSpace.warningBytes
        updateWarning()
        if free < DiskSpace.minimumBytes { askToStop(.diskNearlyFull) }
    }

    private func readFreeBytes(for file: URL) async -> Int64? {
        let folder = file.deletingLastPathComponent()
        let read = freeSpaceReader
        return await Task.detached { read(folder) }.value
    }

    private func diagnose(_ file: URL) async -> RecordingProblemCause {
        let folder = file.deletingLastPathComponent()
        let read = freeSpaceReader
        return await Task.detached { RecordingProblemCause.diagnose(folder: folder, freeBytes: read) }.value
    }

    /// Publishes only when the warning changes: `write` runs per audio buffer.
    private func updateWarning() {
        let warning: RecordingWarning? = failedSeconds > 0 ? .writeFailing(failureCause)
            : isLowOnSpace ? .lowSpace : nil
        if meters.recordingWarning != warning { meters.recordingWarning = warning }
    }

    private func askToStop(_ cause: RecordingProblemCause) {
        guard stopCause == nil, state == .recording || state == .paused else { return }
        stopCause = cause
        recLog.error("asking to stop the recording: \(String(describing: cause), privacy: .public)")
        onMustStop?(cause)
    }

    private func noteWrite(succeeded: Bool, seconds: TimeInterval) {
        guard !succeeded else {
            savedSeconds += seconds
            guard failedSeconds > 0 else { return }
            recoveredCause = failureCause
            failedSeconds = 0
            failureCause = .unknown
            updateWarning()
            return
        }
        let isFirst = failedSeconds == 0
        let before = failedSeconds
        // One large buffer (the system-audio backlog) is one failure, not
        // thirty seconds of them.
        failedSeconds += min(seconds, 1)
        updateWarning()
        let limitReached = before < Self.failureStopSeconds && failedSeconds >= Self.failureStopSeconds
        guard isFirst || limitReached, let url = fileURL else { return }
        let epoch = captureEpoch
        problemTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let cause = await self.diagnose(url)
            guard epoch == self.captureEpoch else { return }
            if self.failedSeconds > 0 {
                self.failureCause = cause
                self.updateWarning()
            }
            if limitReached { self.askToStop(cause) }
        }
    }

    private func resetSaveState() {
        failedSeconds = 0
        savedSeconds = 0
        failureCause = .unknown
        recoveredCause = nil
        isLowOnSpace = false
        stopCause = nil
        if meters.recordingWarning != nil { meters.recordingWarning = nil }
    }

    // MARK: - Dead microphone (#451)

    /// Feed one mic buffer to the silence watch, and publish only when its
    /// verdict flips — at most twice per silent stretch, never per buffer, so
    /// the leaf views that observe `meters` for it don't add churn of their
    /// own and the session itself never publishes from here.
    private func checkMicSilence(_ samples: [Float], sampleRate: Double) {
        let silent = micSilenceWatch.observe(samples, sampleRate: sampleRate)
        guard silent != (meters.silentMicrophone != nil) else { return }
        if silent {
            let warning = SilentMicrophoneWarning.diagnose(device: mic.currentInputDevice,
                                                          lidClosed: lidClosedProvider(),
                                                          source: source)
            meters.silentMicrophone = warning
            let seconds = String(format: "%.1f", micSilenceWatch.silentRunSeconds)
            recLog.error("""
                microphone has delivered exact digital silence for \(seconds, privacy: .public)s \
                (source=\(self.source.rawValue, privacy: .public) \
                cause=\(warning.logLabel, privacy: .public)) — showing the silent-microphone warning
                """)
        } else {
            meters.silentMicrophone = nil
            recLog.log("microphone signal is back after digital silence — clearing the warning")
        }
    }

    /// Forget any silent stretch and take the warning down. Assigns only when
    /// a warning is up, so the common case publishes nothing.
    private func resetMicSilence(keepingTotal: Bool = false) {
        micSilenceWatch.reset(keepingTotal: keepingTotal)
        if meters.silentMicrophone != nil { meters.silentMicrophone = nil }
    }

    // MARK: - Mixing

    /// Internal rather than private so `RecordingSessionMetersTests` can push
    /// buffers through the REAL mic path of a fake session and count who
    /// publishes; nothing in the app calls it from outside this file.
    func consumeMic(_ buffer: AVAudioPCMBuffer) async {
        // Paused: discard the buffer entirely so nothing reaches the WAV or
        // the live transcriber. The engine keeps running; we just drop its
        // output until `resume()`.
        guard state == .recording else { return }
        let samples = AudioConvert.samples(from: buffer)
        // Assign directly instead of hopping through `MainActor.run`: the
        // whole class is already `@MainActor`, so the hop bought nothing and
        // cost a suspension point — one a `pause()` could land inside, which
        // would leave the meter lit at a live-looking level for the rest of
        // the pause with nothing still running to clear it.
        meters.micLevel = AudioMeter.level(from: buffer)
        // On the mic's own samples, before any mixing: in meeting mode the
        // app's audio would otherwise hide a dead microphone.
        checkMicSilence(samples, sampleRate: buffer.format.sampleRate)
        if source == .microphone {
            // Mic-only: the live feed and the saved file are both just the
            // mic, so drive the live transcriber here and write directly.
            if let onLive = onLiveSamples { onLive(samples[0..<samples.count]) }
            await write(samples)
            return
        }
        // Meeting mode: the mic is the master clock. Each mic chunk pulls an
        // equal span of system audio out of `pendingSystem` (silence where
        // the app wasn't playing) and mixes the two, then drives BOTH the
        // saved file and the live transcriber with the result. Driving the
        // mix off the mic's steady 16kHz cadence — rather than the old
        // min(pendingMic, pendingSystem) pairing — means the live feed can't
        // starve when the system leg goes quiet, and the app-audio side now
        // reaches the live pane instead of only the on-disk WAV.
        let mixed = mixWithBufferedSystem(mic: samples)
        if let onLive = onLiveSamples { onLive(mixed[0..<mixed.count]) }
        await write(mixed)
    }

    private func consumeSystem(_ buffer: AVAudioPCMBuffer) async {
        // Paused: drop system audio too (both the inline `.systemAudio`
        // write and the `.meeting` jitter-buffer append) so the paused span
        // is absent from the recording.
        guard state == .recording else { return }
        systemBuffersSinceStart += 1
        let samples = AudioConvert.samples(from: buffer)
        // Direct assignment for the same reason as `consumeMic` — see there.
        meters.systemLevel = AudioMeter.level(from: buffer)
        if source == .systemAudio {
            // No mic to clock against — system audio IS the recording.
            // write() drives the live feed for `.systemAudio`.
            await write(samples)
            return
        }
        // Meeting mode: park the system audio for the mic clock to consume
        // in `consumeMic`. Bound the backlog so a stalled mic clock can't grow
        // it without limit. The cap is generous (~30s), so an SCK burst at
        // session start or slow clock skew just delays app audio until the mic
        // clock catches up — it isn't dropped.
        pendingSystem.append(contentsOf: samples)
        if pendingSystem.count > maxPendingSystem {
            // Hitting the cap means the mic clock has stalled outright
            // (display sleep/wake, input device yanked) while
            // ScreenCaptureKit kept delivering. The old behavior discarded
            // the oldest span, which cost a real user ~58 seconds of the
            // other side of a meeting after a display wake (2,883
            // consecutive 320-sample drops in one diagnostic bundle). The
            // mic isn't producing anything during a stall, so nothing is
            // being written — flush the overflow straight to the WAV and
            // the live feed instead (system-only, full scale, exactly what
            // `flushPendingSystemTail` does at stop). When the mic clock
            // resumes, mixing continues from the ≤30s still buffered.
            let overflowCount = pendingSystem.count - maxPendingSystem
            let overflow = Array(pendingSystem.prefix(overflowCount))
            pendingSystem.removeFirst(overflowCount)
            overflowFlushesSinceStart += 1
            if overflowFlushesSinceStart == 1 || overflowFlushesSinceStart % 100 == 0 {
                recLog.error("system jitter buffer overflow #\(self.overflowFlushesSinceStart, privacy: .public) — mic clock stalled; flushing \(overflow.count, privacy: .public) samples to the WAV instead of dropping")
            }
            if let onLive = onLiveSamples { onLive(overflow[0..<overflow.count]) }
            await write(overflow)
        }
    }

    /// Mix one mic chunk with the head of the buffered system audio and
    /// consume the system samples used. Where both legs overlap they're
    /// averaged (×0.5, so a simultaneously-loud mic + app can't clip); where
    /// no system audio is buffered the mic is kept at FULL scale (never
    /// halved). Drives both the saved WAV and the live transcriber with the
    /// same result.
    private func mixWithBufferedSystem(mic: [Float]) -> [Float] {
        let n = mic.count
        let take = min(n, pendingSystem.count)
        var mixed = [Float](repeating: 0, count: n)
        for i in 0..<n {
            if i < take {
                // Both legs present → average so a simultaneous loud mic + app
                // can't clip past ±1.0.
                mixed[i] = (mic[i] + pendingSystem[i]) * 0.5
            } else {
                // No app audio buffered for this span → keep the mic at FULL
                // scale. Averaging here would silently halve the user's own
                // voice whenever the app is quiet, making a meeting capture
                // quieter than a plain voice memo of the same mic input.
                mixed[i] = mic[i]
            }
        }
        if take > 0 { pendingSystem.removeFirst(take) }
        return mixed
    }

    /// Flush any system audio still buffered when the mic clock stops
    /// (meeting mode only — `.microphone` / `.systemAudio` write inline, so
    /// `pendingSystem` is empty for them). The mic is already torn down by
    /// the time `stop()` calls this, so the trailing span is system-only and
    /// goes out at full scale (the same way mic-only spans are written full
    /// scale in `mixWithBufferedSystem`), so the last bit of app audio isn't
    /// lost.
    private func flushPendingSystemTail() async {
        guard !pendingSystem.isEmpty else { return }
        let tail = pendingSystem
        pendingSystem.removeAll(keepingCapacity: false)
        if let onLive = onLiveSamples { onLive(tail[0..<tail.count]) }
        await write(tail)
    }

    private(set) var writesSinceStart: Int = 0

    /// System-audio buffers consumed this session. Unlike `writesSinceStart`
    /// this tells whether the app-audio leg delivered anything in meeting
    /// mode too.
    private(set) var systemBuffersSinceStart: Int = 0

    private func write(_ samples: [Float]) async {
        guard let file = audioFile, !samples.isEmpty else { return }
        writesSinceStart += 1
        if writesSinceStart <= 3 || writesSinceStart % 50 == 0 {
            let hasOnLive = onLiveSamples != nil
            recLog.log("write #\(self.writesSinceStart) samples=\(samples.count) hasOnLiveCb=\(hasOnLive, privacy: .public)")
        }
        noteWrite(succeeded: save(samples, to: file),
                  seconds: Double(samples.count) / WhisperAudioFormat.sampleRate)
        // Live-transcription feed: `.microphone` and `.meeting` fire
        // `onLiveSamples` from `consumeMic` (the latter with the mic+system
        // mix, so app audio reaches the live pane). `.systemAudio` has no
        // mic clock, so it drives the live feed from here instead.
        if source == .systemAudio, let onLive = onLiveSamples {
            onLive(samples[0..<samples.count])
        }
    }

    private func save(_ samples: [Float], to file: RecordingAudioWriter) -> Bool {
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(samples.count)) else {
            recLog.error("audio file write error: no buffer for \(samples.count, privacy: .public) samples")
            return false
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                channel.update(from: src.baseAddress!, count: samples.count)
            }
        }
        do {
            try file.write(from: buffer)
            return true
        } catch {
            // The file being written lives in the recordings directory, which
            // is the folder the user chose in Settings → Storage, and Cocoa
            // quotes both the file and its containing folder in
            // `localizedDescription`. Domain + code stay public — a disk-full
            // versus a revoked-permission versus a vanished-volume write
            // failure is exactly what this line exists to tell apart, and
            // neither names a path. (Issue #213, CWE-532.)
            let ns = error as NSError
            recLog.error("""
                audio file write error \
                [\(ns.domain, privacy: .public) \(ns.code, privacy: .public)]: \
                \(error.localizedDescription, privacy: .private)
                """)
            return false
        }
    }
}

/// The high-frequency readouts of a `RecordingSession`: the elapsed clock and
/// the mic / system level meters.
///
/// A separate object so that the session itself only publishes on state
/// transitions. Anything that wants the live numbers observes THIS object —
/// and it should be a small leaf view (`RecordingElapsedLabel`,
/// `RecordingChip`), because whatever observes it re-renders at audio-buffer
/// cadence. Nothing at the `App` level may hold it as a `@StateObject`; see
/// `RecordingSession.meters` for the storm that caused.
///
/// Only `RecordingSession` writes these (`fileprivate(set)`): the values are
/// derived from its capture pipeline and its state machine, and letting a
/// view or controller poke them would decouple the meter from the audio it
/// claims to describe.
@MainActor
final class RecordingMeters: ObservableObject {
    @Published fileprivate(set) var elapsed: TimeInterval = 0
    @Published fileprivate(set) var micLevel: Float = 0
    @Published fileprivate(set) var systemLevel: Float = 0
    /// Set while the microphone has been sending exact digital silence for
    /// `DigitalSilenceWatch.defaultThresholdSeconds` or longer — almost
    /// always a MacBook with its lid closed (#451) — and nil otherwise.
    /// Unlike the levels it flips rarely, and `RecordingSession` assigns it
    /// only on a flip; it lives here rather than on the session because the
    /// session is an App-level `@StateObject` that must not publish while
    /// recording.
    @Published fileprivate(set) var silentMicrophone: SilentMicrophoneWarning?
    /// Set while audio isn't being saved, or the disk is nearly full.
    /// Assigned only on a change, like `silentMicrophone` and for the same
    /// reason.
    @Published fileprivate(set) var recordingWarning: RecordingWarning?
}
