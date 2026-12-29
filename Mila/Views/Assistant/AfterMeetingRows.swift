import SwiftUI

/// Slack, Gmail and "Something else". For Settings and first-run setup.
struct AfterMeetingRows: View {
    /// Setup has no "Disconnect"; Settings does.
    var isInSettings = true

    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var settings: AfterMeetingSettings
    @EnvironmentObject private var calendar: CalendarEvents

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ServiceRow(service: .slack) { control(.slack, $settings.slackOn) }
            ServiceRow(service: .gmail, showsLine: !showsMail) { control(.gmail, $settings.gmailOn) }
            if showsMail {
                recipients.padding(.leading, Self.indent).padding(.bottom, 14)
                SettingsLine()
            }
            SettingsSwitchRow(icon: .pen, title: "Something else",
                              detail: "Tell \(llm.tool.assistantName) what to do, in your own words",
                              showsLine: !settings.customOn, isOn: $settings.customOn)
            if settings.customOn {
                VStack(alignment: .leading, spacing: 0) {
                    MilaTextBox("For example: add the action items to our Notion board", text: $settings.customText, minHeight: 44)
                        .accessibilityLabel(Text("What should happen after each meeting"))
                        .accessibilityIdentifier("afterMeeting.custom.text")
                    CustomToolPicker()
                }
                .padding(.leading, Self.indent)
                .padding(.bottom, 14)
                SettingsLine()
            }
        }
    }

    /// Lines up with the titles, next to the icons.
    private static let indent: CGFloat = 46

    /// Also when the last try failed: the next one still goes to whoever is
    /// chosen here.
    private var showsMail: Bool { settings.enabledKinds(connections).contains(.gmail) }

    private func control(_ service: ToolService, _ isOn: Binding<Bool>) -> some View {
        HStack(spacing: 14) {
            if isInSettings {
                Button("Disconnect") { connections.disconnect(service) }.buttonStyle(.milaPlain)
            }
            Toggle(service.title, isOn: isOn).toggleStyle(MilaSwitchStyle()).labelsHidden()
        }
    }

    // MARK: Who gets the email

    @ViewBuilder
    private var recipients: some View {
        let hasCalendar = connections.isConnected(.calendar)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ChoicePill(title: "Only me", isChosen: !settings.emailsEveryone) { settings.emailsEveryone = false }
                ChoicePill(title: "Everyone invited", isChosen: settings.emailsEveryone) { settings.emailsEveryone = true }
                    .disabled(!hasCalendar)
                    .opacity(hasCalendar ? 1 : 0.5)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Who gets the email"))
            if !hasCalendar { SettingsNote("Connect your calendar to email everyone invited.") }
            if let known = connections.connections[.calendar]?.account ?? calendar.myAddress {
                if !settings.emailsEveryone {
                    // Verbatim, or the address turns into a link.
                    Text(verbatim: "It goes to \(known).").font(Theme.small).foregroundStyle(Theme.muted)
                }
            } else {
                MilaTextField("Your email address", text: $settings.myAddress, width: 280)
                    .accessibilityLabel(Text("Your email address"))
                if EmailAddress.clean(settings.myAddress) == nil {
                    SettingsNote("Mila needs your address to email you.")
                }
            }
        }
    }
}

/// Which connected tools "Something else" may use. Nothing until the user
/// ticks it.
private struct CustomToolPicker: View {
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var settings: AfterMeetingSettings
    @State private var opened: Set<String> = []

    var body: some View {
        let name = llm.tool.assistantName
        VStack(alignment: .leading, spacing: 6) {
            if let servers = connections.otherServers {
                if servers.isEmpty {
                    SettingsNote("\(name) has nothing connected that it could use here. Connect it in \(name) first, for example Notion.")
                } else {
                    SettingsNote("What \(name) may use for this. It can't send messages here; that's what Slack and Gmail above are for.")
                    ForEach(servers) { group($0) }
                }
            } else if let problem = connections.otherServersProblem {
                SettingsWarning(text: problem) {
                    Button("Try again") { Task { await connections.loadOtherServers() } }.buttonStyle(.milaNormal)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    SettingsNote("Looking at what \(name) can use")
                }
            }
        }
        .padding(.top, 10)
        .task { await connections.loadOtherServers() }
    }

