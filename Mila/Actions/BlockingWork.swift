import Foundation

/// Somewhere to park a **blocking** wait that is not
/// `DispatchQueue.global()`.
///
/// ## Why this exists (issue #246)
///
/// Every subprocess we run — `LLMRunner.executeProcess`,
/// `ProcessGitCommandRunner.runSync`, and the `runGit` helper in
/// `ObsidianGitSyncerIntegrationTests` — used to hand three *blocking* work
/// items to `DispatchQueue.global()` per invocation: two pipe readers parked
/// in `FileHandle.availableData` until EOF, and one thread parked in
/// `Process.waitUntilExit()`. The caller then blocked a fourth pooled thread
/// waiting on the resulting `DispatchGroup`.
///
/// The global concurrent queues are **non-overcommit**: libdispatch will not
/// spin up a thread for a queued item just because the existing ones are
/// blocked in the kernel. It notices the stall on a delay and grows the pool
/// slowly, up to a hard cap on constrained threads. So the more of these waits
/// are in flight, the longer an item sits before it is *scheduled at all* —
/// which is exactly the "10-15s of dispatch latency on this CI image" that
/// several comments in this codebase already record as ordinary.
///
/// That latency is not a slow wait, it is a wait that has not started, and it
/// is unbounded in the bad case. It produced this signature on CI:
///
/// ```text
/// git checkout -b main did not exit within 60s and was killed
///   (stderr so far: Switched to a new branch 'main'
/// ```
///
/// `Switched to a new branch 'main'` is git's own success message. git ran,
/// succeeded, and wrote to a pipe we were reading — and 65s later the item
/// that was supposed to observe its exit still had not run. The two
/// `LLMSandboxDirectoryTests` timeouts in the same run have the same shape:
/// each overshot its bound by ~6s, which is precisely the SIGTERM + SIGKILL
/// grace, i.e. the exit observer never reported in even after the child was
/// killed.
///
/// A thread of our own cannot be starved and cannot starve anybody else, and
/// if it does leak (a grandchild holding a pipe open forever) it costs one
/// thread rather than one slot in a pool the whole process shares.
///
/// This is deliberately not a queue. A `DispatchQueue(label:)` would also
/// work — private serial queues target an *overcommit* root queue, so they
/// always get a thread — but that is a subtle property to rely on, and it is
/// invisible at the call site. `Thread` says what it means.
///
/// ## What bounds the thread count
///
/// The obvious objection to "a thread per blocking wait" is that it trades a
/// bounded pool that starves for unbounded native threads that do not. It is
/// worth being precise about why that is not what happens here.
///
/// A subprocess invocation costs **four** threads for its lifetime: two pipe
/// readers, one `waitUntilExit()` backstop, and the caller blocked inside
/// `executeProcess` / `runSync`. So the ceiling is four times the number of
/// concurrent CHILD PROCESSES — and every path that spawns one is already
/// bounded, upstream, by something that exists to bound *processes*, which is
/// the scarcer resource:
///
/// | caller | what bounds it | concurrent children |
/// |---|---|---|
/// | `RecordingSummarizer` backfill / regeneration | `maxConcurrent = 2`, with `backfillQueue` holding the rest — added so a 20-recording catch-up sweep does not fork 20 `claude -p` processes | 2 |
/// | `RecordingOrganizer` | one recording at a time | 1 |
/// | `LLMSettings.diagnose` (Settings → Test) | one Settings panel, user-driven | 1 |
/// | `ProcessGitCommandRunner` via `ObsidianGitSyncer` | an `actor`, and `sync` issues its commands sequentially | 1 |
/// | `SpeakerDiarizer.runPython` via `SubprocessRunner` | `diarize` runs on the serial transcription queue; `embedSpeakers` runs once per finished pass or user rename (`OfflineVoiceEmbedder`); health check and installs are user-driven from Settings | a few |
/// | `DiarizationBootstrap` pip installs + codesign via `SubprocessRunner` | one `inFlightBootstrap`, and its steps run sequentially | 1 |
/// | `ModelManager` CoreML `unzip` via `SubprocessRunner` | one per finished encoder download, user-driven | 1 |
/// | `DiagnosticReporter` `ditto` via `SubprocessRunner` | one "Send diagnostics" action, user-driven | 1 |
/// | `LocalBuildKeychain` `security` via `SubprocessRunner` | a lock, one call at a time; local builds only | 1 |
///
/// Even with every one of those in flight at once — a batch summary sweep
/// during a live meeting while an Obsidian sync runs, plus a diarization pass
/// and a bootstrap — that is ~10-12 children and under 50 threads, transient,
/// against a per-process limit in the hundreds.
///
/// Note this is the SAME bound as before. The old code created exactly the same
/// number of work items; the only difference is that they used to contend for a
/// capped shared pool, which is what starved. The change does not raise
/// concurrency, it moves where the concurrency lands.
///
/// The other kind of caller blocks on an audio DEVICE rather than a child:
/// `InputDeviceList` asks for the devices here, one reading at a time, and
/// `MicrophoneRecorder` and `InputLevelMonitor` run their `AVAudioEngine`
/// bring-up and teardown here (#436). Each one is started by a user action —
/// a Record click, a dictation press, a restart of the Settings → Recording level
/// meter (switching the input, reopening the pane, a recording ending) — or
/// by a recording's own recovery: a rebuild after a stall or a configuration
/// change, one at a time per recording and throttled. There is no fixed
/// count per recorder (a rebuild's teardown, a stop and an abandoned
/// bring-up can overlap), but each normally finishes in a moment, so only a
/// handful are alive. A device wedged on the HAL queue keeps every thread
/// that touched it for as long as it stays wedged, so while it does the
/// count grows with the user's retries and recordings — human-paced, so tens
/// at the very worst. On the cooperative pool the same retries cost one of
/// ~one-per-core threads each, and a handful of them stalled every async path
/// in the app.
///
/// **Do not add a cap here.** A limit on thread creation inside this type would
/// re-queue blocked work behind a bound — which is precisely the failure this
/// exists to remove. A new caller that can spawn subprocesses in a batch needs
/// a concurrency limit of its own, like `RecordingSummarizer.maxConcurrent`.
enum BlockingWork {

