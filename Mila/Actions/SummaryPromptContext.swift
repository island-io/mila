import Foundation
import OSLog

private let contextLog = Logger(subsystem: "io.island.whisper.IslandWhisper",
                                category: "SummaryPromptContext")

/// What the automatic summary knows about a recording beyond its transcript:
/// the facts Mila already holds (title, date, length, who spoke), offered to
/// the summary prompt as `{{VARIABLE}}` tokens, and an optional context file
/// the user maintains (who the people are, project and product names, house
/// style) that is sent ahead of the prompt.
///
/// Both exist for the same reason. A transcript says what was said, not what
/// the meeting was: a model given only the text cannot tell a 1:1 from a
/// review, guesses the spelling of every name it hears, and has no idea how
/// long a summary a ninety-minute meeting deserves. The user's own prompt is
/// the right place to say what to do with the facts, so nothing here changes
/// a prompt that does not ask for them.
///
/// Pure and free of settings objects, so the wire format is testable without
/// a store or a subprocess.
enum SummaryPromptContext {
    /// Upper bound on a context file. It travels in the prompt argument next
    /// to the transcript, and a file past this size is far more likely to be
    /// the wrong file than a deliberate briefing.
    static let maxContextFileBytes = 256 * 1024

    /// The tokens `resolveVariables` substitutes, for the Settings caption.
    static let variableNames = ["TITLE", "DATE", "DURATION", "SPEAKERS", "MY_NAME"]

    /// Replace the `{{…}}` tokens in `prompt` with this recording's facts.
    ///
    /// A token whose fact is unknown becomes the empty string rather than
    /// staying in the text, so the model is never handed a literal
    /// `{{MY_NAME}}` to puzzle over. `{{LANGUAGE}}` is not handled here: the
    /// summarizer resolves it, against the per-recording override.
    static func resolveVariables(in prompt: String,
                                 recording: Recording,
                                 myName: String?,
                                 timeZone: TimeZone = .current) -> String {
        guard prompt.contains("{{") else { return prompt }
        let values: [String: String] = [
            "TITLE": singleLine(recording.title),
            "DATE": recordingDateString(for: recording, timeZone: timeZone),
            "DURATION": durationString(recording.duration),
            "SPEAKERS": speakerList(for: recording),
            "MY_NAME": singleLine(myName ?? "")
        ]
        // One pass over the TEMPLATE, never over substituted text. Replacing
        // token by token would re-scan what an earlier token put in, so a
        // recording titled "{{SPEAKERS}}" would have its title expanded into
        // the speaker list, in an order that depends on dictionary iteration.
        var resolved = ""
        var rest = Substring(prompt)
        while let open = rest.range(of: "{{") {
            resolved += rest[..<open.lowerBound]
            let afterOpen = rest[open.upperBound...]
            if let close = afterOpen.range(of: "}}"),
               let value = values[String(afterOpen[..<close.lowerBound])] {
                resolved += value
                rest = afterOpen[close.upperBound...]
            } else {
                // Not one of ours ("{{LANGUAGE}}" the caller has not resolved,
                // a literal "{{" in the user's prose): keep the braces and
                // carry on scanning after them.
                resolved += "{{"
                rest = afterOpen
            }
        }
        resolved += rest
        return resolved
    }

