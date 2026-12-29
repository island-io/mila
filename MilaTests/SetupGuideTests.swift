import XCTest
@testable import Mila

/// The first-run setup, the check that connects an AI, and the short
/// messages in the corner.
@MainActor
final class SetupGuideTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suite = "SetupGuideTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func guide(isNewUser: Bool = true, canUseTools: Bool = true) -> SetupGuide {
        SetupGuide(defaults: defaults, isNewUser: isNewUser, canUseTools: { canUseTools })
    }

    // MARK: - Steps

    func test_a_new_user_goes_through_every_step_once() {
        let guide = guide()
        var seen: [SetupGuide.Step] = []
        while let step = guide.step, seen.count < 10 {
            seen.append(step)
            guide.next()
        }
        XCTAssertEqual(seen, [.welcome, .ai, .calendar, .afterMeetings, .ready])
        XCTAssertNil(self.guide().step, "not shown again")
    }

    func test_someone_who_already_uses_mila_is_not_interrupted() {
        XCTAssertNil(guide(isNewUser: false).step)
        // Even if a later launch takes them for a new user.
        XCTAssertNil(guide(isNewUser: true).step)
    }

    func test_quitting_halfway_continues_there() {
        let first = guide()
        first.next()
        first.next()
        // Mila has files on this Mac by now, so it is no new user any more.
        XCTAssertEqual(guide(isNewUser: false).step, .calendar)
    }

    func test_steps_that_need_tools_are_skipped_without_them() {
        let guide = guide(canUseTools: false)
        guide.next()
        guide.next()
        XCTAssertEqual(guide.step, .ready)
        guide.back()
        XCTAssertEqual(guide.step, .ai)
    }

    func test_back_goes_through_the_same_steps() {
        let guide = guide()
        guide.skipToEnd()
        var seen: [SetupGuide.Step?] = [guide.step]
        for _ in 1...5 {
            guide.back()
            seen.append(guide.step)
        }
        XCTAssertEqual(seen, [.ready, .afterMeetings, .calendar, .ai, .welcome, .welcome])
    }

    func test_opened_again_later_it_does_not_come_back_after_a_restart() {
        let guide = guide(isNewUser: false)
        guide.open(at: .ai)
        XCTAssertEqual(guide.step, .ai)
        XCTAssertNil(self.guide(isNewUser: false).step)
    }

    // MARK: - Connecting an AI

    private func connect(_ tool: LLMTool, result: LLMTestResult) async -> (LLMSettings, AIConnector) {
        let settings = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        settings.tool = .gemini
        let connector = AIConnector(ask: { _, _, _ in result })
        connector.connect(tool, settings: settings)
        XCTAssertEqual(connector.state, .checking(tool))
        XCTAssertEqual(settings.tool, .gemini, "the tool in use stays until the new one answers")
        await connector.finish()
        return (settings, connector)
    }

    func test_a_tool_that_answers_is_used() async {
        let (settings, connector) = await connect(.claude, result: LLMTestResult(succeeded: true, exitCode: 0, stdout: "OK\n"))
        XCTAssertEqual(connector.state, .connected(.claude))
        XCTAssertEqual(settings.tool, .claude)
    }

    func test_a_failed_check_keeps_the_tool_in_use() async {
        for result in [LLMTestResult(exitCode: 1, stderr: "Not logged in · Please run /login"),
                       LLMTestResult(succeeded: true, exitCode: 0, stdout: " \n")] {
            let (settings, connector) = await connect(.claude, result: result)
            guard case .failed(.claude, _) = connector.state else { return XCTFail("\(connector.state)") }
            XCTAssertEqual(settings.tool, .gemini)
        }
    }

    func test_another_model_is_stored_only_when_it_answers() async {
        let settings = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        defer { KeychainHelper.delete(key: suite) }
        let old = ModelEndpoint(provider: .custom, address: "http://localhost:1/v1", model: "old", key: "old-key")
        settings.endpoint = old
        settings.tool = .openaiCompatible
        var new = old
        new.choose(.custom)
        new.address = "https://new.example/v1"
        new.key = ""
        var asked: ModelEndpoint?
        for answers in [false, true] {
            let connector = AIConnector(ask: { _, settings, endpoint in
                asked = endpoint
                XCTAssertEqual(settings.endpoint, old, "nothing changes before it answers")
                return LLMTestResult(succeeded: answers, exitCode: answers ? 0 : 1, stdout: "OK")
            })
            connector.connect(.openaiCompatible, settings: settings, endpoint: new)
            await connector.finish()
            XCTAssertEqual(asked, new)
            XCTAssertEqual(settings.endpoint, answers ? new : old)
        }
        XCTAssertEqual(LLMSettings(defaults: defaults, apiKeyKeychainKey: suite).endpoint, new)
    }

    func test_a_check_that_was_left_changes_nothing() async {
        let gate = TestGate()
        let settings = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
        let connector = AIConnector(ask: { _, _, _ in
            await gate.wait()
            return LLMTestResult(succeeded: true, exitCode: 0, stdout: "OK")
        })
        connector.connect(.claude, settings: settings)
        await Task.yield()
        connector.reset()
        gate.open()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(connector.state, .idle)
        XCTAssertEqual(settings.tool, .none)
    }

    func test_problems_are_recognised() {
        let cases: [(LLMTestResult, AIConnector.Problem)] = [
            (LLMTestResult(setupError: "Could not find claude on PATH."), .notInstalled),
            (LLMTestResult(setupError: "Could not find the host.", url: "https://x.test"), .unreachable("Could not find the host.")),
            (LLMTestResult(exitCode: 15, timedOut: true), .noAnswer),
            (LLMTestResult(exitCode: 1, stderr: "Invalid API key · Please run /login"), .notSignedIn),
            (LLMTestResult(exitCode: 1, stderr: "Please set an Auth method"), .notSignedIn),
            (LLMTestResult(exitCode: 1, stdout: "Claude usage limit reached"), .limitReached),
            (LLMTestResult(url: "https://x.test", httpStatus: 401), .notSignedIn),
            (LLMTestResult(url: "https://x.test", httpStatus: 429), .limitReached),
            (LLMTestResult(exitCode: 1, stderr: "\n Unknown option -x \nmore"), .other("Unknown option -x")),
            (LLMTestResult(succeeded: true, exitCode: 0), .other("")),
        ]
        for (result, problem) in cases { XCTAssertEqual(AIConnector.problem(in: result), problem) }
    }

    func test_errors_from_a_real_call_get_the_same_names() {
        let cases: [(Error, AIConnector.Problem)] = [
            (LLMRunnerError.executableNotFound("claude"), .notInstalled),
            (LLMRunnerError.timedOut(seconds: 60), .noAnswer),
            (LLMRunnerError.emptyOutput, .other("")),
            (LLMRunnerError.nonZeroExit(code: 1, stderr: "Not logged in"), .notSignedIn),
            (OpenAIRequestError.auth("bad"), .notSignedIn),
            (OpenAIRequestError.server(status: 429, message: ""), .limitReached),
        ]
        for (error, problem) in cases { XCTAssertEqual(AIConnector.problem(for: error), problem, "\(error)") }
    }

    /// Every message has to say what to do next.
    func test_messages_name_the_tool_and_the_next_step() {
        XCTAssertEqual(AIConnector.Problem.notInstalled.message(for: .gemini),
                       "Gemini isn't on this Mac yet. Install its command-line tool (gemini), then try again.")
        XCTAssertTrue(AIConnector.Problem.notSignedIn.message(for: .cursor).contains("cursor-agent login"))
        XCTAssertTrue(AIConnector.Problem.limitReached.message(for: .claude).hasPrefix("Claude says you reached its usage limit."))
    }

    // MARK: - Toasts

    func test_a_message_goes_away_by_itself() async throws {
        let center = ToastCenter()
        center.duration = .milliseconds(20)
        center.show("Saved")
        XCTAssertEqual(center.toasts.map(\.text), ["Saved"])
        for _ in 0..<200 where !center.toasts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(center.toasts.isEmpty)
    }

    func test_undo_works_once_and_only_while_the_message_is_shown() throws {
        let center = ToastCenter()
        var undone: [String] = []
        center.show("First", undo: { undone.append("First") })
        center.show("Second", undo: { undone.append("Second") })
        let first = try XCTUnwrap(center.toasts.first)
        center.undo(first)
        center.undo(first)
        XCTAssertEqual(undone, ["First"])
        XCTAssertEqual(center.toasts.map(\.text), ["Second"])
    }
}
