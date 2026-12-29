import XCTest
@testable import Mila

/// Guards the upgrade path for Settings → AI.
///
/// `LLMSettings` and `LiveAISettings` save to `UserDefaults` under fixed
/// string keys. Renaming one would silently reset an upgrading user's tool,
/// prompts or language. So every key is written out here, in both directions:
/// a value already on disk is used at launch, and a change writes that key.
///
/// The output language and the summary prompt keep their `liveAI.` keys,
/// where they have always been.
@MainActor
final class AISettingsKeyCompatibilityTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    /// Isolated Keychain item so constructing an OpenAI-configured
    /// `LLMSettings` never reads or writes the real app's stored token.
    private var keychainKey: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "AISettingsKeyCompatibilityTests.\(UUID())"
        defaults = UserDefaults(suiteName: suiteName)
        keychainKey = "AISettingsKeyCompatibilityTests.\(UUID())"
    }

    override func tearDown() async throws {
        if let suiteName { defaults.removePersistentDomain(forName: suiteName) }
        try await super.tearDown()
    }

    private func makeLLM() -> LLMSettings {
        LLMSettings(defaults: defaults, apiKeyKeychainKey: keychainKey)
    }

    // MARK: - Provider section (shared by every AI feature)

    func test_provider_keys_are_adopted_from_existing_defaults() {
        // Simulate a user who configured the old, separate "LLM" tab.
        defaults.set("cursor", forKey: "llm.tool")
        defaults.set("/opt/homebrew/bin/cursor-agent", forKey: "llm.executablePath")
        defaults.set("--model sonnet", forKey: "llm.extraArgs")
        defaults.set(600.0, forKey: "llm.cli.timeout")

        let llm = makeLLM()

        XCTAssertEqual(llm.tool, .cursor)
        XCTAssertEqual(llm.executablePath, "/opt/homebrew/bin/cursor-agent")
        XCTAssertEqual(llm.extraArgs, "--model sonnet")
        XCTAssertEqual(llm.cliTimeout, 600.0)
    }

    func test_provider_keys_adopt_agy_tool() {
        defaults.set("agy", forKey: "llm.tool")
        let llm = makeLLM()
        XCTAssertEqual(llm.tool, .agy)
    }

    func test_provider_edits_write_the_documented_keys() {
        let llm = makeLLM()

        llm.tool = .claude
        llm.executablePath = "/usr/local/bin/claude"
        llm.extraArgs = "--verbose"
        llm.cliTimeout = 120

        XCTAssertEqual(defaults.string(forKey: "llm.tool"), "claude")
        XCTAssertEqual(defaults.string(forKey: "llm.executablePath"), "/usr/local/bin/claude")
        XCTAssertEqual(defaults.string(forKey: "llm.extraArgs"), "--verbose")
        XCTAssertEqual(defaults.double(forKey: "llm.cli.timeout"), 120)
    }

    func test_openAI_endpoint_keys_round_trip() {
        defaults.set("groq", forKey: "llm.openai.provider")
        defaults.set("https://api.groq.com/openai/v1", forKey: "llm.openai.baseURL")
        defaults.set("llama-3.3-70b-versatile", forKey: "llm.openai.modelName")

        let llm = makeLLM()
        XCTAssertEqual(llm.openAIProvider, .groq)
        XCTAssertEqual(llm.openAIBaseURL, "https://api.groq.com/openai/v1")
        XCTAssertEqual(llm.openAIModelName, "llama-3.3-70b-versatile")

        llm.openAIProvider = .deepseek
        llm.openAIBaseURL = "https://api.deepseek.com/v1"
        llm.openAIModelName = "deepseek-chat"

        XCTAssertEqual(defaults.string(forKey: "llm.openai.provider"), "deepseek")
        XCTAssertEqual(defaults.string(forKey: "llm.openai.baseURL"), "https://api.deepseek.com/v1")
        XCTAssertEqual(defaults.string(forKey: "llm.openai.modelName"), "deepseek-chat")
    }

    // MARK: - Per-feature sections

    func test_name_prompt_and_about_me_round_trip() {
        defaults.set("Give me a title", forKey: "llm.name.prompt")
        defaults.set("I run the design team", forKey: "llm.about")
        defaults.set("opus", forKey: "llm.model")

        let llm = makeLLM()
        XCTAssertEqual(llm.namePrompt, "Give me a title")
        XCTAssertEqual(llm.aboutMe, "I run the design team")
        XCTAssertEqual(llm.modelName, "opus")

        llm.namePrompt = "Three words only"
        llm.aboutMe = "I run sales"
        llm.modelName = "haiku"
        XCTAssertEqual(defaults.string(forKey: "llm.name.prompt"), "Three words only")
        XCTAssertEqual(defaults.string(forKey: "llm.about"), "I run sales")
        XCTAssertEqual(defaults.string(forKey: "llm.model"), "haiku")
    }

    // MARK: - Controls the merge moved between sections

    func test_outputLanguage_still_uses_the_liveAI_key() {
        defaults.set("he", forKey: "liveAI.outputLanguage")
        XCTAssertEqual(LiveAISettings(defaults: defaults).outputLanguage, .hebrew)

        let live = LiveAISettings(defaults: defaults)
        live.outputLanguage = .english
        XCTAssertEqual(defaults.string(forKey: "liveAI.outputLanguage"), "en")

        for (stored, expected) in [("auto", "Auto"), ("fr", "French"), ("klingon", "Auto")] {
            defaults.set(stored, forKey: "liveAI.outputLanguage")
            XCTAssertEqual(LiveAISettings(defaults: defaults).outputLanguage.displayName, expected)
        }
    }

    func test_summaryPrompt_still_uses_the_liveAI_key() {
        defaults.set("Summarize in one line", forKey: "liveAI.summaryPrompt")
        XCTAssertEqual(LiveAISettings(defaults: defaults).summaryPrompt,
                       "Summarize in one line")

        let live = LiveAISettings(defaults: defaults)
        live.summaryPrompt = "Bullet points only"
        XCTAssertEqual(defaults.string(forKey: "liveAI.summaryPrompt"), "Bullet points only")
    }

    func test_liveAI_section_keys_round_trip() {
        defaults.set(false, forKey: "liveAI.enabled")
        defaults.set("claude-haiku-4-5", forKey: "liveAI.model")
        defaults.set(true, forKey: "liveAI.backgroundMode")

        let live = LiveAISettings(defaults: defaults)
        XCTAssertFalse(live.enabled)
        XCTAssertEqual(live.model, "claude-haiku-4-5")
        XCTAssertTrue(live.backgroundMode)

        live.enabled = true
        XCTAssertTrue(defaults.bool(forKey: "liveAI.enabled"))
    }

    // MARK: - Tab identity

    func test_settingsPages_areInTheirSidebarOrder() {
        XCTAssertEqual(SettingsTab.allCases.map(\.title),
                       ["AI", "Calendar", "After meetings", "Recording", "Speakers", "General", "Storage"])
    }

    /// `MilaUITests` hardcode these strings, because that target can't import
    /// the app's types. Nothing else keeps the two in step.
    func test_settingsPages_haveTheIdentifiersTheUITestsUse() {
        XCTAssertEqual(SettingsTab.allCases.map(\.accessibilityID), [
            "settings.section.ai", "settings.section.calendar", "settings.section.afterMeetings",
            "settings.section.recording", "settings.section.speakers", "settings.section.general",
            "settings.section.storage",
        ])
    }

    /// A 200-point sidebar has to leave every page room for a row's text and
    /// its control.
    func test_narrowestSettingsWindow_leavesRoomForThePages() {
        XCTAssertGreaterThanOrEqual(SettingsView.minWindowWidth - 200, 560)
        XCTAssertGreaterThanOrEqual(SettingsView.idealWindowWidth, SettingsView.minWindowWidth)
    }

    // MARK: - Controls the two-tab split moved between screens

    func test_timeout_default_matches_the_reset_button() {
        // Settings → AI's "Reset" writes `LLMSettings.defaultTimeout`.
        // If that drifted from the value used when nothing is persisted, Reset
        // would quietly move users to a different timeout than a fresh install.
        XCTAssertEqual(makeLLM().cliTimeout, LLMSettings.defaultTimeout)
        XCTAssertEqual(LLMSettings.defaultTimeout, 300)

        // And it still round-trips through the documented key.
        let llm = makeLLM()
        llm.cliTimeout = 450
        XCTAssertEqual(defaults.double(forKey: "llm.cli.timeout"), 450)
    }
}
