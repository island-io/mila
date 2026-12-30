import SwiftUI

/// Settings → Calendar.
struct CalendarSettingsPage: View {
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections

    var body: some View {
        SettingsPage(title: SettingsTab.calendar.title) {
            if !llm.isConfigured {
                SettingsNote("Connect AI first. It connects your calendar for you.")
                Button("Connect AI") { SettingsNavigation.shared.pendingTab = .ai }
                    .buttonStyle(.milaPrimary)
                    .padding(.top, 16)
                    .accessibilityIdentifier("calendar.connectAI")
            } else if !llm.tool.canUseTools {
                SettingsNote(LLMTool.noToolsNote)
                Button("Connect Claude") { SettingsNavigation.shared.pendingTab = .ai }
                    .buttonStyle(.milaPrimary)
                    .padding(.top, 16)
            } else {
                CalendarRow()
                if connections.isConnected(.calendar) { TodayList() } else { AccessNote() }
            }
        }
    }
}
