import SwiftUI
import AppKit

/// Settings → AI: which AI is connected, what it knows about you, and the
/// language it writes in.
struct AISettingsPage: View {
    @EnvironmentObject private var settings: LLMSettings
    @EnvironmentObject private var liveAI: LiveAISettings
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings
    @StateObject private var connector = AIConnector()
    @State private var isConnecting = false
    @State private var showAdvanced = false

    var body: some View {
        SettingsPage(title: SettingsTab.ai.title) {
            if settings.tool == .none {
                SettingsNote("Connect AI and every recording gets a summary, a name and a folder by itself.")
                Button("Connect AI") { startConnecting() }
                    .buttonStyle(.milaPrimary)
                    .padding(.top, 16)
                    .accessibilityIdentifier("ai.connect")
            } else {
                SettingsRow(icon: .star,
                            title: settings.tool.assistantName,
                            detail: settings.isConfigured
                                ? "Summarizes, names, files and draws every recording"
                                : "Something is missing. Press Change to finish.") {
                    Button("Change") { startConnecting() }
                        .buttonStyle(.milaNormal)
                        .accessibilityIdentifier("ai.provider.tool")
                    Button("Disconnect") { settings.tool = .none }
                        .buttonStyle(.milaPlain)
                        .accessibilityIdentifier("ai.disconnect")
                }
                about
                if liveAI.allowsVisuals { drawing }
                outputLanguage
                SettingsAdvanced(isExpanded: $showAdvanced) { AIAdvancedOptions() }
            }
        }
        .sheet(isPresented: $isConnecting) {
            ConnectAISheet(connector: connector) { isConnecting = false }
        }
    }

    private func startConnecting() {
        connector.reset()
        isConnecting = true
    }

    private var about: some View {
        words("About you and your work",
              note: "Names, projects and terms that help Mila get things right in every meeting.",
              example: "For example: I work on Mila with Dana and Yossi. “Pine” is our new design.",
              text: $settings.aboutMe, minHeight: 120, id: "ai.about")
    }

    private var drawing: some View {
        words("How to draw",
              note: "For every drawing Mila makes from now on. What you ask for on a drawing itself comes first.",
              example: "For example: Prefer timelines. Hebrew titles. At most 3 slides.",
              text: $settings.drawingStyle, minHeight: 60, id: "ai.drawing")
    }

    private func words(_ title: String, note: String, example: String, text: Binding<String>,
                       minHeight: CGFloat, id: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.ink)
            SettingsNote(note)
                .padding(.top, 2)
                .padding(.bottom, 9)
            DraftTextBox(placeholder: example, text: text, minHeight: minHeight)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
        }
        .padding(.vertical, 18)
        .overlay(alignment: .bottom) { SettingsLine() }
    }

    private var outputLanguage: some View {
        SettingsRow(title: "Write summaries in") {
            SettingsMenu(label: "Write summaries in", value: name(of: liveAI.outputLanguage)) {
                Picker("Write summaries in", selection: $liveAI.outputLanguage) {
                    Text(name(of: .auto)).tag(LiveAISettings.OutputLanguage.auto)
                    ForEach(languageSettings.choices(with: liveAI.outputLanguage.language)) {
                        Text($0.displayName).tag(LiveAISettings.OutputLanguage.language($0))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                MoreLanguagesButton()
            }
            .accessibilityIdentifier("ai.features.outputLanguage")
        }
    }

    private func name(of language: LiveAISettings.OutputLanguage) -> String {
        language == .auto ? "Same as spoken" : language.displayName
    }
}

private struct ConnectAISheet: View {
    @ObservedObject var connector: AIConnector
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Connect your AI")
                .font(Theme.settingsTitle)
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            Text("With AI, every recording gets a summary, a name and a folder by itself. Only the text is sent, never the audio.")
                .font(Theme.text)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.bottom, 20)
            ConnectAIView(connector: connector)
            HStack {
                Spacer()
                Button("Done", action: onDone)
                    .buttonStyle(.milaNormal)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ai.connect.done")
            }
            .padding(.top, 12)
        }
        .padding(24)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.background)
    }
}

/// A text box that saves once typing pauses. The settings object belongs to
/// the whole app, so saving every letter would redraw every window (#280).
struct DraftTextBox: View {
    let placeholder: String
    @Binding var text: String
    var minHeight: CGFloat = 60

    @State private var draft: String?

    var body: some View {
        MilaTextBox(placeholder,
                    text: Binding(get: { draft ?? text }, set: { draft = $0 }),
                    minHeight: minHeight)
            .task(id: draft) {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { save() }
            }
            .onDisappear(perform: save)
    }