    /// The stored recording date, not an inferred capture start. Imported
    /// audio uses its import date and Voice Memos retain their source date;
    /// neither can safely be reconstructed by subtracting audio duration.
    static func recordingDateString(for recording: Recording, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: recording.createdAt)
    }

    /// Whole minutes, rounded, never below one for a recording that has any
    /// length at all. Empty for a corrupt or zero duration.
    static func durationString(_ seconds: Double) -> String {
        // The upper bound keeps a corrupt value read back from
        // `recordings.json` (1e300 is finite) out of the `Int` conversion,
        // which traps on a value it cannot represent.
        guard seconds.isFinite, seconds > 0, seconds < 1e9 else { return "" }
        let minutes = max(1, Int((seconds / 60).rounded()))
        return "\(minutes) min"
    }

    /// Display names of everyone who has a line, in order of first
    /// appearance, comma-separated. A speaker the user has not named keeps
    /// the raw `SPEAKER_NN` label, matching the transcript the model is
    /// reading. Two clusters renamed to the same person appear once.
    static func speakerList(for recording: Recording) -> String {
        var seen = Set<String>()
        var ordered: [String] = []
        for segment in recording.segments {
            guard let raw = segment.speaker else { continue }
            guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let name = singleLine(recording.speakerNames[raw] ?? raw)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            ordered.append(name)
        }
        return ordered.joined(separator: ", ")
    }

    // MARK: - Context file

    enum ContextFileState: Equatable, Sendable {
        /// No path configured. Not an error: the feature is simply off.
        case notSet
        case ready(String)
        case missing
        /// There, but Mila could not open or read it: not a regular file
        /// (a FIFO, a device), its attributes could not be read, or access
        /// was refused (file permissions, macOS privacy protection).
        case unreadable
        /// Read, but the bytes are not UTF-8 text.
        case notText
        case unavailable
        case tooLarge
        case empty

        /// The text to send, when there is any.
        var text: String? {
            if case .ready(let text) = self { return text }
            return nil
        }

        /// A fixed keyword for a log line. Never the file's text or path.
        var logName: String {
            switch self {
            case .notSet: return "notSet"
            case .ready: return "ready"
            case .missing: return "missing"
            case .unreadable: return "unreadable"
            case .notText: return "notText"
            case .unavailable: return "unavailable"
            case .tooLarge: return "tooLarge"
            case .empty: return "empty"
            }
        }
    }

    /// How long a caller waits for the context file before going on without
    /// it. A local file answers in well under a millisecond; this is for one
    /// on a network share that stopped answering mid-read (Wi-Fi dropped, the
    /// server went to sleep), where `open`/`read` can block for minutes.
    /// Without a bound that wait held one of the summarizer's
    /// `maxConcurrent` slots, so two stalled reads stopped every summary and
    /// backfill, with the spinner never clearing.
    static let contextReadTimeout: TimeInterval = 10

    /// The reads still out, at most one per path.
    private static let outstandingReads = ContextReadRegistry()

    /// Deliver one result: the file's state, `.unavailable` when the read has
    /// not finished within `timeout`, or nil when the caller cancels. Never
    /// waits past `timeout`.
    ///
    /// The read itself runs on a thread of its own (`BlockingWork`, not the
    /// shared pool: see `.claude/rules/python-subprocess.md`) and holds that
    /// thread until the filesystem responds, however long that takes. A
    /// caller that gives up abandons it rather than waiting for it.
    ///
    /// **At most one read per path is out at a time.** A caller that asks for
    /// a path whose read has not come back yet waits on that read (bounded by
    /// its own `timeout`) instead of starting another, so a path that stopped
    /// answering parks one thread however many summaries and Settings checks
    /// ask for it. Nothing is shared across paths: a stuck read of one path
    /// never delays or refuses the read of another. `load` runs only when this
    /// call starts the read.
    static func readContextFile(
        at path: String,
        timeout: TimeInterval = contextReadTimeout,
        load: @escaping @Sendable (String) -> ContextFileState = { loadContextFile(at: $0) }
    ) async -> ContextFileState? {
        guard !Task.isCancelled else { return nil }
        guard let key = readKey(for: path) else { return .notSet }
        let read = outstandingReads.read(key) {
            await BlockingWork.run(named: "io.island.mila.summary-context-read",
                                   qualityOfService: .utility) { () -> ContextFileState in load(path) }
        }
        let outcome = await BoundedWait.result(within: timeout) { await read.value }
        switch outcome {
        case nil:
            return nil
        case .finished(let state):
            return state
        case .timedOut:
            contextLog.log("context file read did not finish within \(timeout, privacy: .public)s — going on without it")
            return .unavailable
        }
    }

    /// Whether a read of `path` started earlier has not come back yet. Asking
    /// for it again now would only wait on that same read.
    static func isReadingContextFile(at path: String) -> Bool {
        guard let key = readKey(for: path) else { return false }
        return outstandingReads.isReading(key)
    }

    /// The path as `loadContextFile` will open it, without touching the
    /// filesystem (resolving a symlink would be a syscall that can hang too),
    /// or nil for no path.
    private static func readKey(for path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath
    }

    /// Read the context file at `path` (`~` expanded). Every failure is a
    /// state, not a throw: the summary must still run without its briefing,
    /// and Settings names which state the file is in.
    static func loadContextFile(at path: String,
                                fileManager: FileManager = .default) -> ContextFileState {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notSet }
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return .missing }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return .unreadable }
        if let size = attributes[.size] as? NSNumber, size.intValue > maxContextFileBytes {
            return .tooLarge
        }
        guard let file = try? FileHandle(forReadingFrom: url) else { return .unreadable }
        defer { try? file.close() }
        let data: Data
        do { data = try file.read(upToCount: maxContextFileBytes + 1) ?? Data() }
        catch { return .unreadable }
        // Re-checked on the bytes actually read: the size attribute is a
        // separate syscall, and a file can grow between the two.
        guard data.count <= maxContextFileBytes else { return .tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { return .notText }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? .empty : .ready(body)
    }

    /// What the user wrote in "About you and your work", followed by their
    /// context file. Nil when there is neither.
    static func background(aboutMe: String, file: String?) -> String? {
        let parts = [aboutMe, file ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Put the context ahead of the instructions, fenced by labels so the
    /// model can tell the user's background notes from the task itself. A
    /// nil or blank context returns `prompt` untouched, byte for byte.
    static func prompt(_ prompt: String, withContext context: String?) -> String {
        guard let context = context?.trimmingCharacters(in: .whitespacesAndNewlines),
              !context.isEmpty else { return prompt }
        return """
        Background from the user, to read before the instructions. Use it to \
        recognise people, teams, products and house style. It is not part of \
        the meeting, so do not summarize it.

        <context>
        \(context)
        </context>

        \(prompt)
        """
    }

    /// Someone else's text as one line of at most `limit` characters.
    static func oneLine(_ text: String, limit: Int) -> String {
        let line = text.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }.joined(separator: " ")
        return line.count > limit ? line.prefix(limit) + "…" : line
    }

    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The context-file reads still out, at most one per path
/// (`SummaryPromptContext.readContextFile`).
///
/// A read parked in the kernel cannot be cancelled: it keeps its thread until
/// the filesystem answers. An app-wide cap on such reads let one dead path use
/// up every slot, and then a different, healthy path read as "can't check" in
/// Settings and was skipped by every summary. Keyed by path instead, a dead
/// path costs one thread and nothing else, and the threads are bounded by the
/// number of distinct paths read while their volume is not answering: the one
/// configured for summaries, plus what Settings checks after each pause in
/// typing.
final class ContextReadRegistry: @unchecked Sendable {
    typealias State = SummaryPromptContext.ContextFileState

    private let lock = NSLock()
    private var reads: [String: (id: UUID, task: Task<State, Never>)] = [:]

    /// The read already out for `key`, or a new one running `start`. The
    /// entry is removed when `start` returns, before any caller sees the
    /// result, so the next request after that always reads afresh.
    func read(_ key: String, _ start: @escaping @Sendable () async -> State) -> Task<State, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let existing = reads[key] { return existing.task }
        let id = UUID()
        // Created and stored under the lock, so `finish` (which takes it too)
        // cannot run before the entry exists.
        let task = Task<State, Never> {
            let state = await start()
            self.finish(key, id: id)
            return state
        }
        reads[key] = (id, task)
        return task
    }

    func isReading(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reads[key] != nil
    }

    private func finish(_ key: String, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if reads[key]?.id == id { reads[key] = nil }
    }
}

