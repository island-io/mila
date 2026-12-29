import XCTest
@testable import Mila

/// `SubprocessRunner` replaces five hand-rolled `waitUntilExit()` sites that
/// parked cooperative-pool threads (#399).
final class SubprocessRunnerTests: XCTestCase {

    private let sh = URL(fileURLWithPath: "/bin/sh")

    func test_captures_large_stdout_and_stderr_without_deadlock() async throws {
        let r = try await SubprocessRunner.run(
            executable: sh,
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b 1>&2; exit 3"])
        XCTAssertEqual(r.stdout.count, 300_000)
        XCTAssertEqual(r.stderr.count, 300_000)
        XCTAssertEqual(r.exitCode, 3)
        XCTAssertFalse(r.timedOut)
    }

    func test_discarded_streams_do_not_block_a_chatty_child() async throws {
        let r = try await SubprocessRunner.run(
            executable: sh,
            arguments: ["-c", "head -c 500000 /dev/zero; head -c 500000 /dev/zero 1>&2"],
            stdout: .discard, stderr: .discard)
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertTrue(r.stdout.isEmpty)
    }

    // MARK: - Blocking

    func test_blocking_run_hands_over_stdin() {
        let r = SubprocessRunner.runBlocking(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                             stdin: Data("hello".utf8), timeout: 20)
        XCTAssertEqual(r?.stdout, Data("hello".utf8))
        XCTAssertEqual(r?.exitCode, 0)
    }

    func test_blocking_run_survives_a_child_that_ignores_stdin() {
        let r = SubprocessRunner.runBlocking(executable: sh, arguments: ["-c", "exit 4"],
                                             stdin: Data(repeating: 65, count: 4095), timeout: 20)
        XCTAssertEqual(r?.exitCode, 4)
    }

    /// Even one that ignores SIGTERM, which takes seconds to end.
    func test_blocking_run_returns_at_the_timeout() {
        let started = Date()
        let r = SubprocessRunner.runBlocking(
            executable: sh, arguments: ["-c", "trap '' TERM; while :; do sleep 1; done"], timeout: 0.5)
        XCTAssertNil(r)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.4)
    }

    func test_blocking_run_of_a_missing_program_is_nil() {
        XCTAssertNil(SubprocessRunner.runBlocking(executable: URL(fileURLWithPath: "/nonexistent"),
                                                  arguments: [], timeout: 20))
    }

    func test_timeout_terminates_the_child() async throws {
        let started = Date()
        let r = try await SubprocessRunner.run(executable: sh, arguments: ["-c", "sleep 30"], timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    /// A timeout reaches the processes the child started, not only the child:
    /// `sh -c "find | xargs codesign"` must not leave `xargs` re-signing
    /// dylibs after `sh` is gone. Pins that the runner signals the group.
    func test_timeout_also_kills_the_processes_the_child_started() async throws {
        let r = try await SubprocessRunner.run(
            executable: sh,
            arguments: ["-c", "sleep 30 & echo $!; wait"],
            timeout: 1)
        XCTAssertTrue(r.timedOut)
        let pidText = String(decoding: r.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText), "stdout: \(pidText)")
        // The orphan is reaped by launchd, not by us; give that a moment.
        let deadline = Date().addingTimeInterval(5)
        while kill(pid, 0) == 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotEqual(kill(pid, 0), 0, "the child's own child outlived the timeout")
    }

    func test_a_child_that_ignores_sigterm_is_killed() async throws {
        let started = Date()
        let r = try await SubprocessRunner.run(
            executable: sh,
            arguments: ["-c", "trap '' TERM; while :; do sleep 1; done"],
            timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 12)
    }

    func test_cancelling_the_task_throws_cancellation_promptly() async throws {
        let task = Task { try await SubprocessRunner.run(executable: sh, arguments: ["-c", "sleep 30"]) }
        try await Task.sleep(nanoseconds: 300_000_000)
        let cancelledAt = Date()
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else { return XCTFail("expected cancellation") }
        XCTAssertTrue(error is CancellationError, "\(error)")
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 10)
    }

    /// The child exits but leaves a process of its own holding the pipes, so
    /// the post-exit drain would wait its whole 30 s grace. A cancel in that
    /// window must end the wait and stop that process, not sit it out.
    /// (`sh` stays up for half a second so its process group is read while
    /// it is alive, as it is for any real child.)
    func test_cancel_during_the_post_exit_drain_is_prompt_and_stops_the_straggler() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("subprocess-straggler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let task = Task {
            try await SubprocessRunner.run(
                executable: sh,
                arguments: ["-c", "sleep 30 & echo $! > \"$0\"; sleep 0.5", pidFile.path])
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let cancelledAt = Date()
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else { return XCTFail("expected cancellation") }
        XCTAssertTrue(error is CancellationError, "\(error)")
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 10)

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText), "pid file: \(pidText)")
        // The straggler is reaped by launchd, not by us; give that a moment.
        let deadline = Date().addingTimeInterval(5)
        while kill(pid, 0) == 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotEqual(kill(pid, 0), 0, "the process holding the pipes outlived the cancel")
    }

    func test_launch_failure_is_reported() async {
        do {
            _ = try await SubprocessRunner.run(executable: URL(fileURLWithPath: "/nonexistent/tool"), arguments: [])
            XCTFail("expected a launch failure")
        } catch let failure as SubprocessRunner.Failure {
            guard case .launchFailed(let underlying) = failure else { return XCTFail("unexpected \(failure)") }
            // Callers that only read `localizedDescription` must get the
            // Cocoa reason, not "SubprocessRunner.Failure error 0".
            XCTAssertEqual(failure.localizedDescription, underlying.localizedDescription)
            XCTAssertFalse(failure.localizedDescription.contains("SubprocessRunner"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    /// The reason the helper exists: 16 long-running children must not use
    /// up the cooperative pool, so an unrelated task still runs at once.
    func test_many_children_do_not_starve_the_cooperative_pool() async throws {
        let children = Task {
            try await withThrowingTaskGroup(of: SubprocessRunner.Result.self) { group in
                for _ in 0..<16 {
                    group.addTask { try await SubprocessRunner.run(executable: self.sh, arguments: ["-c", "sleep 2"]) }
                }
                var all: [SubprocessRunner.Result] = []
                for try await r in group { all.append(r) }
                return all
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let probeStart = Date()
        let value = await Task.detached { 1 + 1 }.value
        XCTAssertEqual(value, 2)
        XCTAssertLessThan(Date().timeIntervalSince(probeStart), 1.0)
        let all = try await children.value
        XCTAssertEqual(all.count, 16)
    }

    /// Mila's own input can be open and silent, for example when it was
    /// started from a script. A child that reads it would never finish.
    func test_a_child_does_not_wait_for_milas_own_input() async throws {
        let silent = Pipe()
        let saved = dup(STDIN_FILENO)
        dup2(silent.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        defer {
            if saved >= 0 { dup2(saved, STDIN_FILENO); close(saved) } else { close(STDIN_FILENO) }
        }
        let result = try await SubprocessRunner.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                                    timeout: 3)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 0)
        withExtendedLifetime(silent) {}
    }
}
