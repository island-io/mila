import SwiftUI

/// Settings → After meetings: where the summary goes by itself.
struct AfterMeetingsSettingsPage: View {
    @EnvironmentObject private var llm: LLMSettings

    var body: some View {
        SettingsPage(title: SettingsTab.afterMeetings.title) {
            if !llm.isConfigured {
                SettingsNote("Connect AI first.")
                Button("Connect AI") { SettingsNavigation.shared.pendingTab = .ai }
                    .buttonStyle(.milaPrimary)
                    .padding(.vertical, 16)
            } else if !llm.tool.canUseTools {
                SettingsNote(LLMTool.noToolsNote)
                Button("Connect Claude") { SettingsNavigation.shared.pendingTab = .ai }
                    .buttonStyle(.milaPrimary)
                    .padding(.vertical, 16)
            } else {
                AfterMeetingRows()
                AfterMeetingPlan()
                AccessNote().padding(.bottom, 8)
            }
            ObsidianRows()
        }
    }
}
