import SwiftUI

/// First-run setup, filling the window: one question per step, a way back and
/// a way to skip.
struct SetupView: View {
    let step: SetupGuide.Step

    @EnvironmentObject private var guide: SetupGuide
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var afterMeeting: AfterMeetingSettings
    @StateObject private var connector = AIConnector()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { space in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .font(.system(size: 30, weight: .semibold))
                            .tracking(-0.6)
                            .foregroundStyle(Theme.ink)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.bottom, 8)
                        Text(detail)
                            .font(.system(size: 16))
                            .lineSpacing(4)
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: 430, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 24)
                        content
                    }
                    .frame(maxWidth: 560, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, minHeight: space.size.height)
                    .id(step)
                    .transition(.opacity)
                }
            }
            footer
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: step)
        .background(Theme.background)
    }

    // MARK: Texts

    private var title: String {
        switch step {
        case .welcome: return "Welcome to Mila"
        case .ai: return "Connect your AI"
        case .calendar: return "Connect your calendar"
        case .afterMeetings: return "Where should the summary go?"
        case .ready: return "You're ready"
        }
    }

    private var detail: String {
        switch step {
        case .welcome:
            return "It records your meetings and writes down who said what. The recording stays on this Mac."
        case .ai:
            return "With AI, every recording gets a summary, a name and a folder by itself. Only the text is sent, never the audio."
        case .calendar:
            return "Mila uses it to name each recording and to know who was in the meeting."
        case .afterMeetings:
            return "Connect Slack, Gmail or both. It is sent by itself after every meeting, so you never wait for it."
        case .ready:
            return llm.isConfigured
                ? "Press Record, or join a meeting from Home. Mila names and files it when you save."
                : "Press Record to start. You can connect AI later from the sidebar."
        }
    }

    // MARK: Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: WelcomeStep()
        case .ai: ConnectAIView(connector: connector)
        case .calendar:
            VStack(alignment: .leading, spacing: 0) {
                CalendarRow()
                if connections.isConnected(.calendar) { TodayList() } else { AccessNote() }
            }
        case .afterMeetings:
            VStack(alignment: .leading, spacing: 0) {
                AfterMeetingRows(isInSettings: false)
                AfterMeetingPlan()
            }
        case .ready: ready
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: .star,
                        title: llm.isConfigured ? "\(llm.tool.assistantName) connected" : "No AI connected",
                        detail: llm.isConfigured ? "Summaries, names, folders and drawings"
                                                 : "Recording and transcripts work without it")
            if llm.isConfigured, llm.tool.canUseTools {
                let hasCalendar = connections.isConnected(.calendar)
                SettingsRow(icon: .calendar,
                            title: hasCalendar ? "Google Calendar connected" : "No calendar connected",
                            detail: hasCalendar ? "Your meetings are on Home" : "You can connect it later in Settings")
                AfterMeetingPlan()
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(SetupGuide.Step.allCases, id: \.self) { bar in
                    Capsule()
                        .fill(bar.rawValue <= step.rawValue ? Theme.accent : Theme.line)
                        .frame(width: 26, height: 4)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(Text("Step \(step.rawValue + 1) of \(SetupGuide.Step.allCases.count)"))
            HStack(spacing: 10) {
                if step != .welcome {
                    Button("Back") { guide.back() }
                        .buttonStyle(.milaPlain)
                        .accessibilityIdentifier("setup.back")
                }
                Spacer()
                if step == .ai, !llm.isConfigured {
                    Button("Use Mila without AI") {
                        connector.reset()
                        guide.skipToEnd()
                    }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("setup.withoutAI")
                }
                Button(nextTitle) { guide.next() }
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(step == .ai && !llm.isConfigured)
                    .accessibilityIdentifier("setup.next")
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 64)
    }

    private var nextTitle: String {
        switch step {
        case .ready: return "Start using Mila"
        case .calendar where !connections.isConnected(.calendar): return "Skip for now"
        case .afterMeetings where afterMeeting.enabledKinds(connections).isEmpty: return "Skip for now"
        default: return "Continue"
        }
    }
}

/// The main language, and how far the speech model is.
private struct WelcomeStep: View {
    @State private var isAdding = false
    @EnvironmentObject private var language: RecordingLanguageSettings
    @EnvironmentObject private var models: ModelManager
    @EnvironmentObject private var server: RemoteTranscriptionSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !language.isManaged(.recordingLanguage) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsRow(icon: .language, title: "I mostly speak", detail: "You can switch any time",
                                showsLine: false)
                    HStack(spacing: 8) {
                        ForEach(offered) { choice in
                            ChoicePill(title: choice.displayName, isChosen: language.current == choice) {
                                language.current = choice
                            }
                            .accessibilityIdentifier("setup.language.\(choice.rawValue)")
                        }
                        ChoicePill(title: "More\u{2026}", isChosen: false) { isAdding = true }
                            .accessibilityLabel(MoreLanguagesButton.title)
                            .accessibilityIdentifier("setup.language.more")
                    }
                    .padding(.leading, 46)
                    .padding(.bottom, 13)
                    SettingsLine()
                }
                .sheet(isPresented: $isAdding) {
                    AddLanguageSheet { language.current = $0 }
                }
            }
            // With a transcription server there is nothing to download.
            if !server.isActive { modelStatus }
        }
    }

    /// One line of pills: a language this Mac is set to, until one is added.
    private var offered: [RecordingLanguage] {
        var more = Array(language.added.isEmpty ? language.suggested.prefix(1) : language.added.suffix(2))
        let shown = [.english, .hebrew] + more
        if !shown.contains(language.current) { more = [language.current] + more.suffix(1) }
        return [.english, .hebrew] + more
    }

    private var model: WhisperModel { .bestModel(for: language.current.rawValue) }

    @ViewBuilder
    private var modelStatus: some View {
        if models.isInstalled(model) {
            ConnectedLabel(text: "The speech model is ready")
        } else if let problem = models.lastDownloadErrors[model.name] {
            SettingsWarning(text: "The speech model couldn't be downloaded. \(problem)") {
                Button("Try again") { models.download(model) }.buttonStyle(.milaNormal)
            }
        } else {
            let size = ByteCountFormatter.string(fromByteCount: Int64(model.sizeBytes), countStyle: .file)
            VStack(alignment: .leading, spacing: 9) {
                Text("Downloading the speech model in the background, \(size)")
                    .font(Theme.text)
                    .foregroundStyle(Theme.muted)
                ProgressView(value: models.downloads[model.name] ?? 0)
                    .progressViewStyle(MilaProgressStyle())
                    .accessibilityLabel("Speech model download")
            }
        }
    }
}

/// A thin green bar.
struct MilaProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { space in
            Capsule().fill(Theme.line)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.accent)
                        .frame(width: space.size.width * (configuration.fractionCompleted ?? 0))
                }
                .clipShape(Capsule())
        }
        .frame(height: 5)
    }
}
