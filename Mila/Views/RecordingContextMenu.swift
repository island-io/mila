import SwiftUI
import AppKit

/// The per-recording context menu (Rename / Move to Folder / Re-transcribe /
/// Send to LLM / Export / Reveal / Delete) shared by the "All Transcripts"
/// list rows (`HistoryListView`'s `HistoryRow`) and the sidebar's inline
/// recording sub-rows (`SidebarView`'s `RecordingSubRow`).
///
/// Extracted into a single modifier so the two lists can't drift: the sidebar
/// sub-rows previously carried no context menu at all (issue #62 — a
/// right-click regression), which was only possible because each list built
/// its own menu independently. Both now call
/// `.recordingContextMenu(recording:selection:)`.
///
/// The modifier owns the sheet/dialog state each row needs (rename, new
/// folder, send-to-LLM, permanent-delete confirmation), so callers only pass
/// the recording and the shared `selection` binding (used to navigate away
/// when the currently-selected recording is deleted).
extension View {
    func recordingContextMenu(recording: Recording,
                              selection: Binding<SidebarSelection?>) -> some View {
        modifier(RecordingContextMenu(recording: recording, selection: selection))
    }
}

private struct RecordingContextMenu: ViewModifier {
    let recording: Recording
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var transcription: TranscriptionService
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings
    @EnvironmentObject private var summarizer: RecordingSummarizer
    @EnvironmentObject private var liveAI: LiveAISettings
    @EnvironmentObject private var speakerProfileStore: SpeakerProfileStore
    @EnvironmentObject private var voiceRecognition: VoiceRecognitionSettings
    @EnvironmentObject private var multi: RecordingMultiSelection

    @State private var renameRequest: String?
    /// Non-nil while the `.milashare` export sheet (voice-profile opt-in) is
    /// up; nil goes straight to the save panel.
    @State private var shareSelection: SharedSpeakersExportSelection?
    @State private var promptForNewFolder = false
    @State private var newFolderDraft = ""
    @State private var showingSendSheet = false
    /// Confirmation gate before "Delete Permanently" actually removes the
    /// files — unlike soft-delete there's no Trash to restore from, and
    /// accidental loss of recordings was the #1 user complaint (same
    /// rationale as the rename sheet's Discard confirm).
    @State private var confirmingPermanentDelete = false
    /// The rows "New Folder…" files into: this one, or the whole bulk
    /// selection when the menu was opened on a checked row.
    @State private var newFolderTargets: Set<UUID> = []

