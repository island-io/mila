import Foundation
import Combine
import os

private let modelLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "LLMSettings")

/// A closed set of OpenAI-compatible `/v1/chat/completions` providers. Each
/// ships a base URL and a default model name so the Settings UI can offer
/// working one-click presets, with `.custom` for anything else that speaks
/// the same protocol.
///
/// There is deliberately **no** single hardcoded model fallback: every
/// non-custom preset carries its own `defaultModelName` (see AC-PRESET-06).
/// The locale-aware default-model mechanism in `ModelManager` applies to
/// Whisper *transcription* models only and is not reused here.
enum OpenAIProvider: String, CaseIterable, Identifiable, Codable {
    case ollamaLocal
    case ollamaCloud
    case openai
    case openrouter
    case groq
    case deepseek
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ollamaLocal:  return "Ollama (local)"
        case .ollamaCloud:  return "Ollama Cloud"
        case .openai:       return "OpenAI"
        case .openrouter:   return "OpenRouter"
        case .groq:         return "Groq"
        case .deepseek:     return "DeepSeek"
        case .custom:       return "Custom"
        }
    }

    /// Base URL the client appends `chat/completions` to. Empty for `.custom`
    /// (the user supplies it).
    var baseURL: String {
        switch self {
        case .ollamaLocal:  return "http://localhost:11434/v1"
        case .ollamaCloud:  return "https://ollama.com/v1"
        case .openai:       return "https://api.openai.com/v1"
        case .openrouter:   return "https://openrouter.ai/api/v1"
        case .groq:         return "https://api.groq.com/openai/v1"
        case .deepseek:     return "https://api.deepseek.com/v1"
        case .custom:       return ""
        }
    }

    /// Whether the endpoint expects a Bearer token. A local Ollama server has
    /// no auth by default; every hosted provider does.
    var requiresAPIKey: Bool { self != .ollamaLocal }

    /// Per-preset default model name. Empty for `.custom` (user-supplied).
    var defaultModelName: String { models.first?.id ?? "" }

    /// What the menu offers, the default first. See `AIModels`.
    var models: [AIModel] {
        switch self {
        case .ollamaLocal:
            return [AIModel(id: "gemma4", name: "Gemma 4")]
        case .ollamaCloud:
            return [AIModel(id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash"),
                    AIModel(id: "gpt-oss:120b", name: "GPT-OSS 120B"),
                    AIModel(id: "gemma4:31b", name: "Gemma 4 31B")]
        case .openai:
            return [AIModel(id: "gpt-6-luna", name: "GPT-6 Luna"),
                    AIModel(id: "gpt-6.1-terra", name: "GPT-6.1 Terra"),
                    AIModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol"),
                    AIModel(id: "gpt-6.3-astra", name: "GPT-6.3 Astra")]
        case .openrouter:
            return [AIModel(id: "openai/gpt-6-luna", name: "GPT-6 Luna"),
                    AIModel(id: "anthropic/claude-haiku-5.5", name: "Claude Haiku 5.5"),
                    AIModel(id: "google/gemini-3.8-flash", name: "Gemini 3.8 Flash"),
                    AIModel(id: "anthropic/claude-sonnet-5.6", name: "Claude Sonnet 5.6")]
        case .groq:
            return [AIModel(id: "openai/gpt-oss-120b", name: "GPT-OSS 120B"),
                    AIModel(id: "openai/gpt-oss-20b", name: "GPT-OSS 20B")]
        case .deepseek:
            return [AIModel(id: "deepseek-flash", name: "DeepSeek Flash"),
                    AIModel(id: "deepseek-v4-pro", name: "DeepSeek V4 Pro")]
        case .custom:
            return []
        }
    }

    /// What Mila filled in here up to 2.0. Nobody had to choose it.
    var oldDefaultModelName: String {
        switch self {
        case .ollamaLocal, .ollamaCloud: return "llama3.1"
        case .openai: return "gpt-4o-mini"
        case .openrouter: return "openai/gpt-4o-mini"
        case .groq: return "llama-3.3-70b-versatile"
        case .deepseek: return "deepseek-chat"
        case .custom: return ""
        }
    }
}

