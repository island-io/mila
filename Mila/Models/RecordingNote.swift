import Foundation

/// What is known about the recording that is running, in a small file beside
/// its audio. When the app quits or crashes before Stop there is only the
/// audio, and orphan recovery takes the rest from here
/// (`RecordingStore.recoverOrphanRecordings`). Removed once the recording is
/// in `recordings.json`.
struct RecordingNote: Codable, Equatable {
    var startedAt: Date
    var source: RecordingSource
    var language: String
    /// The name the user typed; empty when there is none.
    var name = ""
    var folder: String?
    var appName: String?
    var appBundleID: String?
    var invite: MeetingInvite?
    /// "Notes for the summary". Only for this recording's.
    var summaryNotes: String?
    /// The AI was connected and allowed to work by itself, so the recording
    /// gets its name and folder like any other. Decided while it ran: an AI
    /// connected later is not for it.
    var isForAI = false

    static let fileExtension = "unsaved-recording"
    /// Mila writes about a kilobyte, and the notes. Anything bigger is not one
    /// of these.
    private static let maxBytes = 200_000

    static func url(for audio: URL) -> URL {
        audio.deletingPathExtension().appendingPathExtension(fileExtension)
    }

    func save(for audio: URL) throws {
        var data = try JSONEncoder().encode(self)
        // Something huge was pasted: the name and the rest matter more.
        if data.count > Self.maxBytes {
            var short = self
            short.summaryNotes = nil
            data = try JSONEncoder().encode(short)
        }
        try data.write(to: Self.url(for: audio), options: .atomic)
    }

    /// Nil when there is none, it can't be read, or it is about another file.
    static func load(for audio: URL) -> RecordingNote? {
        let url = url(for: audio)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        guard let note = try? JSONDecoder().decode(RecordingNote.self, from: data),
              let made = RecordingStore.mintedDate(ofAudioFileName: audio.lastPathComponent),
              abs(note.startedAt.timeIntervalSince(made)) < 86_400 else { return nil }
        return note
    }

    static func remove(for audio: URL) {
        try? FileManager.default.removeItem(at: url(for: audio))
    }

    /// The row a normal Stop would have saved, apart from what only the audio
    /// can tell.
    func apply(to recording: inout Recording) {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = folder.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let defaultTitle = QuickActionsController.defaultTitle(startedAt: startedAt)
        recording.title = typed.isEmpty ? defaultTitle : typed
        recording.isNamedByUser = !typed.isEmpty
        recording.source = source
        if let known = RecordingLanguage(rawValue: language) { recording.language = known.rawValue }
        recording.folder = folder
        recording.appName = appName
        recording.appBundleID = appBundleID
        recording.meetingInvite = invite
        if isForAI {
            recording.pendingOrganizing = PendingOrganizing(defaultTitle: defaultTitle, wantsName: typed.isEmpty,
                                                            wantsFolder: folder == nil)
        }
    }
}