    func body(content: Content) -> some View {
        content
            .contextMenu { menuItems }
            .sheet(item: Binding(
                get: { renameRequest.map(RenameDraft.init) },
                set: { if $0 == nil { renameRequest = nil } }
            )) { draft in
                RenameSheet(
                    initialTitle: draft.title,
                    onConfirm: { newTitle in
                        store.rename(recording, to: newTitle)
                        renameRequest = nil
                    },
                    onCancel: { renameRequest = nil }
                )
            }
            .sheet(isPresented: $promptForNewFolder) {
                FolderNameSheet(
                    title: "New Folder",
                    confirmLabel: "Create",
                    name: $newFolderDraft,
                    onConfirm: {
                        if let created = store.createFolder(newFolderDraft) {
                            if newFolderTargets.count > 1 {
                                store.assign(ids: newFolderTargets, toFolder: created)
                                multi.clear()
                            } else {
                                store.assign(recording, toFolder: created)
                            }
                        }
                        promptForNewFolder = false
                    },
                    onCancel: { promptForNewFolder = false }
                )
            }
            .sheet(isPresented: $showingSendSheet) {
                SendToLLMSheet(recording: recording)
            }
            .recordingShareSheet(selection: $shareSelection, recording: recording, store: store)
            .confirmationDialog("Delete “\(recording.title)” permanently?",
                                isPresented: $confirmingPermanentDelete,
                                titleVisibility: .visible) {
                Button("Delete Permanently", role: .destructive) {
                    store.permanentlyDelete(recording)
                    // To the trash list it was deleted from, as the Delete
                    // key does (`ContentView.confirmPermanentDelete`).
                    if case .recording(let id) = selection, id == recording.id {
                        selection = .category(.recentlyDeleted)
                    }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("The audio file and any transcript will be permanently deleted. This can't be undone.")
            }
    }

    /// Right-clicking one of several checked rows acts on all of them, as in
    /// Finder. Right-clicking an unchecked row keeps the single-row menu.
    private var bulkIDs: Set<UUID>? {
        guard multi.count > 1, multi.contains(recording.id) else { return nil }
        return multi.ids
    }

    @ViewBuilder
    private var menuItems: some View {
        if let ids = bulkIDs {
            bulkMenuItems(ids)
        } else {
            singleMenuItems
        }
    }

    @ViewBuilder
    private func bulkMenuItems(_ ids: Set<UUID>) -> some View {
        if recording.isTrashed {
            Button("Restore \(ids.count) Recordings") {
                store.restore(ids: ids)
                multi.clear()
            }
            Divider()
            Button("Delete \(ids.count) Recordings Permanently…", role: .destructive) {
                multi.requestPermanentDelete(ids)
            }
        } else {
            Menu("Move \(ids.count) Recordings to Folder") {
                BulkFolderMenuItems(ids: ids) {
                    newFolderTargets = ids
                    newFolderDraft = ""
                    promptForNewFolder = true
                }
            }
            Divider()
            Button("Move \(ids.count) Recordings to Trash", role: .destructive) {
                store.softDelete(ids: ids)
                multi.clear()
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }
    }

    @ViewBuilder
    private var singleMenuItems: some View {
        if recording.isTrashed {
            Button("Restore") { store.restore(recording) }
            Divider()
            Button("Delete Permanently", role: .destructive) {
                confirmingPermanentDelete = true
            }
        } else {
            Button("Rename…") {
                renameRequest = recording.title
            }
            Menu("Move to Folder") {
                Button(recording.folder == nil ? "✓ None" : "None") {
                    store.assign(recording, toFolder: nil)
                }
                if !store.folders.isEmpty {
                    Divider()
                    ForEach(store.folders, id: \.self) { folder in
                        Button(recording.folder == folder ? "✓ \(folder)" : folder) {
                            store.assign(recording, toFolder: folder)
                        }
                    }
                }
                Divider()
                Button("New Folder…") {
                    newFolderTargets = [recording.id]
                    newFolderDraft = ""
                    promptForNewFolder = true
                }
            }
            Divider()
            let currentLang = languageSettings.resolve(recording.language)
            let targets = languageSettings.retranscribeTargets(for: recording.language)
            // Busy = this recording is already transcribing or queued. We gate
            // BEFORE mutating the store: `enqueue` drops active/queued ids, but
            // `prepareForRetranscription` persists `.pending`/language first, so
            // without this guard a re-transcribe on a busy row would clobber its
            // status even though the enqueue itself no-ops.
            let isBusy = transcription.activeRecordingID == recording.id
                || transcription.pendingIDs.contains(recording.id)
                || transcription.preparingTranscriptIDs.contains(recording.id)
                // An "End Conversation Here" audio cut is still running; a
                // re-run now would read the full audio and bring the removed
                // lines back (#357). `prepareForRetranscription` refuses too.
                || store.audioTrimPendingIDs.contains(recording.id)
            if transcription.isQueuedOrActive(recording.id) {
                // Take the run off the CPU now and keep the recording; the
                // Re-transcribe items below start it again later.
                Button("Stop Transcribing") {
                    transcription.deferTranscription(of: recording.id)
                }
            }
            Button("Re-transcribe (\(currentLang.label))") {
                // Route through the live-store chokepoint (same as the
                // language-switch action) so we never enqueue a stale snapshot
                // whose `.wav` a since-run compression already deleted.
                guard !isBusy,
                      let prepared = store.prepareForRetranscription(id: recording.id)
                else { return }
                transcription.enqueue(prepared, isRetranscription: true)
            }
            .disabled(isBusy)
            if !targets.isEmpty {
                Menu("Re-transcribe in") {
                    ForEach(targets) { target in
                        Button("\(target.label)") {
                            retranscribe(recording, in: target)
                        }
                    }
                }
                .disabled(isBusy)
            }
            if llm.isConfigured {
                Divider()
                Button("Send to \(llm.tool.displayName)…") {
                    showingSendSheet = true
                }
                .disabled((recording.fullText.isEmpty && recording.segments.isEmpty)
                          || transcription.hasUnfinishedTranscript(recording))
                // Per-recording summary language. Picking one persists it on
                // the live row and regenerates right away, so the user sees
                // the summary + action items come back in that language
                // instead of waiting for the next automatic pass. Re-picking
                // the ✓'d entry is a no-op (`RecordingSummarizer.setSummaryLanguage`).
                SummaryLanguageMenu(
                    choices: languageSettings.choices(
                        including: recording.summaryLanguageOverride?.code),
                    current: recording.summaryLanguageOverride,
                    global: liveAI.outputLanguage,
                    isDisabled: isBusy
                        || summarizer.isSummarizing(recording.id)
                        || recording.fullText
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    onPick: { summarizer.setSummaryLanguage($0, for: recording.id) }
                )
            }
            Divider()
            Button("Share Recording…") {
                shareRecording()
            }
            .disabled(!RecordingShareExporter.canExport(recording))
            Button("Export Subtitles (.srt)…") {
                exportSRT()
            }
            .disabled(recording.segments.isEmpty || transcription.hasUnfinishedTranscript(recording))
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(for: recording)])
            }
            Divider()
            Button("Delete", role: .destructive) {
                store.softDelete(recording)
                // Where the Delete key goes too, so both ways of trashing
                // the open recording leave the user in the same place.
                if case .recording(let id) = selection, id == recording.id {
                    selection = .afterTrashing(recording, folders: store.folders)
                }
            }
        }
    }

    /// Switch the recording's stored language and re-enqueue it. The
    /// `TranscriptionService` reads `recording.language` to pick the right
    /// model (ivrit.ai for Hebrew, OpenAI for English), so updating the
    /// store before enqueueing is enough to re-run with the other model.
    private func retranscribe(_ recording: Recording, in language: RecordingLanguage) {
        // Gate before mutating the store: a busy (active/queued) recording must
        // not have its status/language flipped under an in-flight pass, because
        // `enqueue` would then no-op the re-run while the store mutation stuck.
        guard transcription.activeRecordingID != recording.id,
              !transcription.pendingIDs.contains(recording.id),
              !transcription.preparingTranscriptIDs.contains(recording.id)
        else { return }
        // Mutate only language+status on the LIVE record so we don't clobber a
        // since-compressed `.m4a` audioFileName back to a deleted `.wav`.
        guard let prepared = store.prepareForRetranscription(id: recording.id,
                                                             language: language.code)
        else { return }
        transcription.enqueue(prepared, isRetranscription: true)
    }

    /// Produce a `.milashare` for a colleague. When the recording's named
    /// speakers have voice profiles, an opt-in sheet comes first; otherwise
    /// the save panel opens directly.
    private func shareRecording() {
        if let selection = RecordingShareExporter.exportSelection(
            for: recording, profiles: speakerProfileStore, voiceRecognition: voiceRecognition) {
            shareSelection = selection
        } else {
            let recording = recording
            Task { @MainActor in
                await RecordingShareExporter.saveInteractively(recording, store: store, profiles: [])
            }
        }
    }

    /// Save the recording's SRT to a user-chosen location. NSSavePanel lets
    /// the user place subtitles next to the original video file (the main
    /// "video → SRT" use case) or anywhere else they like. We use the
    /// title as the suggested filename so dragging a video produces
    /// `MyVideo.srt` next to `MyVideo.mp4` by default.
    private func exportSRT() {
        let panel = NSSavePanel()
        panel.title = "Export Subtitles"
        panel.allowedContentTypes = [.init(filenameExtension: "srt") ?? .data]
        panel.nameFieldStringValue = recording.title + ".srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try TranscriptExporter.writeSRT(for: recording, to: url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private struct RenameDraft: Identifiable {
    let title: String
    var id: String { title }
}
