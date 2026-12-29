import Combine
import Foundation
import os

private let calendarLog = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "Calendar")

/// Today's meetings, and the one a recording belongs to.
///
/// Every look at the calendar starts the AI program and costs a little of the
/// user's allowance, so one look covers the whole day and is kept for two
/// hours. Recording looks again after 15 minutes, because meetings made or
/// moved at the last moment matter most then.
@MainActor
final class CalendarEvents: ObservableObject {
    static let keep: TimeInterval = 2 * 3600
    static let keepWhenRecording: TimeInterval = 15 * 60
    /// After a failure, so a broken connection isn't asked again and again.
    static let retryAfter: TimeInterval = 10 * 60
    /// Sooner when a recording starts: its name and guests depend on it.
    static let retryAfterWhenRecording: TimeInterval = 60

    enum Look { case reading, done, failed }

    @Published private(set) var events: [CalendarEvent] = []
    /// How the last look went, so an empty day isn't claimed before it is known.
    @Published private(set) var look = Look.reading

    private let connections: ToolConnections
    private let now: () -> Date
    private let calendar: Calendar
    /// The meeting the user pressed "Join and transcribe" for.
    private var joined: (event: CalendarEvent, at: Date)?
    private var covered: DateInterval?
    private var fetchedAt: Date?
    private var failedAt: Date?
    private var current: Task<Void, Never>?
    /// Goes up with every `forget`, so a look that began before it is ignored.
    private var generation = 0

    init(connections: ToolConnections, calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.connections = connections
        self.calendar = calendar
        self.now = now
    }

    /// Today's meetings that aren't over, soonest first.
    func comingUp(at date: Date? = nil) -> [CalendarEvent] {
        let date = date ?? now()
        return today(at: date).filter { $0.end > date }
    }

    func today(at date: Date? = nil) -> [CalendarEvent] {
        guard connections.isConnected(.calendar) else { return [] }
        let date = date ?? now()
        return events.filter {
            !$0.isAllDay && !$0.isDeclined
                && (calendar.isDate($0.start, inSameDayAs: date) || ($0.start < date && $0.end > date))
        }
    }

    /// Looks at today's calendar unless that was done recently. Call at
    /// launch, when Home opens and when a recording starts.
    func refreshIfNeeded(recordingStarts: Bool = false) async {
        guard connections.isConnected(.calendar) else { return }
        if let current { return await current.value }
        let date = now()
        let keep = recordingStarts ? Self.keepWhenRecording : Self.keep
        if let fetchedAt, let covered, covered.contains(date), date.timeIntervalSince(fetchedAt) < keep { return }
        if let failedAt, date.timeIntervalSince(failedAt) < (recordingStarts ? Self.retryAfterWhenRecording : Self.retryAfter) { return }
        let started = generation
        let task = Task { await refreshToday(date) }
        current = task
        await task.value
        if generation == started { current = nil }
    }

    /// "Join and transcribe": the recording that starts now is of this meeting.
    func willRecord(_ event: CalendarEvent) { joined = (event, now()) }

    private func joinedEvent(_ time: RecordedTime) -> CalendarEvent? {
        guard let joined, abs(joined.at.timeIntervalSince(time.start)) < 120,
              // After a long pause it can be another meeting's.
              time.missing <= time.recorded / 2 else { return nil }
        return joined.event
    }

    /// The meeting a recording that has only just started is probably of. From
    /// the last look at the calendar, without waiting.
    func cachedMatch(start: Date) -> CalendarEvent.Match {
        cachedMatch(RecordedTime(start: start, end: start.addingTimeInterval(1800), recorded: 1800))
    }

    /// The meeting a finished recording is of, in the same way.
    func cachedMatch(for recording: Recording) -> CalendarEvent.Match {
        RecordedTime(recording).map(cachedMatch) ?? .none
    }

    private func cachedMatch(_ time: RecordedTime) -> CalendarEvent.Match {
        guard connections.isConnected(.calendar) else { return .none }
        if let event = joinedEvent(time) { return .one(event) }
        return CalendarEvent.match(events, start: time.start, end: time.end, missing: time.missing)
    }

    /// The meeting a finished recording is of. May look at the calendar.
    func invite(for recording: Recording) async -> MeetingInvite? {
        guard case .one(let event)? = try? await match(for: recording) else { return nil }
        return MeetingInvite(event)
    }

    /// The same without waiting, from the last look at the calendar.
    func cachedInvite(for recording: Recording) -> MeetingInvite? {
        guard case .one(let event) = cachedMatch(for: recording) else { return nil }
        return MeetingInvite(event)
    }

    /// The meeting a running recording is of, by what is known now.
    func cachedInvite(start: Date) -> MeetingInvite? {
        guard case .one(let event) = cachedMatch(start: start) else { return nil }
        return MeetingInvite(event)
    }

