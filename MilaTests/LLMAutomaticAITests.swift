import XCTest
@testable import Mila

/// When the AI may work by itself, and which model it is asked for.
@MainActor
final class LLMAutomaticAITests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suite = "LLMAutomaticAITests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func settings() -> LLMSettings { LLMSettings(defaults: defaults, apiKeyKeychainKey: suite) }

    // MARK: - The old switches

    func test_only_someone_who_had_summaries_off_is_asked() {
        // What was stored: the tool, the summary switch, and whether to ask.
        for (tool, summaries, asks) in [("claude", false, true), ("claude", true, false), ("claude", nil, false),
                                        ("none", false, false), (nil, nil, false)] as [(String?, Bool?, Bool)] {
            UserDefaults().removePersistentDomain(forName: suite)
            if let tool { defaults.set(tool, forKey: "llm.tool") }
            if let summaries { defaults.set(summaries, forKey: "llm.summary.enabled") }
            let llm = settings()
            let name = "\(tool ?? "-"), \(summaries.map(String.init) ?? "-")"
            XCTAssertEqual(llm.needsAutomaticAINotice, asks, name)
            XCTAssertEqual(llm.runsByItself, tool == "claude" && !asks, name)
            XCTAssertEqual(settings().needsAutomaticAINotice, asks, "asks again after a relaunch: \(name)")
        }
    }

    func test_the_old_switches_are_removed() {
        let old = ["llm.summary.enabled", "llm.name.enabled", "llm.action.enabled", "llm.action.transcriptByPath",
                   "llm.speakerNames.enabled", "llm.action.prompt"]
        for key in old { defaults.set(false, forKey: key) }
        defaults.set("Short names", forKey: "llm.name.prompt")
        let llm = settings()
        XCTAssertEqual(old.filter { defaults.object(forKey: $0) != nil }, [])
        XCTAssertEqual(llm.namePrompt, "Short names")
    }

    func test_the_answer_to_the_notice_is_kept() {
        for keepsOff in [false, true] {
            defaults.set("claude", forKey: "llm.tool")
            defaults.set(false, forKey: "llm.summary.enabled")
            let llm = settings()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            if keepsOff { llm.keepAIOff() } else { llm.turnOnAutomaticAI(now: now) }
            for llm in [llm, settings()] {
                XCTAssertFalse(llm.needsAutomaticAINotice)
                XCTAssertEqual(llm.tool, keepsOff ? .none : .claude)
                XCTAssertEqual(llm.runsByItself, !keepsOff)
                if !keepsOff { XCTAssertEqual(llm.automaticSince, now) }
            }
        }
    }

    func test_choosing_another_ai_answers_the_notice() {
        defaults.set("claude", forKey: "llm.tool")
        defaults.set(false, forKey: "llm.summary.enabled")
        let llm = settings()
        llm.tool = .gemini
        XCTAssertTrue(llm.runsByItself)
    }

    /// Recordings from the time without summaries stay as they are.
    func test_old_recordings_are_left_alone_after_the_notice() async throws {
        let root = TestSupport.makeTempRoot(label: "LLMAutomaticAITests")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        defaults.set("claude", forKey: "llm.tool")
        defaults.set(false, forKey: "llm.summary.enabled")
        let llm = settings()
        let store = RecordingStore(rootDirectory: root)
        let now = Date()
        for (title, date) in [("old", now.addingTimeInterval(-60)), ("new", now.addingTimeInterval(60))] {
            store.add(Recording(title: title, createdAt: date, source: .microphone, audioFileName: "\(title).wav",
                                status: .completed, fullText: title))
        }
        var sent: [String] = []
        let summarizer = RecordingSummarizer(store: store, llmSettings: llm,
                                             liveAISettings: LiveAISettings(defaults: defaults),
                                             runLLM: { _, _, transcript, _, _, _, _, _, _, _, _ in
                                                 sent.append(transcript)
                                                 return "A summary."
                                             })
        summarizer.backfillIfNeeded()
        XCTAssertTrue(summarizer.inFlightIDs.isEmpty, "not before the user answered")
        llm.turnOnAutomaticAI(now: now)
        summarizer.backfillIfNeeded()
        for recording in store.recordings { await summarizer.awaitInFlight(recording.id) }
        XCTAssertEqual(sent, ["new"])
    }

    // MARK: - Connecting is for new recordings

    private let complete = ModelEndpoint(provider: .custom, address: "http://localhost:1/v1", model: "m", key: "")

    /// Connects the way setup and Settings do. The AI answers.
    private func connect(_ tool: LLMTool, _ llm: LLMSettings, _ endpoint: ModelEndpoint = ModelEndpoint()) async {
        let connector = AIConnector(ask: { _, _, _ in LLMTestResult(succeeded: true, exitCode: 0, stdout: "OK") })
        connector.connect(tool, settings: llm, endpoint: endpoint)
        await connector.finish()
    }

    func test_every_way_to_connect_leaves_earlier_recordings_alone() async {
        defer { KeychainHelper.delete(key: suite) }
        let noKey = ModelEndpoint(provider: .openai, address: "https://api.openai.com/v1", model: "m", key: "")
        let withKey = ModelEndpoint(provider: .openai, address: "https://api.openai.com/v1", model: "m", key: "test-key")
        let noModel = ModelEndpoint(provider: .custom, address: "http://localhost:1/v1", model: "", key: "")
        let ways: [(String, LLMTool, ModelEndpoint?, (LLMSettings) async -> Void)] = [
            ("the first AI", .none, nil, { await self.connect(.claude, $0) }),
            ("the first AI, another model", .none, nil, { await self.connect(.openaiCompatible, $0, self.complete) }),
            ("a key was missing", .openaiCompatible, noKey, { await self.connect(.openaiCompatible, $0, withKey) }),
            ("another AI instead", .openaiCompatible, noKey, { await self.connect(.gemini, $0) }),
            ("a model was missing", .openaiCompatible, noModel, { $0.endpoint.model = "m" }),
            ("disconnected for a while", .claude, nil, { $0.tool = .none; await self.connect(.claude, $0) }),
        ]
        for (name, tool, endpoint, way) in ways {
            UserDefaults().removePersistentDomain(forName: suite)
            KeychainHelper.delete(key: suite)
            defaults.set(tool.rawValue, forKey: "llm.tool")
            let llm = settings()
            if let endpoint { llm.endpoint = endpoint }
            XCTAssertNil(llm.automaticSince, name)
            let before = Date()
            await way(llm)
            XCTAssertTrue(llm.runsByItself, name)
            for llm in [llm, settings()] {
                XCTAssertGreaterThanOrEqual(llm.automaticSince ?? .distantPast, before.addingTimeInterval(-0.001), name)
            }
        }
    }

    func test_someone_who_stays_connected_loses_no_summary() async {
        defer { KeychainHelper.delete(key: suite) }
        defaults.set("claude", forKey: "llm.tool")
        let llm = settings()
        await connect(.claude, llm)
        await connect(.gemini, llm)
        await connect(.openaiCompatible, llm, complete)
        // From one server to another, through a moment without the key it needs.
        await connect(.openaiCompatible, llm, ModelEndpoint(provider: .openai, address: "https://api.openai.com/v1",
                                                            model: "m", key: "test-key"))
        XCTAssertTrue(llm.runsByItself)
        XCTAssertNil(llm.automaticSince)

        // The Keychain can't be read at one launch.
        KeychainHelper.delete(key: suite)
        XCTAssertFalse(settings().isConfigured)
        KeychainHelper.save(key: suite, value: "test-key")
        let later = settings()
        XCTAssertTrue(later.runsByItself)
        XCTAssertNil(later.automaticSince)
    }

    // MARK: - The notice, and an AI that isn't ready

    func test_an_ai_that_is_not_ready_is_finished_before_the_question() async {
        defer { KeychainHelper.delete(key: suite) }
        defaults.set(LLMTool.openaiCompatible.rawValue, forKey: "llm.tool")
        defaults.set(false, forKey: "llm.summary.enabled")
        let llm = settings()
        XCTAssertTrue(llm.needsAutomaticAINotice)
        XCTAssertFalse(llm.asksAboutAutomaticAI)
        llm.endpoint = complete
        XCTAssertTrue(llm.asksAboutAutomaticAI)
        XCTAssertFalse(llm.runsByItself)
        // Connecting one in setup or Settings is the answer.
        await connect(.openaiCompatible, llm, complete)
        XCTAssertFalse(llm.needsAutomaticAINotice)
        XCTAssertTrue(llm.runsByItself)
        XCTAssertNotNil(llm.automaticSince)
    }

    /// Whoever had summaries off and connects an AI later must not have the
    /// whole library sent.
    func test_connecting_later_leaves_old_recordings_alone() {
        // Had an AI and answered "Keep AI off", chose no AI in Settings, or never had one.
        for (tool, answer) in [("claude", { $0.keepAIOff() }), ("claude", { $0.tool = .none }), ("none", { _ in })]
            as [(String, (LLMSettings) -> Void)] {
            UserDefaults().removePersistentDomain(forName: suite)
            defaults.set(tool, forKey: "llm.tool")
            defaults.set(false, forKey: "llm.summary.enabled")
            answer(settings())
            let llm = settings()
            XCTAssertNil(llm.automaticSince)
            let before = Date()
            llm.tool = .gemini
            XCTAssertTrue(llm.runsByItself)
            for llm in [llm, settings()] {
                XCTAssertGreaterThanOrEqual(llm.automaticSince ?? .distantPast, before.addingTimeInterval(-0.001), tool)
            }
        }
    }

    // MARK: - Usage limit

    func test_only_a_usage_limit_pauses() {
        let llm = settings()
        llm.tool = .claude
        for error in [LLMRunnerError.timedOut(seconds: 300), .nonZeroExit(code: 1, stderr: "Invalid API key"), .emptyOutput] {
            llm.noteFailure(error)
            XCTAssertFalse(llm.isPaused, "\(error)")
        }
        llm.noteFailure(OpenAIRequestError.server(status: 500, message: "oops"))
        XCTAssertFalse(llm.isPaused)

        for error in [LLMRunnerError.nonZeroExit(code: 1, stderr: "Claude usage limit reached. Resets at 5pm."),
                      OpenAIRequestError.server(status: 429, message: "slow down")] as [Error] {
            llm.noteFailure(error)
            XCTAssertTrue(llm.isPaused, "\(error)")
            XCTAssertFalse(llm.runsByItself)
            XCTAssertTrue(llm.isConfigured, "the user can still ask")
            llm.noteSuccess()
            XCTAssertTrue(llm.runsByItself)
        }
    }

    /// A tool can print the whole prompt back before its own words.
    func test_a_meeting_about_a_quota_is_no_usage_limit() {
        let output = "We talked about the sales quota. " + String(repeating: "and so on ", count: 60) + "\nNetwork error"
        XCTAssertFalse(LLMSettings.isUsageLimit(LLMRunnerError.nonZeroExit(code: 1, stderr: output)))
    }

    func test_the_pause_ends_by_itself() async throws {
        let llm = settings()
        llm.tool = .claude
        llm.noteFailure(OpenAIRequestError.server(status: 429, message: ""), pause: 0.05)
        XCTAssertTrue(llm.isPaused)
        for _ in 0..<200 where llm.pausedUntil != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(llm.pausedUntil)
        XCTAssertTrue(llm.runsByItself)
    }

    func test_another_ai_has_its_own_limit() {
        let llm = settings()
        llm.tool = .claude
        llm.noteFailure(OpenAIRequestError.server(status: 429, message: ""))
        llm.tool = .gemini
        XCTAssertTrue(llm.runsByItself)
    }

    // MARK: - Model

    func test_the_model_follows_the_tool_and_the_job() {
        let llm = settings()
        let live = LiveAISettings(defaults: defaults)
        func models() -> [String?] { [LLMSettings.Job.summary, .short, .sorting].map { llm.model(for: $0, liveAI: live) } }

        llm.tool = .claude
        XCTAssertEqual(models(), ["claude-sonnet-5-6", "claude-haiku-5-5", "claude-haiku-5-5"])
        // Live AI's default is a Claude model, which other tools don't know.
        for (tool, model) in [(LLMTool.cursor, "claude-sonnet-5-6-medium"), (.gemini, "flash"), (.agy, nil)] {
            llm.tool = tool
            XCTAssertEqual(models(), [model, model, model], "\(tool)")
        }
        llm.tool = .claude
        llm.extraArgs = "--model opus"
        XCTAssertEqual(models(), [nil, nil, nil], "the user's own argument decides")
        llm.extraArgs = ""
        llm.modelName = "opus"
        XCTAssertEqual(models(), ["opus", "opus", "claude-haiku-5-5"], "picked in Settings; sorting stays cheap")
        llm.tool = .openaiCompatible
        XCTAssertEqual(models(), [nil, nil, nil], "a server never gets another tool's model")
        llm.openAIModelName = "gpt-4o-mini"
        XCTAssertEqual(models(), ["gpt-4o-mini", "gpt-4o-mini", "gpt-4o-mini"])
    }

    func test_another_ai_starts_without_the_old_ones_program_and_model() {
        let llm = settings()
        llm.tool = .claude
        llm.executablePath = "/opt/claude"
        llm.extraArgs = "--verbose"
        llm.modelName = "opus"
        llm.tool = .gemini
        for llm in [llm, settings()] {
            XCTAssertEqual([llm.executablePath, llm.extraArgs, llm.modelName], ["", "", ""])
        }
    }

    /// Chosen in the old Live AI settings.
    func test_an_old_model_is_shown_in_settings_and_stays_with_its_ai() {
        defaults.set("claude", forKey: "llm.tool")
        defaults.set("claude-opus-4-1", forKey: "liveAI.model")
        let llm = settings()
        let live = LiveAISettings(defaults: defaults)
        llm.adoptModel(from: live)
        XCTAssertEqual(llm.modelName, "claude-opus-4-1")
        XCTAssertEqual(llm.model(for: .summary, liveAI: live), "claude-opus-4-1")
        llm.modelName = ""
        llm.adoptModel(from: LiveAISettings(defaults: defaults))
        XCTAssertEqual(llm.modelName, "", "moved only once")
        llm.modelName = "claude-opus-4-1"
        llm.tool = .gemini
        XCTAssertEqual(llm.model(for: .summary, liveAI: live), "flash")
    }

    func test_a_profiles_model_is_not_taken_over() {
        let llm = settings()
        llm.adoptModel(from: LiveAISettings(defaults: defaults, managed: ManagedSettings(liveAIModel: "haiku")))
        XCTAssertEqual(llm.modelName, "")
    }

    func test_the_check_in_settings_asks_for_the_chosen_model() async {
        let llm = settings()
        llm.tool = .cursor
        llm.executablePath = "/bin/echo"
        llm.modelName = "gpt-typo"
        await llm.runTest(liveAI: LiveAISettings(defaults: defaults))
        XCTAssertTrue(llm.lastTestResult?.command.contains("gpt-typo") == true, llm.lastTestResult?.command ?? "-")
    }

    func test_a_model_from_a_profile_wins() {
        let llm = settings()
        llm.tool = .claude
        llm.modelName = "opus"
        let live = LiveAISettings(defaults: defaults, managed: ManagedSettings(liveAIModel: "claude-haiku-4-5"))
        XCTAssertEqual(llm.model(for: .summary, liveAI: live), "claude-haiku-4-5")
    }
}
