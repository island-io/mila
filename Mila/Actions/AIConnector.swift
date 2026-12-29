import Foundation
import Combine

/// The four choices people see when connecting AI. "Another model" covers
/// every endpoint and Antigravity.
enum AIChoice: String, CaseIterable, Identifiable {
    case claude, cursor, gemini, other

    var id: String { rawValue }

    /// The tool behind the choice. `other` depends on what the user picks next.
    var tool: LLMTool? {
        switch self {
        case .claude: return .claude
        case .cursor: return .cursor
        case .gemini: return .gemini
        case .other: return nil
        }
    }

    init?(tool: LLMTool) {
        switch tool {
        case .none: return nil
        case .claude: self = .claude
        case .cursor: self = .cursor
        case .gemini: self = .gemini
        case .agy, .openaiCompatible: self = .other
        }
    }
}

/// Connects Mila to an AI tool: asks it one short question and turns the tool
/// on only when it answers.
///
/// Lives with the view that shows it (setup or Settings), so nothing here
/// redraws the rest of the app.
@MainActor
final class AIConnector: ObservableObject {
    enum State: Equatable {
        case idle
        case checking(LLMTool)
        case connected(LLMTool)
        case failed(LLMTool, Problem)
    }

    enum Problem: Equatable {
        case notInstalled
        case notSignedIn
        case limitReached
        case noAnswer
        case unreachable(String)
        case other(String)
    }

    /// Everything the check needs, so tests can answer without a real tool.
    typealias Ask = @MainActor (_ tool: LLMTool, _ settings: LLMSettings, _ endpoint: ModelEndpoint) async -> LLMTestResult

    @Published private(set) var state: State = .idle

    var isChecking: Bool {
        if case .checking = state { return true }
        return false
    }

    private let ask: Ask
    private var task: Task<Void, Never>?

    init(ask: @escaping Ask = AIConnector.askForOneWord) {
        self.ask = ask
    }

