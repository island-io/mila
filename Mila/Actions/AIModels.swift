import Foundation

/// A model as Settings → AI offers it.
struct AIModel: Equatable, Hashable, Identifiable, Sendable {
    /// What the program or server is asked for. Empty: its own choice.
    var id: String
    var name: String
}

/// The models a call may use, best first. More than one only when Mila chose:
/// the next one is for a program that refuses the first.
struct ModelChoice: Equatable, Sendable {
    var tool: LLMTool
    /// nil is the program's own choice.
    var names: [String?]

    var name: String? { names.first ?? nil }
}

/// The models of each AI. Checked against the makers' pages on 29 December
/// 2026. The first one is Mila's default: good at summaries, not expensive.
enum AIModels {
    static let sonnet = "claude-sonnet-5-6"
    static let haiku = "claude-haiku-5-5"

    static func builtIn(_ tool: LLMTool, provider: OpenAIProvider = .custom) -> [AIModel] {
        switch tool {
        case .none: return []
        case .claude:
            return [AIModel(id: sonnet, name: "Sonnet 5.6"),
                    AIModel(id: haiku, name: "Haiku 5.5"),
                    AIModel(id: "claude-opus-5-6", name: "Opus 5.6")]
        case .cursor:
            return [AIModel(id: "claude-sonnet-5-6-medium", name: "Claude Sonnet 5.6"),
                    AIModel(id: "auto", name: "Auto"),
                    AIModel(id: "gpt-6-luna-medium", name: "GPT-6 Luna"),
                    AIModel(id: "gemini-3.8-flash-medium", name: "Gemini 3.8 Flash"),
                    AIModel(id: "claude-haiku-5-5-medium", name: "Claude Haiku 5.5")]
        case .gemini:
            // Names the program itself turns into the newest model it has.
            return [AIModel(id: "flash", name: "Gemini Flash"),
                    AIModel(id: "flash-lite", name: "Gemini Flash-Lite"),
                    AIModel(id: "pro", name: "Gemini Pro")]
        case .agy:
            // Its documentation gives only these two IDs in full, and both
            // think for long, so neither is a default.
            return [AIModel(id: "", name: "Antigravity's own choice"),
                    AIModel(id: "gemini-helium-xhigh", name: "Gemini Helium"),
                    AIModel(id: "gemini-4-neon-xhigh", name: "Gemini Neon")]
        case .openaiCompatible:
            return provider.models
        }
    }

    // MARK: Names

    /// The name to show for an ID that may not be in any list.
    static func name(of id: String, in models: [AIModel]) -> String {
        if let known = models.first(where: { $0.id == id }) { return known.name }
        // Claude's short names, which older versions of Mila offered.
        if ["haiku", "sonnet", "opus", "fable"].contains(id) { return id.capitalized }
        guard let claude = id.range(of: "claude-") else { return id }
        // "claude-haiku-4-5-20251001" → "Haiku 4.5"
        let parts = id[claude.upperBound...].split(whereSeparator: { "-[@:".contains($0) })
        guard let kind = parts.first, kind.allSatisfy(\.isLetter) else { return id }
        let version = parts.dropFirst().prefix { $0.count < 3 && $0.allSatisfy(\.isNumber) }
        return ([kind.capitalized] + (version.isEmpty ? [] : [version.joined(separator: ".")])).joined(separator: " ")
    }

