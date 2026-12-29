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
            return Launch(arguments: base + added, addedCount: added.count)
        case .none:
            var start = base
            var added = Self.withoutToolFlags(extraArgs)
            var environment: [String: String] = [:]
            switch tool {
            case .claude:
                added += olderProgram ? ["--disallowedTools", Self.claudeBuiltIns] : ["--tools", ""]
                added.append("--strict-mcp-config")
            case .cursor:
                // `-f` approves everything. "ask" is its read-only mode.
                start.removeAll { $0 == "-f" && $0 != prompt }
                added += ["--trust", "--mode", "ask"]
            case .gemini:
                added += ["-e", "none"]
                environment = try GeminiLimits.environment(folder: folder)
            case .agy, .none, .openaiCompatible:
                break
            }
            return Launch(arguments: start + added, addedCount: added.count, environment: environment)
        }
    }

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
    static let adminFile = "/Library/Application Support/GeminiCli/settings.json"

    static let settings = """
        {"tools":{"core":["mila-none"],"allowed":[],"exclude":["delegate_to_agent","activate_skill",\
        "save_memory","run_shell_command","web_fetch","google_web_search","read_file","list_directory"]},\
        "mcp":{"allowed":["mila-none"]}}
        """

    static func environment(folder: URL = AssistantFolder.url,
                            adminFileExists: Bool = FileManager.default.fileExists(atPath: adminFile))
        throws -> [String: String] {
        // A company's own file stays in charge.
        guard !adminFileExists else { return [:] }
        let file = folder.appendingPathComponent("gemini-no-tools.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(settings.utf8).write(to: file, options: .atomic)
        return ["GEMINI_CLI_SYSTEM_SETTINGS_PATH": file.path]
    }
}

/// Where Mila keeps the files for these runs.
enum AssistantFolder {
    static let url = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("Mila-assistant", isDirectory: true)
}
