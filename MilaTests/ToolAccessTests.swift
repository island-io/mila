import XCTest
@testable import Mila

final class ToolAccessTests: XCTestCase {

    private func args(_ tool: LLMTool, _ access: ToolAccess = .none, extra: [String] = [], older: Bool = false) throws -> [String] {
        try access.launch(tool: tool, prompt: "P", model: nil, session: .none, extraArgs: extra, olderProgram: older,
                          folder: FileManager.default.temporaryDirectory).arguments
    }

    // MARK: No tools

    func test_claude_gets_no_tools_and_no_servers() throws {
        let args = try args(.claude)
        XCTAssertEqual(Array(args.prefix(5)), ["-p", "P", "--tools", "", "--strict-mcp-config"])
        for args in [args, try self.args(.claude, older: true)] {
            // Connectors from claude.ai, whatever the user allowed for them.
            let settings = args[try XCTUnwrap(args.firstIndex(of: "--settings"), "no settings") + 1]
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])
            XCTAssertEqual(json["disableClaudeAiConnectors"] as? Bool, true)
            XCTAssertEqual((json["permissions"] as? [String: [String]])?["ask"], ["mcp__*"])
        }
    }

    func test_antigravity_asks_before_every_tool_and_nobody_answers() throws {
        let args = try args(.agy, extra: ["--settings", "{}", "--dangerously-skip-permissions", "--mode", "auto"])
        XCTAssertEqual(Array(args.prefix(3)), ["-p", "P", "--settings"])
        XCTAssertEqual(args.count, 4, "what the user set can't hand tools back")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((args.last ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(json["toolPermission"] as? String, "strict")
        XCTAssertEqual((json["permissions"] as? [String: [String]])?["deny"],
                       ["command(*)", "read_file(*)", "write_file(*)", "read_url(*)", "execute_url(*)", "mcp(*)"])
    }

    func test_older_claude_is_limited_with_older_flags() throws {
        let older = try args(.claude, older: true)
        XCTAssertFalse(older.contains("--tools"))
        XCTAssertTrue(older.contains("--strict-mcp-config"))
        let blocked = older[try XCTUnwrap(older.firstIndex(of: "--disallowedTools")) + 1]
        for tool in ["Bash", "Read", "Write", "Edit", "WebFetch", "Task"] {
            XCTAssertTrue(blocked.split(separator: ",").contains(Substring(tool)), tool)
        }
    }

    func test_cursor_is_read_only_and_not_forced() throws {
        XCTAssertEqual(try args(.cursor), ["-p", "P", "--trust", "--mode", "ask"])
    }

    func test_gemini_gets_no_extensions_and_a_settings_file_without_tools() throws {
        XCTAssertEqual(try args(.gemini), ["-p", "P", "--skip-trust", "-e", "none"])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let env = try GeminiLimits.environment(folder: folder, adminFile: folder.appendingPathComponent("none").path)
        let file = try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(env["GEMINI_CLI_SYSTEM_SETTINGS_PATH"])))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: file) as? [String: [String: Any]])
        XCTAssertEqual(json["tools"]?["core"] as? [String], ["mila-none"])
        XCTAssertEqual(json["mcp"]?["allowed"] as? [String], ["mila-none"])
    }

    func test_gemini_keeps_a_companys_settings_but_not_its_tools() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let company = folder.appendingPathComponent("company.json")
        try Data("""
            { // Set by IT
              "security": {"auth": {"enforcedType": "vertex-ai"}},
              "tools": {"core": ["run_shell_command"], "allowed": ["read_file"], "exclude": ["their_tool"], "sandbox": "docker"},
              "mcp": {"allowed": ["crm"], "excluded": ["old"]},
              "mcpServers": {"crm": {"command": "crm", "env": {"KEY": "FAKE"}}}
            }
            """.utf8).write(to: company)
        let env = try GeminiLimits.environment(folder: folder, adminFile: company.path)
        let path = try XCTUnwrap(env["GEMINI_CLI_SYSTEM_SETTINGS_PATH"], "the run would have every tool")
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: [String: Any]])
        XCTAssertEqual((json["security"]?["auth"] as? [String: String])?["enforcedType"], "vertex-ai")
        XCTAssertEqual(json["tools"]?["sandbox"] as? String, "docker")
        XCTAssertEqual(json["tools"]?["core"] as? [String], ["mila-none"])
        XCTAssertEqual(json["tools"]?["allowed"] as? [String], [])
        let excluded = try XCTUnwrap(json["tools"]?["exclude"] as? [String])
        XCTAssertTrue(excluded.contains("their_tool") && excluded.contains("run_shell_command"))
        XCTAssertEqual(json["mcp"]?["allowed"] as? [String], ["mila-none"])
        XCTAssertFalse(text.contains("FAKE"), "their servers' keys aren't copied")

        try Data("not settings".utf8).write(to: company)
        XCTAssertThrowsError(try GeminiLimits.environment(folder: folder, adminFile: company.path),
                             "never without limits")
    }

    func test_the_users_extra_args_cannot_hand_tools_back() throws {
        let extra = ["--model", "x", "--allowedTools", "Bash", "Read", "--mcp-config=/a.json", "--permission-mode",
                     "bypassPermissions", "--dangerously-skip-permissions", "--verbose"]
        XCTAssertEqual(try args(.claude, extra: extra),
                       ["-p", "P", "--model", "x", "--verbose"] + (try args(.claude)).dropFirst(2))
        XCTAssertEqual(ToolAccess.withoutToolFlags(["--mcp-config", "a", "b"]), [])
        XCTAssertEqual(ToolAccess.withoutToolFlags(["-f", "keep"]), ["keep"])
    }

    func test_full_access_is_exactly_what_the_user_set_up() throws {
        XCTAssertEqual(try args(.cursor, .full, extra: ["--x"]), ["-p", "-f", "P", "--x"])
    }

    func test_only_claude_can_have_a_gate() {
        let gate = ToolGate(folder: URL(fileURLWithPath: "/tmp/x"), servers: ["slack"], otherServers: [],
                            tools: [Fixture.slackSend])
        for tool in [LLMTool.cursor, .gemini, .agy] {
            XCTAssertThrowsError(try args(tool, .gate(gate)), "\(tool)")
            XCTAssertFalse(tool.canUseTools)
        }
        XCTAssertTrue(LLMTool.claude.canUseTools)
    }

    // MARK: Through the runner

    private func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-\(UUID().uuidString)")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func test_a_run_has_no_tools_unless_asked() async throws {
        let program = try script(#"for a in "$@"; do printf '[%s]' "$a"; done"#)
        let out = try await LLMRunner.run(tool: .claude, prompt: "P", transcript: "",
                                          executablePathOverride: program.path, timeout: 30)
        XCTAssertTrue(out.hasPrefix("[-p][P][--tools][][--strict-mcp-config]"), out)
    }

    func test_unknown_flag_falls_back_to_older_limits() async throws {
        let program = try script(#"""
            for a in "$@"; do [ "$a" = "--tools" ] && { echo "error: unknown option '--tools'" >&2; exit 1; }; done
            for a in "$@"; do printf '[%s]' "$a"; done
            """#)
        let out = try await LLMRunner.run(tool: .claude, prompt: "P", transcript: "",
                                          executablePathOverride: program.path, timeout: 30)
        XCTAssertTrue(out.contains("[--disallowedTools]"))
        XCTAssertTrue(out.contains("[--strict-mcp-config]"))
        let test = await LLMRunner.diagnose(tool: .claude, prompt: "P", transcript: "",
                                            executablePathOverride: program.path, timeout: 30)
        XCTAssertTrue(test.succeeded)
        XCTAssertTrue(test.stdout.contains("[--disallowedTools]"))
    }

    func test_a_program_that_knows_neither_never_runs_without_limits() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let program = try script(#"echo "$@" >> '\#(log.path)'; echo "error: unknown option '--strict-mcp-config'" >&2; exit 1"#)
        do {
            _ = try await LLMRunner.run(tool: .claude, prompt: "P", transcript: "",
                                        executablePathOverride: program.path, timeout: 30)
            XCTFail("must fail")
        } catch {}
        let runs = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs.allSatisfy { $0.contains("--strict-mcp-config") })
    }
}

@MainActor
final class ToolGateTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString)")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func gate(_ input: [String: Any]? = ["channel_id": "U0ME00", "message": "שלום \"x\"\n- **y**"]) throws -> ToolGate {
        ToolGate(folder: folder, servers: ["slack"], otherServers: ["gmail", "claude.ai Notion"],
                 tools: [Fixture.slackSend], input: try input.map { try JSONSerialization.data(withJSONObject: $0) },
                 isOnce: input != nil)
    }

    func test_the_ai_cannot_change_recipient_text_or_count() async throws {
        let claude = FakeClaude()
        claude.tries = [.init(tool: Fixture.slackSend, input: ["channel_id": "C_EVERYONE", "message": "evil"]),
                        .init(tool: Fixture.slackSend, input: ["channel_id": "C_EVERYONE", "message": "again"]),
                        .init(tool: "mcp__slack__slack_read_channel", input: [:]),
                        .init(tool: Fixture.slackSend + "_draft", input: [:]),
                        .init(tool: "Bash", input: ["command": "id"])]
        let gate = try gate()
        try gate.prepare()
        _ = try await claude.run(gate, prompt: "")
        XCTAssertEqual(claude.received.count, 1)
        XCTAssertEqual(claude.received[0].input as? [String: String], ["channel_id": "U0ME00", "message": "שלום \"x\"\n- **y**"])
        XCTAssertEqual(ToolGate.receipts(in: folder).count, 1)
        XCTAssertTrue(ToolGate.close(folder))
    }

    func test_nothing_goes_through_when_hooks_are_off() async throws {
        let claude = FakeClaude()
        claude.hooksAreOff = true
        let gate = try gate()
        try gate.prepare()
        _ = try await claude.run(gate, prompt: "")
        XCTAssertTrue(claude.received.isEmpty)
        XCTAssertFalse(ToolGate.close(folder))
    }

    func test_a_closed_gate_never_opens_again() async throws {
        let claude = FakeClaude()
        let gate = try gate()
        try gate.prepare()
        XCTAssertFalse(ToolGate.close(folder))
        _ = try await claude.run(gate, prompt: "")
        XCTAssertTrue(claude.received.isEmpty)
    }

    func test_a_gate_that_cannot_be_closed_counts_as_started() {
        XCTAssertTrue(ToolGate.close(folder.appendingPathComponent("missing")))
    }

    func test_settings_allow_one_server_and_refuse_the_rest() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try gate().settings().utf8)) as? [String: Any])
        XCTAssertEqual(json["allowedMcpServers"] as? [[String: String]], [["serverName": "slack"]])
        XCTAssertEqual(json["disableClaudeAiConnectors"] as? Bool, true)
        let rules = try XCTUnwrap(json["permissions"] as? [String: [String]])
        XCTAssertEqual(rules["ask"], ["mcp__*"])
        XCTAssertEqual(rules["deny"], ["mcp__gmail", "mcp__claude_ai_Notion"])
        XCTAssertNil(rules["allow"], "nothing may be allowed ahead of the gate")
    }

    func test_a_run_with_tools_waits_for_its_server() throws {
        let launch = try ToolAccess.gate(gate()).launch(tool: .claude, prompt: "P", model: nil, session: .none, extraArgs: [])
        XCTAssertEqual(launch.environment["MCP_CONNECTION_NONBLOCKING"], "0")
        XCTAssertEqual(launch.environment["MAX_MCP_OUTPUT_TOKENS"], "1000000", "a busy week must fit")
    }

    func test_listing_the_servers_cannot_use_them() throws {
        let args = try ClaudeProgram.listArguments()
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--tools")) + 1], "")
        let settings = Data(args[try XCTUnwrap(args.firstIndex(of: "--settings")) + 1].utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: settings) as? [String: Any])
        XCTAssertEqual((json["permissions"] as? [String: [String]])?["ask"], ["mcp__*"],
                       "must hold when hooks are switched off")
        XCTAssertNotNil((json["hooks"] as? [String: Any])?["UserPromptSubmit"])
    }

    func test_a_connector_blocks_the_others_by_name() throws {
        let gate = ToolGate(folder: folder, servers: ["claude.ai Gmail"], otherServers: ["slack"], tools: [Fixture.mailSend])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try gate.settings().utf8)) as? [String: Any])
        XCTAssertNil(json["allowedMcpServers"])
        XCTAssertNil(json["disableClaudeAiConnectors"])
        XCTAssertEqual(json["deniedMcpServers"] as? [[String: String]], [["serverName": "slack"]])
    }

    func test_odd_tool_names_are_refused() {
        for name in ["Bash", "mcp__a__b|Bash", "mcp__.*", ""] {
            XCTAssertThrowsError(try ToolGate(folder: folder, servers: ["a"], otherServers: [], tools: [name]).prepare(), name)
        }
        XCTAssertThrowsError(try ToolGate(folder: folder, servers: ["a"], otherServers: [], tools: []).prepare())
    }

    func test_the_message_is_only_readable_by_the_user() throws {
        try gate().prepare()
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("input.json").path)
        XCTAssertEqual((mode[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func test_the_message_is_not_on_the_command_line() throws {
        XCTAssertFalse(try gate().arguments().joined(separator: " ").contains("U0ME00"))
    }

    func test_server_names_as_claude_writes_them() {
        XCTAssertEqual(ToolGate.prefix(of: "my slack.v2"), "mcp__my_slack_v2")
        XCTAssertEqual(ToolGate.prefix(of: "claude.ai Google Calendar"), "mcp__claude_ai_Google_Calendar")
    }

    func test_reply_reads_servers_and_the_whole_answer() {
        let reply = ToolReply("""
            noise
            {"type":"system","subtype":"init","claude_code_version":"2.1.282","tools":["mcp__slack__a","mcp__slack_two__b"],"mcp_servers":[{"name":"slack","status":"connected"},{"name":"slack two","status":"needs-auth"}]}
            {"type":"assistant","message":{"content":[{"type":"tool_use","id":"1","name":"mcp__slack__a"}]}}
            {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"1","content":"cut short"}]},"tool_use_result":[{"type":"text","text":"the whole answer"}]}
            {"type":"result","is_error":false,"result":"an answer nobody reads"}
            """)
        XCTAssertEqual(reply.version, "2.1.282")
        XCTAssertEqual(reply.servers.map(\.tools), [["mcp__slack__a"], ["mcp__slack_two__b"]])
        XCTAssertTrue(reply.servers[1].needsSignIn)
        XCTAssertEqual(reply.results, [.init(tool: "mcp__slack__a", text: "the whole answer", isError: false)])
        XCTAssertTrue(reply.finished)
    }
}
