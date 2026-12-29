import SwiftUI

/// One card on Home: what changed for someone who had the AI switched off, an
/// offer to connect it, or one to sort old recordings and how that goes. Never
/// two at once.
struct HomeSetupCard: View {
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var guide: SetupGuide
    @EnvironmentObject private var sorter: FolderSorter
    @EnvironmentObject private var actions: QuickActionsController
    /// Only so that the number of recordings follows it.
    @EnvironmentObject private var store: RecordingStore
    @AppStorage(Self.hidesAICardKey) private var hidesAICard = false

    static let hidesAICardKey = "home.hidesAICard"

    var body: some View {
        if llm.asksAboutAutomaticAI {
            HomeCard(icon: .star, title: AutomaticAINotice.title, detail: AutomaticAINotice.detail) {
                Button("Keep AI off") {
                    llm.keepAIOff()
                    // That was the answer to this one too.
                    hidesAICard = true
                }
                .buttonStyle(.milaPlain)
                .accessibilityIdentifier("home.ai.keepOff")
                Button("Turn it on") { llm.turnOnAutomaticAI() }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("home.ai.turnOn")
            }
        } else if !llm.isConfigured, !hidesAICard {
            HomeCard(icon: .star, title: "Connect AI when you want to",
                     detail: "Mila will summarize, name, file and draw your recordings.",
                     onHide: { hidesAICard = true }) {
                Button("Connect") { guide.open(at: .ai) }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("home.ai.connect")
            }
        } else if !actions.isRecording, let progress = sorter.progress {
            HomeCard(icon: .folder, title: "Sorting your recordings into folders", detail: sorter.status ?? "",
                     progress: Double(progress.done) / Double(max(progress.total, 1))) {
                StopSortingButton()
            }
        } else if !actions.isRecording, let count = sorter.offer {
            HomeCard(icon: .folder, title: "Sort your recordings into folders?",
                     detail: "\(count) recordings have no folder. Your AI can pick one for each in the background. You can undo it.") {
                Button("Not now") { sorter.endOffer() }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("home.folders.notNow")
                Button("Sort \(count) recordings") { sorter.start(.unfiled) }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("home.folders.sort")
            }
        }
    }
}

/// For someone who had automatic summaries off, on Home and in setup.
enum AutomaticAINotice {
    static let title = "AI now works by itself"
    static let detail = "Every new recording gets a summary, a name and a folder. You had automatic summaries off, so nothing runs until you choose."
}

struct HomeCard<Actions: View>: View {
    let icon: MilaIcon
    let title: String
    let detail: String
    var progress: Double?
    var onHide: (() -> Void)?
    @ViewBuilder var actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                SettingsIcon(icon: icon)
                texts.frame(minWidth: 260, idealWidth: 260, maxWidth: .infinity, alignment: .leading)
                buttons
            }
            // The buttons go below when they would leave the text a sliver.
            HStack(alignment: .top, spacing: 12) {
                SettingsIcon(icon: icon)
                VStack(alignment: .leading, spacing: 10) {
                    texts.frame(maxWidth: .infinity, alignment: .leading)
                    buttons.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 13)
        .groupedList()
        .accessibilityElement(children: .contain)
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(Theme.text.weight(.semibold))
                .foregroundStyle(Theme.ink)
            Text(detail)
                .font(Theme.text)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let progress {
                ProgressView(value: progress).progressViewStyle(.linear).tint(Theme.accent).padding(.top, 4)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 4) {
            actions
            if let onHide {
                Button(action: onHide) { MilaIcon.close.view(size: 14) }
                    .buttonStyle(.milaIcon)
                    .help("Hide")
                    .accessibilityLabel("Hide")
            }
        }
    }
}