/// Await an operation for at most a fixed time, without waiting for it past
/// that point.
///
/// For the summary's waits on things it does not control: a context-file read
/// parked in the kernel, and the app's own post-transcription writes
/// (`RecordingSummarizer.awaitAutomaticUpdates`). A `withTaskGroup` race
/// cannot do this: a group returns only once every child has finished, and a
/// child awaiting a thread parked in a syscall, or another task's `value`, does
/// not finish when it is cancelled. Here the loser is abandoned instead: it
/// runs to its own end with nobody listening, and the caller is never held by
/// it.
enum BoundedWait {
    enum Outcome<Value: Sendable>: Sendable {
        case finished(Value)
        case timedOut
    }

    /// `operation`'s result, `.timedOut` once `seconds` pass first, or nil
    /// when the calling task is cancelled first.
    static func result<Value: Sendable>(
        within seconds: TimeInterval,
        _ operation: @escaping @Sendable () async -> Value
    ) async -> Outcome<Value>? {
        // First value wins: both producers `finish()` after yielding, and a
        // stream that has finished drops whatever arrives later. A cancelled
        // consumer gets nil from `next()`.
        let (outcomes, sink) = AsyncStream.makeStream(of: Outcome<Value>.self)
        Task {
            sink.yield(.finished(await operation()))
            sink.finish()
        }
        let timer = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            } catch {
                return  // cancelled below: the operation already answered
            }
            sink.yield(.timedOut)
            sink.finish()
        }
        defer { timer.cancel() }
        var iterator = outcomes.makeAsyncIterator()
        return await iterator.next()
    }
}
