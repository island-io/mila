import Foundation
import XCTest
@testable import Mila

/// Stands in for Claude. It obeys the gate the way Claude does: it runs the
/// real shell hooks from the real settings, so a mistake in them fails here.
@MainActor
final class FakeClaude: AssistantProgram {
    struct Call { var tool: String; var input: [String: Any] }

    var isSupported = true
    var known: [ToolServer] = [.slack, .gmail, .calendar, .notion]
    /// What the "AI" tries to do in a run. nil: the call it was asked for.
    var tries: [Call]?
    /// What a tool answers.
    var answers: [String: String] = [:]
    /// What Claude prints instead of the answer.
    var prints: String?
    /// The tool itself says no.
    var refusal: String?
    /// Hooks switched off by the user or a company.
    var hooksAreOff = false
    /// The program dies after the server got the call.
    var diesAfterCall = false
    /// The program dies before it does anything.
    var diesAtOnce = false
    var signIn = "claude.ai"
    /// The user's own copy is too old.
    var isTooOld = false
    /// It can't say what it has.
    var listFails = false
    var updateWorks = true
    var onUpdating: ((Int?) -> Void)?
    private(set) var updates = 0
    var onSignIn: ((FakeClaude, String) -> Void)?
    var beforeRun: (() async -> Void)?
    /// The server got the call, and Claude hasn't noted it yet.
    var afterCall: (() -> Void)?

    /// Every call that really reached a server.
    private(set) var received: [Call] = []
    private(set) var runs = 0
    private(set) var prompts: [String] = []
    private(set) var added: [String] = []
    private(set) var removed: [String] = []
    private(set) var signedIn: [String] = []

    func servers() async throws -> [ToolServer] {
        if isTooOld { throw AssistantError.needsUpdate }
        if listFails { throw LLMRunnerError.timedOut(seconds: 60) }
        return known
    }
    var duringUpdate: (() async -> Void)?
    func update() async {
        updates += 1
        await duringUpdate?()
        if updateWorks { isTooOld = false }
    }
    func signInMethod() async -> String { signIn }
    func signIn(to server: String) async throws { signedIn.append(server); onSignIn?(self, server) }
    func addSlack(named name: String) async throws {
        added.append(name)
        known.append(ToolServer(name: name, status: "needs-auth", tools: []))
    }
    func remove(_ server: String) async throws { removed.append(server) }

    func received(_ tool: String) -> [[String: Any]] { received.filter { $0.tool == tool }.map(\.input) }

    func run(_ gate: ToolGate, prompt: String) async throws -> ToolReply {
        runs += 1
        prompts.append(prompt)
        await beforeRun?()
        if diesAtOnce { throw LLMRunnerError.timedOut(seconds: 1) }
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(gate.settings().utf8)) as? [String: Any])
        let hooks = try XCTUnwrap(settings["hooks"] as? [String: [[String: Any]]])
        var events: [[String: Any]] = []
        for (index, attempt) in (tries ?? [Call(tool: gate.tools[0], input: [:])]).enumerated() {
            var input = attempt.input
            var allowed = false
            if !hooksAreOff {
                let before = try hook(hooks["PreToolUse"], attempt.tool, input)
                if before?["permissionDecision"] as? String == "ask" {
                    input = before?["updatedInput"] as? [String: Any] ?? input
                    let decision = try hook(hooks["PermissionRequest"], attempt.tool, input)?["decision"] as? [String: Any]
                    allowed = decision?["behavior"] as? String == "allow"
                }
            }
            let id = "call\(index)"
            events.append(["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": attempt.tool]]]])
            if allowed {
                received.append(Call(tool: attempt.tool, input: input))
                afterCall?()
                if diesAfterCall { throw LLMRunnerError.timedOut(seconds: 1) }
                if refusal == nil { _ = try hook(hooks["PostToolUse"], attempt.tool, input, answers[attempt.tool] ?? "{}") }
            }
            let printed = refusal ?? prints ?? answers[attempt.tool] ?? "{}"
            events.append(["type": "user", "tool_use_result": [["type": "text", "text": printed]],
                           "message": ["content": [["type": "tool_result", "tool_use_id": id, "is_error": !allowed || refusal != nil]]]])
        }
        events.append(["type": "result", "is_error": false])
        return ToolReply(try events.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n"))
    }

    private func hook(_ groups: [[String: Any]]?, _ tool: String, _ input: [String: Any],
                      _ response: String? = nil) throws -> [String: Any]? {
        var answer: [String: Any]?
        for group in groups ?? [] {
            guard let matcher = group["matcher"] as? String,
                  tool.range(of: matcher, options: .regularExpression) != nil else { continue }
            for command in group["hooks"] as? [[String: Any]] ?? [] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: try XCTUnwrap(command["command"] as? String))
                process.arguments = command["args"] as? [String]
                let stdin = Pipe(), stdout = Pipe()
                process.standardInput = stdin
                process.standardOutput = stdout
                try process.run()
                stdin.fileHandleForWriting.write(try JSONSerialization.data(
                    withJSONObject: ["tool_name": tool, "tool_input": input,
                                     "tool_response": response.map { [["type": "text", "text": $0]] } ?? []]))
                try stdin.fileHandleForWriting.close()
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    answer = object["hookSpecificOutput"] as? [String: Any]
                }
            }
        }
        return answer
    }
}

extension ToolServer {
    static func made(_ name: String, _ tools: [String]) -> ToolServer {
        ToolServer(name: name, status: "connected", tools: tools.map { ToolGate.prefix(of: name) + "__" + $0 })
    }
    static let slack = made("slack", ["slack_send_message", "slack_read_user_profile", "slack_read_channel"])
    static let gmail = made("claude.ai Gmail", ["send_message", "search_threads", "get_thread", "trash_message"])
    static let calendar = made("google-calendar", ["list-events", "list-calendars", "create-event", "delete-event"])
    static let notion = made("notion", ["API-post-page", "API-delete-a-block", "API-post-search", "send_page"])
}

enum Fixture {
    static let slackSend = "mcp__slack__slack_send_message"
    static let mailSend = "mcp__claude_ai_Gmail__send_message"
    static let eventList = "mcp__google-calendar__list-events"

    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    static func event(_ id: String = "e1", _ title: String = "Refund process", start: String, end: String,
                      guests: [[String: Any]] = [["email": "dana@example.com", "self": true, "organizer": true],
                                                 ["email": "yossi@example.com", "displayName": "Yossi"]]) -> [String: Any] {
        ["id": id, "summary": title, "start": ["dateTime": start], "end": ["dateTime": end], "attendees": guests]
    }

    static func answer(_ events: [[String: Any]]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["events": events]), as: UTF8.self)
    }
}