    /// Checks `tool` and, when it answers, makes it the one Mila uses. The
    /// tool in use stays until then, so a failed change breaks nothing.
    /// `endpoint` is for "Another model" and is stored only then, too.
    func connect(_ tool: LLMTool, settings: LLMSettings, endpoint: ModelEndpoint = ModelEndpoint()) {
        task?.cancel()
        state = .checking(tool)
        task = Task { [weak self, ask] in
            let result = await ask(tool, settings, endpoint)
            // Whoever left the page has not said yes to this AI.
            guard !Task.isCancelled, let self else { return }
            if result.works {
                if tool == .openaiCompatible { settings.endpoint = endpoint }
                settings.tool = tool
                // Also for the AI that was there already: connecting it is
                // the answer to the notice.
                settings.turnOnAutomaticAI()
                self.state = .connected(tool)
            } else {
                self.state = .failed(tool, Self.problem(in: result))
            }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        state = .idle
    }

    /// Waits for a check in progress. For tests.
    func finish() async { await task?.value }

    static func askForOneWord(tool: LLMTool, settings: LLMSettings, endpoint: ModelEndpoint) async -> LLMTestResult {
        await LLMRunner.diagnose(
            tool: tool,
            prompt: "Reply with only the word OK.",
            transcript: "",
            extraArgs: tool == settings.tool ? settings.extraArgsTokens : [],
            // A path typed for one tool is the wrong program for another.
            executablePathOverride: tool == settings.tool && !settings.executablePath.isEmpty
                ? settings.executablePath : nil,
            model: tool == .openaiCompatible && !endpoint.model.isEmpty ? endpoint.model : nil,
            timeout: 60,
            openAIBaseURL: endpoint.address,
            openAIAPIKey: endpoint.key,
            feature: .settingsTest)
    }

    /// The same for a call Mila made by itself.
    nonisolated static func problem(for error: Error) -> Problem {
        var result = LLMTestResult(exitCode: 1)
        switch error {
        case LLMRunnerError.executableNotFound: return .notInstalled
        case LLMRunnerError.timedOut: return .noAnswer
        case LLMRunnerError.emptyOutput, OpenAIRequestError.emptyOutput: return .other("")
        case LLMRunnerError.nonZeroExit(_, let output): result.stderr = String(output.suffix(400))
        case OpenAIRequestError.auth: return .notSignedIn
        case OpenAIRequestError.server(429, _): return .limitReached
        default: return .unreachable(error.localizedDescription)
        }
        return problem(in: result)
    }

    nonisolated static func saysLimitReached(_ text: String) -> Bool {
        let words = text.lowercased()
        return ["usage limit", "rate limit", "quota", "credit balance", "limit reached", "hit your limit"]
            .contains { words.contains($0) }
    }

    /// Reads a failed check. The tools report problems only as text, each in
    /// its own words.
    nonisolated static func problem(in result: LLMTestResult) -> Problem {
        if result.timedOut { return .noAnswer }
        if result.httpStatus == 401 || result.httpStatus == 403 { return .notSignedIn }
        if result.httpStatus == 429 { return .limitReached }
        if !result.didLaunch, let error = result.setupError {
            return result.url.isEmpty && error.contains("Could not find") ? .notInstalled : .unreachable(error)
        }
        let said = [result.stderr, result.stdout].joined(separator: "\n")
        let words = said.lowercased()
        func mentions(_ phrases: String...) -> Bool { phrases.contains { words.contains($0) } }
        if saysLimitReached(said) { return .limitReached }
        if mentions("not logged in", "/login", "log in", "login required", "sign in", "not authenticated",
                    "authentication", "unauthorized", "api key", "oauth", "auth method", "credentials") {
            return .notSignedIn
        }
        let firstLine = said.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        return .other(String(plainWords(of: firstLine, in: said).prefix(200)))
    }

    /// A server's error often comes as JSON. Only its message is for people,
    /// and servers put it under different names. Without one, everything is
    /// shown: a line that is hard to read still says more than none.
    private nonisolated static func plainWords(of line: String, in said: String) -> String {
        guard line.contains("{") else { return line }
        let texts = said.matches(of: /"(message|error|detail)"\s*:\s*("(?:\\.|[^"\\])+")/)
        for name in ["message", "error", "detail"] {
            if let match = texts.first(where: { $0.1 == name }),
               let text = try? JSONDecoder().decode(String.self, from: Data(match.2.utf8)) {
                return text
            }
        }
        // JSON over several lines begins with one that says nothing.
        return line.hasSuffix("{") ? said.split(whereSeparator: \.isWhitespace).joined(separator: " ") : line
    }
}

extension AIConnector.Problem {
    /// What went wrong and what to do about it.
    func message(for tool: LLMTool) -> String {
        let name = tool.assistantName
        switch self {
        case .notInstalled:
            return tool == .claude
                ? "Claude isn't on this Mac yet. Mila can install it for you."
                : "\(name) isn't on this Mac yet. Install its command-line tool (\(tool.executableName)), then try again."
        case .notSignedIn:
            switch tool {
            case .openaiCompatible: return "The server refused the key. Check it and try again."
            case .cursor: return "\(name) is on this Mac but you aren't signed in. Open Terminal, run “cursor-agent login”, then try again."
            default: return "\(name) is on this Mac but you aren't signed in. Open Terminal, run “\(tool.executableName)” and sign in, then try again."
            }
        case .limitReached:
            return "\(name) says you reached its usage limit. Try again later, or choose another AI."
        case .noAnswer:
            return "\(name) didn't answer in time. Try again."
        case .unreachable(let why):
            return "Mila couldn't reach it. \(why)"
        case .other(let said):
            return said.isEmpty ? "\(name) gave no answer. Try again." : "\(name) answered with an error: \(said)"
        }
    }
}
