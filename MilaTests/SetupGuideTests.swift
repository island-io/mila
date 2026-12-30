import SwiftUI
import XCTest
@testable import Mila

/// The setup, the check that connects an AI, and the short
/// messages in the corner.
@MainActor
final class SetupGuideTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var root: URL!
    private var store: RecordingStore!
    private var llm: LLMSettings!

    override func setUp() async throws {
        try await super.setUp()
        suite = "SetupGuideTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        root = TestSupport.makeTempRoot(label: "SetupGuideTests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = RecordingStore(rootDirectory: root)
        llm = LLMSettings(defaults: defaults, apiKeyKeychainKey: suite)
    }

    override func tearDown() async throws {
        store.waitForPendingWrites()
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func guide(isNewUser: Bool = true, isTestRun: Bool = false, sorter: FolderSorter? = nil,
                       canUseTools: Bool = true) -> SetupGuide {
        SetupGuide(defaults: defaults, isNewUser: isNewUser, isTestRun: isTestRun, sorter: sorter,
                   canUseTools: { canUseTools })
    }

    /// What the app makes at each launch. Its AI finds no folder that fits.
    private func sorter(canOffer: Bool = true) -> FolderSorter {
        FolderSorter(store: store, llm: llm, liveAI: LiveAISettings(defaults: defaults), toasts: ToastCenter(),
                     defaults: defaults, canOffer: canOffer, runLLM: { _ in #"{"folders": []}"# })
    }

    private func addRecordings(_ count: Int, folder: String? = nil, on date: Date = Date()) {
        for number in 0..<count {
            store.add(Recording(title: "Talk \(number)", createdAt: date, source: .meeting, audioFileName: "\(UUID()).wav",
                                status: .completed, fullText: "hello", folder: folder))
        }
    }

    /// Goes to the end and returns what was shown.
    private func walk(_ guide: SetupGuide) -> [SetupGuide.Step] {
        var seen: [SetupGuide.Step] = []
        while let step = guide.step, seen.count < 10 {
            seen.append(step)
            guide.next()
        }
        return seen
    }

    // MARK: - Steps

    func test_a_new_user_goes_through_every_step_once() {
        let guide = guide()
        XCTAssertFalse(guide.isUpgrade)
        XCTAssertEqual(guide.steps, [.welcome, .ai, .calendar, .afterMeetings, .ready])
        XCTAssertEqual(walk(guide), guide.steps)
        // By the next launch they count as someone who already uses Mila.
        for isNewUser in [true, false] {
            XCTAssertNil(self.guide(isNewUser: isNewUser).step, "not shown again")
        }
    }

    // MARK: - People who used Mila before

    func test_someone_who_already_uses_mila_goes_through_it_once() {
        // Test versions of 2.0 marked it as done without showing it.
        for wasMarkedDone in [false, true] {
            UserDefaults().removePersistentDomain(forName: suite)
            if wasMarkedDone { defaults.set(true, forKey: "setup.done") }
            let guide = guide(isNewUser: false)
            XCTAssertTrue(guide.isUpgrade)
            XCTAssertEqual(walk(guide), [.welcome, .ai, .calendar, .afterMeetings, .ready])
            XCTAssertNil(self.guide(isNewUser: false).step, "not shown again")
        }
    }

    func test_someone_who_leaves_at_once_is_not_asked_again() {
        guide(isNewUser: false).finish()
        XCTAssertNil(guide(isNewUser: false).step)
    }

    func test_who_it_is_for_is_kept_when_mila_quits_halfway() {
        for isNewUser in [true, false] {
            UserDefaults().removePersistentDomain(forName: suite)
            guide(isNewUser: isNewUser).next()
            let guide = guide(isNewUser: false)
            XCTAssertEqual(guide.step, .ai)
            XCTAssertEqual(guide.isUpgrade, !isNewUser)
        }
    }

    func test_a_test_run_shows_and_saves_nothing() {
        addRecordings(5)
        llm.tool = .claude
        let sorter = sorter(canOffer: false)
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        for isNewUser in [true, false] {
            let guide = guide(isNewUser: isNewUser, isTestRun: true, sorter: sorter)
            XCTAssertNil(guide.step)
            XCTAssertNil(sorter.offer)
            // `--ui-test-show-setup`
            guide.open(at: .welcome)
            XCTAssertEqual(walk(guide).last, .ready)
        }
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
    }

    func test_a_double_click_on_continue_is_noticed() {
        let guide = guide(isNewUser: false)
        guide.next()
        XCTAssertTrue(guide.isDoubleClick())
        XCTAssertFalse(guide.isDoubleClick(at: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.01)))
        guide.click { guide.next() }
        XCTAssertEqual(guide.step, .ai)
        guide.click(at: Date().addingTimeInterval(1)) { guide.next() }
        XCTAssertNotEqual(guide.step, .ai)
    }

    /// "Continue" comes up where "Sort" was.
    func test_a_double_click_on_sort_does_not_continue() async {
        addRecordings(5)
        llm.tool = .claude
        let sorter = sorter()
        let guide = guide(isNewUser: false, sorter: sorter)
        guide.open(at: .folders)
        let later = Date().addingTimeInterval(1)
        XCTAssertFalse(guide.isDoubleClick(at: later))
        try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.05))
        guide.click { sorter.start(.unfiled) }
        XCTAssertTrue(sorter.isActive)
        guide.click { guide.next() }
        XCTAssertEqual(guide.step, .folders)
        sorter.stop()
    }

    /// Setup is hidden while a recording runs, and Home has its own way in.
    func test_connect_ai_during_a_recording_does_not_end_the_setup() {
        let guide = guide(isNewUser: false)
        guide.open(at: .ai)
        guide.back()
        XCTAssertEqual(guide.step, .welcome)
    }

    // MARK: - Recordings without a folder

    func test_someone_with_unfiled_recordings_is_asked_once() {
        addRecordings(5)
        addRecordings(1, folder: "Work")
        llm.tool = .claude
        let sorter = sorter()
        let guide = guide(isNewUser: false, sorter: sorter)
        XCTAssertEqual(sorter.offer, 5)
        for _ in 1...4 { guide.next() }
        XCTAssertEqual(guide.step, .folders)
        guide.back()
        XCTAssertEqual(guide.step, .afterMeetings)
        guide.next()
        // "Not now"
        sorter.endOffer()
        guide.next()
        XCTAssertEqual(guide.step, .ready)
        guide.back()
        XCTAssertEqual(guide.step, .afterMeetings, "answered")
        guide.next()
        XCTAssertEqual(guide.step, .ready)
        XCTAssertNil(self.sorter().offer, "nor on Home after a relaunch")
        XCTAssertEqual(sorter.count(.unfiled), 5, "Settings can still do it")
    }

    func test_the_folder_step_needs_an_ai_but_not_its_tools() {
        addRecordings(5)
        for hasAI in [false, true] {
            UserDefaults().removePersistentDomain(forName: suite)
            llm.tool = hasAI ? .gemini : .none
            let seen = walk(guide(isNewUser: false, sorter: sorter(), canUseTools: false))
            XCTAssertEqual(seen, hasAI ? [.welcome, .ai, .folders, .ready] : [.welcome, .ai, .ready])
        }
    }

    func test_a_few_unfiled_recordings_are_not_worth_a_question() {
        addRecordings(4)
        addRecordings(20, folder: "Work")
        llm.tool = .claude
        XCTAssertFalse(walk(guide(isNewUser: false, sorter: sorter())).contains(.folders))
    }

    /// Home asks then, not the setup they opened to connect it.
    func test_an_ai_connected_later_brings_the_question_to_home() {
        addRecordings(5)
        let sorter = sorter()
        let guide = guide(isNewUser: false, sorter: sorter)
        guide.next()
        guide.skipToEnd()
        guide.next()
        XCTAssertNil(guide.step)
        XCTAssertNil(sorter.offer)
        guide.open(at: .ai)
        llm.tool = .claude
        XCTAssertEqual(walk(guide), [.ai, .calendar, .afterMeetings, .ready])
        XCTAssertEqual(sorter.offer, 5)
        XCTAssertEqual(self.sorter().offer, 5, "stays until it is answered")
    }

    func test_new_users_are_never_asked() {
        llm.tool = .claude
        XCTAssertFalse(walk(guide(sorter: sorter())).contains(.folders))
        addRecordings(8)
        let sorter = sorter()
        XCTAssertNil(guide(isNewUser: false, sorter: sorter).step)
        XCTAssertNil(sorter.offer)
    }

    func test_sorting_is_an_answer_too() async {
        addRecordings(5)
        llm.tool = .claude
        let sorter = sorter()
        sorter.start(.unfiled)
        await sorter.settle()
        XCTAssertFalse(sorter.isActive)
        XCTAssertEqual(sorter.count(.unfiled), 5, "none fitted")
        XCTAssertNil(sorter.offer)
    }

    /// The page stays, with the bar and "Stop", until they continue.
    func test_the_folder_step_shows_how_the_sorting_goes() async {
        addRecordings(5)
        llm.tool = .claude
        let sorter = sorter()
        let guide = guide(isNewUser: false, sorter: sorter)
        for _ in 1...4 { guide.next() }
        sorter.start(.unfiled)
        XCTAssertTrue(sorter.isActive)
        XCTAssertEqual(guide.step, .folders)
        XCTAssertEqual(sorter.status, "Looking at 5 recordings")
        guide.next()
        XCTAssertEqual(guide.step, .ready)
        guide.back()
        XCTAssertEqual(guide.step, .folders, "to watch it again")
        XCTAssertEqual(self.guide(isNewUser: false, sorter: self.sorter()).step, .folders, "and after a relaunch")
        sorter.stop()
        XCTAssertNil(sorter.progress)
        XCTAssertNil(sorter.status)
        XCTAssertEqual(guide.step, .folders, "it says how it ended")
        guide.next()
        guide.back()
        XCTAssertEqual(guide.step, .afterMeetings)
    }

    func test_a_question_that_is_gone_after_a_relaunch_is_skipped() {
        addRecordings(5)
        llm.tool = .claude
        let first = guide(isNewUser: false, sorter: sorter())
        for _ in 1...4 { first.next() }
        XCTAssertEqual(guide(isNewUser: false, sorter: sorter()).step, .folders)
        llm.tool = .none
        XCTAssertEqual(guide(isNewUser: false, sorter: sorter()).step, .ready)
    }

    // MARK: - Old recordings and a new AI

    func test_connecting_an_ai_does_not_summarize_what_was_recorded_before() async {
        addRecordings(30, on: Date().addingTimeInterval(-60))
        XCTAssertFalse(llm.isConfigured)
        XCTAssertFalse(llm.needsAutomaticAINotice)
        var sent: [String] = []
        let summarizer = RecordingSummarizer(store: store, llmSettings: llm,
                                             liveAISettings: LiveAISettings(defaults: defaults),
                                             runLLM: { _, _, transcript, _, _, _, _, _, _, _, _ in
                                                 sent.append(transcript)
                                                 return "A summary."
                                             })
        llm.tool = .claude
        store.add(Recording(title: "New", createdAt: Date().addingTimeInterval(60), source: .meeting,
                            audioFileName: "new.wav", status: .completed, fullText: "new"))
        summarizer.backfillIfNeeded()
        for recording in store.recordings { await summarizer.awaitInFlight(recording.id) }
        XCTAssertEqual(sent, ["new"])
        XCTAssertTrue(llm.runsByItself)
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
        guide.finish()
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

    /// "Check what Mila sends" said "It works" for an empty answer.
    func test_an_empty_answer_does_not_work() {
        XCTAssertTrue(LLMTestResult(succeeded: true, exitCode: 0, stdout: "OK").works)
        XCTAssertFalse(LLMTestResult(succeeded: true, exitCode: 0, stdout: " \n").works)
        XCTAssertFalse(LLMTestResult(succeeded: false, exitCode: 1, stdout: "OK").works)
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

    /// Setup as the window shows it: gone when the guide says so.
    private struct Shown: View {
        @EnvironmentObject var guide: SetupGuide
        let connector: AIConnector
        var body: some View {
            if let step = guide.step { SetupView(step: step, connector: connector) }
        }
    }

    func test_leaving_the_step_or_the_setup_ends_the_check() async throws {
        for leave in [{ $0.skipToEnd() }, { $0.finish() }] as [(SetupGuide) -> Void] {
            llm.tool = .none
            UserDefaults().removePersistentDomain(forName: suite)
            let gate = TestGate()
            let connector = AIConnector(ask: { _, _, _ in
                await gate.wait()
                return LLMTestResult(succeeded: true, exitCode: 0, stdout: "OK")
            })
            let guide = guide(isNewUser: false)
            guide.next()
            let connections = ToolConnections(program: FakeClaude(), assistantName: { "Claude" }, openURL: { _ in },
                                              defaults: defaults)
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Shown(connector: connector)
                .environmentObject(guide).environmentObject(llm).environmentObject(connections).environmentObject(sorter())
                .environmentObject(AfterMeetingSettings(defaults: defaults)).environmentObject(ToastCenter())
                .environmentObject(ClaudeSetupSettings(defaults: defaults, tokenStore: NoToken(), appSupportRoot: root,
                                                       systemCLILookup: { nil }))
                .defaultAppStorage(defaults))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            connector.connect(.claude, settings: llm)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(connector.state, .checking(.claude), "still on the step")
            leave(guide)
            for _ in 0..<100 where connector.state != .idle { try await Task.sleep(for: .milliseconds(10)) }
            gate.open()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(llm.tool, .none)
            window.contentView = nil
        }
    }

    private struct NoToken: ClaudeTokenStoring {
        func load() -> String? { nil }
        func save(_ token: String) -> Bool { false }
        func delete() -> Bool { true }
    }

    /// Closing the window drops the view and its connector.
    func test_a_check_nobody_waits_for_changes_nothing() async {
        let gate = TestGate()
        var connector: AIConnector? = AIConnector(ask: { _, _, _ in
            await gate.wait()
            return LLMTestResult(succeeded: true, exitCode: 0, stdout: "OK")
        })
        connector?.connect(.claude, settings: llm)
        await Task.yield()
        connector = nil
        gate.open()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(llm.tool, .none)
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
        // A server's own error is JSON.
        for (said, shown) in [
            (#"API Error: 500 {"type":"error","error":{"type":"api_error","message":"Internal \"server\" error"}}"#, #"Internal "server" error"#),
            (#"API Error: 500 {"type":"error","error":{"type":"api_er"#, #"API Error: 500 {"type":"error","error":{"type":"api_er"#),
            // These said "gave no answer".
            (#"{"error":"model 'x' not found"}"#, "model 'x' not found"),
            (#"{"detail":"No such model"}"#, "No such model"),
            (#"{"error":"bad_request","message":"No such model"}"#, "No such model"),
            (#"{"code":12}"#, #"{"code":12}"#),
            ("{\n  \"code\": 12\n}", #"{ "code": 12 }"#),
            ("Something broke", "Something broke")
        ] {
            XCTAssertEqual(AIConnector.problem(in: LLMTestResult(exitCode: 1, stdout: said)), .other(shown))
        }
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