    private func save() {
        guard let draft else { return }
        if draft != text { text = draft }
        self.draft = nil
    }
}

// MARK: - Advanced

private struct AIAdvancedOptions: View {
    @EnvironmentObject private var settings: LLMSettings
    @EnvironmentObject private var liveAI: LiveAISettings
    @State private var showCheck = false

    var body: some View {
        if !settings.isOpenAICompatible { modelRow }
        SettingsRow(title: "Give up after", detail: "For slow models or long meetings") {
            SettingsStepper(label: "Give up after", value: timeoutText,
                            number: Binding(get: { settings.cliTimeout },
                                            set: { settings.cliTimeout = min(max($0, 30), 900) }),
                            range: 30...900, step: 30)
                .accessibilityIdentifier("ai.provider.timeout")
        }

        VStack(alignment: .leading, spacing: 18) {
            PromptField(title: "How to write summaries",
                        text: $liveAI.summaryPrompt,
                        original: LiveAISettings.defaultSummaryPrompt,
                        note: "Mila adds the transcript and asks for action items itself. You can use {{LANGUAGE}}, {{TITLE}}, {{DATE}}, {{DURATION}}, {{SPEAKERS}} and {{MY_NAME}}.",
                        height: 130)
            PromptField(title: "How to name recordings",
                        text: $settings.namePrompt,
                        original: LLMSettings.defaultNamePrompt,
                        height: 70)
            SummaryContextFileRow(path: $settings.summaryContextFile)
            if !settings.isOpenAICompatible { program }
        }
        .padding(.vertical, 18)
        .overlay(alignment: .bottom) { SettingsLine() }

        if settings.tool == .claude { ManagedClaudeRow() }
        check
    }

    // MARK: Model

    @ViewBuilder
    private var modelRow: some View {
        SettingsRow(title: "Model",
                    detail: isManaged ? nil : "Leave on automatic unless you want a cheaper one",
                    managed: isManaged ? .liveAIModel : nil) {
            if settings.tool == .claude {
                SettingsMenu(label: "Model", value: claudeModelName) {
                    Picker("Model", selection: model) {
                        Text("Automatic").tag("")
                        ForEach(Self.claudeModels, id: \.self) { Text($0.capitalized).tag($0) }
                        if !isListedModel { Text(model.wrappedValue).tag(model.wrappedValue) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .disabled(isManaged)
                .accessibilityIdentifier("ai.model")
            } else {
                MilaTextField("Automatic", text: model, width: 200)
                    .disabled(isManaged)
                    .accessibilityLabel("Model")
                    .accessibilityIdentifier("ai.model")
            }
        }
    }

    /// Names the Claude program accepts for the newest model of each kind.
    private static let claudeModels = ["haiku", "sonnet", "opus"]

    /// The organization's profile sets it.
    private var isManaged: Bool { liveAI.isManaged(.liveAIModel) }

    private var model: Binding<String> {
        isManaged ? .constant(liveAI.model) : $settings.modelName
    }

    private var isListedModel: Bool {
        model.wrappedValue.isEmpty || Self.claudeModels.contains(model.wrappedValue)
    }

    private var claudeModelName: String {
        if model.wrappedValue.isEmpty { return "Automatic" }
        return isListedModel ? model.wrappedValue.capitalized : model.wrappedValue
    }

    private var timeoutText: String {
        let seconds = Int(settings.cliTimeout)
        if seconds < 60 { return "\(seconds) seconds" }
        let minutes = Double(seconds) / 60
        let number = minutes == minutes.rounded() ? "\(Int(minutes))" : String(format: "%.1f", minutes)
        return minutes == 1 ? "1 minute" : "\(number) minutes"
    }

    // MARK: Program

    private var program: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsField(label: "Where the \(settings.tool.assistantName) program is",
                          note: "Only if Mila can't find it by itself.") {
                MilaTextField("Find it for me", text: $settings.executablePath)
                    .accessibilityLabel("Where the program is")
                    .accessibilityIdentifier("ai.provider.executablePath")
            }
            SettingsField(label: "Extra options for the program", note: "Added every time Mila runs it.") {
                MilaTextField("None", text: $settings.extraArgs)
                    .accessibilityLabel("Extra options for the program")
                    .accessibilityIdentifier("ai.provider.extraArgs")
            }
        }
    }

    // MARK: Check

    private var check: some View {
        SettingsAdvanced(title: "Check what Mila sends", isExpanded: $showCheck) {
            VStack(alignment: .leading, spacing: 12) {
                SettingsNote("Mila names this sample conversation with your settings, and shows what it sent and what came back.")
                MilaTextBox(text: $settings.testTranscript, minHeight: 90)
                    .accessibilityLabel("Sample conversation")
                Button { Task { await settings.runTest(liveAI: liveAI) } } label: {
                    if settings.isTesting { ProgressView().controlSize(.small) } else { Text("Run") }
                }
                .buttonStyle(.milaNormal)
                .disabled(settings.isTesting)
                .accessibilityLabel("Run the check")
                .accessibilityIdentifier("ai.provider.runTest")
                if let result = settings.lastTestResult { LLMTestResultView(result: result) }
            }
            .padding(.bottom, 14)
        }
    }
}

/// Mila's own copy of Claude: test, reinstall, sign out.
private struct ManagedClaudeRow: View {
    @EnvironmentObject private var claude: ClaudeSetupSettings
    @State private var confirmingSignOut = false