    /// The event for a recording. Looks again when today's list doesn't
    /// cover it, or when `fresh` (before emailing the guests).
    func match(for recording: Recording, fresh: Bool = false) async throws -> CalendarEvent.Match {
        guard connections.isConnected(.calendar) else { throw AssistantError.noServer }
        guard let time = RecordedTime(recording) else { return .none }
        if !fresh {
            await refreshIfNeeded()
            if joinedEvent(time) != nil || (covered?.contains(time.start) == true && covered?.contains(time.end) == true) { return cachedMatch(time) }
        }
        let around = DateInterval(start: time.start.addingTimeInterval(-3600), end: time.end.addingTimeInterval(3600))
        let found = try await fetch(around)
        // Its guests as they are now, not as they were when it was joined.
        if let event = joinedEvent(time), let current = found.first(where: { $0.id == event.id }) {
            return .one(current)
        }
        // A wrong name is easy to fix, an email to the wrong people is not.
        return CalendarEvent.match(found, start: time.start, end: time.end, missing: time.missing,
                                   atLeast: fresh ? 600 : 180)
    }

    /// The user's own address, as their meetings show it.
    var myAddress: String? {
        events.lazy.flatMap(\.people).first(where: \.isMe)?.email
    }

    func forget() {
        generation += 1
        current?.cancel()
        current = nil
        events = []
        look = .reading
        covered = nil
        fetchedAt = nil
        failedAt = nil
    }

    private func refreshToday(_ date: Date) async {
        // A few hours of yesterday too: a recording can run past midnight.
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
        let day = DateInterval(start: start.addingTimeInterval(-4 * 3600), end: end)
        look = .reading
        let started = generation
        do {
            let found = try await fetch(day)
            // Disconnected, or connected to another account, while it ran.
            guard generation == started, connections.isConnected(.calendar) else { return }
            if events != found { events = found }
            look = .done
            covered = day
            fetchedAt = date
            failedAt = nil
        } catch {
            guard generation == started else { return }
            look = .failed
            failedAt = date
        }
    }

    private func fetch(_ time: DateInterval) async throws -> [CalendarEvent] {
        guard let connection = connections.connections[.calendar] else { throw AssistantError.noServer }
        do {
            let answer = try await connections.program.read(connection.tools.work, on: connection.server,
                                                            input: Self.input(for: connection.tools.work, time))
            return try CalendarEvent.parse(answer)
        } catch {
            // Only which kind: the text can name accounts and meetings.
            calendarLog.error("calendar read failed: \(Self.kind(of: error), privacy: .public)")
            if connections.connections[.calendar] == connection { connections.report(error, for: .calendar) }
            throw error
        }
    }

    private static func kind(of error: Error) -> String {
        guard let error = error as? AssistantError else { return String(describing: type(of: error)) }
        if case .refused = error { return "refused" }
        if case .updateFailed = error { return "updateFailed" }
        return "\(error)"
    }

    /// Both servers want local times without a zone, and the zone by name.
    static func input(for tool: String, _ time: DateInterval, zone: TimeZone = .current) -> [String: Any] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let start = formatter.string(from: time.start), end = formatter.string(from: time.end)
        if tool.hasSuffix("list-events") {
            return ["calendarId": "primary", "timeMin": start, "timeMax": end, "timeZone": zone.identifier,
                    "fields": ["organizer", "conferenceData", "hangoutLink", "description", "eventType"]]
        }
        return ["startTime": start, "endTime": end, "timeZone": zone.identifier, "pageSize": 250]
    }
}

/// When Mila made a recording: from Record to Stop. The one answer for its
/// name, its invitation and who gets the email.
struct RecordedTime: Equatable {
    let start: Date
    let end: Date
    /// How much of it there is.
    let recorded: TimeInterval

    /// What was paused, or cut off since. Nothing says which of the two, or
    /// when it was.
    var missing: TimeInterval { max(0, end.timeIntervalSince(start) - recorded) }
}

extension RecordedTime {
    /// Nil for one Mila didn't make: a shared one was someone else's meeting,
    /// and an imported file is dated by its import.
    ///
    /// Nothing on the recording says that it was imported, but the name of its
    /// audio holds the time Mila began to write it. While recording, that is
    /// at least as long ago as the recording is long. Copying a file is much
    /// quicker.
    init?(_ recording: Recording) {
        guard recording.source != .voiceMemo, !recording.isShared,
              let start = RecordingStore.mintedDate(ofAudioFileName: recording.audioFileName),
              recording.createdAt >= start,
              recording.createdAt.timeIntervalSince(start) >= recording.duration / 2 else { return nil }
        // Mila saves a recording when it stops.
        self.init(start: start, end: recording.createdAt, recorded: max(0, recording.duration))
    }
}