/// Which local LLM CLI Mila will shell out to for naming
/// recordings and running post-recording actions. We deliberately keep this
/// to a closed set of known CLIs so the Settings UI can show working
/// defaults + concrete examples — supporting arbitrary CLIs would force the
/// user to know shell-quoting rules.
enum LLMTool: String, CaseIterable, Identifiable, Codable {
    case none
    case claude
    case cursor
    case gemini
    case agy
    case openaiCompatible = "openai_compatible"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none:            return "Off"
        case .claude:          return "Claude (claude CLI)"
        case .cursor:          return "Cursor (cursor-agent CLI)"
        case .gemini:          return "Gemini (gemini CLI)"
        case .agy:             return "Antigravity (agy CLI)"
        case .openaiCompatible: return "OpenAI Compatible"
        }
    }

    /// The name to use in a sentence.
    var assistantName: String {
        switch self {
        case .none:             return "AI"
        case .claude:           return "Claude"
        case .cursor:           return "Cursor"
        case .gemini:           return "Gemini"
        case .agy:              return "Antigravity"
        case .openaiCompatible: return "Your model"
        }
    }

    /// Default executable name (looked up via the user's `$PATH`). Empty for
    /// `.openaiCompatible` — the HTTP branch in `LLMRunner.run` returns before
    /// `resolveExecutable` is ever reached for this case.
    var executableName: String {
        switch self {
        case .none:            return ""
        case .claude:          return "claude"
        case .cursor:          return "cursor-agent"
        case .gemini:          return "gemini"
        case .agy:             return "agy"
        case .openaiCompatible: return ""
        }
    }

    /// Arguments for a one-shot, non-interactive print. Both `claude -p` and
    /// `cursor-agent -p` accept a prompt argument and stream the answer to
    /// stdout, exiting when done.
    ///
    /// `cursor-agent` also requires `-f` (force / trust the current working
    /// directory) in non-interactive mode — without it, the very first
    /// run bails with "Workspace Trust Required". We always pass it because
    /// the cwd is whatever launchd handed Mila, the user never
    /// sees it, and we're only asking the LLM to read a transcript.
    ///
    /// `model`, when non-empty, picks a specific model instead of the CLI's
    /// default — used by Live AI mode to pin a cheap model (Haiku) for
    /// the high-frequency action-item loop without changing the user's
    /// global CLI default.
    ///
    /// `session`, when non-`.none`, attaches the invocation to a named
    /// Claude conversation. Two modes:
    ///   * `.new(uuid)` → pass `--session-id <uuid>`; claude CREATES the
    ///     conversation. Reusing the same uuid later via `--session-id`
    ///     fails with "Session ID is already in use."
    ///   * `.resume(uuid)` → pass `--resume <uuid>`; claude continues
    ///     an existing conversation with all prior turns + responses in
    ///     scope.
    ///
    /// cursor-agent has no documented equivalent in `-p` mode and any
    /// session value is silently ignored for that tool.
    func arguments(prompt: String,
                   model: String? = nil,
                   session: LLMSession = .none) -> [String] {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasModel = !(trimmedModel?.isEmpty ?? true)
        switch self {
        case .none:            return []
        case .openaiCompatible: return []   // HTTP path never spawns a process
        case .claude:
            var args: [String] = ["-p", prompt]
            if hasModel, let m = trimmedModel {
                args.append(contentsOf: ["--model", m])
            }
            switch session {
            case .none:
                break
            case .new(let id):
                args.append(contentsOf: ["--session-id", id.uuidString])
            case .resume(let id):
                args.append(contentsOf: ["--resume", id.uuidString])
            }
            return args
        case .cursor:
            var args: [String] = ["-p", "-f", prompt]
            if hasModel, let m = trimmedModel {
                args.append(contentsOf: ["--model", m])
            }
            // session intentionally ignored — see doc above.
            return args
        case .gemini:
            // `gemini -p <prompt>` runs one-shot and streams the answer to
            // stdout. `--skip-trust` is the gemini analogue of cursor's `-f`:
            // we always launch in an isolated, empty sandbox dir (for TCC
            // safety) which gemini treats as an untrusted workspace and
            // otherwise refuses to run in headless mode. `-m` pins a model
            // (e.g. gemini-2.5-flash); the CLI's configured default is used
            // when omitted.
            var args: [String] = ["-p", prompt, "--skip-trust"]
            if hasModel, let m = trimmedModel {
                args.append(contentsOf: ["-m", m])
            }
            // session intentionally ignored — gemini's -p mode has no
            // documented conversation-resume flag.
            return args
        case .agy:
            // `agy -p <prompt>` runs one-shot and prints the answer to
            // stdout. `--model` pins a specific model (e.g. gemini-3.8-flash-high);
            // the CLI's configured default is used when omitted.
            var args: [String] = ["-p", prompt]
            if hasModel, let m = trimmedModel {
                args.append(contentsOf: ["--model", m])
            }
            // session intentionally ignored — agy's -p mode has no
            // documented conversation-resume flag.
            return args
        }
    }
}

/// Stateful-conversation mode for the LLM CLI. See
/// `LLMTool.arguments(prompt:model:session:)`.
enum LLMSession: Equatable {
    case none
    case new(UUID)
    case resume(UUID)
}

