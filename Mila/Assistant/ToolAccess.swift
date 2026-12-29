import Foundation

/// What an AI program may touch during one run.
///
/// Without limits these programs start every server the user configured and
/// can use all of them. A transcript is text from other people, so a run that
/// reads one gets nothing at all.
enum ToolAccess: Equatable {
    /// No tools, no servers. Naming, summaries, folders, drawing.
    case none
    /// Everything the user's own setup allows. Only for something the user
    /// started by hand and that needs it.
    case full
    /// The tools of a `ToolGate` and nothing else. Claude only.
    case gate(ToolGate)

    struct Launch: Equatable {
        var arguments: [String]
        /// How many of them, at the end, are hidden in the log.
        var addedCount: Int
        var environment: [String: String] = [:]
    }

    /// The command line for one run. `extraArgs` are the user's own.
    func launch(tool: LLMTool, prompt: String, model: String?, session: LLMSession,
                extraArgs: [String], olderProgram: Bool = false,
                folder: URL = AssistantFolder.url) throws -> Launch {
        let base = tool.arguments(prompt: prompt, model: model, session: session)
        switch self {
        case .full:
            return Launch(arguments: base + extraArgs, addedCount: extraArgs.count)
        case .gate(let gate):
            guard tool == .claude else { throw ToolGate.Failure.notSupported }
            let added = try gate.arguments()
            return Launch(arguments: base + added, addedCount: added.count, environment: ToolGate.waitForServers)
        case .none:
            var start = base
            var added = Self.withoutToolFlags(extraArgs)
            var environment: [String: String] = [:]
            switch tool {
            case .claude:
                added += olderProgram ? ["--disallowedTools", Self.claudeBuiltIns] : ["--tools", ""]
                added += ["--strict-mcp-config", "--settings", Self.claudeNoServers]
            case .cursor:
                // `-f` approves everything. "ask" is its read-only mode.
                start.removeAll { $0 == "-f" && $0 != prompt }
                added += ["--trust", "--mode", "ask"]
            case .gemini:
                added += ["-e", "none"]
                environment = try GeminiLimits.environment(folder: folder)
            case .agy:
                added += ["--settings", Self.antigravityNoTools]
            case .none, .openaiCompatible:
                break
            }
            return Launch(arguments: start + added, addedCount: added.count, environment: environment)
        }
    }

    /// In case a connector from claude.ai gets past `--strict-mcp-config`: a
    /// question nobody answers is a no, also for tools the user allowed.
    private static let claudeNoServers = #"{"disableClaudeAiConnectors":true,"permissions":{"ask":["mcp__*"]}}"#

    /// Antigravity has no flag for "no tools". "strict" asks before every one,
    /// and in a run without a person the answer is no. The rules say it again
    /// for the tools that have one. From its documentation; not tried on a Mac
    /// that has it.
    private static let antigravityNoTools = #"{"toolPermission":"strict","permissions":{"deny":["command(*)","# +
        #""read_file(*)","write_file(*)","read_url(*)","execute_url(*)","mcp(*)"]}}"#

    /// `--tools` is newer than `--disallowedTools`.
    private static let claudeBuiltIns = "Bash,BashOutput,KillShell,Read,Edit,MultiEdit,Write,NotebookEdit,NotebookRead,"
        + "Glob,Grep,LS,WebFetch,WebSearch,Task,Agent,TodoWrite,Skill,SlashCommand,ExitPlanMode"

    /// Flags in the user's "Extra args" that would hand tools back.
    /// The number is how many values follow; nil is "until the next flag".
    private static let toolFlags: [String: Int?] = [
        "--tools": nil, "--allowedTools": nil, "--allowed-tools": nil, "--mcp-config": nil, "--add-dir": nil,
        "--allowed-mcp-server-names": nil, "--include-directories": nil, "--extensions": nil, "-e": nil,
        "--permission-mode": 1, "--settings": 1, "--plugin-dir": 1, "--approval-mode": 1, "--mode": 1,
        "--dangerously-skip-permissions": 0, "--allow-dangerously-skip-permissions": 0,
        "--approve-mcps": 0, "--yolo": 0, "-y": 0, "-f": 0, "--force": 0, "--chrome": 0,
    ]

    static func withoutToolFlags(_ args: [String]) -> [String] {
        var kept: [String] = []
        var index = 0
        while index < args.count {
            let name = args[index].split(separator: "=", maxSplits: 1).first.map(String.init) ?? args[index]
            guard let values = toolFlags[name] else {
                kept.append(args[index])
                index += 1
                continue
            }
            let hasValueInside = args[index].contains("=")
            index += 1
            if hasValueInside { continue }
            var left = values ?? .max
            while left > 0, index < args.count, values != nil || !args[index].hasPrefix("-") {
                index += 1
                left -= 1
            }
        }
        return kept
    }
}

/// Gemini has no flag that turns its own tools off, but it reads a settings
/// file that outranks the user's.
enum GeminiLimits {
    /// Where a company puts its own. Mila's copy keeps everything in it except
    /// what would give a run tools.
    static let adminFile = "/Library/Application Support/GeminiCli/settings.json"

    struct UnreadableCompanySettings: LocalizedError {
        var errorDescription: String? {
            "Mila can't read your company's Gemini settings, so it can't keep Gemini away from its tools."
        }
    }

    private static let builtIns = ["delegate_to_agent", "activate_skill", "save_memory", "run_shell_command",
                                   "web_fetch", "google_web_search", "read_file", "list_directory"]

    static func settings(company: [String: Any] = [:]) -> [String: Any] {
        var all = company
        var tools = all["tools"] as? [String: Any] ?? [:]
        tools["core"] = ["mila-none"]
        tools["allowed"] = [String]()
        tools["exclude"] = (tools["exclude"] as? [String] ?? []) + builtIns
        tools["discoveryCommand"] = ""
        all["tools"] = tools
        var servers = all["mcp"] as? [String: Any] ?? [:]
        servers["allowed"] = ["mila-none"]
        all["mcp"] = servers
        // None of them starts, and they can hold keys.
        all["mcpServers"] = nil
        return all
    }

    static func environment(folder: URL = AssistantFolder.url,
                            adminFile: String = ProcessInfo.processInfo.environment["GEMINI_CLI_SYSTEM_SETTINGS_PATH"]
                                ?? GeminiLimits.adminFile) throws -> [String: String] {
        var company: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: adminFile) {
            // Gemini allows comments in it.
            guard let data = FileManager.default.contents(atPath: adminFile),
                  let object = try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any]
            else { throw UnreadableCompanySettings() }
            company = object
        }
        let file = folder.appendingPathComponent("gemini-no-tools.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: settings(company: company), options: .sortedKeys)
            .write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return ["GEMINI_CLI_SYSTEM_SETTINGS_PATH": file.path]
    }
}

/// Where Mila keeps the files for these runs.
enum AssistantFolder {
    static let url = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("Mila-assistant", isDirectory: true)
}
