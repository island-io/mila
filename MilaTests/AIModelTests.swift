import XCTest
@testable import Mila

@MainActor
final class AIModelTests: XCTestCase {
    /// Stands in for the user's Claude: what it does with each name.
    private final class FakeClaude: ClaudeModelLookup {
        var usesShortNames = false
        var answers: [String: String] = [:]
        func answering(_ model: String, executablePath: String) async -> String? { answers[model] }
        func forget() {}
    }

    private let suite = "AIModelTests"
    private var defaults: UserDefaults!
    private var llm: LLMSettings!
    private var live: LiveAISettings!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        llm = LLMSettings(defaults: defaults, apiKeyKeychainKey: "AIModelTests.key")
        live = LiveAISettings(defaults: defaults)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private static let refusal = LLMRunnerError.nonZeroExit(
        code: 1, stderr: "There's an issue with the selected model (x). It may not exist or you may not have access to it.")

    /// The names a job is tried with, when the program refuses `refused`.
    private func tried(_ job: LLMSettings.Job, refused: [String?] = [], error: Error = refusal) async -> [String?] {
        var names: [String?] = []
        _ = try? await llm.withModel(llm.modelChoice(for: job, liveAI: live)) { name -> String in
            names.append(name)
            if refused.contains(name) { throw error }
            return "ok"
        }
        return names
    }

    // MARK: - Which model

    /// Settings must not say that the chosen model does what Haiku does.
    func test_settings_says_what_the_model_is_used_for() {
        let all = "For summaries, names and drawings"
        for tool in [LLMTool.claude, .cursor, .gemini, .agy, .openaiCompatible] {
            llm.tool = tool
            let isSame = llm.modelChoice(for: .short, liveAI: live) == llm.modelChoice(for: .summary, liveAI: live)
            XCTAssertEqual(isSame, tool != .claude, "\(tool)")
            XCTAssertEqual(llm.modelUse(liveAI: live), tool == .claude
                           ? all + ". Small jobs, like who is speaking, use Haiku." : all, "\(tool)")
        }
        llm.tool = .claude
        llm.modelName = "claude-opus-5-6"
        XCTAssertEqual(llm.modelUse(liveAI: live), all)
    }

    func test_sorting_uses_claudes_cheapest_model_and_the_same_as_ever_elsewhere() {
        llm.tool = .claude
        XCTAssertEqual(llm.model(for: .sorting, liveAI: live), "claude-haiku-5-5")
        llm.modelName = "claude-opus-5-6"
        XCTAssertEqual(llm.model(for: .sorting, liveAI: live), "claude-haiku-5-5")
        XCTAssertEqual(llm.model(for: .summary, liveAI: live), "claude-opus-5-6")
        llm.extraArgs = "--model=opus"
        XCTAssertNil(llm.model(for: .sorting, liveAI: live), "the user's own option decides")
        llm.extraArgs = ""
        let managed = LiveAISettings(defaults: defaults, managed: ManagedSettings(liveAIModel: "claude-sonnet-5"))
        XCTAssertEqual(llm.model(for: .sorting, liveAI: managed), "claude-sonnet-5")
        for tool in [LLMTool.cursor, .gemini, .agy] {
            llm.tool = tool
            XCTAssertEqual(llm.model(for: .sorting, liveAI: live), llm.model(for: .summary, liveAI: live), "\(tool)")
            llm.modelName = "mine"
            XCTAssertEqual(llm.model(for: .sorting, liveAI: live), "mine", "\(tool)")
        }
    }

    func test_a_program_that_refuses_the_default_gets_another_one() async {
        llm.tool = .claude
        let refused = await tried(.summary, refused: ["claude-sonnet-5-6"])
        XCTAssertEqual(refused, ["claude-sonnet-5-6", "sonnet"])
        let fine = await tried(.summary)
        XCTAssertEqual(fine, ["claude-sonnet-5-6"])
        let all = await tried(.summary, refused: ["claude-sonnet-5-6", "sonnet"])
        XCTAssertEqual(all, ["claude-sonnet-5-6", "sonnet"], "and then the error is shown")
        llm.tool = .gemini
        let gemini = await tried(.short, refused: ["flash"])
        XCTAssertEqual(gemini, ["flash", nil])
        llm.tool = .cursor
        let cursor = await tried(.short, refused: ["claude-sonnet-5-6-medium"])
        XCTAssertEqual(cursor, ["claude-sonnet-5-6-medium", "auto"])
    }