    var body: some View {
        // Someone who installed Claude themselves looks after it themselves.
        if claude.isInstalled {
            VStack(alignment: .leading, spacing: 0) {
                SettingsRow(title: "Claude, installed by Mila", detail: detail, showsLine: false) {
                    if claude.state.isBusy {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { claude.cancelSignIn() }.buttonStyle(.milaPlain)
                    } else {
                        Button("Reinstall") { claude.reinstall() }
                            .buttonStyle(.milaPlain)
                            .accessibilityIdentifier("ai.provider.claudeSetup.reinstall")
                        Button("Sign out") { confirmingSignOut = true }
                            .buttonStyle(.milaNormal)
                            .accessibilityIdentifier("ai.provider.claudeSetup.signOut")
                    }
                }
                if claude.signOutFailed {
                    SettingsWarning("Mila couldn't remove your sign-in from the Keychain, so you are still signed in. Open Keychain Access and delete “\(KeychainClaudeTokenStore.defaultKey)”.")
                }
                SettingsLine()
            }
            .confirmationDialog("Sign out of Claude in Mila?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Sign out") { claude.signOut() }
                Button("Sign out and delete Mila's copy", role: .destructive) { claude.signOut(removeBinary: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A Claude you installed yourself is never touched.")
            }
        }
    }

    private var detail: String {
        if case .problem(let why) = claude.status { return why }
        let version = claude.installedVersion.map { "Version \($0). " } ?? ""
        return version + claude.status.label
    }
}

/// Instructions for the AI, with a way back to Mila's own.
///
/// Resetting replaces what someone wrote in one click, so it can be undone,
/// by the visible button and by ⌘Z (#176).
struct PromptField: View {
    let title: String
    @Binding var text: String
    let original: String
    var note: String?
    var height: CGFloat = 90

    /// Outlives redraws, so the undo history survives a keystroke.
    @StateObject private var undo = PromptUndoBridge()

    var body: some View {
        SettingsField(label: title, note: note) {
            UndoableTextEditor(text: $text, undo: undo)
                .frame(height: height)
                .milaField()
                .accessibilityLabel(title)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 12) {
                if undo.canUndo {
                    Button("Undo") { undo.undo() }.accessibilityIdentifier("ai.prompt.undo")
                }
                if text != original {
                    Button("Use Mila's own") { text = original }
                }
            }
            .buttonStyle(.plain)
            .font(Theme.small)
            .foregroundStyle(Theme.accent)
        }
    }
}

/// The optional background file. Says what state the file is in, because a
/// missing one is otherwise silent.
private struct SummaryContextFileRow: View {
    @Binding var path: String
    @State private var state: SummaryPromptContext.ContextFileState = .notSet
    /// Bumped when Mila becomes active again, so a file fixed in Finder (or a
    /// share that came back) is re-checked rather than keeping a stale line.
    @State private var recheck = 0

    private struct Check: Equatable {
        let path: String
        let generation: Int
    }

