import Foundation

/// What Claude printed during a run, one event per line.
struct ToolReply {
    struct Result: Equatable { let tool: String; let text: String; let isError: Bool }

    var version = ""
    /// The one it really uses, which isn't always the one it was asked for.
    var model = ""
    var servers: [ToolServer] = []
    var results: [Result] = []
    /// The run came to its normal end.
    var finished = false

    init(_ output: String) {
        var calls: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            switch event["type"] as? String {
            case "system" where event["subtype"] as? String == "init":
                version = event["claude_code_version"] as? String ?? ""
                model = event["model"] as? String ?? ""
                let tools = event["tools"] as? [String] ?? []
                servers = (event["mcp_servers"] as? [[String: Any]] ?? []).compactMap { server in
                    guard let name = server["name"] as? String else { return nil }
                    let prefix = ToolGate.prefix(of: name) + "__"
                    return ToolServer(name: name, status: server["status"] as? String ?? "",
                                      tools: tools.filter { $0.hasPrefix(prefix) })
                }
            case "assistant":
                for part in content where part["type"] as? String == "tool_use" {
                    if let id = part["id"] as? String, let name = part["name"] as? String { calls[id] = name }
                }
            case "user":
                for part in content where part["type"] as? String == "tool_result" {
                    guard let id = part["tool_use_id"] as? String, let tool = calls[id] else { continue }
                    // The event keeps the whole answer. What the AI was shown
                    // is cut short when it is long.
                    let whole = Self.text(event["tool_use_result"]) ?? Self.text(part["content"]) ?? ""
                    results.append(Result(tool: tool, text: whole, isError: part["is_error"] as? Bool ?? false))
                }
            case "result":
                finished = event["is_error"] as? Bool != true
            default: break
            }
        }
    }

    static func text(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let whole = value as? [String: Any] { return text(whole["content"]) }
        guard let blocks = value as? [[String: Any]] else { return nil }
        return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

/// One server the user's Claude knows.
struct ToolServer: Equatable, Sendable, Identifiable {
    var name: String
    var status: String
    var tools: [String]

    var id: String { name }
    var isConnected: Bool { status == "connected" }
    var isStarting: Bool { status == "pending" }
    var needsSignIn: Bool { status.lowercased().contains("auth") }

    /// "claude.ai Notion" → "Notion", "my-jira" → "My jira".
    var title: String {
        ToolServer.plain(ToolGate.isConnector(name) ? String(name.dropFirst("claude.ai ".count)) : name)
    }

    func title(of tool: String) -> String {
        var short = String(tool.dropFirst(ToolGate.prefix(of: name).count + 2))
        if short.hasPrefix("API-") { short.removeFirst(4) }
        return ToolServer.plain(short)
    }

    private static func plain(_ name: String) -> String {
        let words = name.replacingOccurrences(of: "[-_.]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces).lowercased()
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}
