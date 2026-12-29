import Combine
import Foundation
import os

/// Sends a finished recording's summary where the user asked, once.
///
/// How "once" is kept:
/// 1. `prepare` lists what to do when Mila itself finishes a recording. No
///    other recording ever gets a list.
/// 2. Before a send, the recording is saved as `sending` with the attempt's
///    id. If that can't be saved, nothing is sent.
/// 3. The attempt's gate lets one call through, ever (`ToolGate`).
/// 4. After the run, or after a relaunch, the gate says what happened: no call
///    started, a call with a receipt, or a call nobody confirmed. The last one
///    is never repeated unless the user asks.
///
/// Deleting the recording stops a send whose call hasn't started. Undoing the
/// delete sends it after all.
@MainActor
final class AfterMeetingRunner: ObservableObject {
    /// An old meeting's summary shouldn't go out days later just because Mila
    /// was closed.
    static let waitsAtMost: TimeInterval = 24 * 3600

    private let store: RecordingStore
    private let settings: AfterMeetingSettings
    private let connections: ToolConnections
    private let calendar: CalendarEvents
    private let folder: URL
    private let now: () -> Date
    private var running: Set<UUID> = []
    /// Whether a recording has its final name, so `resume` may send it.
    var isSettled: (Recording) -> Bool = { _ in true }
    /// Something went out. The text is for the user.
    var onSent: ((String) -> Void)?
    private var hasResumed = false
    private var restores: AnyCancellable?
    private let log = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "AfterMeeting")

    init(store: RecordingStore, settings: AfterMeetingSettings, connections: ToolConnections,
         calendar: CalendarEvents, folder: URL = AssistantFolder.url.appendingPathComponent("attempts"),
         now: @escaping () -> Date = Date.init) {
        self.store = store
        self.settings = settings
        self.connections = connections
        self.calendar = calendar
        self.folder = folder
        self.now = now
        restores = store.restored.sink { [weak self] ids in
            Task { await self?.restored(ids) }
        }
    }

    private func restored(_ ids: [UUID]) async {
        for id in ids {
            // One without its final name comes in through `onSettled`.
            guard let recording = recording(id), isSettled(recording) else { continue }
            await run(id)
        }
    }

    // MARK: What to do

    /// Call once, right after Mila saved a recording it made. Not for
    /// imported files, Voice Memos or shared recordings.
    func prepare(_ recordingID: UUID) {
        guard let recording = recording(recordingID), recording.afterMeeting.isEmpty,
              !recording.isShared, recording.source != .voiceMemo, recording.voiceMemoUniqueID == nil else { return }
        let kinds = settings.enabledKinds(connections)
        guard !kinds.isEmpty else { return }
        store.setAfterMeeting(kinds.map { AfterMeetingItem(kind: $0, date: now()) }, recordingID: recordingID)
    }

    /// Turns everything that hasn't been sent yet off for this recording.
    func turnOff(for recordingID: UUID) {
        guard var items = recording(recordingID)?.afterMeeting else { return }
        for index in items.indices where items[index].state == .waiting {
            items[index].state = .skipped
            items[index].detail = Self.turnedOff(items[index].kind)
        }
        store.setAfterMeeting(items, recordingID: recordingID)
    }

    /// The user closed the save dialog. It may have been open for days, and
    /// nothing goes out before, so the wait starts now.
    func userSaved(_ recordingID: UUID) {
        guard var items = recording(recordingID)?.afterMeeting, items.contains(where: { $0.state == .waiting }) else { return }
        for index in items.indices where items[index].state == .waiting { items[index].date = now() }
        store.setAfterMeeting(items, recordingID: recordingID)
    }

    static func turnedOff(_ kind: AfterMeetingItem.Kind) -> String {
        "Not \(kind == .custom ? "done" : "sent"). You turned it off for this recording."
    }

    /// The user asked for it again.
    func tryAgain(_ kind: AfterMeetingItem.Kind, for recordingID: UUID) async {
        guard let item = recording(recordingID)?.afterMeeting.first(where: { $0.kind == kind }),
              [.failed, .maybe, .skipped].contains(item.state) else { return }
        change(kind, of: recordingID, to: .waiting, nil, askedAgain: true)
        await run(recordingID)
    }

    // MARK: Doing it

    /// Call when the summary and the action items are ready. Safe to call
    /// again: only what is still waiting is done.
    func run(_ recordingID: UUID) async {
        guard !running.contains(recordingID) else { return }
        running.insert(recordingID)
        defer { running.remove(recordingID) }
        while let recording = recording(recordingID), !recording.isTrashed,
              let item = recording.afterMeeting.first(where: { $0.state == .waiting }) {
            let isEmpty = MeetingMessage(recording).isEmpty
            guard now().timeIntervalSince(item.date) < Self.waitsAtMost else {
                change(item.kind, of: recordingID, to: .failed, isEmpty
                       ? "There was no summary, so nothing was \(item.kind == .custom ? "done" : "sent")."
                       : "Mila was closed for a while, so this wasn't sent.")
                continue
            }
            // A summary written later still goes out.
            guard !isEmpty else { return sayNoSummary(recording) }
            await perform(item.kind, recording)
        }
    }

    static let noSummary = "waiting for a summary"

    private func sayNoSummary(_ recording: Recording) {
        for item in recording.afterMeeting where item.state == .waiting && item.detail != Self.noSummary {
            change(item.kind, of: recording.id, to: .waiting, Self.noSummary)
        }
    }

    /// Call at launch; a second call does nothing. Settles what a quit or crash interrupted, then
    /// goes on with what is still waiting.
    func resume() async {
        guard !hasResumed else { return }
        hasResumed = true
        removeLeftovers()
        // One that is running now is not left over from last time.
        for recording in store.recordings where !running.contains(recording.id) && recording.afterMeeting.contains(where: { $0.state == .sending }) {
            for item in recording.afterMeeting where item.state == .sending {
                guard let attempt = item.attempt, let plan = savedPlan(attempt) else {
                    change(item.kind, of: recording.id, to: .maybe, Self.maybeText(item.kind))
                    continue
                }
                settle(item.kind, of: recording.id, attempt, plan, finished: false, nothingStarted: .waiting)
            }
        }
        for recording in store.recordings where recording.afterMeeting.contains(where: { $0.state == .waiting }) && isSettled(recording) {
            await run(recording.id)
        }
    }

    private func perform(_ kind: AfterMeetingItem.Kind, _ recording: Recording) async {
        let plan: Plan
        do {
            plan = try await self.plan(kind, recording)
        } catch let stop as Stop {
            change(kind, of: recording.id, to: stop.state, stop.text)
            return
        } catch {
            change(kind, of: recording.id, to: .failed, problem(error, kind))
            return
        }
        // The user may have turned it off, or deleted the recording, meanwhile.
        guard let live = self.recording(recording.id), !live.isTrashed,
              live.afterMeeting.first(where: { $0.kind == kind })?.state == .waiting else { return }

        let attempt = UUID()
        do {
            try plan.gate(attemptFolder(attempt)).prepare()
            try JSONEncoder().encode(plan).write(to: attemptFolder(attempt).appendingPathComponent("plan.json"))
        } catch {
            change(kind, of: recording.id, to: .failed, "Mila couldn't prepare the message. Your disk may be full.")
            return
        }
        guard change(kind, of: recording.id, to: .sending, nil, attempt: attempt) else {
            _ = ToolGate.close(attemptFolder(attempt))
            change(kind, of: recording.id, to: .failed, "Mila couldn't save the recording, so nothing was sent.")
            return
        }
        var finished = false
        var failure: Error?
        var isStopped = false
        let folder = attemptFolder(attempt)
        let program = connections.program
        let send = Task { try await program.run(plan.gate(folder), prompt: plan.prompt).finished }
        // A call that already started can't be taken back, so that one runs to
        // its end and is remembered.
        let deletion = store.$recordings.sink { recordings in
            guard !isStopped, recordings.first(where: { $0.id == recording.id })?.isTrashed ?? true,
                  !ToolGate.close(folder) else { return }
            isStopped = true
            send.cancel()
        }
        do {
            finished = try await send.value
        } catch {
            failure = error
        }
        deletion.cancel()
        settle(kind, of: recording.id, attempt, plan, finished: finished,
               nothingStarted: isStopped ? .waiting : .failed, failure, wasStopped: isStopped)
    }

    /// Decides from the gate's own files what happened. What the AI says
    /// about it doesn't count.
    private func settle(_ kind: AfterMeetingItem.Kind, of recordingID: UUID, _ attempt: UUID, _ plan: Plan,
                        finished: Bool, nothingStarted: AfterMeetingItem.State, _ failure: Error? = nil,
                        wasStopped: Bool = false) {
        let folder = attemptFolder(attempt)
        // A program that is slow to end may still ask after it was stopped. The
        // gate was closed by then, so that call was refused.
        let started = ToolGate.close(folder) && !wasStopped
        let saved: Bool
        if !started {
            saved = change(kind, of: recordingID, to: nothingStarted, nothingStarted == .waiting ? nil : problem(failure, kind))
        } else if plan.isConfirmed(by: ToolGate.receipts(in: folder), finished: finished) {
            saved = change(kind, of: recordingID, to: .sent, plan.doneText)
            onSent?(kind == .custom ? "Your own step is done" : plan.doneText)
        } else {
            saved = change(kind, of: recordingID, to: .maybe, Self.maybeText(kind))
        }
        // The folder holds the message, so it goes as soon as the recording
        // remembers the outcome, or is gone itself.
        if saved || recording(recordingID) == nil { try? FileManager.default.removeItem(at: folder) }
        let state = recording(recordingID)?.afterMeeting.first { $0.kind == kind }?.state
        log.log("\(kind.rawValue, privacy: .public) \(state?.rawValue ?? "gone", privacy: .public)")
    }

    /// Messages of recordings that were deleted while Mila was sending them.
    /// With a library that couldn't be read, or isn't there because its disk
    /// isn't, nobody knows which those are.
    private func removeLeftovers() {
        guard store.libraryLoadIssue == nil, !store.recordings.isEmpty else { return }
        let known = Set(store.recordings.flatMap(\.afterMeeting).compactMap(\.attempt).map(\.uuidString))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where UUID(uuidString: name) != nil && !known.contains(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: Plans

    /// Everything about one send, decided before the AI program starts.
    struct Plan: Codable {
        /// More than one server only for "Something else".
        var servers: [String]
        var otherServers: [String]
        var tools: [String]
        /// nil when the AI fills the calls in itself.
        var input: Data?
        var prompt: String
        var doneText: String

        func gate(_ folder: URL) -> ToolGate {
            ToolGate(folder: folder, servers: servers, otherServers: otherServers, tools: tools,
                     input: input, isOnce: input != nil)
        }

        /// One receipt, from the right tool, for exactly what Mila asked.
        func isConfirmed(by receipts: [ToolGate.Receipt], finished: Bool) -> Bool {
            guard let input else { return finished && !receipts.isEmpty && receipts.allSatisfy { tools.contains($0.tool) } }
            guard receipts.count == 1, let receipt = receipts.first, tools == [receipt.tool],
                  let wanted = try? JSONSerialization.jsonObject(with: input) as? NSDictionary else { return false }
            return wanted.isEqual(to: receipt.input)
        }
    }

    /// Ends one item before anything is sent.
    private struct Stop: Error { let state: AfterMeetingItem.State; let text: String }

    private func plan(_ kind: AfterMeetingItem.Kind, _ recording: Recording) async throws -> Plan {
        let message = MeetingMessage(recording)
        switch kind {
        case .slack:
            let slack = try connection(.slack)
            guard let me = slack.account else { throw AssistantError.noServer }
            // A user's own id opens the chat with themselves.
            return try await onePlan(slack, ["channel_id": me, "message": message.slack], "Sent to you on Slack")
        case .gmail:
            let gmail = try connection(.gmail)
            let (to, done) = settings.emailsEveryone
                ? (try await guests(of: recording), "Emailed to everyone invited")
                : ([try ownAddress()], "Emailed to you")
            return try await onePlan(gmail, ["to": to, "subject": message.title, "body": message.plain,
                                             "htmlBody": message.html], done)
        case .custom:
            return try await customPlan(message)
        }
    }

    private func onePlan(_ connection: ToolConnections.Connection, _ input: [String: Any], _ done: String) async throws -> Plan {
        let known = try await connections.program.servers()
        guard let server = known.first(where: { $0.name == connection.server }) else { throw AssistantError.noServer }
        guard !server.needsSignIn else { throw AssistantError.needsSignIn }
        guard !server.isStarting else { throw AssistantError.stillStarting }
        guard server.tools.contains(connection.tools.work) else { throw AssistantError.noServer }
        return Plan(servers: [server.name],
                    otherServers: known.map(\.name).filter { $0 != server.name },
                    tools: [connection.tools.work],
                    input: try JSONSerialization.data(withJSONObject: input),
                    prompt: "Call the tool \(connection.tools.work) exactly once with short placeholder text. "
                        + "Then reply with only the word DONE.",
                    doneText: done)
    }

    private func customPlan(_ message: MeetingMessage) async throws -> Plan {
        guard let text = settings.customInstruction else {
            throw Stop(state: .skipped, text: "Not done. The step is turned off or empty.")
        }
        let known = try await connections.program.servers()
        let allowed = known.compactMap(CustomTools.allowed).filter { !settings.customTools.isDisjoint(with: $0.tools) }
        let tools = allowed.flatMap(\.tools).filter(settings.customTools.contains)
        guard !tools.isEmpty else {
            throw Stop(state: .failed, text: "Choose in Settings what your own step may use.")
        }
        let names = allowed.map(\.name)
        return Plan(servers: names, otherServers: known.map(\.name).filter { !names.contains($0) },
                    tools: tools, input: nil,
                    prompt: "\(text)\n\n<meeting>\n\(message.title)\n\n\(message.plain)\n</meeting>",
                    doneText: "Done: \(text)")
    }

    private func connection(_ service: ToolService) throws -> ToolConnections.Connection {
        guard connections.program.isSupported else { throw AssistantError.notSupported }
        guard let connection = connections.connections[service] else { throw AssistantError.noServer }
        return connection
    }

    // MARK: Who gets it

    /// Where "Only me" goes. Never taken from the recording.
    func ownAddress() throws -> String {
        let known = connections.connections[.calendar]?.account ?? calendar.myAddress ?? settings.myAddress
        guard let address = EmailAddress.clean(known) else {
            throw Stop(state: .failed, text: "Add your email address in Settings → After meetings.")
        }
        return address
    }

    private func guests(of recording: Recording) async throws -> [String] {
        // Mila saves a recording when it ends.
        let end = recording.createdAt
        let match: CalendarEvent.Match
        do {
            match = try await calendar.match(start: end.addingTimeInterval(-recording.duration), end: end, fresh: true)
        } catch {
            throw Stop(state: .failed, text: "Mila couldn't read your calendar, so the email wasn't sent.")
        }
        switch match {
        case .none:
            throw Stop(state: .skipped, text: "Not emailed. No meeting in your calendar matches this recording.")
        case .several:
            throw Stop(state: .skipped, text: "Not emailed. Two meetings in your calendar match this recording.")
        case .one(let event):
            guard !event.isMissingPeople, !event.people.isEmpty else {
                throw Stop(state: .skipped, text: "Not emailed. The calendar doesn't show who was invited.")
            }
            var to = event.people.map(\.email)
            // "You included", also when the user isn't on the guest list.
            if !event.people.contains(where: \.isMe), let me = try? ownAddress(), !to.contains(me) { to.append(me) }
            return to
        }
    }

    // MARK: Helpers

    private func recording(_ id: UUID) -> Recording? { store.recordings.first { $0.id == id } }

    private func attemptFolder(_ attempt: UUID) -> URL { folder.appendingPathComponent(attempt.uuidString, isDirectory: true) }

    private func savedPlan(_ attempt: UUID) -> Plan? {
        (try? Data(contentsOf: attemptFolder(attempt).appendingPathComponent("plan.json")))
            .flatMap { try? JSONDecoder().decode(Plan.self, from: $0) }
    }

    /// Returns whether it is safely on disk.
    @discardableResult
    private func change(_ kind: AfterMeetingItem.Kind, of recordingID: UUID, to state: AfterMeetingItem.State,
                        _ detail: String?, attempt: UUID? = nil, askedAgain: Bool = false) -> Bool {
        guard var items = recording(recordingID)?.afterMeeting,
              let index = items.firstIndex(where: { $0.kind == kind }) else { return false }
        items[index].state = state
        items[index].detail = detail
        items[index].attempt = attempt
        // Going back to waiting after a crash keeps the date, so an old one
        // still runs out.
        if askedAgain || (state != .sending && state != .waiting) { items[index].date = now() }
        return store.setAfterMeeting(items, recordingID: recordingID)
    }

    private func problem(_ error: Error?, _ kind: AfterMeetingItem.Kind) -> String {
        let service: ToolService? = kind == .slack ? .slack : kind == .gmail ? .gmail : nil
        if let error, let service { connections.report(error, for: service) }
        let what = service?.title ?? "Your own step"
        switch error as? AssistantError {
        case .noServer, .needsSignIn: return "\(what) isn't connected anymore. Connect it again in Settings."
        case .notSupported, .notInstalled: return "Not \(kind == .custom ? "done" : "sent"). This needs Claude, and it isn't connected."
        case .needsUpdate: return "Not \(kind == .custom ? "done" : "sent"). Your Claude is too old for this. Update it in Settings → After meetings."
        default: return kind == .custom ? "Claude didn't do your own step." : "Not sent. Claude didn't answer."
        }
    }

    private static func maybeText(_ kind: AfterMeetingItem.Kind) -> String {
        switch kind {
        case .slack: return "It may have been sent. Look in Slack before you try again."
        case .gmail: return "It may have been sent. Look in your sent mail before you try again."
        case .custom: return "Your own step may be partly done. Look before you try again."
        }
    }
}