/// Service, address, model and key of "Another model".
struct ModelEndpoint: Equatable {
    var provider: OpenAIProvider = .custom
    var address = ""
    var model = ""
    var key = ""

    /// Fills in what `service` needs. An address or model the user typed
    /// stays. A key is never sent to another address than it was typed for.
    mutating func choose(_ service: OpenAIProvider) {
        if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || address == provider.baseURL {
            if address != service.baseURL { key = "" }
            address = service.baseURL
        }
        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || [provider.defaultModelName, provider.oldDefaultModelName].contains(model) {
            model = service.defaultModelName
        }
        provider = service
    }
}

/// Which AI Mila is connected to, and how it is asked.
///
/// There is one choice: connected or not (#503). Connected means Mila
/// summarizes, names and files every new recording by itself, so callers
/// that work without being asked check `runsByItself`, and things the user
/// clicked check `isConfigured`.
@MainActor
final class LLMSettings: ObservableObject {
    @Published var tool: LLMTool {
        didSet {
            guard tool != oldValue else { return }
            let hadAI = isReady(oldValue)
            defaults.set(tool.rawValue, forKey: Keys.tool)
            // They belong to the program they were typed for.
            executablePath = ""
            extraArgs = ""
            // A `.milaconfig` can name a Claude model before anything is
            // connected.
            if !(oldValue == .none && tool == .claude) { modelName = "" }
            // Defer the Keychain read until the user actually selects the
            // OpenAI tool — local/CLI-only users never trigger the macOS
            // Keychain prompt. Mirrors `RemoteTranscriptionSettings.backend`.
            if tool == .openaiCompatible { loadOpenAIAPIKeyIfNeeded() }
            // Another AI has its own limit, and picking one is an answer to
            // the notice.
            noteSuccess()
            if tool == .none {
                keepAIOff()
            } else {
                turnOnAutomaticAI()
                if !hadAI, isConfigured { startWithThisAI() }
            }
        }
    }

    /// Optional override of the CLI executable path. When empty we rely on
    /// the system `$PATH` — convenient on dev machines, less so for users
    /// who installed claude/cursor in a non-shell-default location (e.g.
    /// `~/.local/bin`).
    @Published var executablePath: String {
        didSet {
            guard executablePath != oldValue else { return }
            defaults.set(executablePath, forKey: Keys.executablePath)
        }
    }

    @Published var namePrompt: String {
        didSet { defaults.set(namePrompt, forKey: Keys.namePrompt) }
    }

    /// Value `cliTimeout` falls back to when nothing is persisted, and the
    /// value Settings → AI's "Reset" restores. Named rather than
    /// repeated as a literal so the two can't drift apart.
    static let defaultTimeout: TimeInterval = 300

    /// The longest one call may take before Mila stops it.
    @Published var cliTimeout: TimeInterval {
        didSet {
            guard cliTimeout != oldValue else { return }
            defaults.set(cliTimeout, forKey: Keys.cliTimeout)
        }
    }

    /// Optional path to a text or Markdown file sent ahead of the summary
    /// prompt on every automatic summary: who the people are, product and
    /// project names, house style. Empty means off. The file is read at send
    /// time, so editing it needs no trip to Settings. See
    /// `SummaryPromptContext.loadContextFile` for what happens when the file
    /// is missing or too large (the summary still runs, without it).
    @Published var summaryContextFile: String {
        didSet {
            guard summaryContextFile != oldValue else { return }
            defaults.set(summaryContextFile, forKey: Keys.summaryContextFile)
        }
    }

    // MARK: - Working by itself

    /// Whether Mila may use the AI without being asked: after a recording,
    /// and at launch for work that was left over.
    var runsByItself: Bool {
        isConfigured && !needsAutomaticAINotice && !isPaused
    }

    /// The user had automatic summaries switched off before the switches
    /// went away. Nothing runs by itself until they have seen what changed
    /// and chosen (`turnOnAutomaticAI` or `keepAIOff`).
    @Published private(set) var needsAutomaticAINotice: Bool

    /// Whether to ask now. Without a working AI there is nothing to turn on.
    var asksAboutAutomaticAI: Bool { needsAutomaticAINotice && isConfigured }

    /// When an AI was last connected after a time without one, or the notice
    /// was answered. Recordings from before it are never sent by themselves.
    /// Nil: one was connected all along.
    private(set) var automaticSince: Date?

    /// Whether this recording was in Mila before the AI was connected. Check it
    /// wherever something is sent without being asked. False when the user
    /// asked for this transcript with an AI connected.
    func isFromBefore(_ recording: Recording) -> Bool {
        guard let automaticSince, !recording.wasAskedFor else { return false }
        return recording.arrivedAt < automaticSince
    }