    var body: some View {
        SettingsField(label: "File to read before every summary", note: caption) {
            HStack(spacing: 8) {
                MilaTextField("None", text: $path)
                    .accessibilityLabel("File to read before every summary")
                    .accessibilityIdentifier("llm.summary.contextFile.field")
                Button("Choose") { choose() }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("llm.summary.contextFile.choose")
            }
        }
        // Keyed on the path, so typing re-checks and a superseded wait is
        // cancelled; the short pause keeps a keystroke from costing a read.
        // Also re-run when the user comes back to Mila (`recheck`): the file
        // can change state without the path changing.
        .task(id: Check(path: path, generation: recheck)) {
            let current = path
            try? await Task.sleep(nanoseconds: 300_000_000)
            while !Task.isCancelled {
                guard let loaded = await SummaryPromptContext.readContextFile(at: current),
                      !Task.isCancelled else { return }
                state = loaded
                guard loaded == .unavailable else { return }
                // The read is still out (a share that stopped answering).
                // Asking again now would only wait on that same read, so wait
                // for it to come back, then check once more: the line then
                // says what the file is rather than "can't check" for good.
                repeat {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                } while !Task.isCancelled && SummaryPromptContext.isReadingContextFile(at: current)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Already saying "can't check" with this path's read still out:
            // the loop above is waiting on that read and reports when it comes
            // back, so starting over would only wait on it again. Any other
            // line is re-checked, since it can be stale (a summary's read may
            // be the one stuck), and the re-check shares that read.
            guard !(state == .unavailable && SummaryPromptContext.isReadingContextFile(at: path)) else { return }
            recheck += 1
        }
    }

    private var caption: String {
        switch state {
        case .notSet: return "Optional. A text or Markdown file for longer background."
        case .ready(let text): return "Read again before every summary (\(text.count) characters)."
        case .missing: return "There is no file here. Summaries run without it."
        case .unreadable: return "Mila can't open this file. Summaries run without it."
        case .notText: return "This isn't a text file. Summaries run without it."
        case .unavailable: return "Mila can't check this file right now. Summaries run without it until it can."
        case .tooLarge: return "This file is over \(SummaryPromptContext.maxContextFileBytes / 1024) KB. Summaries run without it."
        case .empty: return "This file is empty. Summaries run without it."
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
        }
    }
}

/// What a check sent and got back, so a person can fix a program that
/// doesn't answer.
private struct LLMTestResultView: View {
    let result: LLMTestResult

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusLine

            if !result.command.isEmpty {
                labeledBlock("What Mila ran", text: result.command, copyable: true)
            }
            // OpenAI HTTP path: show the JSON body that was POSTed, for
            // copy-paste debugging. Empty for the CLI path.
            if !result.requestBody.isEmpty {
                labeledBlock("What Mila sent", text: result.requestBody, copyable: true)
            }
            if let error = result.setupError {
                labeledBlock("Problem", text: error, copyable: false)
            }
            if result.didLaunch {
                let outputLabel = "What came back"
                let diagLabel = "Messages from the program"
                if !result.stdout.isEmpty {
                    labeledBlock(outputLabel, text: result.stdout, copyable: true)
                }
                if !trimmed(result.stderr).isEmpty {
                    labeledBlock(diagLabel, text: result.stderr, copyable: true)
                }
                if result.stdout.isEmpty && trimmed(result.stderr).isEmpty {
                    SettingsNote("Nothing came back.")
                }
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
        .groupedList()
    }

    /// True for the OpenAI HTTP diagnostic path (which populates `url`),
    /// false for the CLI path. Picks Response/Error vs stdout/stderr labels.
    private var isHTTP: Bool { !result.url.isEmpty }

    private var statusLine: some View {
        HStack(spacing: 8) {
            icon
            Text(statusText)
                .font(.system(size: 14, weight: .medium))
            Spacer()
            if result.durationSeconds > 0 {
                Text(String(format: "%.1fs", result.durationSeconds))
                    .font(Theme.small)
                    .monospacedDigit()
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    @ViewBuilder
    private var icon: some View {
        if result.succeeded {
            MilaIcon.check.view(size: 16).foregroundStyle(Theme.accent)
        } else {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var statusText: String {
        if result.succeeded { return "It works" }
        if result.timedOut {
            return isHTTP ? "The server didn't answer in time"
                          : "The program didn't answer in time"
        }
        if let error = result.setupError, !result.didLaunch { return error }
        if let code = result.exitCode { return "The program stopped with error \(code)" }
        if let status = result.httpStatus { return "The server answered with error \(status)" }
        return "It didn't work"
    }

    private func labeledBlock(_ label: String, text: String, copyable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.muted)
                Spacer()
                if copyable {
                    Button {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(text, forType: .string)
                    } label: {
                        MilaIcon.copy.view(size: 14)
                    }
                    .buttonStyle(.milaPlain)
                    .accessibilityLabel("Copy \(label)")
                    .help("Copy")
                }
            }
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: 160)
            .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        }
    }

    private func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
