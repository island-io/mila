import SwiftUI

extension ToolService {
    var icon: MilaIcon {
        switch self {
        case .calendar: return .calendar
        case .slack: return .hash
        case .gmail: return .mail
        }
    }

    var purpose: String {
        switch self {
        case .calendar: return "Names your recordings and shows who was invited"
        case .slack: return "A message to you with the summary and action items"
        case .gmail: return "An email with the summary and action items"
        }
    }
}

/// Who opens the sign-in page and who keeps the access.
struct AccessNote: View {
    @EnvironmentObject private var llm: LLMSettings

    var body: some View {
        SettingsNote("\(llm.tool.assistantName) opens the sign-in page in your browser and keeps the access. Mila never sees your password.")
            .padding(.top, 12)
    }
}

/// Google Calendar: connect it, or see that it is connected. For Settings and
/// first-run setup.
struct CalendarRow: View {
    @EnvironmentObject private var connections: ToolConnections

    var body: some View {
        ServiceRow(service: .calendar, isPrimary: true) {
            HStack(spacing: 14) {
                ConnectedLabel()
                Button("Disconnect") { connections.disconnect(.calendar) }.buttonStyle(.milaPlain)
            }
        }
    }
}

/// One service: its row, and what went wrong below it.
struct ServiceRow<Connected: View>: View {
    let service: ToolService
    var isPrimary = false
    var showsLine = true
    @ViewBuilder var connected: Connected

    @EnvironmentObject private var connections: ToolConnections

    var body: some View {
        let state = connections.state(service)
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: service.icon, title: service.title, detail: detail(state),
                        showsLine: showsLine && state.problem == nil) {
                switch state {
                case .connected:
                    connected
                case .connecting:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { connections.cancelConnecting(service) }.buttonStyle(.milaPlain)
                    }
                case .notConnected, .broken, .outdated:
                    HStack(spacing: 14) {
                        if connections.canForget(service) {
                            Button("Disconnect") { connections.disconnect(service) }
                                .buttonStyle(.milaPlain)
                                .accessibilityLabel(Text("Disconnect \(service.title)"))
                        }
                        ConnectButton(service: service, isPrimary: isPrimary)
                    }
                }
            }
            if let problem = state.problem { SettingsWarning(problem) }
        }
        .accessibilityIdentifier("assistant.\(service.rawValue)")
    }

    private func detail(_ state: ToolConnections.State) -> String {
        if case .connecting(let message) = state { return message }
        return service.purpose
    }
}

/// "Connect", or "Update Claude" when that has to come first.
struct ConnectButton: View {
    let service: ToolService
    var isPrimary = false

    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var llm: LLMSettings

    var body: some View {
        let updates = connections.state(service).isOutdated
        // It was connected and stopped working: "Disconnect" is beside it.
        let isAgain = connections.canForget(service)
        Button(updates ? "Update \(llm.tool.assistantName)" : isAgain ? "Connect again" : "Connect") { connections.connect(service) }
            .buttonStyle(isPrimary || isAgain ? .milaPrimary : .milaNormal)
            .accessibilityLabel(Text(updates ? "Update \(llm.tool.assistantName) and connect \(service.title)"
                                             : "Connect \(service.title)\(isAgain ? " again" : "")"))
    }
}

/// Today's meetings under the connected calendar.
struct TodayList: View {
    @EnvironmentObject private var calendar: CalendarEvents

    var body: some View {
        let today = calendar.today()
        VStack(alignment: .leading, spacing: 8) {
            Text("Today")
                .font(Theme.sectionHeading)
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            if today.isEmpty {
                switch calendar.look {
                case .reading:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        SettingsNote("Reading your calendar")
                    }
                case .done: SettingsNote("No meetings today.")
                case .failed: SettingsNote("Mila couldn't read your calendar. It tries again when you record.")
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(today) { event in
                        MeetingRow(event: event, detail: event.details(withApp: false)) { EmptyView() }
                        if event.id != today.last?.id { Theme.line.frame(height: 1) }
                    }
                }
                .groupedList()
            }
        }
        .padding(.top, 20)
        .task { await calendar.refreshIfNeeded() }
    }
}

/// A meeting: icon, title, and time and people below.
struct MeetingRow<Trailing: View>: View {
    let event: CalendarEvent
    let detail: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            MilaIcon.calendar.view()
                .foregroundStyle(Theme.muted)
                .frame(width: 32, height: 32)
                .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(event.title)
                    .font(Theme.text.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 14)
        // As tall as a recording's row: the two lists are next to each other.
        .frame(height: 62)
    }
}

extension CalendarEvent {
    /// "10:00 · Zoom · Dana, Yossi"
    func details(withApp: Bool) -> String {
        let names = others.prefix(4).map(\.shortName).joined(separator: ", ")
        let more = others.count > 4 ? " and \(others.count - 4) more" : ""
        return [start.formatted(date: .omitted, time: .shortened), withApp ? appName : nil,
                names.isEmpty ? nil : names + more]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
