import Foundation
import Combine

/// The save dialog: which recording it is open for, and what Save and Discard
/// do. It opens the moment a recording stops and never waits for anything.
/// Transcribing, summarizing, naming and filing go on in the background
/// (`RecordingOrganizer`).
@MainActor
final class PostRecordingCoordinator: ObservableObject {
    /// The recording the dialog is open for.
    @Published private(set) var pending: Recording?
    /// Whether `pending` follows a click. After an automatic stop it doesn't,
    /// and the dialog must not take the keyboard from the app the user is in.
    private(set) var pendingFollowsClick = true
    /// The name typed while recording, to start the dialog's field with.
    private(set) var typedName = ""
    /// The name the recording gets if the user types none: the meeting's in
    /// the calendar, or the AI's. Empty until it is known.
    @Published private(set) var suggestedName = ""

    /// Called when a recording has been saved, by the dialog or without it.
    var onSaved: ((UUID) -> Void)?

    private let store: RecordingStore
    private let transcription: TranscriptionService
    private var defaultTitle = ""
    private var cancellables: Set<AnyCancellable> = []

    /// Late-bound by `MilaApp`. A discarded recording may already have a note
    /// in the vault.
    var obsidianExporter: ObsidianExporter?

    init(store: RecordingStore, transcription: TranscriptionService) {
        self.store = store
        self.transcription = transcription
        // Close the dialog when its recording is deleted some other way (the
        // short-and-empty rule, or emptying Trash).
        store.permanentlyDeleted
            .sink { [weak self] ids in
                guard let self, let shown = self.pending, ids.contains(shown.id) else { return }
                self.pending = nil
            }
            .store(in: &cancellables)
    }

    /// Opens the dialog for a recording that was just added. While it is open
    /// for an earlier one, the new recording is saved without asking: nobody
    /// may be there to close the first one before the next call is over.
    func present(_ recording: Recording, typedName: String = "", defaultTitle: String = "",
                 userIsActing: Bool = true) {
        // UI-TEST: the record-while-finalizing test makes two recordings in a
        // row, and a dialog after each would cover the Record button.
        if CommandLine.arguments.contains("--ui-test-finalize-regression") { return }
        guard pending == nil else { return }
        self.typedName = typedName
        self.defaultTitle = defaultTitle
        suggestedName = recording.pendingOrganizing?.wantsName == true
            ? RecordingOrganizer.title(from: recording.meetingInvite?.title ?? "") : ""
        pendingFollowsClick = userIsActing
        pending = recording
    }

    func isOpen(for id: UUID) -> Bool { pending?.id == id }

    func suggest(_ name: String, for id: UUID) {
        if isOpen(for: id), suggestedName != name { suggestedName = name }
    }

    /// Save, and every other way the dialog closes except Discard.
    func save(name: String) {
        guard let recording = pending else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name == suggestedName {
            // Not typed, so Re-process may still replace it.
            if store.recordings.first(where: { $0.id == recording.id })?.isNamedByUser == false {
                store.rename(recording, to: name, byUser: false)
                store.setPendingOrganizing(for: recording.id) { $0?.wantsName = false }
            }
        } else if !name.isEmpty {
            store.rename(recording, to: name)
        } else if !typedName.isEmpty, !defaultTitle.isEmpty,
                  store.recordings.first(where: { $0.id == recording.id })?.title == typedName {
            // The name typed while recording was cleared again, so this is a
            // recording without a name after all.
            store.rename(recording, to: defaultTitle, byUser: false)
            store.setPendingOrganizing(for: recording.id) { $0?.wantsName = true }
        }
        pending = nil
        onSaved?(recording.id)
    }

    /// Deletes the recording and everything made from it, and stops the work
    /// still going on for it: the AI calls end through
    /// `RecordingStore.permanentlyDeleted`.
    func discard() {
        guard let recording = pending else { return }
        pending = nil
        transcription.cancel(recordingID: recording.id)
        let stored = store.recordings.first { $0.id == recording.id }
        if let stored { store.permanentlyDelete(stored) }
        // The stored title is the one the note in the vault is named after.
        obsidianExporter?.discardNote(for: stored ?? recording)
    }
}
