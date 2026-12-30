import AVFoundation
import SwiftUI

/// Setup, filling the window: one question per step, a way back and a way to
/// skip. Someone who already used Mila sees what they have done as done.
struct SetupView: View {
    let step: SetupGuide.Step

    @EnvironmentObject private var guide: SetupGuide
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var afterMeeting: AfterMeetingSettings
    @EnvironmentObject private var sorter: FolderSorter
    @AppStorage(HomeSetupCard.hidesAICardKey) private var hidesAICard = false
    @StateObject private var connector: AIConnector
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor
    init(step: SetupGuide.Step, connector: AIConnector? = nil) {
        self.step = step
        _connector = StateObject(wrappedValue: connector ?? AIConnector())
    }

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
            // Setup covers the ones in the rest of the window.
            .overlay(alignment: .bottomTrailing) { ToastStack().padding(20) }
            footer
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: step)
        // A check that is still going must not connect an AI behind their back.
        .onChange(of: step) { connector.reset() }
        .onDisappear { connector.reset() }
        .background(Theme.background)
    }

    // MARK: Texts

    private var title: String {
        switch step {
        case .welcome: return guide.isUpgrade ? "Mila has changed" : "Welcome to Mila"
        case .ai:
            if llm.asksAboutAutomaticAI { return AutomaticAINotice.title }
            return guide.isUpgrade && llm.isConfigured ? "Your AI is connected" : "Connect your AI"
        case .calendar:
            return guide.isUpgrade && connections.isConnected(.calendar) ? "Your calendar is connected" : "Connect your calendar"
        case .afterMeetings: return "Where should the summary go?"
        case .folders:
            if sorter.offer != nil { return "Sort your recordings into folders?" }
            if sorter.isActive { return "Sorting your recordings" }
            return sorter.outcome == nil ? "Your recordings are where they were" : "Sorting is done"
        case .ready: return "You're ready"
        }
    }

    private var detail: String {
        switch step {
        case .welcome where guide.isUpgrade:
            return "It has a new look, and it can now file your recordings and send the summary after a meeting. Your recordings are where you left them."
        case .welcome:
            return "It records your meetings and writes down who said what. The recording stays on this Mac."
        case .ai where llm.asksAboutAutomaticAI:
            return AutomaticAINotice.detail
        case .ai where guide.isUpgrade:
            return "\(llm.isConfigured ? "Every" : "With AI, every") new recording gets a summary, a name and a folder by itself. \(ConnectAIView.whatIsSent)"
        case .ai:
            return "With AI, every recording gets a summary, a name and a folder by itself. \(ConnectAIView.whatIsSent)"
        case .calendar:
            return "Mila uses it to name each recording and to know who was in the meeting."
        case .afterMeetings:
            return "Connect Slack, Gmail or both. It is sent by itself after every meeting, so you never wait for it."
        case .folders:
            if let count = sorter.offer {
                return "\(count) of your recordings have no folder. Your AI can read the name and a short part of each one, and pick a folder for it."
            }
            if sorter.isActive { return "You can watch it here, or continue. It goes on in the background." }
            return "You can sort your recordings any time in Settings under General."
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
        case .folders where sorter.offer == nil:
            SortProgress()
        case .folders:
            VStack(alignment: .leading, spacing: 0) {
                SettingsRow(icon: .folder, title: "Your folders stay as they are",
                            detail: "Recordings that are already in one don't move")
                SettingsRow(icon: .star, title: "It runs in the background",
                            detail: "You can use Mila meanwhile. It counts toward your AI's usage limit.")
                SettingsRow(icon: .undo, title: "You can undo it",
                            detail: "When it's done, or later in Settings under General")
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
                if guide.isUpgrade { sorting }
                AfterMeetingPlan()
            } else if guide.isUpgrade {
                sorting
            }
        }
    }

    /// What came of the question about folders.
    @ViewBuilder
    private var sorting: some View {
        if let progress = sorter.progress {
            SettingsRow(icon: .folder, title: "Sorting \(progress.total) recordings into folders", detail: sorter.status) {
                StopSortingButton()
            }
        } else if let outcome = sorter.outcome {
            SettingsRow(icon: .folder, title: outcome.text,
                        detail: sorter.canUndo ? [outcome.rest, "You can undo it in Settings under General."].compactMap { $0 }.joined(separator: " ")
                            : outcome.rest)
        }
    }

    // MARK: Footer

    private var footer: some View {
        // The dots are in the middle, and move over when the buttons need the
        // room.
        HStack(spacing: 10) {
            HStack {
                if step != .welcome {
                    Button("Back") { guide.click { guide.back() } }
                        .buttonStyle(.milaPlain)
                        .accessibilityIdentifier("setup.back")
                }
            }
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                ForEach(guide.steps.indices, id: \.self) { index in
                    Capsule()
                        .fill(index <= position ? Theme.accent : Theme.line)
                        .frame(width: 26, height: 4)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(Text("Step \(position + 1) of \(guide.steps.count)"))
            HStack(spacing: 10) {
                if step == .welcome, guide.isUpgrade {
                    Button("Skip for now") { guide.click { guide.finish() } }
                        .buttonStyle(.milaPlain)
                        .accessibilityIdentifier("setup.leave")
                }
                if step == .ai, !llm.isConfigured {
                    Button("Use Mila without AI") {
                        guide.click {
                            connector.reset()
                            llm.keepAIOff()
                            guide.skipToEnd()
                        }
                    }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("setup.withoutAI")
                }
                // No Return key for these two: they have to be meant.
                if step == .ai, llm.asksAboutAutomaticAI {
                    Button("Keep AI off") {
                        guide.click {
                            connector.reset()
                            llm.keepAIOff()
                            // Nor does Home have to offer it.
                            hidesAICard = true
                            guide.skipToEnd()
                        }
                    }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("setup.ai.keepOff")
                    Button("Turn it on") {
                        guide.click {
                            llm.turnOnAutomaticAI()
                            guide.next()
                        }
                    }
                    .buttonStyle(.milaPrimary)
                    .disabled(connector.isChecking)
                    .accessibilityIdentifier("setup.ai.turnOn")
                } else if step == .folders, let count = sorter.offer {
                    Button("Not now") {
                        guide.click {
                            sorter.endOffer()
                            guide.next()
                        }
                    }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("setup.folders.notNow")
                    Button("Sort \(count) recordings") { guide.click { sorter.start(.unfiled) } }
                    .buttonStyle(.milaPrimary)
                    .accessibilityIdentifier("setup.folders.sort")
                } else {
                    Button(nextTitle) { guide.click { guide.next() } }
                        .buttonStyle(.milaPrimary)
                        .keyboardShortcut(.defaultAction)
                        .disabled(step == .ai && (!llm.isConfigured || connector.isChecking))
                        .accessibilityIdentifier("setup.next")
                }
            }
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 24)
        .frame(height: 64)
    }

    private var position: Int { guide.steps.firstIndex(of: step) ?? 0 }

    private var nextTitle: String {
        switch step {
        case .ready: return guide.isUpgrade ? "Done" : "Start using Mila"
        case .calendar where !connections.isConnected(.calendar): return "Skip for now"
        case .afterMeetings where afterMeeting.enabledKinds(connections).isEmpty: return "Skip for now"
        default: return "Continue"
        }
    }
}

/// The main language, and how far the speech model is.
private struct WelcomeStep: View {
    @State private var isAdding = false
    @EnvironmentObject private var guide: SetupGuide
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
            // It is asked for at the first recording.
            if guide.isUpgrade, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                ConnectedLabel(text: "Mila can use your microphone")
            }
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
        } else if !guide.isUpgrade || models.downloads[model.name] != nil {
            // Someone who already used Mila can have deleted it.
            VStack(alignment: .leading, spacing: 9) {
                Text("Downloading the speech model in the background, \(model.downloadSize)")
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
