import SwiftUI

/// Home → "Coming up": the next meetings, or an offer to connect a calendar.
struct ComingUpSection: View {
    /// Opens the meeting and starts recording.
    let join: (CalendarEvent) -> Void
    var isRecording = false

    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var calendar: CalendarEvents

    @AppStorage("home.hidesCalendarCard") private var hidesOffer = false

    private static let limit = 3

    var body: some View {
        if llm.isConfigured, llm.tool.canUseTools, !llm.needsAutomaticAINotice {
            if connections.isConnected(.calendar) {
                // Meetings end while Home is open.
                TimelineView(.everyMinute) { time in meetings(at: time.date) }
                    .task { await calendar.refreshIfNeeded() }
            } else if !hidesOffer {
                offer
            }
        }
    }

    @ViewBuilder
    private func meetings(at date: Date) -> some View {
        let next = Array(calendar.comingUp(at: date).prefix(Self.limit))
        if !next.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Coming up")
                    .font(Theme.sectionHeading)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(next) { event in
                        MeetingRow(event: event, detail: event.details(withApp: true)) {
                            Button(event.joinLink == nil ? "Record" : "Join and record") { join(event) }
                                .buttonStyle(.milaNormal)
                                .fixedSize()
                                .disabled(isRecording)
                                .accessibilityIdentifier("home.comingUp.join")
                        }
                        if event.id != next.last?.id { Theme.line.frame(height: 1) }
                    }
                }
                .groupedList()
            }
        }
    }

    private var offer: some View {
        let state = connections.state(.calendar)
        return HomeCard(icon: .calendar, title: "See your meetings here", detail: offerDetail(state),
                        onHide: state.isConnecting ? nil : { hidesOffer = true }) {
            if state.isConnecting {
                ProgressView().controlSize(.small).padding(.trailing, 6)
                Button("Cancel") { connections.cancelConnecting(.calendar) }.buttonStyle(.milaPlain)
            } else {
                Button("Connect") { connections.connect(.calendar) }
                    .buttonStyle(.milaNormal)
                    .accessibilityLabel(Text("Connect Google Calendar"))
                    .accessibilityIdentifier("home.connectCalendar")
            }
        }
    }

    private func offerDetail(_ state: ToolConnections.State) -> String {
        switch state {
        case .connecting(let message), .broken(let message): return message
        default: return "Connect your calendar and Mila knows who is in each one."
        }
    }
}
