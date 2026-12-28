import XCTest
@testable import Mila

/// How `LiveSpeakerDiarizer` reads its daemon's stdout and stderr (#464):
/// lines are handled in the order they were written, EOF after the last one,
/// and neither pipe costs a cooperative-pool thread.
///
/// `/bin/sh` stands in for the Python daemon. The scripts end in a `read` so
/// they stay up until `stop()` closes their stdin.
@MainActor
final class LiveSpeakerDiarizerDaemonOutputTests: XCTestCase {

    // MARK: - Line splitting

    /// Every way to cut the text in two, which includes cuts inside the
    /// two-byte, three-byte and four-byte characters and next to a newline.
    func test_lines_survive_a_chunk_boundary_at_any_byte() {
        let expected = [#"{"ready":true}"#, #"{"error":"é ש € 🎙"}"#, "last"]
        let bytes = Data((expected.joined(separator: "\n") + "\n").utf8)
        for cut in 0...bytes.count {
            var splitter = DaemonLineSplitter()
            let lines = splitter.append(bytes.prefix(cut)) + splitter.append(bytes.dropFirst(cut))
            XCTAssertEqual(lines.map { String(decoding: $0, as: UTF8.self) }, expected, "cut at byte \(cut)")
            XCTAssertNil(splitter.finish(), "cut at byte \(cut)")
        }
    }

    func test_a_line_arriving_one_byte_at_a_time_comes_out_once() {
        var splitter = DaemonLineSplitter()
        let lines = Data("héllo\n".utf8).flatMap { splitter.append(Data([$0])) }
        XCTAssertEqual(lines, [Data("héllo".utf8)])
    }

    func test_several_lines_in_one_chunk_come_out_in_order() {
        var splitter = DaemonLineSplitter()
        XCTAssertEqual(splitter.append(Data("a\n\nb\nc".utf8)), [Data("a".utf8), Data(), Data("b".utf8)])
        XCTAssertEqual(splitter.append(Data("d\n".utf8)), [Data("cd".utf8)])
    }

    func test_a_line_without_a_newline_is_returned_only_at_EOF() {
        var splitter = DaemonLineSplitter()
        XCTAssertEqual(splitter.append(Data("done\npart".utf8)), [Data("done".utf8)])
        XCTAssertEqual(splitter.append(Data("ial".utf8)), [])
        XCTAssertEqual(splitter.finish(), Data("partial".utf8))
        XCTAssertNil(splitter.finish())
    }

    // MARK: - Stdout

    /// The first reply is larger than a pipe holds (64 KB), so it can only be
    /// read in several chunks. Any two of them swapped would change the
    /// numbers or break the JSON.
    func test_a_reply_read_in_several_chunks_reaches_its_own_request() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        await launch(diarizer, #"""
            printf '{"ready":true}\n'
            read -r request
            awk 'BEGIN { printf "{\"embedding\":[0"; for (i = 1; i < 30000; i++) printf ",%d", i; print "]}" }'
            read -r request
            printf '{"embed'
            printf 'ding":[0,1]}\n'
            read -r request
            """#)
        guard diarizer.isReady else { return XCTFail("no handshake: \(diarizer.lastError ?? "nil")") }

        await embed(diarizer, at: 0)
        await embed(diarizer, at: 2)

        XCTAssertNil(diarizer.lastError)
        XCTAssertEqual(diarizer.intervals.map(\.start), [0, 2])
        XCTAssertEqual(diarizer.intervals.map(\.speaker), ["SPEAKER_00", "SPEAKER_01"])
        XCTAssertEqual(diarizer.currentProfiles().map(\.observedCentroid),
                       [(0..<30_000).map(Float.init), [0, 1]])
    }

    /// EOF is right behind the reply, and must not fail the request the
    /// daemon has just answered.
    func test_a_reply_written_just_before_exit_is_used() async {
        for ending in [#"\n"#, ""] {
            let diarizer = LiveSpeakerDiarizer()
            defer { diarizer.stop() }
            await launch(diarizer, #"""
                printf '{"ready":true}\n'
                read -r request
                printf '{"embedding":[1,0]}\#(ending)'
                """#)
            guard diarizer.isReady else { return XCTFail("no handshake: \(diarizer.lastError ?? "nil")") }

            await embed(diarizer, at: 0)

            XCTAssertEqual(diarizer.intervals.map(\.speaker), ["SPEAKER_00"], "ending: '\(ending)'")
        }
    }

    func test_exit_without_a_reply_fails_the_waiting_request() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        await launch(diarizer, #"""
            printf '{"ready":true}\n'
            read -r request
            """#)
        guard diarizer.isReady else { return XCTFail("no handshake: \(diarizer.lastError ?? "nil")") }

        await embed(diarizer, at: 0)

        XCTAssertTrue(diarizer.intervals.isEmpty)
        XCTAssertEqual(diarizer.lastError, "Diar daemon: daemon exited")
        XCTAssertFalse(diarizer.isReady)
    }

    /// The daemon's own reason wins over "did not become ready", even when it
    /// exits without ending the line.
    func test_an_error_before_the_handshake_is_reported() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        let reported = expectation(description: "the daemon's own error was reported")
        reported.assertForOverFulfill = false
        let observer = diarizer.$lastError.sink { if $0 == "no models" { reported.fulfill() } }
        defer { observer.cancel() }

        await launch(diarizer, #"printf '{"error":"no models"}'"#)

        XCTAssertFalse(diarizer.isReady)
        await fulfillment(of: [reported], timeout: 30)
        XCTAssertEqual(diarizer.lastError, "no models")
    }

    /// Output that was read before `stop()` but not handled yet belongs to a
    /// recording that is over: neither its lines nor its EOF may touch the
    /// next daemon.
    func test_leftover_output_of_a_stopped_daemon_does_not_reach_the_next_one() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-diar-output-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let go = try openFIFO(folder.appendingPathComponent("go").path)
        defer { close(go.fd) }
        let written = try openFIFO(folder.appendingPathComponent("written").path)
        defer { close(written.fd) }

        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        await launch(diarizer, #"""
            printf '{"ready":true}\n'
            read -r line < "$1"
            printf '{"error":"stale"}\n'
            printf '%200000s' ''
            echo > "$2"
            """#, go.path, written.path)
        guard diarizer.isReady else { return XCTFail("no handshake: \(diarizer.lastError ?? "nil")") }

        // No `await` from here to stop(), so the main actor cannot handle
        // anything in between. The script gets past its 200 KB only once most
        // of it, and so the line before it, has been read off the pipe.
        XCTAssertEqual(write(go.fd, "\n", 1), 1)
        var poller = pollfd(fd: written.fd, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&poller, 1, 30_000), 1, "stdout was not drained while the main actor was busy")
        diarizer.stop()

        await launch(diarizer, #"""
            printf '{"ready":true}\n'
            read -r request
            printf '{"embedding":[1,0]}\n'
            read -r request
            """#)
        await embed(diarizer, at: 0)

        XCTAssertNil(diarizer.lastError)
        XCTAssertTrue(diarizer.isReady)
        XCTAssertEqual(diarizer.currentProfiles().map(\.observedCentroid), [[1, 0]])
    }

    // MARK: - Stderr

    /// 256 KB is four times what a pipe holds: a daemon nobody reads would
    /// block before the handshake. (Spaces, so nothing is logged.)
    func test_a_daemon_that_fills_stderr_keeps_answering() async {
        let diarizer = LiveSpeakerDiarizer()
        defer { diarizer.stop() }
        await launch(diarizer, #"""
            printf '%262144s' '' >&2
            printf '{"ready":true}\n'
            read -r request
            printf '%262144s' '' >&2
            printf '{"embedding":[1,0]}\n'
            read -r request
            """#)
        guard diarizer.isReady else { return XCTFail("no handshake: \(diarizer.lastError ?? "nil")") }

        await embed(diarizer, at: 0)

        XCTAssertEqual(diarizer.intervals.map(\.speaker), ["SPEAKER_00"])
    }

    /// More daemons than the pool has threads. When each one's stderr reader
    /// held a thread, a task at the readers' priority never got to run.
    func test_running_daemons_leave_the_cooperative_pool_free() async {
        var diarizers: [LiveSpeakerDiarizer] = []
        defer { diarizers.forEach { $0.stop() } }
        for _ in 0..<(ProcessInfo.processInfo.activeProcessorCount * 2) {
            let diarizer = LiveSpeakerDiarizer()
            diarizers.append(diarizer)
            await launch(diarizer, #"printf '{"ready":true}\n'; read -r request"#)
            guard diarizer.isReady else { return XCTFail("no handshake: \(diarizer.lastError ?? "nil")") }
        }

        let ran = expectation(description: "an unrelated task ran")
        Task.detached(priority: .utility) { ran.fulfill() }
        await fulfillment(of: [ran], timeout: 30)
    }

    // MARK: - Helpers

    /// `arguments` are `$1`, `$2`, … in `script`.
    private func launch(_ diarizer: LiveSpeakerDiarizer, _ script: String, _ arguments: String...) async {
        await diarizer.launchDaemon(executableURL: URL(fileURLWithPath: "/bin/sh"),
                                    arguments: ["-c", script, "daemon"] + arguments)
    }

    /// One request and its reply. Two seconds long, so an unknown voice gets a
    /// speaker of its own.
    private func embed(_ diarizer: LiveSpeakerDiarizer, at start: Double) async {
        await diarizer.process(samples: [0, 0, 0, 0], startSeconds: start, endSeconds: start + 2)
    }

    /// Opened for reading and writing, so neither this open nor the script's
    /// waits for the other side.
    private func openFIFO(_ path: String) throws -> (fd: Int32, path: String) {
        guard mkfifo(path, 0o600) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return (fd, path)
    }
}
