import Combine
import Foundation

/// Which services are connected, and connecting them.
///
/// The AI program holds the sign-in. Mila remembers only which server to use
/// and who the user is there; no password or token ever passes through here.
@MainActor
final class ToolConnections: ObservableObject {
    enum State: Equatable {
        case notConnected
        case connecting(String)
        case connected(String)
        case broken(String)
        /// The user's own Claude is too old, and Mila can update it.
        case outdated(String)

        var isConnected: Bool { if case .connected = self { return true } else { return false } }
        var isConnecting: Bool { if case .connecting = self { return true } else { return false } }
        var isOutdated: Bool { if case .outdated = self { return true } else { return false } }
        var problem: String? {
            switch self {
            case .broken(let why), .outdated(let why): return why
            case .notConnected, .connecting, .connected: return nil
            }
        }
    }

    struct Connection: Codable, Equatable {
        var server: String
        var tools: ToolService.Tools
        /// The user's own Slack id or email address.
        var account: String?
        var addedByMila = false
    }

    nonisolated static let addedSlackName = "mila-slack"
    private static let connectorsPage = URL(string: "https://claude.ai/customize/connectors")!

    @Published private(set) var states: [ToolService: State] = [:]
    @Published private(set) var connections: [ToolService: Connection] = [:]
    /// The user's other servers, for "Something else". nil until asked for.
    @Published private(set) var otherServers: [ToolServer]?
    /// Why they aren't known, when asking for them failed.
    @Published private(set) var otherServersProblem: String?

    /// A service was connected or disconnected.
    var onChange: ((ToolService, Bool) -> Void)?

    let program: AssistantProgram
    private let defaults: UserDefaults
    private let assistantName: () -> String
    private let openURL: (URL) -> Void
    private let pollInterval: Duration
    private let pollLimit: Int
    private var work: [ToolService: Task<Void, Never>] = [:]

    init(program: AssistantProgram, assistantName: @escaping () -> String,
         openURL: @escaping (URL) -> Void, defaults: UserDefaults = .standard,
         pollInterval: Duration = .seconds(6), pollLimit: Int = 50) {
        self.program = program
        self.assistantName = assistantName
        self.openURL = openURL
        self.defaults = defaults
        self.pollInterval = pollInterval
        self.pollLimit = pollLimit
        for service in ToolService.allCases {
            guard let data = defaults.data(forKey: Self.key(service)),
                  let saved = try? JSONDecoder().decode(Connection.self, from: data) else { continue }
            connections[service] = saved
            states[service] = .connected(saved.server)
        }
        program.onUpdating = { [weak self] in self?.showUpdate($0) }
    }

    private static func key(_ service: ToolService) -> String { "assistant.connection.\(service.rawValue)" }

    func state(_ service: ToolService) -> State { states[service] ?? .notConnected }
    func isConnected(_ service: ToolService) -> Bool { state(service).isConnected }

    /// It stopped working, but Mila still remembers it and would use it again.
    func canForget(_ service: ToolService) -> Bool {
        state(service).problem != nil && connections[service] != nil
    }

    // MARK: Connecting

    /// For one that is outdated, this updates Claude first.
    func connect(_ service: ToolService) {
        guard !state(service).isConnecting else { return }
        let updates = state(service).isOutdated
        states[service] = .connecting(updates ? "Updating \(assistantName())" : asking)
        work[service] = Task {
            do {
                if updates { await program.update() }
                let made = try await makeConnection(service)
                try Task.checkCancellation()
                save(made, for: service)
                states[service] = .connected(made.server)
                onChange?(service, true)
            } catch {
                guard !Task.isCancelled else { return }
                if updates, error as? AssistantError == .needsUpdate {
                    states[service] = .outdated("Mila couldn't update \(assistantName()). Open Terminal and run “claude update”, or “brew upgrade claude-code” if you installed it with Homebrew. Then try again.")
                } else {
                    states[service] = problem(error, service)
                }
            }
            work[service] = nil
        }
    }

    private var asking: String { "Asking \(assistantName()) to set it up" }

    private func showUpdate(_ percent: Int?) {
        let text = "Updating \(assistantName())" + (percent.map { ", \($0)%" } ?? "")
        for (service, state) in states where state.isConnecting && state != .connecting(text) {
            states[service] = .connecting(text)
        }
    }

    func cancelConnecting(_ service: ToolService) {
        work.removeValue(forKey: service)?.cancel()
        states[service] = connections[service].map { .connected($0.server) } ?? .notConnected
    }

    /// Mila stops using it. The user's own server stays as it is; only one
    /// Mila added is taken away again.
    func disconnect(_ service: ToolService) {
        work.removeValue(forKey: service)?.cancel()
        let old = connections[service]
        save(nil, for: service)
        states[service] = .notConnected
        onChange?(service, false)
        if let old, old.addedByMila { Task { try? await program.remove(old.server) } }
    }

    /// A lookup or a send found that the connection no longer works.
    func report(_ error: Error, for service: ToolService) {
        guard isConnected(service) else { return }
        switch error as? AssistantError {
        case .needsSignIn, .noServer, .needsUpdate, .unreadable: states[service] = problem(error, service)
        default: break
        }
    }

    /// Something went out through it, so what was wrong with it is over.
    func worked(_ service: ToolService) {
        guard canForget(service), let connection = connections[service] else { return }
        states[service] = .connected(connection.server)
    }

    /// The servers "Something else" could use.
    func loadOtherServers() async {
        otherServersProblem = nil
        do {
            otherServers = try await program.servers().compactMap(CustomTools.allowed)
        } catch {
            // The page was closed.
            guard !Task.isCancelled else { return }
            otherServersProblem = otherServersProblem(error)
        }
    }