    func test_a_chosen_model_is_never_swapped() async {
        llm.tool = .claude
        llm.claudeModels = {
            let claude = FakeClaude()
            claude.answers = ["claude-opus-5-6": "claude-sonnet-5"]
            return claude
        }()
        llm.modelName = "claude-opus-5-6"
        let names = await tried(.summary, refused: ["claude-opus-5-6"])
        XCTAssertEqual(names, ["claude-opus-5-6"])
    }

    func test_other_failures_are_not_tried_again() async {
        llm.tool = .claude
        for error: Error in [LLMRunnerError.nonZeroExit(code: 1, stderr: "Not logged in"),
                             LLMRunnerError.nonZeroExit(code: 1, stderr: "Claude usage limit reached. This model is not available"),
                             CancellationError()] {
            let names = await tried(.summary, refused: ["claude-sonnet-5-6"], error: error)
            XCTAssertEqual(names, ["claude-sonnet-5-6"], "\(error)")
        }
    }

    // MARK: - What Claude really answers with

    func test_a_model_claude_quietly_swaps_is_passed_over() async {
        llm.tool = .claude
        let claude = FakeClaude()
        llm.claudeModels = claude
        claude.answers = ["claude-haiku-5-5": "claude-opus-5-5", "haiku": "claude-haiku-4-5-20251001"]
        var names = await tried(.sorting)
        XCTAssertEqual(names, ["haiku"])
        claude.answers["haiku"] = "claude-opus-5-5"
        names = await tried(.sorting)
        XCTAssertEqual(names, ["claude-sonnet-5-6"])
        claude.answers = [:]
        names = await tried(.sorting)
        XCTAssertEqual(names, ["claude-haiku-5-5"], "it couldn't be told")
    }

    func test_settings_say_which_model_answers_instead() async {
        llm.tool = .claude
        let claude = FakeClaude()
        llm.claudeModels = claude
        claude.answers = ["claude-sonnet-5-6": "claude-sonnet-5-6"]
        var other = await llm.otherModelAnswering(liveAI: live)
        XCTAssertNil(other)
        claude.answers = ["claude-sonnet-5-6": "claude-opus-5-5", "sonnet": "claude-sonnet-5"]
        other = await llm.otherModelAnswering(liveAI: live)
        XCTAssertEqual(other, "claude-sonnet-5")
        llm.modelName = "claude-haiku-5-5"
        claude.answers = ["claude-haiku-5-5": "claude-opus-5-5"]
        other = await llm.otherModelAnswering(liveAI: live)
        XCTAssertEqual(other, "claude-opus-5-5")
    }

    func test_a_company_that_decides_the_models_gets_the_short_names() async {
        llm.tool = .claude
        let claude = FakeClaude()
        claude.usesShortNames = true
        claude.answers = ["sonnet": "us.anthropic.claude-sonnet-4-5-20250929-v1:0"]
        llm.claudeModels = claude
        XCTAssertEqual(llm.modelChoice(for: .summary, liveAI: live).names, ["sonnet"])
        XCTAssertEqual(llm.modelChoice(for: .sorting, liveAI: live).names, ["haiku", "sonnet"])
        let other = await llm.otherModelAnswering(liveAI: live)
        XCTAssertEqual(other.map { AIModels.name(of: $0, in: []) }, "Sonnet 4.5")
    }

    func test_company_setups_are_seen_in_the_environment_and_in_claudes_settings() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("AIModelTests-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"env":{"CLAUDE_CODE_USE_BEDROCK":"1"}}"#.utf8).write(to: file)
        XCTAssertTrue(ClaudeModels.usesShortNames(environment: [:], files: [file.path]))
        XCTAssertTrue(ClaudeModels.usesShortNames(environment: ["ANTHROPIC_DEFAULT_SONNET_MODEL": "x"], files: []))
        XCTAssertFalse(ClaudeModels.usesShortNames(environment: ["CLAUDE_CODE_USE_VERTEX": "0"], files: ["/nowhere"]))
    }

