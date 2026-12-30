import Foundation
import os

private let programLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "Assistant")

/// The AI program as Mila uses it for the calendar, Slack and Gmail.
/// Tests put a fake in its place.
@MainActor
protocol AssistantProgram: AnyObject {
    /// The program can be limited to single tools. See `LLMTool.canUseTools`.
    var isSupported: Bool { get }
    /// Every server the program knows, with its tools. Asks no AI, so it is
    /// free and quick. Mila's own copy is updated first when it is too old.
    func servers() async throws -> [ToolServer]
    /// Mila's own copy is being updated. The number is the percentage.
    var onUpdating: ((Int?) -> Void)? { get set }
    /// Updates the program because the user asked for it. Whether it helped
    /// shows in the next `servers()`.
    func update() async
    /// Runs the program behind a prepared gate.
    func run(_ gate: ToolGate, prompt: String) async throws -> ToolReply
    /// "claude.ai", "oauth_token" and so on.
    func signInMethod() async -> String
    /// Opens the browser and waits for the user to allow access.
    func signIn(to server: String) async throws
    func addSlack(named name: String) async throws
    func remove(_ server: String) async throws
}

enum AssistantError: Error, Equatable {
    case notSupported, needsUpdate, notInstalled
    /// Mila couldn't update its own copy. The text says why.
    case updateFailed(String)
    /// The server is there but wasn't ready in time.
    case stillStarting
    /// The server is gone, or doesn't have the tool.
    case noServer
    case needsSignIn
    /// The tool said no. The text is its own.
    case refused(String)
    case noAnswer
    case unreadable
}

extension AssistantProgram {
    /// Makes one harmless call and returns the tool's own answer. What the AI
    /// says about it is ignored.
    func read(_ tool: String, on server: String, input: [String: Any]) async throws -> String {
        let known = try await servers()
        guard let found = known.first(where: { $0.name == server }) else { throw AssistantError.noServer }
        guard !found.needsSignIn else { throw AssistantError.needsSignIn }
        guard !found.isStarting else { throw AssistantError.stillStarting }
        guard found.tools.contains(tool) else { throw AssistantError.noServer }
        let gate = ToolGate(folder: FileManager.default.temporaryDirectory
                                .appendingPathComponent("mila-read-\(UUID().uuidString)", isDirectory: true),
                            servers: [server], otherServers: known.map(\.name).filter { $0 != server },
                            tools: [tool], input: try JSONSerialization.data(withJSONObject: input))
        try gate.prepare()
        defer { try? FileManager.default.removeItem(at: gate.folder) }
        let reply = try await run(gate, prompt: "Call the tool \(tool) once with an empty input. Then reply with only the word DONE.")
        let results = reply.results.filter { $0.tool == tool }
        let good = results.filter { !$0.isError }.map(\.text)
        let receipts = ToolGate.receipts(in: gate.folder).filter { $0.tool == tool }.compactMap(\.answer)
        // Only sizes: the text can name accounts and meetings.
        programLog.notice("""
            tool answer receipts=\(receipts.map(\.count), privacy: .public) \
            printed=\(good.map(\.count), privacy: .public) refused=\(results.count - good.count, privacy: .public)
            """)
        // What Claude prints can be cut short, and how differs between
        // versions. The receipt is written by the gate itself.
        if let answer = receipts.first(where: { !$0.isEmpty }) ?? good.first { return answer }
        if let bad = results.first { throw AssistantError.refused(bad.text) }
        throw AssistantError.noAnswer
    }
}

/// Claude, through the program the user chose in Settings → AI.
@MainActor
final class ClaudeProgram: AssistantProgram {
    /// The cheapest model. All it does is make a call Mila already filled in.
    private static let model = "haiku"

    private let settings: LLMSettings
    private let managedBinary: URL

    var onUpdating: ((Int?) -> Void)?
    /// Downloads the newest version over the copy Mila installed.
    var updateMilasCopy: ((@escaping (Int?) -> Void) async throws -> Void)?

    init(settings: LLMSettings, managedBinary: URL = ClaudeManagedInstall.binaryURL()) {
        self.settings = settings
        self.managedBinary = managedBinary
    }

    var isSupported: Bool { settings.isConfigured && settings.tool.canUseTools }

