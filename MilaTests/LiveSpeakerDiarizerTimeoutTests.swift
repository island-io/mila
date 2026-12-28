import XCTest
@testable import Mila

/// A speaker-detection daemon that is alive but stuck must not hold up the end
/// of a recording. Driven by shell scripts that speak the daemon's line
/// protocol, like `LiveSpeakerDiarizerDaemonOutputTests`.
@MainActor
final class LiveSpeakerDiarizerTimeoutTests: XCTestCase {

    private var diarizer: LiveSpeakerDiarizer!
    private var pidFile: URL!

    override func setUp() async throws {
        try await super.setUp()
        diarizer = LiveSpeakerDiarizer()
        pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("diar-pid-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        diarizer.stop()
        diarizer = nil
        try? FileManager.default.removeItem(at: pidFile)
        try await super.tearDown()
    }

    private func launch(_ script: String) async {
        await diarizer.launchDaemon(executableURL: URL(fileURLWithPath: "/bin/sh"),
                                    arguments: ["-c", script])
        XCTAssertTrue(diarizer.isReady, String(describing: diarizer.lastError))
    }

    /// Ignores the polite request to exit and never answers.
    private var stuckDaemon: String {
        """
        trap '' TERM
        echo $$ > '\(pidFile.path)'
        printf '{"ready":true}\\n'
        exec sleep 60
        """
    }

    private var healthyDaemon: String {
        """
        printf '{"ready":true}\\n'
        while IFS= read -r line; do
          case "$line" in *shutdown*) exit 0 ;; esac
          printf '{"embedding":[1,0,0]}\\n'
        done
        """
    }

    private func samples() -> [Float] { [Float](repeating: 0.1, count: 32_000) }

    private func submit(_ count: Int) {
        for i in 0..<count {
            diarizer.submit(samples: samples(), startSeconds: Double(i * 2), endSeconds: Double(i * 2 + 2))
        }
    }

    private func seconds(_ work: () async -> Void) async -> TimeInterval {
        let start = Date()
        await work()
        return Date().timeIntervalSince(start)
    }

    private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    func test_a_request_gives_up_after_the_limit_and_the_daemon_is_forced_to_exit() async throws {
        diarizer.requestTimeout = .milliseconds(300)
        diarizer.killDelay = .milliseconds(300)
        await launch(stuckDaemon)
        let pid = try XCTUnwrap(pid_t(try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))

        let elapsed = await seconds {
            await diarizer.process(samples: samples(), startSeconds: 0, endSeconds: 2)
        }

        XCTAssertLessThan(elapsed, 5)
        XCTAssertFalse(diarizer.isReady)
        XCTAssertTrue(diarizer.didTimeOut)
        let deadline = Date().addingTimeInterval(5)
        while isAlive(pid), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(isAlive(pid), "the daemon ignored SIGTERM and was not killed")
    }

    func test_ten_queued_utterances_cost_one_limit_not_ten() async {
        diarizer.requestTimeout = .milliseconds(500)
        await launch(stuckDaemon)
        submit(10)

        let elapsed = await seconds { await diarizer.awaitPending() }

        XCTAssertLessThan(elapsed, 2.5)
        XCTAssertEqual(diarizer.intervals.count, 0)
        XCTAssertTrue(diarizer.didTimeOut)
    }

    func test_the_wait_at_stop_is_limited_even_when_the_daemon_still_answers() async {
        diarizer.stopWaitLimit = .seconds(1)
        await launch("""
            printf '{"ready":true}\\n'
            while IFS= read -r line; do
              case "$line" in *shutdown*) exit 0 ;; esac
              sleep 0.3
              printf '{"embedding":[1,0,0]}\\n'
            done
            """)
        submit(20)

        let elapsed = await seconds { await diarizer.awaitPending() }

        XCTAssertLessThan(elapsed, 3, "20 replies at 0.3 s would take 6 s")
        XCTAssertGreaterThan(diarizer.intervals.count, 0, "labels already assigned are kept")
        XCTAssertLessThan(diarizer.intervals.count, 20)
        XCTAssertTrue(diarizer.didTimeOut)
    }

    func test_a_late_answer_changes_nothing_and_a_new_daemon_works() async throws {
        diarizer.requestTimeout = .milliseconds(300)
        diarizer.killDelay = .seconds(10)
        await launch("""
            trap '' TERM
            printf '{"ready":true}\\n'
            IFS= read -r line
            sleep 1
            printf '{"embedding":[0,1,0]}\\n'
            """)
        await diarizer.process(samples: samples(), startSeconds: 0, endSeconds: 2)

        diarizer.requestTimeout = .seconds(10)
        await launch(healthyDaemon)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(diarizer.intervals.count, 0, "the old daemon's reply was matched to something")

        await diarizer.process(samples: samples(), startSeconds: 2, endSeconds: 4)
        XCTAssertEqual(diarizer.intervals.map(\.speaker), ["SPEAKER_00"])
        XCTAssertTrue(diarizer.isReady)
    }

    func test_a_healthy_daemon_does_not_time_out_and_reset_forgets_a_timeout() async {
        await launch(healthyDaemon)
        submit(3)
        await diarizer.awaitPending()
        XCTAssertEqual(diarizer.intervals.count, 3)
        XCTAssertFalse(diarizer.didTimeOut)

        diarizer.stop()
        diarizer.requestTimeout = .milliseconds(200)
        await launch(stuckDaemon)
        await diarizer.process(samples: samples(), startSeconds: 0, endSeconds: 2)
        XCTAssertTrue(diarizer.didTimeOut)
        diarizer.reset()
        XCTAssertFalse(diarizer.didTimeOut, "the next recording starts clean")
    }

    /// The next recording can already be running when a daemon is given up on.
    /// Its audio so far is replayed at once, while the new daemon still loads.
    func test_what_is_skipped_until_the_replacement_is_ready_counts_as_missing() async {
        diarizer.requestTimeout = .milliseconds(200)
        await launch(stuckDaemon)
        await diarizer.process(samples: samples(), startSeconds: 0, endSeconds: 2)
        diarizer.reset()

        submit(1)
        await diarizer.awaitPending()
        XCTAssertTrue(diarizer.didTimeOut, "the opening of the next recording has no label")

        diarizer.reset()
        diarizer.requestTimeout = .seconds(10)
        await launch(healthyDaemon)
        diarizer.stop()
        submit(1)
        await diarizer.awaitPending()
        XCTAssertFalse(diarizer.didTimeOut, "an ordinary cold start is as before")
    }

    /// Only the recording right after a given-up daemon can lose its opening to
    /// the replacement, also when that replacement never becomes ready.
    func test_a_replacement_that_never_starts_does_not_mark_later_recordings() async {
        diarizer.requestTimeout = .milliseconds(200)
        await launch(stuckDaemon)
        await diarizer.process(samples: samples(), startSeconds: 0, endSeconds: 2)
        diarizer.reset()
        submit(1)
        await diarizer.awaitPending()
        XCTAssertTrue(diarizer.didTimeOut)
        diarizer.stop()

        diarizer.reset()
        submit(1)
        await diarizer.awaitPending()
        XCTAssertFalse(diarizer.didTimeOut)
    }

    /// The offline pass is skipped for three live speakers or fewer, which
    /// after a timeout would leave the missing labels missing.
    func test_after_a_timeout_the_offline_pass_runs_whatever_the_live_count() {
        for count in 0...3 {
            XCTAssertTrue(QuickActionsController.willFinalizeSpeakers(
                liveTranscriptIsAuthoritative: true, liveSpeakerCount: count,
                diarizationConfigured: true, liveDiarizerTimedOut: true))
            XCTAssertFalse(QuickActionsController.willFinalizeSpeakers(
                liveTranscriptIsAuthoritative: true, liveSpeakerCount: count,
                diarizationConfigured: true, liveDiarizerTimedOut: false))
        }
        XCTAssertFalse(QuickActionsController.willFinalizeSpeakers(
            liveTranscriptIsAuthoritative: true, liveSpeakerCount: 0,
            diarizationConfigured: false, liveDiarizerTimedOut: true))
        XCTAssertFalse(QuickActionsController.willFinalizeSpeakers(
            liveTranscriptIsAuthoritative: false, liveSpeakerCount: 0,
            diarizationConfigured: true, liveDiarizerTimedOut: true),
            "the batch pass diarizes this one")
    }

    /// The offline pass can hang on the same GPU, so after a timeout it gets a
    /// limit of its own. A normal pass keeps none.
    func test_after_a_timeout_the_offline_pass_has_a_limit() {
        XCTAssertNil(QuickActionsController.rediarizeTimeout(
            recordingSeconds: 7200, liveDiarizerTimedOut: false))
        XCTAssertEqual(QuickActionsController.rediarizeTimeout(
            recordingSeconds: 30, liveDiarizerTimedOut: true), 600)
        XCTAssertEqual(QuickActionsController.rediarizeTimeout(
            recordingSeconds: 7200, liveDiarizerTimedOut: true), 7200)
    }
}