    func test_claude_is_asked_which_model_it_will_use_in_an_empty_folder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AIModelTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let program = folder.appendingPathComponent("claude")
        try Data("""
            #!/bin/sh
            echo "$PWD" >> "\(folder.path)/calls"
            echo '{"type":"system","subtype":"init","model":"claude-opus-5-5"}'
            """.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let claude = ClaudeModels()
        for _ in 0..<2 {
            let model = await claude.answering("claude-haiku-5-5", executablePath: program.path)
            XCTAssertEqual(model, "claude-opus-5-5")
        }
        let calls = try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.count, 1, "asked once")
        XCTAssertTrue(calls.first?.hasSuffix("/llm-sandbox") == true, "\(calls)")
        claude.forget()
        _ = await claude.answering("claude-haiku-5-5", executablePath: program.path)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").count, 2)
    }

    func test_same_model() {
        for (asked, answering, same) in [
            ("claude-haiku-5-5", "claude-haiku-5-5-20260901", true),
            ("claude-sonnet-5-6", "us.anthropic.claude-sonnet-5-6-v1:0", true),
            ("claude-sonnet-5-6[1m]", "claude-sonnet-5-6", true),
            ("haiku", "claude-haiku-4-5-20251001", true),
            ("claude-sonnet-5", "claude-sonnet-5-6", false),
            ("claude-sonnet-5", "claude-sonnet-5-20260101", true),
            ("claude-haiku-5-5", "claude-opus-5-5", false),
        ] {
            XCTAssertEqual(AIModels.isSame(asked, answering), same, "\(asked) \(answering)")
        }
    }

    // MARK: - What a program says

    /// Claude 2.1.282 runs models newer than itself and notes it on stderr.
    func test_claudes_note_about_a_new_model_hides_no_reason() async {
        let note = #"[claude-code:unrecognized_model] {"model":"claude-sonnet-5-6"}"# + "\n"
        XCTAssertEqual(LLMRunner.failureText(stdout: "Not logged in", stderr: note), "Not logged in")
        XCTAssertEqual(LLMRunner.failureText(stdout: "", stderr: note + "Real reason"), "Real reason")
        XCTAssertFalse(LLMRunner.refusedModel(LLMRunnerError.nonZeroExit(
            code: 1, stderr: LLMRunner.failureText(stdout: "", stderr: note))))
    }

    func test_refusals() {
        for text in ["Cannot use this model: x. Available models: " + String(repeating: "auto, ", count: 900),
                     "ModelNotFoundError: Requested entity was not found.",
                     "Model claude-sonnet-5-6 not found",
                     "API Error: 400 The provided model identifier is invalid.",
                     "claude-sonnet-5-6 is not available on your Vertex deployment",
                     "This version of Claude does not support this model"] {
            XCTAssertTrue(LLMRunner.refusedModel(LLMRunnerError.nonZeroExit(code: 1, stderr: text)), String(text.prefix(60)))
        }
        for text in ["Connection error", "Please run /login", "command not found"] {
            XCTAssertFalse(LLMRunner.refusedModel(LLMRunnerError.nonZeroExit(code: 1, stderr: text)), text)
        }
    }

    // MARK: - Lists

    func test_a_programs_list_is_read() {
        let models = AIModels.printed("""
        Available models

        auto - Auto (default)
        gpt-6-luna-medium - GPT-6 Luna
        gemini-helium-xhigh

        Tip: use --model <id> to pick one.
        """)
        XCTAssertEqual(models, [AIModel(id: "auto", name: "Auto"), AIModel(id: "gpt-6-luna-medium", name: "GPT-6 Luna"),
                                AIModel(id: "gemini-helium-xhigh", name: "gemini-helium-xhigh")])
    }

    func test_a_servers_list_leaves_out_what_cant_write() {
        let data = Data(#"{"data":[{"id":"whisper-1"},{"id":"gpt-6-luna","name":"GPT-6 Luna"},{"id":"text-embedding-3"}]}"#.utf8)
        XCTAssertEqual(AIModels.served(data), [AIModel(id: "gpt-6-luna", name: "GPT-6 Luna")])
        XCTAssertEqual(AIModels.served(Data("<html>".utf8)), [])
    }

    func test_a_server_is_asked_for_its_list() async {
        let transport = ListTransport()
        let models = await AIModels.live(.openaiCompatible, executablePath: "", address: "https://example.test/v1/",
                                         key: "k", transport: transport)
        XCTAssertEqual(models.map(\.id), ["m1"])
        let request = await transport.request
        XCTAssertEqual(request?.url?.absoluteString, "https://example.test/v1/models")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
    }

    private actor ListTransport: OpenAITransport {
        var request: URLRequest?
        func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            self.request = request
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"data":[{"id":"m1"}]}"#.utf8))
        }
    }

    func test_the_menu_shows_what_is_there_and_always_the_chosen_one() {
        func menu(_ live: [String], chosen: String, _ provider: OpenAIProvider) -> [String] {
            AIModels.menu(provider.models, live: live.map { AIModel(id: $0, name: $0) }, chosen: chosen).map(\.id)
        }
        XCTAssertEqual(menu([], chosen: "gpt-6-luna", .openai), OpenAIProvider.openai.models.map(\.id))
        XCTAssertEqual(menu(["gemma4:latest", "qwen3.5"], chosen: "gemma4", .ollamaLocal), ["gemma4", "qwen3.5"])
        XCTAssertEqual(menu(["qwen3.5"], chosen: "gemma4", .ollamaLocal), ["gemma4", "qwen3.5"])
        XCTAssertEqual(menu(["gemma4:latest"], chosen: "gemma4:latest", .ollamaLocal), ["gemma4:latest"])
        let many = (0..<40).map { "m\($0)" } + ["gpt-6.1-terra"]
        XCTAssertEqual(menu(many, chosen: "mine", .openai), ["gpt-6.1-terra", "mine"])
    }

    // MARK: - Models that are gone

    private func stored(_ model: String, provider: OpenAIProvider, address: String? = nil) -> LLMSettings {
        defaults.removePersistentDomain(forName: suite)
        defaults.set(provider.rawValue, forKey: "llm.openai.provider")
        defaults.set(address ?? provider.baseURL, forKey: "llm.openai.baseURL")
        defaults.set(model, forKey: "llm.openai.modelName")
        return LLMSettings(defaults: defaults, apiKeyKeychainKey: "AIModelTests.key")
    }

    func test_a_default_that_is_gone_moves_to_the_new_one_and_a_choice_stays() {
        XCTAssertEqual(stored("llama-3.3-70b-versatile", provider: .groq).openAIModelName, "openai/gpt-oss-120b")
        XCTAssertEqual(defaults.string(forKey: "llm.openai.modelName"), "openai/gpt-oss-120b")
        XCTAssertEqual(stored("deepseek-chat", provider: .deepseek).openAIModelName, "deepseek-flash")
        XCTAssertEqual(stored("gpt-5", provider: .openai).openAIModelName, "gpt-5")
        XCTAssertEqual(stored("llama3.1", provider: .ollamaLocal).openAIModelName, "llama3.1", "it is on this Mac")
        XCTAssertEqual(stored("gpt-4o-mini", provider: .openai, address: "https://proxy.test/v1").openAIModelName, "gpt-4o-mini")

        let settings = stored("gpt-4o-mini", provider: .openai)
        XCTAssertEqual(settings.openAIModelName, "gpt-6-luna")
        settings.openAIModelName = "gpt-4o-mini"
        XCTAssertEqual(LLMSettings(defaults: defaults, apiKeyKeychainKey: "AIModelTests.key").openAIModelName,
                       "gpt-4o-mini", "typed again, so it is a choice")
    }

    func test_another_service_replaces_an_old_default() {
        var endpoint = ModelEndpoint()
        endpoint.choose(.openai)
        endpoint.model = "gpt-4o-mini"
        endpoint.choose(.groq)
        XCTAssertEqual(endpoint.model, "openai/gpt-oss-120b")
    }
}