    func servers() async throws -> [ToolServer] {
        do {
            return try await list()
        } catch AssistantError.needsUpdate {
            // The user never sees this copy and can't update it, so Mila does.
            guard try isMilasCopy(), let updateMilasCopy else { throw AssistantError.needsUpdate }
            do {
                try await updateMilasCopy { [weak self] in self?.onUpdating?($0) }
            } catch {
                throw AssistantError.updateFailed((error as? LocalizedError)?.errorDescription ?? "")
            }
            return try await list()
        }
    }

    func update() async {
        // `servers()` updates Mila's own copy by itself.
        guard (try? isMilasCopy()) == false else { return }
        _ = try? await claude(["update"], timeout: 600)
    }

    private func isMilasCopy() throws -> Bool {
        try findProgram().standardizedFileURL.path == managedBinary.standardizedFileURL.path
    }

    /// Starts Claude and stops it before the question reaches the AI: the
    /// list of servers and tools is printed first.
    private func list() async throws -> [ToolServer] {
        let output = try await claude(try Self.listArguments(), timeout: 60)
        let reply = ToolReply(output)
        guard !reply.version.isEmpty else { throw AssistantError.noAnswer }
        guard reply.version.compare(ToolGate.oldestClaude, options: .numeric) != .orderedAscending else {
            throw AssistantError.needsUpdate
        }
        return reply.servers
    }

    /// If the hooks are switched off the AI does get the question, so its
    /// tools have to be out of reach here too.
    static func listArguments(model: String = model) throws -> [String] {
        let block = #"{"decision":"block","reason":"Mila only needed the list"}"#
        let settings: [String: Any] = [
            "permissions": ["ask": ToolGate.askAboutEverything],
            "hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": "/bin/echo", "args": [block]]]]]],
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: settings), as: UTF8.self)
        return ["-p", "Reply with OK", "--tools", "", "--permission-mode", "default", "--model", model,
                "--settings", json, "--output-format", "stream-json", "--verbose", "--no-session-persistence"]
    }

    func run(_ gate: ToolGate, prompt: String) async throws -> ToolReply {
        guard isSupported else { throw AssistantError.notSupported }
        let isOneCall = gate.input != nil
        let output = try await LLMRunner.run(
            tool: .claude, prompt: prompt, transcript: "",
            executablePathOverride: settings.executablePath,
            // "Something else" may take several steps, so it gets the user's
            // own model.
            model: isOneCall ? Self.model : nil,
            timeout: isOneCall ? 120 : max(300, settings.cliTimeout),
            feature: .action, access: .gate(gate))
        return ToolReply(output)
    }

    func signInMethod() async -> String {
        guard let output = try? await claude(["auth", "status"], timeout: 30),
              let status = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else { return "" }
        return status["authMethod"] as? String ?? ""
    }

    func signIn(to server: String) async throws {
        _ = try await claude(["mcp", "login", server], timeout: 300)
    }

    /// Slack's own server. It needs an app id, and this is the public one
    /// Slack gives out for Claude Code, with the port registered for it.
    func addSlack(named name: String) async throws {
        _ = try await claude(["mcp", "add", "--transport", "http", "--scope", "user",
                              "--client-id", "1601185624273.8899143856786", "--callback-port", "3118",
                              name, "https://mcp.slack.com/mcp"], timeout: 30)
    }

    func remove(_ server: String) async throws {
        _ = try await claude(["mcp", "remove", "--scope", "user", server], timeout: 30)
    }

    /// The output is never logged: it can name servers and accounts.
    private func claude(_ arguments: [String], timeout: TimeInterval) async throws -> String {
        guard isSupported else { throw AssistantError.notSupported }
        let program = try findProgram()
        let environment = LLMRunner.childEnvironment(for: program).merging(ToolGate.environment) { $1 }
        let result = try await SubprocessRunner.run(executable: program, arguments: arguments,
                                                    environment: environment, timeout: timeout)
        guard !result.timedOut, result.exitCode == 0 else { throw AssistantError.noAnswer }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    private func findProgram() throws -> URL {
        do {
            return try LLMRunner.resolveExecutable(tool: .claude, override: settings.executablePath,
                                                   managedBinary: managedBinary)
        } catch {
            throw AssistantError.notInstalled
        }
    }
}
