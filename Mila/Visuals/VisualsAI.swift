import Foundation
import os

private let visualsLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "Visuals")

/// The AI the user connected, as the drawings use it.
enum VisualsAI {
    /// An answer is a few hundred words, so a longer wait means it is stuck.
    static let timeout: TimeInterval = 120

    @MainActor
    static func ask(llm: LLMSettings, liveAI: LiveAISettings) -> VisualsController.Ask {
        { prompt, transcript in
            let tool = llm.tool, isEndpoint = tool == .openaiCompatible
            do {
                let answer = try await llm.withModel(llm.modelChoice(for: .summary, liveAI: liveAI)) { model in
                    try await LLMRunner.run(
                        tool: tool,
                        prompt: fullPrompt(prompt, llm: llm),
                        transcript: transcript,
                        executablePathOverride: llm.executablePath.isEmpty ? nil : llm.executablePath,
                        model: model,
                        extraArgs: noToolsArguments(tool) + llm.extraArgsTokens,
                        timeout: min(llm.cliTimeout, timeout),
                        openAIBaseURL: isEndpoint ? llm.openAIBaseURL : nil,
                        openAIAPIKey: isEndpoint ? llm.openAIAPIKey : nil,
                        jsonMode: isEndpoint,
                        // Small models on the user's Mac need it. Models that
                        // think before they answer can refuse it.
                        temperature: isEndpoint && OpenAILocality.isLocal(baseURL: llm.openAIBaseURL) ? 0.2 : nil,
                        feature: .visuals)
                }
                llm.noteSuccess()
                return answer
            } catch {
                // Never the error's own text: it can quote the transcript (#193).
                visualsLog.error("drawing failed: \(LLMRunnerError.logMessage(for: error), privacy: .public)")
                throw error
            }
        }
    }

    @MainActor
    static func fullPrompt(_ prompt: String, llm: LLMSettings) -> String {
        SummaryPromptContext.prompt(VisualsPrompt.prompt(prompt, style: llm.drawingStyle),
                                    withContext: SummaryPromptContext.background(aboutMe: llm.aboutMe, file: nil))
    }

    /// Drawing needs only the prompt. The transcript is other people's words,
    /// so a run that reads it shouldn't be able to do anything. Gemini and
    /// Antigravity have no switch for that.
    static func noToolsArguments(_ tool: LLMTool) -> [String] {
        switch tool {
        case .claude: return ["--tools", "", "--strict-mcp-config"]
        case .cursor: return ["--mode", "ask"]
        case .none, .gemini, .agy, .openaiCompatible: return []
        }
    }

    static func explain(_ error: Error, tool: LLMTool) -> String {
        let name = tool.assistantName
        if let error = error as? OpenAIRequestError {
            switch error {
            case .auth: return AIConnector.Problem.notSignedIn.message(for: tool)
            case .server(429, _): return AIConnector.Problem.limitReached.message(for: tool)
            default: return "\(name) didn't answer."
            }
        }
        switch error as? LLMRunnerError {
        case .timedOut: return "\(name) took too long to answer."
        case .toolDisabled: return "No AI is connected."
        case .executableNotFound: return "Mila can't find \(name) on this Mac."
        case .nonZeroExit(_, let stderr):
            let problem = AIConnector.problem(in: LLMTestResult(exitCode: 1, stderr: stderr))
            if problem == .notSignedIn || problem == .limitReached { return problem.message(for: tool) }
            return "\(name) didn't answer."
        case .launchFailed, .emptyOutput, .cancelled, nil: return "\(name) didn't answer."
        }
    }
}