    private func otherServersProblem(_ error: Error) -> String {
        let ai = assistantName()
        switch error as? AssistantError {
        case .notInstalled: return "Mila can't find \(ai) on this Mac."
        case .needsUpdate: return "The \(ai) on this Mac is too old for this. Update it, then try again."
        case .updateFailed(let why): return "Mila couldn't update its copy of \(ai). \(why)"
        default: return "\(ai) didn't say what it can use."
        }
    }

    private func makeConnection(_ service: ToolService) async throws -> Connection {
        guard program.isSupported else { throw AssistantError.notSupported }
        var known = try await program.servers()
        try Task.checkCancellation()
        // An update may have changed it.
        if state(service) != .connecting(asking) { states[service] = .connecting(asking) }
        if usable(service, in: known) == nil {
            guard !known.contains(where: { service.mayBe($0) && $0.isStarting }) else { throw AssistantError.stillStarting }
            try await askUser(service, known: known)
            known = try await waitUntilUsable(service)
        }
        guard let (server, tools) = usable(service, in: known) else { throw AssistantError.noServer }
        let answer = try await program.read(tools.check, on: server.name, input: service.checkInput)
        return Connection(server: server.name, tools: tools, account: try service.account(from: answer),
                          addedByMila: server.name == Self.addedSlackName)
    }

    private func usable(_ service: ToolService, in servers: [ToolServer]) -> (ToolServer, ToolService.Tools)? {
        for server in servers where server.isConnected {
            if let tools = service.tools(of: server) { return (server, tools) }
        }
        return nil
    }

    /// Gets the sign-in page in front of the user.
    private func askUser(_ service: ToolService, known: [ToolServer]) async throws {
        try Task.checkCancellation()
        let waiting = known.first { service.mayBe($0) && $0.needsSignIn }
        let allow = "Allow access in your browser"
        if let waiting {
            states[service] = .connecting(allow)
            try await program.signIn(to: waiting.name)
        } else if service == .slack {
            if !known.contains(where: { $0.name == Self.addedSlackName }) {
                try await program.addSlack(named: Self.addedSlackName)
            }
            try Task.checkCancellation()
            states[service] = .connecting(allow)
            try await program.signIn(to: Self.addedSlackName)
        } else {
            // Google has no sign-in of its own for these programs, so the
            // user turns it on in their Claude account.
            guard await program.signInMethod() == "claude.ai" else { throw NeedsClaudeAccount() }
            try Task.checkCancellation()
            states[service] = .connecting("Connect \(service.title) on the page in your browser, then come back")
            openURL(Self.connectorsPage)
        }
    }

    private struct NeedsClaudeAccount: Error {}

    private func waitUntilUsable(_ service: ToolService) async throws -> [ToolServer] {
        for _ in 0..<pollLimit {
            let known = try await program.servers()
            if usable(service, in: known) != nil { return known }
            try await Task.sleep(for: pollInterval)
        }
        throw AssistantError.noServer
    }

    private func save(_ connection: Connection?, for service: ToolService) {
        connections[service] = connection
        defaults.set(connection.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key(service))
    }

    private func problem(_ error: Error, _ service: ToolService) -> State {
        let text = message(for: error, service)
        return error as? AssistantError == .needsUpdate ? .outdated(text) : .broken(text)
    }

    private func message(for error: Error, _ service: ToolService) -> String {
        let ai = assistantName()
        if error is NeedsClaudeAccount {
            return "\(service.title) comes with a Claude account. Sign in to Claude with your Claude account on this Mac, then try again."
        }
        switch error as? AssistantError {
        case .notSupported: return LLMTool.noToolsNote
        case .notInstalled: return "Mila can't find \(ai) on this Mac."
        case .needsUpdate: return "The \(ai) on this Mac is too old for this. Mila can update it for you."
        case .updateFailed(let why): return "Mila couldn't update its copy of \(ai). \(why)"
        case .stillStarting: return "\(service.title) is taking long to start in \(ai). Try again in a minute."
        case .needsSignIn: return "\(service.title) wants you to sign in again."
        case .noServer:
            return service == .slack
                ? "Slack didn't connect. Your company may need to allow Claude in Slack first."
                : "\(ai) can't reach \(service.title). Connect it in your Claude account, then try again."
        case .refused(let why) where !why.isEmpty:
            let short = why.count > 200 ? why.prefix(200) + "…" : why[...]
            return "\(service.title) reported a problem: \(short)"
        case .refused, .unreadable: return "\(service.title) didn't answer the way Mila expected. Try again."
        case .noAnswer, nil:
            return service == .slack
                ? "Slack didn't connect. Try again, or ask your company to allow Claude in Slack."
                : "\(ai) didn't answer. Try again."
        }
    }
}

/// What "Something else" may use.
enum CustomTools {
    /// The parts of a server the user may choose from, or nil for none.
    ///
    /// The AI fills these calls in itself, and it reads the summary, which
    /// comes from what people said. So nothing that writes to people is
    /// offered: that has its own rows, where Mila decides who gets it.
    static func allowed(_ server: ToolServer) -> ToolServer? {
        let name = server.name.lowercased()
        guard server.isConnected,
              !["slack", "mail", "calendar", "outlook", "teams", "telegram", "whatsapp", "discord", "twilio"]
                .contains(where: name.contains),
              ToolService.allCases.allSatisfy({ $0.tools(of: server) == nil }) else { return nil }
        var part = server
        let prefix = ToolGate.prefix(of: server.name).count + 2
        part.tools = server.tools.filter { tool in
            let short = tool.dropFirst(prefix).lowercased()
            return !["send", "mail", "message", "reply", "forward", "invite", "share", "post_to", "notify", "sms"]
                .contains(where: short.contains)
        }
        return part.tools.isEmpty ? nil : part
    }
}
