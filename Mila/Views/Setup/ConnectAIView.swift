import SwiftUI

/// Choosing and connecting an AI: four cards, and what happened below them.
/// Used by first-run setup and by Settings → AI.
struct ConnectAIView: View {
    @ObservedObject var connector: AIConnector
    @EnvironmentObject private var settings: LLMSettings
    @EnvironmentObject private var claude: ClaudeSetupSettings

    /// For the text above it.
    static let whatIsSent = "Only text is sent, never the audio. If you connect a calendar, that includes the meeting's title, time and people."

    /// "Another model" opens its fields before anything is checked.
    @State private var showsOther = false
    /// What is typed there. Mila uses it only after "Connect".
    @State private var endpoint = ModelEndpoint()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                ForEach(AIChoice.allCases) { choice in
                    ChoiceCard(title: choice.title, detail: choice.detail, isChosen: isChosen(choice)) {
                        choose(choice)
                    }
                    .accessibilityIdentifier("ai.choice.\(choice.rawValue)")
                }
            }
            status
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
            if showsOther { OtherModelFields(connector: connector, endpoint: $endpoint) }
        }
        .onAppear {
            showsOther = AIChoice(tool: settings.tool) == .other
            endpoint = settings.endpoint
        }
        .sheet(isPresented: claudeCodeSheet) { ClaudeCodeSheet() }
        // Mila installed Claude and signed in: check it like any other.
        .onChange(of: claude.signIns) { connector.connect(.claude, settings: settings) }
    }

    private func isChosen(_ choice: AIChoice) -> Bool {
        switch connector.state {
        case .checking(let tool), .failed(let tool, _), .connected(let tool):
            return AIChoice(tool: tool) == choice
        case .idle:
            return showsOther ? choice == .other : AIChoice(tool: settings.tool) == choice
        }
    }

    private func choose(_ choice: AIChoice) {
        showsOther = choice == .other
        if let tool = choice.tool {
            connector.connect(tool, settings: settings)
        } else {
            settings.loadStoredEndpointKey()
            endpoint = settings.endpoint
            connector.reset()
        }
    }

    // MARK: Status

    @ViewBuilder
    private var status: some View {
        if case .working(let what) = claude.status, connector.state != .checking(.claude) {
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text(what).font(Theme.text).foregroundStyle(Theme.muted)
                Button("Cancel") { claude.cancelSignIn() }.buttonStyle(.milaPlain)
            }
        } else {
            switch connector.state {
            case .checking(let tool):
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text(tool == .openaiCompatible ? "Checking your model" : "Looking for \(tool.assistantName) on this Mac")
                        .font(Theme.text)
                        .foregroundStyle(Theme.muted)
                    // Not "Cancel": in Settings that one closes the sheet.
                    Button("Stop") { connector.reset() }
                        .buttonStyle(.milaPlain)
                        .accessibilityIdentifier("ai.stopCheck")
                }
            case .failed(let tool, let problem):
                failure(tool, problem)
            case .connected(let tool):
                connected(tool)
            case .idle:
                if case .problem(let why) = claude.status, !settings.isConfigured {
                    SettingsWarning(text: why) {
                        Button("Try again") { claude.setUp() }.buttonStyle(.milaNormal)
                    }
                } else if settings.isConfigured, !showsOther || AIChoice(tool: settings.tool) == .other {
                    connected(settings.tool)
                }
            }
        }
    }

    private func connected(_ tool: LLMTool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ConnectedLabel(text: "\(tool.assistantName) is connected")
                .accessibilityIdentifier("ai.connected")
            if !tool.canUseTools {
                SettingsNote(LLMTool.noToolsNote)
            }
        }
    }

    private func failure(_ tool: LLMTool, _ problem: AIConnector.Problem) -> some View {
        SettingsWarning(text: problem.message(for: tool)) {
            if tool == .claude, problem == .notInstalled || problem == .notSignedIn {
                // Mila can do both for Claude: download the official program
                // and open the sign-in page.
                Button(problem == .notInstalled ? "Install Claude" : "Sign in") { claude.setUp() }
                    .buttonStyle(.milaPrimary)
                    .accessibilityIdentifier("ai.claude.setUp")
            }
            Button("Try again") { connector.connect(tool, settings: settings, endpoint: endpoint) }
                .buttonStyle(.milaNormal)
        }
        .accessibilityIdentifier("ai.connectFailed")
    }

    private var claudeCodeSheet: Binding<Bool> {
        Binding(
            get: {
                switch claude.state {
                case .awaitingCode, .verifying: return true
                default: return false
                }
            },
            // Closing the sheet gives up on signing in. Otherwise a process
            // keeps waiting for a code nobody will type.
            set: { if !$0 { claude.cancelSignIn() } }
        )
    }
}

private extension AIChoice {
    var title: String {
        switch self {
        case .claude: return "Claude"
        case .cursor: return "Cursor"
        case .gemini: return "Gemini"
        case .other: return "Another model"
        }
    }

    var detail: String {
        switch self {
        case .claude: return "Use your Claude account"
        case .cursor: return "Use your Cursor account"
        case .gemini: return "Use your Google account"
        case .other: return "OpenAI, Ollama or your own server"
        }
    }
}

extension LLMTool {
    /// Whether it can reach the calendar, Slack and Gmail for the user. Only
    /// programs that were tested to obey `ToolGate`'s limits: with the others
    /// something said in a meeting could decide who gets a message.
    var canUseTools: Bool { self == .claude }