    @ViewBuilder
    private func group(_ server: ToolServer) -> some View {
        let chosen = settings.customTools.intersection(server.tools).count
        let isOpen = opened.contains(server.name)
        Button {
            opened.formSymmetricDifference([server.name])
        } label: {
            HStack(spacing: 6) {
                MilaIcon.right.view(size: 13).rotationEffect(.degrees(isOpen ? 90 : 0))
                Text(server.title).font(.system(size: 14, weight: .medium))
                Text(chosen == 0 ? "Nothing allowed yet" : "\(chosen) of \(server.tools.count) allowed")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.ink)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(isOpen ? "Collapse" : "Expand"))
        if isOpen {
            ForEach(server.tools, id: \.self) { tool in
                HStack(spacing: 9) {
                    CheckBox(isOn: settings.customTools.contains(tool), label: server.title(of: tool)) {
                        settings.customTools.formSymmetricDifference([tool])
                    }
                    Text(server.title(of: tool)).font(Theme.small).foregroundStyle(Theme.ink)
                }
                .padding(.leading, 19)
                .padding(.vertical, 2)
            }
        }
    }
}

/// Says exactly what will happen after each meeting, and why something that
/// is turned on won't. Never less than what can happen: a person who reads
/// that nothing is sent must be able to rely on it.
struct AfterMeetingPlan: View {
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var connections: ToolConnections
    @EnvironmentObject private var settings: AfterMeetingSettings
    @EnvironmentObject private var calendar: CalendarEvents

    var body: some View {
        let lines = Self.lines(settings, connections, calendar, assistant: llm.tool.assistantName)
        VStack(alignment: .leading, spacing: 6) {
            Text("What happens after each meeting")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.ink)
            VStack(alignment: .leading, spacing: 6) {
                ForEach([Line(text: "Mila saves the summary in the app.")] + lines, id: \.self) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if line.chance == .sure {
                                Text(verbatim: "•")
                            } else {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .frame(width: 13)
                        .accessibilityHidden(true)
                        Text(verbatim: line.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(Theme.text)
                    .foregroundStyle(Theme.ink)
                }
            }
            if lines.allSatisfy({ $0.chance == .none }) { SettingsNote("Nothing is sent anywhere.") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Theme.softFill, in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .padding(.top, 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("afterMeeting.plan")
    }

    struct Line: Hashable {
        enum Chance {
            case sure
            /// It didn't work last time or can't right now. Mila tries anyway.
            case maybe
            /// It is turned on, and the text says why it won't happen.
            case none
        }

        let text: String
        var chance = Chance.sure
    }

    static func lines(_ settings: AfterMeetingSettings, _ connections: ToolConnections, _ calendar: CalendarEvents,
                      assistant: String) -> [Line] {
        let kinds = settings.enabledKinds(connections)
        // One failed try doesn't stop the next: `AfterMeetingRunner` uses every
        // connection Mila remembers.
        func sent(_ text: String, with service: ToolService) -> Line {
            guard !connections.isConnected(service) else { return Line(text: text) }
            return Line(text: "\(text) \(service.title) didn't work last time, but Mila tries again after each meeting.", chance: .maybe)
        }
        var lines: [Line] = []
        if kinds.contains(.slack) {
            lines.append(sent("You get a Slack message with the summary and action items.", with: .slack))
        }
        if kinds.contains(.gmail) {
            if settings.emailsEveryone {
                if connections.isConnected(.calendar) {
                    lines.append(sent("Everyone invited gets the summary by email, you included.", with: .gmail))
                } else if connections.connections[.calendar] != nil {
                    // It can work again by itself, at the latest after a relaunch.
                    lines.append(Line(text: "Everyone invited gets the summary by email once your calendar works again. "
                                      + "Connect it again, or choose “Only me”.", chance: .maybe))
                } else {
                    lines.append(Line(text: "Nobody gets an email: without your calendar Mila can't see who was invited. "
                                      + "Connect it, or choose “Only me”.", chance: .none))
                }
            } else if settings.ownAddress(connections, calendar) == nil {
                lines.append(Line(text: "You don't get an email until Mila has your address.", chance: .none))
            } else {
                lines.append(sent(kinds.contains(.slack) && connections.isConnected(.slack)
                    ? "You get the same summary by email." : "You get the summary and action items by email.", with: .gmail))
            }
        }
        if settings.customOn {
            // What it can reach isn't known before it was asked.
            let reachable = connections.otherServers.map { Set($0.flatMap(\.tools)) } ?? settings.customTools
            if settings.customInstruction == nil {
                lines.append(Line(text: "\(assistant) does your own step once you write what it should do.", chance: .none))
            } else if settings.customTools.isEmpty {
                lines.append(Line(text: "\(assistant) can't do your own step until you choose what it may use.", chance: .none))
            } else if settings.customTools.isDisjoint(with: reachable) {
                lines.append(Line(text: "\(assistant) can't do your own step: what you chose for it isn't connected right now. "
                                  + "Mila looks again after each meeting.", chance: .maybe))
            } else {
                lines.append(Line(text: "\(assistant) does this: \(settings.customInstruction ?? "")"))
            }
        }
        return lines
    }
}
