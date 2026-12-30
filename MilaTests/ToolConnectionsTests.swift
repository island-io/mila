import XCTest
@testable import Mila

@MainActor
final class ToolConnectionsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var opened: [URL] = []

    override func setUp() async throws {
        suite = "ToolConnectionsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        opened = []
    }
    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func make(_ claude: FakeClaude) -> ToolConnections {
        claude.answers["mcp__slack__slack_read_user_profile"] = "# Your profile\nUser ID: U0FAKE12345\nReal name: Dana"
        claude.answers["mcp__mila-slack__slack_read_user_profile"] = "**User ID:** U0FAKE99999"
        claude.answers["mcp__google-calendar__list-calendars"] = #"{"calendars":[{"id":"team@x.com"},{"id":"Dana@example.com","primary":true}]}"#
        return ToolConnections(program: claude, assistantName: { "Claude" }, openURL: { [unowned self] in opened.append($0) },
                               defaults: defaults, pollInterval: .milliseconds(1), pollLimit: 3)
    }

    private func connect(_ service: ToolService, _ connections: ToolConnections) async {
        connections.connect(service)
        XCTAssertTrue(connections.state(service).isConnecting)
        await until { !connections.state(service).isConnecting }
    }

    func test_uses_a_server_the_user_already_has() async {
        let claude = FakeClaude()
        let connections = make(claude)
        await connect(.slack, connections)
        await connect(.calendar, connections)
        await connect(.gmail, connections)
        XCTAssertEqual(connections.state(.slack), .connected("slack"))
        XCTAssertEqual(connections.connections[.slack]?.account, "U0FAKE12345")
        XCTAssertEqual(connections.connections[.calendar]?.account, "dana@example.com")
        XCTAssertEqual(connections.state(.gmail), .connected("claude.ai Gmail"))
        XCTAssertTrue(claude.added.isEmpty)
        XCTAssertTrue(claude.received.allSatisfy { !$0.tool.contains("send") }, "checking only reads")
    }

    func test_remembers_after_relaunch() async {
        let claude = FakeClaude()
        await connect(.slack, make(claude))
        let again = make(claude)
        XCTAssertEqual(again.state(.slack), .connected("slack"))
        XCTAssertEqual(again.state(.calendar), .notConnected)
    }

    func test_nothing_secret_is_saved() async throws {
        await connect(.slack, make(FakeClaude()))
        let saved = try XCTUnwrap(defaults.data(forKey: "assistant.connection.slack"))
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["server", "tools", "account", "addedByMila"])
    }

    func test_a_slack_server_that_cannot_say_who_the_user_is_is_not_used() async {
        let claude = FakeClaude()
        claude.known = [.made("slack", ["conversations_add_message", "channels_list"])]
        claude.onSignIn = { claude, name in
            claude.known.removeAll { $0.name == name }
            claude.known.append(.made(name, ["slack_send_message", "slack_read_user_profile"]))
        }
        let connections = make(claude)
        await connect(.slack, connections)
        XCTAssertEqual(claude.added, ["mila-slack"])
        XCTAssertEqual(claude.signedIn, ["mila-slack"])
        XCTAssertEqual(connections.state(.slack), .connected("mila-slack"))
        XCTAssertEqual(connections.connections[.slack]?.addedByMila, true)
        connections.disconnect(.slack)
        await until { claude.removed == ["mila-slack"] }
    }

    func test_disconnect_leaves_the_users_own_server() async {
        let claude = FakeClaude()
        let connections = make(claude)
        var changes: [Bool] = []
        connections.onChange = { changes.append($1) }
        await connect(.slack, connections)
        connections.disconnect(.slack)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(claude.removed.isEmpty)
        XCTAssertEqual(changes, [true, false])
        XCTAssertNil(defaults.data(forKey: "assistant.connection.slack"))
    }

    func test_google_opens_the_users_claude_page() async {
        let claude = FakeClaude()
        claude.known = []
        let connections = make(claude)
        await connect(.calendar, connections)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://claude.ai/customize/connectors"])
        guard case .broken = connections.state(.calendar) else { return XCTFail("nothing was connected") }
    }

    func test_google_needs_a_claude_account() async {
        let claude = FakeClaude()
        claude.known = []
        claude.signIn = "oauth_token"
        let connections = make(claude)
        await connect(.gmail, connections)
        XCTAssertTrue(opened.isEmpty)
        guard case .broken(let why) = connections.state(.gmail) else { return XCTFail() }
        XCTAssertTrue(why.contains("Claude account"))
    }

    func test_an_answer_without_one_clear_slack_id_is_refused() {
        XCTAssertThrowsError(try ToolService.slack.account(from: "Hello!"))
        XCTAssertThrowsError(try ToolService.slack.account(from: "User ID: U0AAAAAAA\nUser ID: U0BBBBBBB"))
        XCTAssertThrowsError(try ToolService.slack.account(from: "User ID: C0CHANNEL"))
        XCTAssertThrowsError(try ToolService.slack.account(from: "Status: my User ID: U0AAAAAAA is cool"))
    }

    func test_an_old_claude_is_updated_with_one_click() async {
        let claude = FakeClaude()
        claude.isTooOld = true
        let connections = make(claude)
        await connect(.calendar, connections)
        XCTAssertTrue(connections.state(.calendar).isOutdated)
        XCTAssertEqual(claude.updates, 0, "the user's own copy is only updated when they ask")
        connections.connect(.calendar)
        XCTAssertEqual(connections.state(.calendar), .connecting("Updating Claude"))
        await until { !connections.state(.calendar).isConnecting }
        XCTAssertEqual(claude.updates, 1)
        XCTAssertEqual(connections.state(.calendar), .connected("google-calendar"))
    }

    func test_an_update_that_did_not_help_says_what_to_do() async throws {
        let claude = FakeClaude()
        claude.isTooOld = true
        claude.updateWorks = false
        let connections = make(claude)
        await connect(.calendar, connections)
        await connect(.calendar, connections)
        XCTAssertTrue(connections.state(.calendar).isOutdated)
        XCTAssertTrue(try XCTUnwrap(connections.state(.calendar).problem).contains("claude update"))
    }

    /// Claude 2.1.358 prints an error in place of a long answer.
    func test_reads_an_answer_that_claude_did_not_print() async {
        let claude = FakeClaude()
        claude.prints = "Error: result exceeds maximum allowed tokens. Output has been saved to a file."
        let connections = make(claude)
        await connect(.calendar, connections)
        XCTAssertEqual(connections.state(.calendar), .connected("google-calendar"))
        XCTAssertEqual(connections.connections[.calendar]?.account, "dana@example.com")
    }

    func test_shows_what_the_calendar_itself_complained_about() async throws {
        let claude = FakeClaude()
        claude.refusal = "Sign in to Google again"
        let connections = make(claude)
        await connect(.calendar, connections)
        XCTAssertEqual(connections.state(.calendar).problem, "Google Calendar reported a problem: Sign in to Google again")
    }

    func test_an_outdated_connection_can_be_disconnected() async {
        let claude = FakeClaude()
        let connections = make(claude)
        await connect(.slack, connections)
        XCTAssertFalse(connections.canForget(.slack))
        connections.report(AssistantError.needsUpdate, for: .slack)
        XCTAssertTrue(connections.state(.slack).isOutdated)
        XCTAssertTrue(connections.canForget(.slack))
        connections.disconnect(.slack)
        XCTAssertNil(connections.connections[.slack])
        XCTAssertFalse(connections.canForget(.slack))
    }

    /// The first try is still updating when the user cancels it and connects
    /// again. The second one must stay theirs to cancel.
    func test_a_cancelled_try_does_not_disturb_the_next_one() async {
        let claude = FakeClaude()
        claude.isTooOld = true
        let connections = make(claude)
        await connect(.calendar, connections)
        var first: CheckedContinuation<Void, Never>?, second: CheckedContinuation<Void, Never>?
        claude.duringUpdate = { await withCheckedContinuation { first = $0 } }
        connections.connect(.calendar)
        await until { first != nil }
        connections.cancelConnecting(.calendar)

        claude.isTooOld = false
        claude.beforeRun = { await withCheckedContinuation { second = $0 } }
        connections.connect(.calendar)
        await until { second != nil }
        first?.resume()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(connections.state(.calendar).isConnecting)
        connections.cancelConnecting(.calendar)
        second?.resume()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(connections.state(.calendar), .notConnected)
        XCTAssertNil(connections.connections[.calendar], "cancelled, so nothing may be saved")
    }

    func test_shows_how_far_an_update_is() async {
        let claude = FakeClaude()
        let connections = make(claude)
        connections.connect(.calendar)
        claude.onUpdating?(43)
        XCTAssertEqual(connections.state(.calendar), .connecting("Updating Claude, 43%"))
        XCTAssertEqual(connections.state(.slack), .notConnected)
        await until { !connections.state(.calendar).isConnecting }
        claude.onUpdating?(50)
        XCTAssertTrue(connections.isConnected(.calendar))
    }

    func test_a_slow_calendar_is_not_taken_for_a_missing_one() async throws {
        let claude = FakeClaude()
        claude.known = [ToolServer(name: "google-calendar", status: "pending", tools: [])]
        claude.signIn = "oauth_token"
        let connections = make(claude)
        await connect(.calendar, connections)
        let problem = try XCTUnwrap(connections.state(.calendar).problem)
        XCTAssertFalse(problem.contains("Claude account"), problem)
        XCTAssertTrue(problem.contains("Try again"), problem)
    }

    func test_a_slow_start_does_not_end_a_connection() async {
        let claude = FakeClaude()
        let connections = make(claude)
        await connect(.calendar, connections)
        claude.known = [ToolServer(name: "google-calendar", status: "pending", tools: [])]
        do {
            _ = try await claude.read("mcp__google-calendar__list-events", on: "google-calendar", input: [:])
            XCTFail("it isn't ready")
        } catch { connections.report(error, for: .calendar) }
        XCTAssertTrue(connections.isConnected(.calendar))
    }

    func test_cancel_goes_back() async {
        let claude = FakeClaude()
        claude.known = []
        let connections = make(claude)
        connections.connect(.calendar)
        connections.cancelConnecting(.calendar)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(connections.state(.calendar), .notConnected)
        XCTAssertTrue(opened.isEmpty)
    }

    func test_something_else_never_offers_ways_to_message_people() async {
        let claude = FakeClaude()
        claude.known.append(.made("company-mail", ["archive"]))
        let connections = make(claude)
        await connections.loadOtherServers()
        XCTAssertEqual(connections.otherServers?.map(\.name), ["notion"])
        XCTAssertEqual(connections.otherServers?.first?.tools,
                       ["mcp__notion__API-post-page", "mcp__notion__API-delete-a-block", "mcp__notion__API-post-search"])
        XCTAssertEqual(ToolServer.notion.title(of: "mcp__notion__API-delete-a-block"), "Delete a block")
    }

    /// "Looking at what Claude can use" went on forever.
    func test_something_else_says_when_the_tools_cannot_be_listed() async {
        let claude = FakeClaude()
        claude.listFails = true
        let connections = make(claude)
        await connections.loadOtherServers()
        XCTAssertNil(connections.otherServers)
        XCTAssertEqual(connections.otherServersProblem, "Claude didn't say what it can use.")
        claude.isTooOld = true
        await connections.loadOtherServers()
        XCTAssertEqual(connections.otherServersProblem, "The Claude on this Mac is too old for this. Update it, then try again.")
        (claude.isTooOld, claude.listFails) = (false, false)
        await connections.loadOtherServers()
        XCTAssertNil(connections.otherServersProblem)
        XCTAssertEqual(connections.otherServers?.map(\.name), ["notion"])
    }
}