    static let noToolsNote = "Your model can summarize, name, file and draw. The calendar, Slack and Gmail need Claude."
}

private struct ChoiceCard: View {
    let title: String
    let detail: String
    let isChosen: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isChosen ? Theme.accent : Theme.ink)
                Text(detail).font(Theme.small).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(isChosen ? Theme.softFill : hovering ? Theme.hover : Theme.surface, in: shape)
            .overlay(shape.strokeBorder(isChosen ? Theme.accent : Theme.line))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// Address, model and key for a model that isn't Claude, Cursor or Gemini.
struct OtherModelFields: View {
    @ObservedObject var connector: AIConnector
    @Binding var endpoint: ModelEndpoint
    @EnvironmentObject private var settings: LLMSettings

    /// Antigravity is a program, not an address, so it has no fields.
    @State private var isAntigravity = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group { fields }
                // What is checked is what gets saved.
                .disabled(connector.isChecking)
            Button("Connect") {
                connector.connect(isAntigravity ? .agy : .openaiCompatible, settings: settings, endpoint: endpoint)
            }
            .buttonStyle(.milaPrimary)
            .disabled(!canConnect || connector.isChecking)
            .accessibilityIdentifier("ai.other.connect")
            if isChanged { SettingsNote("Mila keeps using the model you had until this one is connected.") }
        }
        .onAppear { isAntigravity = settings.tool == .agy }
    }

    @ViewBuilder
    private var fields: some View {
        SettingsField(label: "Service") {
            SettingsMenu(label: "Service", value: isAntigravity ? "Antigravity" : endpoint.provider.menuName) {
                ForEach(OpenAIProvider.allCases) { service in
                    Button(service.menuName) { choose(service) }
                }
                Divider()
                Button("Antigravity") { isAntigravity = true; connector.reset() }
            }
            .accessibilityIdentifier("ai.provider.preset")
        }
        if isAntigravity {
            SettingsNote("Mila uses the Antigravity program (agy) on this Mac, with the account you signed in to there.")
        } else {
            SettingsField(label: "Address") {
                MilaTextField("https://api.openai.com/v1", text: $endpoint.address)
                    .accessibilityLabel("Address")
                    .accessibilityIdentifier("ai.provider.baseURL")
            }
            SettingsField(label: "Model") {
                MilaTextField(OpenAIProvider.openai.defaultModelName, text: $endpoint.model)
                    .accessibilityLabel("Model")
                    .accessibilityIdentifier("ai.provider.model")
            }
            SettingsField(label: "Key",
                          note: "Kept in your Mac's Keychain. Leave empty for a model on this Mac.") {
                MilaTextField("Paste the key", text: $endpoint.key, isSecure: true)
                    .accessibilityLabel("Key")
                    .accessibilityIdentifier("ai.provider.apiKey")
            }
            if !endpoint.address.isEmpty, !OpenAILocality.isLocal(baseURL: endpoint.address) {
                SettingsNote("This isn't on your Mac, so the text of your recordings is sent there. Audio never is.")
            }
        }
    }

    private var isChanged: Bool {
        settings.isConfigured && AIChoice(tool: settings.tool) == .other
            && (isAntigravity ? settings.tool != .agy : settings.tool == .agy || endpoint != settings.endpoint)
    }

    private var canConnect: Bool {
        isAntigravity || (!endpoint.address.trimmingCharacters(in: .whitespaces).isEmpty
                          && !endpoint.model.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private func choose(_ service: OpenAIProvider) {
        isAntigravity = false
        // Back to the one in use: with its own address and key.
        if service == settings.openAIProvider { endpoint = settings.endpoint } else { endpoint.choose(service) }
        connector.reset()
    }
}

extension OpenAIProvider {
    var menuName: String {
        switch self {
        case .ollamaLocal: return "Ollama on this Mac"
        case .custom: return "Your own server"
        default: return displayName
        }
    }
}

/// Claude's sign-in page shows a code; this takes it.
private struct ClaudeCodeSheet: View {
    @EnvironmentObject private var claude: ClaudeSetupSettings
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in to Claude")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.ink)
            Text("Your browser opened Claude's sign-in page. Approve it there, then paste the code it shows you.")
                .font(Theme.text)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if case .awaitingCode(let url) = claude.state {
                Button("Open the page again") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.link)
                    .foregroundStyle(Theme.accent)
                    .accessibilityIdentifier("ai.provider.claudeSetup.reopenURL")
            }
            MilaTextField("Paste the code", text: $code)
                .disabled(isVerifying)
                .onSubmit(submit)
                .accessibilityIdentifier("ai.provider.claudeSetup.code")
            if let rejection = claude.session?.lastRejection { SettingsWarning(rejection) }
            HStack {
                Button("Cancel") { claude.cancelSignIn() }
                    .buttonStyle(.milaPlain)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(action: submit) {
                    if isVerifying { ProgressView().controlSize(.small) } else { Text("Continue") }
                }
                .buttonStyle(.milaPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(isVerifying || trimmed.isEmpty)
                .accessibilityIdentifier("ai.provider.claudeSetup.submitCode")
            }
        }
        .padding(22)
        .frame(width: 420)
        .background(Theme.background)
    }

    private var isVerifying: Bool {
        if case .verifying = claude.state { return true }
        return false
    }

    private var trimmed: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func submit() {
        guard !trimmed.isEmpty, !isVerifying else { return }
        claude.submit(code: trimmed)
        // Don't keep a one-time code around after handing it over.
        code = ""
    }
}
