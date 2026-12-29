import Combine
import Foundation

/// What happens by itself after each meeting.
@MainActor
final class AfterMeetingSettings: ObservableObject {
    @Published var slackOn: Bool { didSet { defaults.set(slackOn, forKey: "afterMeeting.slack") } }
    @Published var gmailOn: Bool { didSet { defaults.set(gmailOn, forKey: "afterMeeting.gmail") } }
    /// Off: only the user gets the email.
    @Published var emailsEveryone: Bool { didSet { defaults.set(emailsEveryone, forKey: "afterMeeting.gmail.everyone") } }
    /// The user's own address, when no service could tell Mila.
    @Published var myAddress: String { didSet { defaults.set(myAddress, forKey: "afterMeeting.gmail.myAddress") } }
    @Published var customOn: Bool { didSet { defaults.set(customOn, forKey: "afterMeeting.custom") } }
    @Published var customText: String { didSet { defaults.set(customText, forKey: "afterMeeting.custom.text") } }
    /// The tools the user ticked for "Something else".
    @Published var customTools: Set<String> {
        didSet { defaults.set(customTools.sorted(), forKey: "afterMeeting.custom.tools") }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        slackOn = defaults.bool(forKey: "afterMeeting.slack")
        gmailOn = defaults.bool(forKey: "afterMeeting.gmail")
        emailsEveryone = defaults.bool(forKey: "afterMeeting.gmail.everyone")
        myAddress = defaults.string(forKey: "afterMeeting.gmail.myAddress") ?? ""
        customOn = defaults.bool(forKey: "afterMeeting.custom")
        customText = defaults.string(forKey: "afterMeeting.custom.text") ?? ""
        customTools = Set(defaults.stringArray(forKey: "afterMeeting.custom.tools") ?? [])
    }

    /// Connecting a service turns it on, disconnecting turns it off.
    func connectionChanged(_ service: ToolService, connected: Bool) {
        switch service {
        case .slack: slackOn = connected
        case .gmail: gmailOn = connected
        case .calendar: if !connected { emailsEveryone = false }
        }
    }

    /// Where "Only me" goes. Never taken from the recording.
    func ownAddress(_ connections: ToolConnections, _ calendar: CalendarEvents) -> String? {
        EmailAddress.clean(connections.connections[.calendar]?.account ?? calendar.myAddress ?? myAddress)
    }

    var customInstruction: String? {
        let text = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        return customOn && !text.isEmpty ? text : nil
    }

    func enabledKinds(_ connections: ToolConnections) -> [AfterMeetingItem.Kind] {
        guard connections.program.isSupported else { return [] }
        return AfterMeetingItem.Kind.allCases.filter {
            switch $0 {
            // Also when the connection broke: the recording then says so.
            case .slack: return slackOn && connections.connections[.slack] != nil
            case .gmail: return gmailOn && connections.connections[.gmail] != nil
            case .custom: return customInstruction != nil
            }
        }
    }
}