    /// Start `body` on a thread of its own, right now.
    ///
    /// `name` shows up in a sample / crash report, which is the whole reason
    /// to prefer this over `Thread.detachNewThread`: the point of the change
    /// is to make "who is blocked on what" legible, and an unnamed thread is
    /// not.
    ///
    /// `qualityOfService` is the thread's own: a dedicated thread does not
    /// inherit the priority of the task that is waiting for it, so work the
    /// user is actively waiting on (a microphone they just asked to start)
    /// says so here.
    static func onDedicatedThread(named name: String,
                                  qualityOfService: QualityOfService = .default,
                                  _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.qualityOfService = qualityOfService
        thread.start()
    }

    /// Run `body` on a thread of its own and await what it returns.
    ///
    /// The awaiting task is suspended on a continuation for the whole time
    /// `body` runs, so it holds no cooperative-pool thread: if `body` never
    /// returns, the cost is the one dedicated thread, and every other task in
    /// the process keeps running. That is the point for calls that can wedge
    /// on a device — `AVAudioEngine.stop()` on a Bluetooth headset stuck
    /// mid-profile-switch (#436) — where a `Task.detached` parked one of the
    /// pool's ~one-per-core threads per retry until async work everywhere in
    /// the app stalled.
    ///
    /// Not cancellation-responsive, on purpose: nothing can unblock a thread
    /// parked in the kernel. A caller that needs a bound races this against a
    /// deadline and abandons it; the abandoned wait is a suspended task, not a
    /// parked thread.
    static func run<T>(named name: String,
                       qualityOfService: QualityOfService = .default,
                       _ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            onDedicatedThread(named: name, qualityOfService: qualityOfService) {
                continuation.resume(returning: body())
            }
        }
    }

    /// `run(named:qualityOfService:_:)` for a `body` that throws; the error is
    /// rethrown to the awaiting task.
    static func run<T>(named name: String,
                       qualityOfService: QualityOfService = .default,
                       _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            onDedicatedThread(named: name, qualityOfService: qualityOfService) {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}