    /// An AI was connected after a time without one.
    let connectedAfterBreak = PassthroughSubject<Void, Never>()

    private func startWithThisAI() {
        leaveEarlierRecordingsAlone()
        connectedAfterBreak.send()
    }

    private func leaveEarlierRecordingsAlone(now: Date = Date()) {
        // Whole seconds, as recordings.json saves dates: after a relaunch a
        // recording from the same second must not look older.
        let since = now.timeIntervalSince1970.rounded(.down)
        automaticSince = Date(timeIntervalSince1970: since)
        defaults.set(since, forKey: Keys.automaticSince)
    }

    /// Answers the notice.
    func turnOnAutomaticAI(now: Date = Date()) {
        guard needsAutomaticAINotice else { return }
        leaveEarlierRecordingsAlone(now: now)
        clearNotice()
    }

    func keepAIOff() {
        guard needsAutomaticAINotice else { return }
        clearNotice()
        tool = .none
    }

    private func clearNotice() {
        defaults.removeObject(forKey: Keys.automaticAINotice)
        needsAutomaticAINotice = false
    }

    /// Set while the AI says its usage limit was reached. Mila stops asking
    /// by itself until then instead of failing once per recording.
    @Published private(set) var pausedUntil: Date?
    private var pauseTask: Task<Void, Never>?

