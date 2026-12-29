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

    private func joinedEvent(start: Date) -> CalendarEvent? {
        guard let joined, abs(joined.at.timeIntervalSince(start)) < 120 else { return nil }
        return joined.event
    }

    /// From the last look at the calendar, without waiting. For a name while
    /// recording has only just started, leave `end` out.
    func cachedMatch(start: Date, end: Date? = nil) -> CalendarEvent.Match {
        guard connections.isConnected(.calendar) else { return .none }
        if let event = joinedEvent(start: start) { return .one(event) }
        return CalendarEvent.match(events, start: start, end: end ?? start.addingTimeInterval(1800))
    }

    /// The meeting a finished recording is of. May look at the calendar.
    func invite(for recording: Recording) async -> MeetingInvite? {
        guard connections.isConnected(.calendar), let time = Self.timeRecorded(recording),
              case .one(let event)? = try? await match(start: time.start, end: time.end) else { return nil }
        return MeetingInvite(event)
    }

    /// The same without waiting, from the last look at the calendar.
    func cachedInvite(for recording: Recording) -> MeetingInvite? {
        guard let time = Self.timeRecorded(recording) else { return nil }
        return cachedInvite(start: time.start, end: time.end)
    }

    func cachedInvite(start: Date, end: Date) -> MeetingInvite? {
        guard case .one(let event) = cachedMatch(start: start, end: end) else { return nil }
        return MeetingInvite(event)
    }

    /// When Mila made this recording. Nil for one it didn't make: a shared one
    /// was someone else's meeting, and an imported file is dated by its import.
    ///
    /// Nothing on the recording says that it was imported, but the name of its
    /// audio holds the time Mila began to write it. While recording, that is
    /// as long ago as the recording is long. Copying a file is much quicker.
    private static func timeRecorded(_ recording: Recording) -> DateInterval? {
        let name = (recording.audioFileName as NSString).deletingPathExtension
        // "… 2026-12-29T10-05-00Z-0A1B2C", see `RecordingStore.freshAudioURL`.
        guard recording.source != .voiceMemo, !recording.isShared,
              RecordingStore.isMintedAudioFileName(recording.audioFileName),
              let start = try? Date(String(name.suffix(27).prefix(20)), strategy: stamp),
              recording.createdAt.timeIntervalSince(start) >= recording.duration / 2 else { return nil }
        // Not up to `createdAt`: the end can have been cut off since.
        return DateInterval(start: start, duration: max(0, recording.duration))
    }

    private static let stamp = Date.VerbatimFormatStyle(
        format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)T\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))-\(minute: .twoDigits)-\(second: .twoDigits)Z",
        locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian)).parseStrategy

    /// The event for a recording. Looks again when today's list doesn't
    /// cover it, or when `fresh` (before emailing the guests).
    func match(start: Date, end: Date, fresh: Bool = false) async throws -> CalendarEvent.Match {
        guard connections.isConnected(.calendar) else { throw AssistantError.noServer }
        if !fresh {
            await refreshIfNeeded()
            if joinedEvent(start: start) != nil || (covered?.contains(start) == true && covered?.contains(end) == true) { return cachedMatch(start: start, end: end) }
        }
        let around = DateInterval(start: start.addingTimeInterval(-3600), end: end.addingTimeInterval(3600))
        let found = try await fetch(around)
        // Its guests as they are now, not as they were when it was joined.
        if let event = joinedEvent(start: start), let current = found.first(where: { $0.id == event.id }) {
            return .one(current)
        }
        // A wrong name is easy to fix, an email to the wrong people is not.
        return CalendarEvent.match(found, start: start, end: end, atLeast: fresh ? 600 : 180)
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
