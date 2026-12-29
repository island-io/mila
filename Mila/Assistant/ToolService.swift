import Foundation

/// The three things Mila can reach through the user's AI program.
enum ToolService: String, CaseIterable, Identifiable, Codable {
    case calendar, slack, gmail

    var id: String { rawValue }

    var title: String {
        switch self {
        case .calendar: return "Google Calendar"
        case .slack: return "Slack"
        case .gmail: return "Gmail"
        }
    }

    /// The only tools Mila ever uses there.
    struct Tools: Codable, Equatable {
        /// Reads something harmless, to see that the connection works.
        var check: String
        /// Lists events (calendar) or sends (Slack, Gmail).
        var work: String
    }

    /// Whether this server can do the job, judged by its tools: a name alone
    /// says too little ("slack" can be anyone's server).
    func tools(of server: ToolServer) -> Tools? {
        let prefix = ToolGate.prefix(of: server.name) + "__"
        func tool(_ names: String...) -> String? {
            names.map { prefix + $0 }.first(where: server.tools.contains)
        }
        switch self {
        case .calendar:
            guard let list = tool("list_events", "list-events"),
                  let calendars = tool("list_calendars", "list-calendars") else { return nil }
            return Tools(check: calendars, work: list)
        case .slack:
            // Slack's own server. Others can't say who the user is, and
            // without that Mila can't be sure a message goes only to them.
            guard let send = tool("slack_send_message"), let me = tool("slack_read_user_profile") else { return nil }
            return Tools(check: me, work: send)
        case .gmail:
            guard let send = tool("send_message"), let search = tool("search_threads"),
                  tool("get_thread") != nil else { return nil }
            return Tools(check: search, work: send)
        }
    }

    /// A server of this kind that isn't signed in shows no tools yet.
    func mayBe(_ server: ToolServer) -> Bool {
        let name = server.name.lowercased()
        switch self {
        case .calendar: return name.contains("calendar")
        case .slack: return name == "claude.ai slack" || name == ToolConnections.addedSlackName
        case .gmail: return name.contains("gmail")
        }
    }

    var checkInput: [String: Any] {
        switch self {
        case .calendar, .slack: return [:]
        case .gmail: return ["query": "in:sent", "pageSize": 1]
        }
    }

    /// Who the user is there: a Slack id or an email address.
    func account(from answer: String) throws -> String? {
        switch self {
        case .slack:
            let ids = answer.matches(of: /(?m)^\W*User ID\W+([UW][A-Z0-9]{5,})\W*$/).map { String($0.1) }
            guard let id = ids.first, Set(ids).count == 1 else { throw AssistantError.unreadable }
            return id
        case .calendar:
            guard let json = try? JSONSerialization.jsonObject(with: Data(answer.utf8)) else { throw AssistantError.unreadable }
            let list = (json as? [String: Any])?["calendars"] ?? (json as? [String: Any])?["items"] ?? json
            guard let calendars = list as? [[String: Any]] else { throw AssistantError.unreadable }
            let own = calendars.filter { $0["primary"] as? Bool == true }.compactMap { $0["id"] as? String }
            return own.count == 1 ? own.first.flatMap(EmailAddress.clean) : nil
        case .gmail:
            // The address in a search result comes without its dots, so it
            // isn't safe to send to.
            guard (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) is [String: Any] else {
                throw AssistantError.unreadable
            }
            return nil
        }
    }
}

enum EmailAddress {
    /// One plain address, or nil.
    static func clean(_ text: String) -> String? {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return address.wholeMatch(of: /[a-z0-9._%+'\-]+@[a-z0-9\-]+(\.[a-z0-9\-]+)+/) == nil ? nil : address
    }
}