    /// Whether `answering`, as Claude reports it, is the model asked for.
    /// It can have a date, a company's prefix or "[1m]" around the name.
    static func isSame(_ asked: String, _ answering: String) -> Bool {
        let asked = asked.lowercased().replacingOccurrences(of: "[1m]", with: ""), answering = answering.lowercased()
        guard let match = answering.range(of: asked) else { return false }
        // "claude-sonnet-5" is not "claude-sonnet-5-6".
        guard asked.last?.isNumber == true else { return true }
        return answering[match.upperBound...].range(of: #"^[-.]?\d{1,2}(\D|$)"#, options: .regularExpression) == nil
    }

    // MARK: What the program or server offers

    /// What the menu shows: Mila's list without what isn't there, and the
    /// rest too when that is short.
    static func menu(_ builtIn: [AIModel], live: [AIModel], chosen: String) -> [AIModel] {
        var models = builtIn
        if !live.isEmpty {
            models = builtIn.filter { model in model.id.isEmpty || live.contains { isListed(model.id, as: $0.id) } }
            if live.count <= 15 {
                models += live.filter { model in !models.contains { isListed($0.id, as: model.id) } }
            }
        }
        if !chosen.isEmpty, !models.contains(where: { $0.id == chosen }) {
            // Ollama lists "gemma4" as "gemma4:latest".
            models.removeAll { isListed(chosen, as: $0.id) || isListed($0.id, as: chosen) }
            models.insert(AIModel(id: chosen, name: name(of: chosen, in: builtIn + live)),
                          at: chosen == builtIn.first?.id ? 0 : models.count)
        }
        return models
    }

    private static func isListed(_ id: String, as listed: String) -> Bool {
        id == listed || id + ":latest" == listed
    }

    /// Asks the program or server. Empty when it has no list or didn't answer.
    static func live(_ tool: LLMTool, executablePath: String, address: String, key: String,
                     transport: OpenAITransport = URLSessionTransport(URLSession.shared)) async -> [AIModel] {
        switch tool {
        case .cursor: return await printed(by: tool, ["--list-models"], executablePath)
        case .agy: return await printed(by: tool, ["models"], executablePath)
        case .openaiCompatible:
            guard let request = try? OpenAIClient.modelsRequest(baseURL: address, apiKey: key),
                  let (response, data) = try? await transport.send(request), response.statusCode == 200 else { return [] }
            return served(data)
        case .none, .claude, .gemini: return []
        }
    }

    private static func printed(by tool: LLMTool, _ arguments: [String], _ executablePath: String) async -> [AIModel] {
        guard let program = try? LLMRunner.resolveExecutable(tool: tool, override: executablePath),
              let result = try? await SubprocessRunner.run(
                executable: program, arguments: arguments, environment: LLMRunner.childEnvironment(for: program),
                directory: LLMRunner.sandboxDirectory(), stderr: .discard, timeout: 20),
              !result.timedOut, result.exitCode == 0 else { return [] }
        return printed(String(decoding: result.stdout, as: UTF8.self))
    }

    /// One model per line, as "id - Name" or only "id". Other lines are talk.
    static func printed(_ output: String) -> [AIModel] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            let split = line.range(of: " - ")
            let id = split.map { String(line[..<$0.lowerBound]) } ?? line
            guard id.contains(where: \.isLetter), !id.hasSuffix(":"), !id.hasPrefix("-"),
                  !id.contains(where: \.isWhitespace) else { return nil }
            let name = split.map { line[$0.upperBound...].trimmingCharacters(in: .whitespaces) } ?? id
            return AIModel(id: id, name: name.replacingOccurrences(of: " (default)", with: ""))
        }
    }

    static func served(_ data: Data) -> [AIModel] {
        struct List: Decodable {
            struct Model: Decodable { var id: String; var name: String? }
            var data: [Model]
        }
        let list = (try? JSONDecoder().decode(List.self, from: data))?.data ?? []
        return list.filter { model in !otherKinds.contains { model.id.lowercased().contains($0) } }
            .map { AIModel(id: $0.id, name: $0.name ?? $0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Servers list everything they have, also what can't write a summary.
    private static let otherKinds = ["embed", "whisper", "tts", "audio", "realtime", "image", "dall-e", "moderation",
                                     "transcribe", "sora", "guard", "rerank", "orpheus", "lyria", ":batch"]
}

/// What Mila can learn about the models of the user's Claude without asking
/// the AI anything. In its own type so tests never start a real Claude.
@MainActor
protocol ClaudeModelLookup {
    /// The company decides what the short names mean (Bedrock, Vertex, or a
    /// fixed model). A full name would go around that.
    var usesShortNames: Bool { get }
    /// The model Claude really uses when asked for `model`. A Claude with a
    /// list of allowed models quietly takes another one, which can cost many
    /// times more. nil when it can't be told.
    func answering(_ model: String, executablePath: String) async -> String?
    /// Answers are kept until this, because Claude's settings can change.
    func forget()
}

@MainActor
final class ClaudeModels: ClaudeModelLookup {
    private var known: [String: Task<String?, Never>] = [:]

    private lazy var shortNames = Self.usesShortNames()
    var usesShortNames: Bool { shortNames }

    func forget() {
        known = [:]
        shortNames = Self.usesShortNames()
    }

    func answering(_ model: String, executablePath: String) async -> String? {
        let key = executablePath + "\n" + model
        let task = known[key] ?? Task { await Self.ask(model, executablePath) }
        known[key] = task
        let answer = await task.value
        // It may work next time.
        if answer == nil { known[key] = nil }
        return answer
    }

    /// Starts Claude and stops it before the question reaches the AI: which
    /// model it will use is printed first. Takes a second and costs nothing.
    private static func ask(_ model: String, _ executablePath: String) async -> String? {
        guard let program = try? LLMRunner.resolveExecutable(tool: .claude, override: executablePath),
              let arguments = try? ClaudeProgram.listArguments(model: model),
              let result = try? await SubprocessRunner.run(
                executable: program, arguments: arguments + ["--strict-mcp-config"],
                environment: LLMRunner.childEnvironment(for: program),
                // An empty folder, as in every run: nothing to look through.
                directory: LLMRunner.sandboxDirectory(), stderr: .discard, timeout: 20)
        else { return nil }
        let reply = ToolReply(String(decoding: result.stdout, as: UTF8.self))
        return reply.model.isEmpty ? nil : reply.model
    }

    /// Only whether the names are there: the files can hold keys.
    nonisolated static func usesShortNames(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        files: [String]? = nil
    ) -> Bool {
        let own = environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude"
        let files = files ?? [own + "/settings.json", own + "/remote-settings.json",
                              "/Library/Application Support/ClaudeCode/managed-settings.json"]
        let settings = files.compactMap { path -> [String: Any]? in
            guard let data = FileManager.default.contents(atPath: path) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["env"] as? [String: Any]
        }
        return ([environment] + settings).contains { values in
            ["ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL", "CLAUDE_CODE_USE_BEDROCK",
             "CLAUDE_CODE_USE_MANTLE", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"].contains { key in
                values[key].map { !["", "0", "false"].contains("\($0)") } ?? false
            }
        }
    }
}
