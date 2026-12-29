import SwiftUI

/// One card on Home about the AI: what changed for someone who had it
/// switched off, or an offer to connect it. Never both.
struct HomeSetupCard: View {
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var guide: SetupGuide
    @AppStorage("home.hidesAICard") private var hidesAICard = false

    var body: some View {
        if llm.needsAutomaticAINotice {
            HomeCard(icon: .star, title: "AI now works by itself",
                     detail: "Every new recording gets a summary, a name and a folder. You had automatic summaries off, so nothing runs until you choose.") {
                Button("Keep AI off") { llm.keepAIOff() }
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
        }
    }
}

struct HomeCard<Actions: View>: View {
    let icon: MilaIcon
    let title: String
    let detail: String
    var onHide: (() -> Void)?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(icon: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.text.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text(detail)
                    .font(Theme.text)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
        .padding(.horizontal, 15)
        .padding(.vertical, 13)
        .groupedList()
        .accessibilityElement(children: .contain)
    }
}