    var isPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }

    /// Tells the settings how a call Mila made by itself went wrong.
    func noteFailure(_ error: Error, pause: TimeInterval = 30 * 60) {
        guard Self.isUsageLimit(error) else { return }
        pausedUntil = Date().addingTimeInterval(pause)
        pauseTask?.cancel()
        pauseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            guard !Task.isCancelled else { return }
            self?.pausedUntil = nil
        }
    }

    /// An answer came back, so the limit is over.
    func noteSuccess() {
        guard pausedUntil != nil else { return }
        pauseTask?.cancel()
        pausedUntil = nil
    }

    nonisolated static func isUsageLimit(_ error: Error) -> Bool {
        switch error {
        case OpenAIRequestError.server(let status, let message):
            return status == 429 || AIConnector.saysLimitReached(message)
        case LLMRunnerError.nonZeroExit(_, let output):
            // The end only: a tool can print the whole prompt back first,
            // and a meeting may well be about a quota.
            return AIConnector.saysLimitReached(String(output.suffix(400)))
        default:
            return false
        }
    }

    // MARK: - Model

    /// What a call is for. `short` is a name, a folder or who is speaking:
    /// easy work, so Claude does it with its cheapest model unless the user
    /// picked one. `sorting` is many old recordings at once, which adds up, so
    /// there Claude always does.
    enum Job { case summary, short, sorting }

    /// Set by the app. Without it Claude is simply asked for its default.
    var claudeModels: ClaudeModelLookup?

    /// The model to ask for, or nil for the tool's own choice.
    func model(for job: Job, liveAI: LiveAISettings) -> String? { modelChoice(for: job, liveAI: liveAI).name }

    /// The same with what to try if the program refuses Mila's default. Run
    /// the call with `withModel`.
    func modelChoice(for job: Job, liveAI: LiveAISettings) -> ModelChoice {
        ModelChoice(tool: tool, names: modelNames(for: job, liveAI: liveAI))
    }

    private func modelNames(for job: Job, liveAI: LiveAISettings) -> [String?] {
        if tool == .openaiCompatible { return [openAIModelName.isEmpty ? nil : openAIModelName] }
        if liveAI.isManaged(.liveAIModel) { return [liveAI.model.isEmpty ? nil : liveAI.model] }
        if extraArgsNameModel { return [nil] }
        let haiku: [String?] = claudeModels?.usesShortNames == true
            ? ["haiku", "sonnet"] : [AIModels.haiku, "haiku", AIModels.sonnet]
        if job == .sorting, tool == .claude { return haiku }
        if !modelName.isEmpty { return [modelName] }
        switch tool {
        case .claude where job == .short: return haiku
        case .claude: return claudeModels?.usesShortNames == true ? ["sonnet"] : [AIModels.sonnet, "sonnet"]
        // Free plans have only "auto".
        case .cursor: return [AIModels.builtIn(.cursor)[0].id, "auto"]
        case .gemini: return [AIModels.builtIn(.gemini)[0].id, nil]
        case .none, .agy, .openaiCompatible: return [nil]
        }
    }

    /// What the model shown in Settings does.
    func modelUse(liveAI: LiveAISettings) -> String {
        let all = "For summaries, names and drawings"
        // Only Claude has a cheaper model for those. A new recording's name
        // usually comes with its summary.
        guard modelChoice(for: .short, liveAI: liveAI) != modelChoice(for: .summary, liveAI: liveAI) else { return all }
        return all + ". Small jobs, like who is speaking, use Haiku."
    }

    /// The user's own options come last on the command line, so they decide.
    var extraArgsNameModel: Bool {
        extraArgsTokens.contains { token in
            ["--model", "-m"].contains { token == $0 || token.hasPrefix($0 + "=") }
        }
    }

    /// Runs `call` with the model of `choice`. When Mila chose it and the
    /// program refuses it or would quietly use another one, the next is tried.
    /// A model the user or their organization chose is never replaced.
    func withModel<T: Sendable>(_ choice: ModelChoice,
                                _ call: @MainActor (String?) async throws -> T) async throws -> T {
        var names = choice.names[await firstAnswering(choice)...]
        while let name = names.popFirst() {
            do {
                return try await call(name)
            } catch where !names.isEmpty && !Task.isCancelled && LLMRunner.refusedModel(error) {
                modelLog.notice("\(choice.tool.rawValue, privacy: .public) refused the default model, trying another")
            }
        }
        // Never reached: the last one returns or throws.
        return try await call(nil)
    }

    private func firstAnswering(_ choice: ModelChoice) async -> Int {
        guard choice.tool == .claude, choice.names.count > 1, let claudeModels else { return 0 }
        for (index, name) in choice.names.enumerated() {
            guard let name, let answering = await claudeModels.answering(name, executablePath: executablePath),
                  !AIModels.isSame(name, answering) else { return index }
        }
        return choice.names.count - 1
    }

    /// The model Claude uses for summaries when it isn't the one Settings
    /// shows. nil when it is, or can't be told.
    func otherModelAnswering(liveAI: LiveAISettings) async -> String? {
        guard tool == .claude, !extraArgsNameModel, let claudeModels else { return nil }
        claudeModels.forget()
        let choice = modelChoice(for: .summary, liveAI: liveAI)
        guard let asked = choice.name, let name = choice.names[await firstAnswering(choice)],
              let answering = await claudeModels.answering(name, executablePath: executablePath) else { return nil }
        // Settings shows Mila's default by its full name, also when a company
        // decides what "sonnet" means.
        let shown = choice.names == ["sonnet"] && modelName.isEmpty ? AIModels.sonnet : asked
        return AIModels.isSame(shown, answering) ? nil : answering
    }

    /// Models used to be chosen in Live AI. Moves that choice here, where
    /// Settings shows it. Call at launch.
    func adoptModel(from liveAI: LiveAISettings) {
        guard !liveAI.isManaged(.liveAIModel), !liveAI.model.isEmpty,
              liveAI.model != LiveAISettings.defaultModel else { return }
        if modelName.isEmpty { modelName = liveAI.model }
        liveAI.model = LiveAISettings.defaultModel
    }

    // MARK: - Asking

    /// What the user wrote about themselves and their work. Sent before every
    /// prompt, so names and terms come out right.
    @Published var aboutMe: String {
        didSet {
            guard aboutMe != oldValue else { return }
            defaults.set(aboutMe, forKey: Keys.aboutMe)
        }
    }

    /// How every drawing should look, in the user's words. Empty: Mila's own way.
    @Published var drawingStyle: String {
        didSet {
            guard drawingStyle != oldValue else { return }
            defaults.set(drawingStyle, forKey: Keys.drawingStyle)
        }
    }

    /// The model the user picked. Empty means automatic, see `model(for:)`.
    @Published var modelName: String {
        didSet {
            guard modelName != oldValue else { return }
            defaults.set(modelName, forKey: Keys.modelName)
        }
    }

    /// Extra arguments added every time Mila runs the tool, written as in a
    /// shell (see `extraArgsTokens`).
    @Published var extraArgs: String {
        didSet {
            guard extraArgs != oldValue else { return }
            defaults.set(extraArgs, forKey: Keys.extraArgs)
        }
    }

    /// `extraArgs` parsed into an argv array, ready to hand to `LLMRunner`.
    var extraArgsTokens: [String] { LLMRunner.tokenizeArguments(extraArgs) }

    // MARK: - OpenAI-compatible endpoint

    /// Which OpenAI-compatible provider the user picked (drives the preset
    /// picker). Defaults to `.custom` so the base URL / model fields start
    /// empty and the user chooses a provider to fill them.
    @Published var openAIProvider: OpenAIProvider {
        didSet {
            guard openAIProvider != oldValue else { return }
            defaults.set(openAIProvider.rawValue, forKey: Keys.openAIProvider)
        }
    }

    @Published var openAIBaseURL: String {
        didSet {
            guard openAIBaseURL != oldValue else { return }
            defaults.set(openAIBaseURL, forKey: Keys.openAIBaseURL)
        }
    }

    @Published var openAIModelName: String {
        didSet {
            guard openAIModelName != oldValue else { return }
            defaults.set(openAIModelName, forKey: Keys.openAIModelName)
        }
    }

    /// Bearer token for the OpenAI-compatible endpoint. Stored in the
    /// **Keychain**, never `UserDefaults` — mirrors `RemoteTranscriptionSettings`
    /// verbatim: write-through on `didSet`, lazy restore via
    /// `loadOpenAIAPIKeyIfNeeded`, and an `isAdoptingStoredAPIKey` guard so
    /// adopting the stored value doesn't trigger a redundant Keychain write.
    @Published var openAIAPIKey: String {
        didSet {
            guard openAIAPIKey != oldValue else { return }
            guard !isAdoptingStoredAPIKey else { return }
            KeychainHelper.save(key: apiKeyKeychainKey, value: openAIAPIKey)
        }
    }

    /// "Another model" as it is used now. Settings edits a copy and stores it
    /// only after the model answered. Change its parts only through here: what
    /// was missing may be what kept old recordings from being sent.
    var endpoint: ModelEndpoint {
        get {
            ModelEndpoint(provider: openAIProvider, address: openAIBaseURL,
                          model: openAIModelName, key: openAIAPIKey)
        }
        set {
            // Else an emptied key would be read back from the Keychain.
            loadOpenAIAPIKeyIfNeeded()
            let hadAI = isConfigured
            openAIProvider = newValue.provider
            openAIBaseURL = newValue.address
            openAIModelName = newValue.model
            openAIAPIKey = newValue.key
            if !hadAI, isConfigured { startWithThisAI() }
        }
    }

    /// Whether a blank API key makes the configured endpoint unusable, so
    /// `isConfigured` must report "not ready" rather than let the summary and
    /// the name fire requests that are guaranteed to come back 401.
    ///
    /// Mirrors `RemoteTranscriptionSettings.requiresAPIKey`: a *named hosted*
    /// preset (OpenAI, Groq, OpenRouter, DeepSeek, Ollama Cloud) always needs a
    /// token; a local server and a `.custom` endpoint do not — a self-hosted or
    /// LAN box is assumed open unless the user supplies one, and guessing
    /// otherwise would lock those users out of the feature entirely.
    static func requiresAPIKeyForReadiness(provider: OpenAIProvider,
                                           baseURL: String) -> Bool {
        switch provider {
        case .ollamaLocal, .custom:
            return false
        default:
            // A named preset repointed at localhost (e.g. a local proxy) is
            // local-server territory too — don't demand a key there either.
            return !OpenAILocality.isLocal(baseURL: baseURL)
        }
    }

    /// Whether an AI is connected. "Enabled AND ready" (per
    /// `.claude/rules/feature-gates.md`): the OpenAI tool needs a non-blank
    /// base URL AND a non-blank model name — without a model, every call
    /// would launch HTTP requests guaranteed to fail (issue celarent7/mila#3/#4,
    /// CodeRabbit #3) — plus an API key whenever the selected provider is a
    /// named hosted one (see `requiresAPIKeyForReadiness`). Local/anonymous and
    /// `.custom` endpoints stay configured without a key. The CLI tools are
    /// ready as soon as they're selected.
    var isConfigured: Bool { isReady(tool) }

    private func isReady(_ tool: LLMTool) -> Bool {
        switch tool {
        case .none:             return false
        case .openaiCompatible:
            let url = openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = openAIModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, !model.isEmpty else { return false }
            guard Self.requiresAPIKeyForReadiness(provider: openAIProvider,
                                                  baseURL: url) else { return true }
            return !openAIAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:                return true
        }
    }

    /// True iff the OpenAI-compatible endpoint is the active tool. Drives the
    /// Settings UI's CLI-vs-HTTP field swap (AC-UI-01/02): CLI-only fields
    /// (executable path, extra args) render only when this is false.
    var isOpenAICompatible: Bool { tool == .openaiCompatible }

    // MARK: - Test / diagnostics
    //
    // Backing state for the Settings → AI "Test" panel. The transcript /
    // result here are an ephemeral scratch area for answering "why isn't my
    // LLM working?" — they're not persisted (the extra-args the test uses ARE
    // persisted; see `extraArgs` above). Kept on the app-lifetime settings
    // object (not view @State) so the result survives tab switches while the
    // Settings window is open.

    /// Editable transcript fed to the test run; prefilled with a short sample
    /// meeting so the button works on a fresh install with one click.
    @Published var testTranscript: String = LLMSettings.sampleTranscript
    @Published private(set) var isTesting = false
    @Published private(set) var lastTestResult: LLMTestResult?

    /// Run the configured prompt against the sample transcript and stash the
    /// full result (command + streams + exit code) for the UI to render.
    func runTest(liveAI: LiveAISettings) async {
        // A fast double-tap can enqueue two `Task { await runTest(…) }` calls
        // before the button re-renders disabled — bail on the second so we
        // don't spawn duplicate subprocesses or let a late finisher overwrite
        // a newer result.
        guard !isTesting else { return }
        isTesting = true
        lastTestResult = nil
        defer { isTesting = false }
        let choice = modelChoice(for: .short, liveAI: liveAI)
        for name in choice.names[await firstAnswering(choice)...] {
            let result = await LLMRunner.diagnose(
                tool: tool,
                prompt: namePrompt,
                transcript: testTranscript,
                extraArgs: extraArgsTokens,
                executablePathOverride: executablePath.isEmpty ? nil : executablePath,
                model: name,
                // Use the same timeout real runs use so the test faithfully
                // reproduces production behaviour — including letting the user
                // confirm that raising the timeout fixes a slow agentic run.
                timeout: cliTimeout,
                openAIBaseURL: openAIBaseURL,
                openAIAPIKey: openAIAPIKey,
                jsonMode: false)
            lastTestResult = result
            // As in `withModel`.
            guard let code = result.exitCode, code != 0,
                  LLMRunner.refusedModel(LLMRunnerError.nonZeroExit(
                    code: code, stderr: LLMRunner.failureText(stdout: result.stdout, stderr: result.stderr)))
            else { return }
        }
    }

    /// Sample meeting transcript used by the test panel. Deliberately short,
    /// concrete, and decision-laden so both "suggest a title" and "summarize"
    /// prompts have something real to chew on.
    static let sampleTranscript = """
        Alex: Thanks for joining. The goal today is to lock the Q3 launch date for the mobile app.
        Priya: Engineering is on track — the remaining blocker is the offline-sync bug, which I expect closed by Wednesday.
        Sam: Marketing needs two weeks of lead time once we have a firm date for the press push.
        Alex: Then let's target August 19th for launch, with a go/no-go check the Friday before.
        Priya: Works for me. I'll send the updated timeline today.
        Sam: I'll draft the announcement and share it for review by next Monday.
        Alex: Great — action items: Priya closes the sync bug and sends the timeline, Sam drafts the announcement. Let's reconvene Friday.
        """

    private let defaults: UserDefaults
    /// Keychain item the OpenAI API key is stored under. Injectable so tests
    /// never read/clobber the real app's item — mirrors
    /// `RemoteTranscriptionSettings.apiKeyKeychainKey`. Net-new param with a
    /// production-safe default (existing `MilaApp.init()` call site is
    /// unchanged).
    private let apiKeyKeychainKey: String
    private var hasLoadedOpenAIAPIKey = false
    private var isAdoptingStoredAPIKey = false

    init(defaults: UserDefaults = .standard,
         apiKeyKeychainKey: String = Keys.openAIAPIKey) {
        self.defaults = defaults
        self.apiKeyKeychainKey = apiKeyKeychainKey
        let rawTool = defaults.string(forKey: Keys.tool) ?? LLMTool.none.rawValue
        self.tool = LLMTool(rawValue: rawTool) ?? .none
        self.executablePath = defaults.string(forKey: Keys.executablePath) ?? ""
        self.namePrompt = defaults.string(forKey: Keys.namePrompt) ?? Self.defaultNamePrompt
        self.summaryContextFile = defaults.string(forKey: Keys.summaryContextFile) ?? ""
        self.cliTimeout = (defaults.object(forKey: Keys.cliTimeout) as? Double) ?? Self.defaultTimeout
        self.extraArgs = defaults.string(forKey: Keys.extraArgs) ?? ""
        self.aboutMe = defaults.string(forKey: Keys.aboutMe) ?? ""
        self.drawingStyle = defaults.string(forKey: Keys.drawingStyle) ?? ""
        self.modelName = defaults.string(forKey: Keys.modelName) ?? ""
        self.needsAutomaticAINotice = Self.migrateSwitches(in: defaults)
        self.automaticSince = (defaults.object(forKey: Keys.automaticSince) as? Double)
            .map(Date.init(timeIntervalSince1970:))

        let provider = OpenAIProvider(rawValue: defaults.string(forKey: Keys.openAIProvider) ?? "") ?? .custom
        let address = defaults.string(forKey: Keys.openAIBaseURL) ?? ""
        self.openAIProvider = provider
        self.openAIBaseURL = address
        self.openAIModelName = Self.currentModelName(in: defaults, provider: provider, address: address)
        // Start empty; defer the Keychain read until OpenAI is the active tool
        // (here if it's the restored choice, otherwise lazily in `tool.didSet`).
        self.openAIAPIKey = ""
        if tool == .openaiCompatible { loadOpenAIAPIKeyIfNeeded() }
    }

    /// The services stopped offering the models Mila used to fill in, or are
    /// about to. One the user typed instead stays, and so does a model on
    /// their own Mac, which works as long as it is installed.
    private static func currentModelName(in defaults: UserDefaults, provider: OpenAIProvider, address: String) -> String {
        let stored = defaults.string(forKey: Keys.openAIModelName) ?? ""
        // Once: typed again after this, it is a choice.
        guard !defaults.bool(forKey: Keys.openAIModelMoved) else { return stored }
        defaults.set(true, forKey: Keys.openAIModelMoved)
        guard !stored.isEmpty, provider != .ollamaLocal, address == provider.baseURL,
              stored == provider.oldDefaultModelName else { return stored }
        defaults.set(provider.defaultModelName, forKey: Keys.openAIModelName)
        return provider.defaultModelName
    }

    /// The separate switches are gone (#503). Removes their keys, and returns
    /// whether the user has to be told first, because they had summaries off.
    private static func migrateSwitches(in defaults: UserDefaults) -> Bool {
        let hasAI = LLMTool(rawValue: defaults.string(forKey: Keys.tool) ?? "") ?? .none != .none
        if hasAI, defaults.object(forKey: Keys.oldSummarySwitch) as? Bool == false {
            defaults.set(true, forKey: Keys.automaticAINotice)
        }
        for key in Keys.oldSwitches { defaults.removeObject(forKey: key) }
        return defaults.bool(forKey: Keys.automaticAINotice)
    }

    /// Reads the stored key before the user edits it in "Another model".
    /// Not done sooner, because reading the Keychain can show a prompt.
    func loadStoredEndpointKey() { loadOpenAIAPIKeyIfNeeded() }

    /// Lazily read the OpenAI API key from the Keychain the first time the
    /// OpenAI tool becomes active. Idempotent (guarded by
    /// `hasLoadedOpenAIAPIKey`) and non-destructive: an in-progress user edit
    /// is kept rather than overwritten by the stored value.
    private func loadOpenAIAPIKeyIfNeeded() {
        guard !hasLoadedOpenAIAPIKey else { return }
        hasLoadedOpenAIAPIKey = true
        guard openAIAPIKey.isEmpty else { return }
        guard let stored = KeychainHelper.load(key: apiKeyKeychainKey),
              !stored.isEmpty else { return }
        // Suppress the `apiKey.didSet` write-through for this one assignment
        // so adopting the stored value doesn't re-save it (a redundant Keychain
        // write that could itself prompt).
        isAdoptingStoredAPIKey = true
        openAIAPIKey = stored
        isAdoptingStoredAPIKey = false
    }

    /// Default name prompt is deliberately *tool-free*. The previous default
    /// asked claude to read the Mac calendar, which made the CLI hang trying
    /// to use an MCP it didn't have — the symptom users hit was "Suggest
    /// never returns". Plain summarisation is the safe baseline; calendar
    /// lookup is offered as an example for users whose claude/cursor setup
    /// genuinely has that integration wired up.
    static let defaultNamePrompt =
        "Read the transcript below and reply with a 3–6 word title for it. Respond with just the title — no quotes, no punctuation, no preamble."

    private enum Keys {
        static let tool = "llm.tool"
        static let executablePath = "llm.executablePath"
        static let namePrompt = "llm.name.prompt"
        static let summaryContextFile = "llm.summary.contextFile"
        static let automaticAINotice = "llm.automaticAINotice.pending"
        static let automaticSince = "llm.automatic.since"
        static let oldSummarySwitch = "llm.summary.enabled"
        static let oldSwitches = [oldSummarySwitch, "llm.name.enabled", "llm.action.enabled",
                                  "llm.action.prompt", "llm.action.transcriptByPath",
                                  "llm.speakerNames.enabled"]
        static let cliTimeout = "llm.cli.timeout"
        static let extraArgs = "llm.extraArgs"
        static let aboutMe = "llm.about"
        static let drawingStyle = "llm.drawing.style"
        static let modelName = "llm.model"
        static let openAIProvider = "llm.openai.provider"
        static let openAIBaseURL = "llm.openai.baseURL"
        static let openAIModelName = "llm.openai.modelName"
        static let openAIModelMoved = "llm.openai.modelName.moved"
        static let openAIAPIKey = "llm.openai.apiKey"   // Keychain item, not UserDefaults
    }
}
