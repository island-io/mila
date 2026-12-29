import XCTest
@testable import Mila

/// Runs a small script in place of Claude.
@MainActor
final class ClaudeProgramTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeProgramTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = "ClaudeProgramTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private var script: URL { folder.appendingPathComponent("claude") }

    /// Its calendar needs a moment, like the real one: Claude says "pending"
    /// unless it was told to wait. "claude update" makes it a new version.
    private func install(_ version: String) throws {
        let text = """
        #!/bin/sh
        here="$(dirname "$0")"
        if [ "$1" = update ]; then echo asked > "$here/updated"; exit 0; fi
        version=\(version)
        [ -e "$here/updated" ] && version=2.1.999
        if [ "$MCP_CONNECTION_NONBLOCKING" = 0 ]; then
          status=connected; tools='"mcp__google-calendar__list-events","mcp__google-calendar__list-calendars"'
        else status=pending; tools=; fi
        echo "{\\"type\\":\\"system\\",\\"subtype\\":\\"init\\",\\"claude_code_version\\":\\"$version\\",\\"tools\\":[$tools],\\"mcp_servers\\":[{\\"name\\":\\"google-calendar\\",\\"status\\":\\"$status\\"}]}"
        """
        try Data(text.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    private func make(isMilasCopy: Bool) -> ClaudeProgram {
        let settings = LLMSettings(defaults: defaults)
        settings.tool = .claude
        settings.executablePath = script.path
        return ClaudeProgram(settings: settings,
                             managedBinary: isMilasCopy ? script : folder.appendingPathComponent("other"))
    }

    func test_waits_for_a_server_that_is_slow_to_start() async throws {
        try install("2.1.282")
        let servers = try await make(isMilasCopy: false).servers()
        XCTAssertEqual(servers.map(\.status), ["connected"])
        XCTAssertNotNil(servers.first.flatMap(ToolService.calendar.tools))
    }

    func test_milas_own_copy_is_updated_without_asking() async throws {
        try install("2.1.263")
        let claude = make(isMilasCopy: true)
        var seen: [Int?] = []
        claude.onUpdating = { seen.append($0) }
        claude.updateMilasCopy = { [unowned self] progress in
            progress(nil)
            progress(43)
            try install("2.1.358")
        }
        let servers = try await claude.servers()
        XCTAssertEqual(servers.map(\.name), ["google-calendar"])
        XCTAssertEqual(seen, [nil, 43])
    }

    func test_says_why_milas_own_copy_could_not_be_updated() async throws {
        try install("2.1.263")
        let claude = make(isMilasCopy: true)
        claude.updateMilasCopy = { _ in throw ClaudeSetupSettings.UpdateFailed(errorDescription: "No internet.") }
        do {
            _ = try await claude.servers()
            XCTFail("it is still too old")
        } catch { XCTAssertEqual(error as? AssistantError, .updateFailed("No internet.")) }
    }

    func test_the_users_own_copy_is_updated_only_on_request() async throws {
        try install("2.1.263")
        let claude = make(isMilasCopy: false)
        claude.updateMilasCopy = { _ in XCTFail("not Mila's copy") }
        do {
            _ = try await claude.servers()
            XCTFail("it is too old")
        } catch { XCTAssertEqual(error as? AssistantError, .needsUpdate) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("updated").path))
        await claude.update()
        let servers = try await claude.servers()
        XCTAssertEqual(servers.count, 1)
    }
}
