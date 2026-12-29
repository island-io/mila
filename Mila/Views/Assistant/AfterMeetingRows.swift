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

    private var showsMail: Bool { settings.gmailOn && connections.isConnected(.gmail) }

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
/// is turned on won't.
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
                            if line.happens {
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
            if !lines.contains(where: \.happens) { SettingsNote("Nothing is sent anywhere.") }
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
        let text: String
        /// False: it is turned on, and the text says why it won't happen.
        var happens = true
    }

    static func lines(_ settings: AfterMeetingSettings, _ connections: ToolConnections, _ calendar: CalendarEvents,
                      assistant: String) -> [Line] {
        let kinds = settings.enabledKinds(connections)
        func lost(_ service: ToolService) -> Line? {
            connections.isConnected(service) ? nil
                : Line(text: "\(service.title) isn't connected right now, so nothing is sent there. Connect it again.", happens: false)
        }
        var lines: [Line] = []
        let slack = lost(.slack)
        if kinds.contains(.slack) {
            lines.append(slack ?? Line(text: "You get a Slack message with the summary and action items."))
        }
        if kinds.contains(.gmail) {
            if let gmail = lost(.gmail) {
                lines.append(gmail)
            } else if settings.emailsEveryone {
                lines.append(connections.isConnected(.calendar)
                    ? Line(text: "Everyone invited gets the summary by email, you included.")
                    : Line(text: "Nobody gets an email: without your calendar Mila can't see who was invited. "
                           + "Connect it, or choose “Only me”.", happens: false))
            } else if settings.ownAddress(connections, calendar) == nil {
                lines.append(Line(text: "You don't get an email until Mila has your address.", happens: false))
            } else {
                lines.append(Line(text: kinds.contains(.slack) && slack == nil
                    ? "You get the same summary by email." : "You get the summary and action items by email."))
            }
        }
        if settings.customOn {
            // What it can reach isn't known before it was asked.
            let reachable = connections.otherServers.map { Set($0.flatMap(\.tools)) } ?? settings.customTools
            if settings.customInstruction == nil {
                lines.append(Line(text: "\(assistant) does your own step once you write what it should do.", happens: false))
            } else if settings.customTools.isEmpty {
                lines.append(Line(text: "\(assistant) can't do your own step until you choose what it may use.", happens: false))
            } else if settings.customTools.isDisjoint(with: reachable) {
                lines.append(Line(text: "\(assistant) can't do your own step: what you chose for it isn't connected right now.",
                                  happens: false))
            } else {
                lines.append(Line(text: "\(assistant) does this: \(settings.customInstruction ?? "")"))
            }
        }
        return lines
    }
}
