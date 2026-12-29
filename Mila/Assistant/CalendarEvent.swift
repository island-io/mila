import Foundation

struct CalendarEvent: Equatable, Identifiable, Sendable {
    struct Person: Equatable, Sendable {
        var email: String
        var name: String?
        var isMe = false

        /// The calendar often knows only the address.
        var shortName: String { name ?? String(email.prefix { $0 != "@" }) }
    }

    var id: String
    var title: String
    var start: Date
    var end: Date
    /// Everyone invited, the user included. Rooms are left out.
    var people: [Person] = []
    var isOrganizer = false
    /// Nil when it is a shared calendar rather than a person.
    var organizer: Person?
    var joinLink: URL?
    /// All day, or time the user blocked for themselves: not a meeting.
    var isAllDay = false
    /// The user said no.
    var isDeclined = false
    /// The calendar left some guests out of its answer.
    var isMissingPeople = false

    var others: [Person] { people.filter { !$0.isMe } }

    /// "Zoom", from the link.
    var appName: String? { joinLink.flatMap(JoinLink.appName) }
}

// MARK: - Reading the calendar's answer

extension CalendarEvent {
    /// The events in a calendar tool's answer. Anything that isn't a list of
    /// events is an error, never "no meetings today".
    static func parse(_ text: String) throws -> [CalendarEvent] {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw AssistantError.unreadable
        }
        guard let list = (json["events"] ?? json["items"]) as? [[String: Any]] else {
            // Google's server answers `{}` when there is nothing.
            guard json.isEmpty else { throw AssistantError.unreadable }
            return []
        }
        let events = list.compactMap(CalendarEvent.init(json:))
        guard !events.isEmpty || list.allSatisfy({ $0["status"] as? String == "cancelled" }) else {
            throw AssistantError.unreadable
        }
        return events.sorted { $0.start < $1.start }
    }

    /// Shown for an event without a title. It names nothing.
    static let untitled = "Meeting"

    private init?(json: [String: Any]) {
        guard json["status"] as? String != "cancelled",
              let id = json["id"] as? String,
              let start = Self.date(json["start"]), let end = Self.date(json["end"]), end.day >= start.day else { return nil }
        self.id = id
        self.start = start.day
        self.end = end.day
        isAllDay = start.isAllDay || !["default", "", "fromGmail"].contains(json["eventType"] as? String ?? "")
        let title = (json["summary"] as? String ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
        self.title = title.isEmpty ? Self.untitled : title

        let organizer = json["organizer"] as? [String: Any]
        isMissingPeople = json["attendeesOmitted"] as? Bool ?? false
        for guest in json["attendees"] as? [[String: Any]] ?? [] {
            guard let email = guest["email"] as? String, guest["resource"] as? Bool != true,
                  !email.hasSuffix("resource.calendar.google.com") else { continue }
            guard let address = EmailAddress.clean(email) else { isMissingPeople = true; continue }
            let isMe = guest["self"] as? Bool ?? false
            let name = (guest["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if isMe {
                isDeclined = guest["responseStatus"] as? String == "declined"
                isOrganizer = guest["organizer"] as? Bool ?? false
            }
            if !people.contains(where: { $0.email == address }) {
                people.append(Person(email: address, name: name, isMe: isMe))
            }
            if guest["organizer"] as? Bool == true { self.organizer = people.first { $0.email == address } }
        }
        if organizer?["self"] as? Bool == true {
            isOrganizer = true
        }
        if self.organizer == nil, let email = organizer?["email"] as? String,
           !email.hasSuffix("calendar.google.com"), let address = EmailAddress.clean(email) {
            self.organizer = people.first { $0.email == address }
                ?? Person(email: address, name: (organizer?["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                          isMe: organizer?["self"] as? Bool ?? false)
        }
        joinLink = JoinLink.find(in: json)
    }

    /// `{dateTime, timeZone}` or `{date}`.
    private static func date(_ value: Any?) -> (day: Date, isAllDay: Bool)? {
        guard let value = value as? [String: Any] else { return nil }
        let zone = (value["timeZone"] as? String).flatMap(TimeZone.init(identifier:)) ?? .current
        if let text = value["dateTime"] as? String {
            let options: [ISO8601DateFormatter.Options] = [.withInternetDateTime, [.withInternetDateTime, .withFractionalSeconds]]
            for option in options {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = option
                if let date = formatter.date(from: text) { return (date, false) }
            }
            return local(text, "yyyy-MM-dd'T'HH:mm:ss", zone).map { ($0, false) }
        }
        return (value["date"] as? String).flatMap { local($0, "yyyy-MM-dd", zone) }.map { ($0, true) }
    }

    private static func local(_ text: String, _ format: String, _ zone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter.date(from: text)
    }
}

/// The meeting's own link. Invitations come from other people, so only
/// addresses of the meeting apps themselves count.
enum JoinLink {
    private static let hosts = [("zoom.us", "Zoom"), ("meet.google.com", "Google Meet"),
                                ("teams.microsoft.com", "Teams"), ("teams.live.com", "Teams"),
                                ("webex.com", "Webex")]

    static func appName(_ url: URL) -> String? {
        guard url.scheme == "https", url.user == nil, let host = url.host()?.lowercased() else { return nil }
        return hosts.first { host == $0.0 || host.hasSuffix("." + $0.0) }?.1
    }

    static func find(in json: [String: Any]) -> URL? {
        let conference = json["conferenceData"] as? [String: Any]
        let entries = conference?["entryPoints"] as? [[String: Any]] ?? []
        let video = conference?["videoEntryPoint"] as? [String: Any]
        let direct = [entries.first { $0["entryPointType"] as? String == "video" }?["uri"],
                      video?["uri"], json["conferenceUrl"], json["hangoutLink"]].compactMap { $0 as? String }
        let written = [json["location"], json["description"]].compactMap { $0 as? String }
            .flatMap { $0.matches(of: /https:\/\/[^\s"'<>\\)]+/).map { String($0.output) } }
        return (direct + written).lazy
            .compactMap { URL(string: $0.replacingOccurrences(of: "&amp;", with: "&")) }
            .first { appName($0) != nil }
    }
}

// MARK: - Which event was recorded

extension CalendarEvent {
    enum Match: Equatable {
        case one(CalendarEvent)
        case none
        /// Two meetings fit about equally well. Guessing could name the
        /// recording, or email its summary, wrongly.
        case several
    }

    /// The event a recording belongs to: they overlap for at least half of
    /// one of the two, and for more than a moment of the event. A two-minute
    /// note to yourself during a meeting is not that meeting.
    /// `atLeast` caps how long "more than a moment" is.
    ///
    /// `missing` is how much of the time between start and end was not
    /// recorded. Nobody knows which part, so an event only counts when it fits
    /// even if all of that was during it.
    static func match(_ events: [CalendarEvent], start: Date, end: Date, missing: TimeInterval = 0,
                      atLeast: TimeInterval = 180) -> Match {
        let length = max(end.timeIntervalSince(start) - missing, 1)
        let fits = events.filter { !$0.isAllDay && !$0.isDeclined }.compactMap { event -> (CalendarEvent, Double, Bool)? in
            let overlap = min(end, event.end).timeIntervalSince(max(start, event.start))
            let eventLength = event.end.timeIntervalSince(event.start)
            let enough = max(min(length, eventLength) / 2, min(eventLength / 4, atLeast))
            return overlap > 0 && overlap >= enough ? (event, overlap, overlap - missing >= enough) : nil
        }.sorted { $0.1 > $1.1 }
        guard let best = fits.first else { return .none }
        if fits.count > 1, fits[1].1 >= (best.1 - missing) / 2 { return .several }
        return best.2 ? .one(best.0) : .none
    }
}
