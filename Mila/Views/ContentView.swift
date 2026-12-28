import SwiftUI
import AppKit
import ScreenCaptureKit

struct ContentView: View {
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var transcription: TranscriptionService
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var session: RecordingSession
    @EnvironmentObject private var dictation: DictationController
    @EnvironmentObject private var modelManager: ModelManager
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings
    @EnvironmentObject private var postRecording: PostRecordingCoordinator
    @EnvironmentObject private var llmSettings: LLMSettings
    @EnvironmentObject private var liveAISettings: LiveAISettings
    @EnvironmentObject private var updater: UpdaterViewModel
    @EnvironmentObject private var shareImporter: RecordingShareImporter

    @State private var selection: SidebarSelection? = .home
    @State private var search: String = ""
    /// Rows checked in the visible recordings list for a bulk action.
    /// `@State`, not `@StateObject`, so ContentView does not observe it: a
    /// ⌘-click would otherwise re-run this body and, through it, the list's
    /// filtering (#408). The rows, the bulk bar and
    /// `PermanentDeleteConfirmation` observe it; this view only reads it
    /// when a key arrives.
    @State private var multiSelection = RecordingMultiSelection()
    /// The open recording has transcript lines selected
    /// (`TranscriptLinesSelectedKey`): Delete is theirs, not the recording's.
    @State private var openRecordingHasLineSelection = false
    /// The open recording the Delete key asked to move to the trash, waiting
    /// on the confirmation.
    @State private var pendingTrashRecordingID: UUID?
    /// `search` after a short pause, handed to the recordings lists. Each
    /// list re-filters every transcript whenever its body runs, and a new
    /// query is one of the things that makes it run, so the query must not
    /// follow every keystroke. This only debounces typing. Other updates that
    /// re-render the list still re-filter it (#408 leaves a result cache for
    /// later). Clearing the field applies at once.
    @State private var debouncedSearch: String = ""
    /// Tracked so we can ping the AppKit chrome hack whenever the user
    /// toggles the sidebar. Without this, the sidebar's
    /// NSVisualEffectView is freshly added with default `.behindWindow`
    /// blending and our "freeze to .withinWindow" hack — which only
    /// runs on `didBecomeKeyNotification` — doesn't fire, producing
    /// the brief flicker the user sees on sidebar reopen.
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    private var recordingNavigation: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(selection: $selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            ZStack(alignment: .top) {
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Read here, inside the detail column, so the value goes
                    // back to false once no recording is open.
                    .onPreferenceChange(TranscriptLinesSelectedKey.self) { selected in
                        openRecordingHasLineSelection = selected
                    }

                VStack(spacing: 8) {
                    if let progress = activeDownloadProgress() {
                        ModelDownloadBanner(progress: progress)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    // A leaf view, so `ContentView` itself does not observe
                    // the profile store (#342).
                    DamagedVoiceProfilesBanner()
                    // Auto-save has no rename sheet to host the title
                    // spinner, so it rides in this existing top overlay stack
                    // — alongside the banners, never behind them over the
                    // detail pane (issue #288).
                    if isSelectedRecordingSuggestingTitle {
                        SuggestingTitleBanner()
                    }
                    LibraryLoadIssueBanner()
                }
                .padding(.top, 8)
            }
            .toolbar {
                // The recording chip lives in the toolbar, where it has a
                // place of its own. It used to float over the top-right of
                // the detail pane, on top of whatever was there: on a
                // recording's page, its header buttons (#462). Home has its
                // own live recording view with a timer and controls, so the
                // chip shows only once the user has navigated away from it.
                if actions.isRecording, (selection ?? .home) != .home {
                    ToolbarItem(placement: .primaryAction) {
                        RecordingChip()
                    }
                }
                // Empty Trash sits on the leading side and only while the
                // Recently Deleted view is open — a destructive bulk action
                // has no place in the toolbar of a normal recordings list.
                if isViewingTrash {
                    ToolbarItem(placement: .destructiveAction) {
                        EmptyTrashButton()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    InputDevicePickerToolbarItem()
                }
                // The language picker affects which whisper model the
                // NEXT transcription uses. Changing it mid-recording
                // doesn't switch models live and silently confuses
                // users who think they can flip languages on the fly.
                // Hide it during a recording — the input device
                // picker stays because swapping mics mid-call is a
                // legitimate operation.
                if !actions.isRecording {
                    ToolbarItem(placement: .primaryAction) {
                        LanguagePickerToolbarItem()
                    }
                }
            }
        }

    }

    private var navigationWithAlerts: some View {
        recordingNavigation
        .environmentObject(multiSelection)
        .background(RecordingListKeyMonitor(handler: handleListKey))
        // Leaving a list (or opening a recording from it) drops the bulk
        // selection, as switching folders does in Finder.
        .onChange(of: selection) { _, _ in multiSelection.clear() }
        // So does a list that goes away while `selection` stays put: Home's
        // search results when the query is cleared, or a recording's live
        // view taking over. Rows checked there are no longer on screen, and
        // a bulk action (the sidebar's context menu) must not reach them.
        .onChange(of: isShowingRecordingList) { _, showing in
            if !showing { multiSelection.setVisible([]) }
        }
        .modifier(PermanentDeleteConfirmation(multi: multiSelection,
                                              title: permanentDeleteTitle(for:),
                                              onConfirm: confirmPermanentDelete(_:)))
        .confirmationDialog(
            trashOpenRecordingTitle,
            isPresented: Binding(
                get: { pendingTrashRecordingID != nil },
                set: { if !$0 { pendingTrashRecordingID = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                confirmTrashOpenRecording()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("You can restore it from Recently Deleted.")
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search")
        .task(id: search) {
            if search.trimmingCharacters(in: .whitespaces).isEmpty {
                debouncedSearch = search
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { debouncedSearch = search }
        }
        .alert(
            "Transcription error",
            isPresented: Binding(
                get: { transcription.lastError != nil },
                set: { if !$0 { transcription.lastError = nil } }
            ),
            actions: { Button("OK") { transcription.lastError = nil } },
            message: { Text(transcription.lastError ?? "") }
        )
        // "End Conversation Here" trimmed the transcript but not the audio
        // (#357). Shown here rather than in the detail view because the audio
        // work can finish after the user has navigated elsewhere.
        .alert(
            "Transcript trim",
            isPresented: Binding(
                get: { store.trimNotice != nil },
                set: { if !$0 { store.trimNotice = nil } }
            ),
            actions: { Button("OK") { store.trimNotice = nil } },
            message: { Text(store.trimNotice ?? "") }
        )
        .alert(
            "Recording stopped because your Mac slept",
            isPresented: Binding(
                get: { actions.sleepInterruption != nil },
                set: { if !$0 { actions.sleepInterruption = nil } }
            ),
            actions: {
                if let info = actions.sleepInterruption {
                    Button("Open recording") {
                        selection = .recording(info.recordingID)
                        actions.sleepInterruption = nil
                    }
                }
                Button("OK", role: .cancel) {
                    actions.sleepInterruption = nil
                }
            },
            message: {
                if let info = actions.sleepInterruption {
                    Text(sleepInterruptionMessage(info))
                } else {
                    Text("")
                }
            }
        )
        .alert(
            "Microphone isn't picking up sound",
            // Live AI mode renders a live transcript pane — if no text is
            // appearing, the user can see that directly, so the modal
            // "no sound" alert becomes redundant noise on top of an
            // already-busy screen. Suppress it whenever the split-pane
            // recording view is showing.
            isPresented: Binding(
                get: { actions.noSoundWarningShown && !isInLiveAIRecording },
                set: { if !$0 { actions.noSoundWarningShown = false } }
            ),
            actions: {
                Button("Keep recording") {
                    actions.noSoundWarningShown = false
                }
                Button("Stop") {
                    actions.noSoundWarningShown = false
                    Task { await actions.stopRecording() }
                }
            },
            message: {
                Text("Mila hasn't heard any audio in the last 10 seconds. This is fine if you're recording a quiet section — otherwise check the input device in the toolbar or in Settings → Audio.")
            }
        )
        .alert(
            "Microphone access needed",
            isPresented: $actions.microphonePermissionMissing,
            actions: {
                Button("Open Privacy Settings") {
                    actions.openMicrophoneSettings()
                    actions.microphonePermissionMissing = false
                }
                Button("Cancel", role: .cancel) {
                    actions.microphonePermissionMissing = false
                }
            },
            message: {
                Text("Mila needs microphone access to record audio. In System Settings → Privacy & Security → Microphone, turn Mila on. If you don't see Mila listed, this is likely because the app was previously named IslandWhisper — quit and relaunch Mila after toggling the switch.")
            }
        )
        .alert(
            "Screen & System Audio Recording permission needed",
            isPresented: $actions.screenRecordingPermissionMissing,
            actions: {
                Button("Open Privacy Settings") {
                    actions.openScreenRecordingSettings()
                    actions.screenRecordingPermissionMissing = false
                }
                Button("Cancel", role: .cancel) {
                    actions.screenRecordingPermissionMissing = false
                }
            },
            message: {
                Text("macOS hasn't granted Mila access to system audio. In System Settings → Privacy & Security → Screen & System Audio Recording, remove any existing Mila entry, then check the box for this build. (Stale entries from previous builds can look granted but are no longer valid.)")
            }
        )
    }

    var body: some View {
        navigationWithAlerts
        .sheet(isPresented: $actions.isAppPickerShown) {
            AppPickerSheet()
        }
        .sheet(item: Binding(
            get: { postRecording.pending },
            set: { newValue in if newValue == nil { postRecording.pending = nil } }
        )) { recording in
            RenameRecordingSheet(initialRecording: recording)
        }
        // Pre-update enticement: when Sparkle's scheduled poll finds a newer
        // version, show the custom "What's New" popup instead of Sparkle's
        // stock window (the standard window still runs for an explicit
        // "Check for Updates…"). "Update Now" hands back to Sparkle's install
        // flow; "Later" / dismiss records the version as seen.
        .sheet(item: Binding(
            get: { updater.availableUpdate },
            set: { newValue in if newValue == nil { updater.dismissUpdate() } }
        )) { update in
            WhatsNewPopup(
                update: update,
                onUpdateNow: { updater.proceedWithUpdate() },
                onLater: { updater.dismissUpdate() }
            )
        }
        .overlay(alignment: .bottom) {
            if let msg = postRecording.activityStatus {
                LLMActivityBanner(message: msg, isError: postRecording.activityIsError)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(msg)
            }
        }
        .animation(.easeOut(duration: 0.2), value: postRecording.activityStatus)
        // A just-imported `.milashare` opens itself, the way a just-finished
        // recording does — the user double-clicked a file and expects to
        // see it, not to hunt for it in a list sorted by the SENDER's date.
        .onChange(of: shareImporter.lastImport) { _, completion in
            if let completion { selection = .recording(completion.recordingID) }
        }
        // Auto-save (#288): reveal the recording an ordinary Stop just saved
        // instead of opening the rename sheet. Consumed on change and on
        // appearance (the reveal can land before this view is mounted).
        .onChange(of: actions.autoSaveRevealID) { _, _ in consumeAutoSaveReveal() }
        .onAppear { consumeAutoSaveReveal() }
        // If the revealed recording is permanently deleted (or auto-dropped
        // as a short+empty misfire) while still selected, settle back to Home
        // rather than showing a detail pane for a row that is gone. No data
        // is restored — the delete stands.
        .onReceive(store.permanentlyDeleted) { ids in
            if let id = selectedRecordingID, ids.contains(id) {
                selection = .home
            }
        }
        .onChange(of: columnVisibility) { _, _ in
            // Sidebar visibility changed — ping the AppDelegate so it
            // re-applies the withinWindow blending on the (possibly
            // freshly-recreated) NSVisualEffectViews inside the
            // sidebar pane. Without this, opening the sidebar shows
            // a frame or two of the default `behindWindow` material
            // before our chrome hack catches up, which reads as a
            // flicker.
            NotificationCenter.default.post(name: .milaSidebarVisibilityDidChange, object: nil)
        }
    }

    /// True while the detail pane is showing the "Recently Deleted" list —
    /// gates the toolbar's "Empty Trash" action so it doesn't appear over
    /// any other view.
    private var isViewingTrash: Bool {
        if case .category(.recentlyDeleted) = selection { return true }
        return false
    }

    /// True while the detail pane is a recordings list that rows can be
    /// checked in: a folder, a category, or Home showing search results.
    private var isShowingRecordingList: Bool {
        switch selection ?? .home {
        case .category, .defaultFolder, .folder:
            return true
        case .home:
            // The debounced query, as Home's routing uses (#408): the raw
            // one turns non-empty a moment before Home shows the results.
            return !shouldShowLiveAIRecordingView
                && !debouncedSearch.trimmingCharacters(in: .whitespaces).isEmpty
        case .queue, .more, .recording:
            return false
        }
    }

    private func permanentDeleteTitle(for ids: Set<UUID>) -> String {
        if ids.count == 1, let rec = store.recordings.first(where: { ids.contains($0.id) }) {
            return "Delete \u{201C}\(rec.title)\u{201D} permanently?"
        }
        return "Delete \(ids.count) recordings permanently?"
    }

    /// Delete / ⌘⌫, ⌘A and Esc for the recordings lists and the open
    /// recording. Returns false for a key that does nothing here, so it
    /// reaches the rest of the app.
    private func handleListKey(_ key: RecordingListKey) -> Bool {
        switch key {
        case .selectAll:
            guard isShowingRecordingList, !multiSelection.visibleOrder.isEmpty else { return false }
            multiSelection.selectAllVisible()
            return true
        case .clearSelection:
            guard isShowingRecordingList, !multiSelection.isEmpty else { return false }
            multiSelection.clear()
            return true
        case .delete:
            return deleteFromKeyboard()
        case .commandDelete:
            // The open recording uses Command-Delete to trim transcript lines.
            return isShowingRecordingList && deleteFromKeyboard()
        }
    }

    /// Checked rows in a list go to the trash (or, in the trash, ask to be
    /// deleted for good). With nothing checked, the open recording asks to do
    /// the same.
    private func deleteFromKeyboard() -> Bool {
        if isShowingRecordingList {
            guard !multiSelection.isEmpty else { return false }
            if isViewingTrash {
                multiSelection.requestPermanentDelete(multiSelection.ids)
            } else {
                store.softDelete(ids: multiSelection.ids)
                multiSelection.clear()
            }
            return true
        }
        guard let id = selectedRecordingID,
              let rec = store.recordings.first(where: { $0.id == id }) else { return false }
        // Selected transcript lines are what a Delete is about (⌘⌫ removes
        // them). Never the whole recording, nor even a dialog offering it,
        // which a user who meant the lines could confirm by reflex.
        guard !openRecordingHasLineSelection else { return false }
        if rec.isTrashed {
            multiSelection.requestPermanentDelete([id])
        } else {
            // Unlike a checked row, an open recording was never picked for
            // deletion, so a stray keypress (a Backspace just after Return
            // committed a title edit) must not trash it on its own.
            pendingTrashRecordingID = id
        }
        return true
    }

    private var trashOpenRecordingTitle: String {
        let title = pendingTrashRecordingID
            .flatMap { id in store.recordings.first(where: { $0.id == id }) }?.title
        return title.map { "Move \u{201C}\($0)\u{201D} to Trash?" } ?? "Move this recording to Trash?"
    }

    private func confirmTrashOpenRecording() {
        guard let id = pendingTrashRecordingID else { return }
        pendingTrashRecordingID = nil
        guard let rec = store.recordings.first(where: { $0.id == id }), !rec.isTrashed else { return }
        store.softDelete(rec)
        if selectedRecordingID == id {
            selection = .afterTrashing(rec, folders: store.folders)
        }
    }

    private func confirmPermanentDelete(_ ids: Set<UUID>) {
        // An open trashed recording that is about to vanish: land on the
        // trash list rather than the "Recording not found" placeholder.
        if let id = selectedRecordingID, ids.contains(id) {
            selection = .category(.recentlyDeleted)
        }
        store.permanentlyDelete(ids: ids)
        multiSelection.clear()
    }

    /// The recording id the sidebar selection currently points at, if any.
    private var selectedRecordingID: UUID? {
        if case .recording(let id)? = selection { return id }
        return nil
    }

    /// True while the currently-selected recording's background title
    /// suggestion is in flight. The auto-save path has no rename sheet to
    /// host the spinner, so the top overlay stack shows it instead.
    private var isSelectedRecordingSuggestingTitle: Bool {
        guard let id = selectedRecordingID,
              store.recordings.contains(where: { $0.id == id && !$0.isTrashed }) else { return false }
        return postRecording.autoSuggestingIDs.contains(id)
    }

    /// Consume the controller's one-shot auto-save reveal: select the saved
    /// recording so the user sees it (and can rename it later) without the
    /// rename sheet. Only an existing, untrashed row is revealed — a row that
    /// was already auto-dropped (short + empty) is skipped.
    private func consumeAutoSaveReveal() {
        guard let id = actions.consumeAutoSaveReveal() else { return }
        selection = .recording(id)
    }

    /// True iff the detail pane is currently rendering `LiveAIRecordingView`
    /// — used to suppress alerts/banners that don't make sense when the
    /// live transcript + action-items pane is doing its own UI.
    private var isInLiveAIRecording: Bool {
        (selection ?? .home) == .home
            && actions.isRecording
            && liveAISettings.enabled
            && llmSettings.isConfigured
            && actions.recordingRunsLivePipeline
    }

    /// Whether the home pane should swap to `LiveAIRecordingView`.
    /// Keyed on the controller's per-recording decision
    /// (`recordingRunsLivePipeline`: hardware gate AND "Transcribe while
    /// recording"), not on the settings, so a toggle flipped mid-call
    /// neither strands the user in an empty live pane nor yanks away a
    /// running one. The UI-test bypass for the hardware gate lives
    /// centrally in `MilaApp.init()` (it injects a non-Air
    /// `SystemCapabilities` into `LiveAISettings`), so this works in both
    /// production and UI-test launches. The
    /// `--ui-test-rtl-live-hebrew` route additionally forces the
    /// view even when no recording is in progress so the layout
    /// regression test can assert without driving real audio.
    private var shouldShowLiveAIRecordingView: Bool {
        let uiTestForcesLiveView =
            CommandLine.arguments.contains("--ui-test-rtl-live-hebrew")
        if uiTestForcesLiveView { return true }
        // Background mode keeps the user on HomeView during recording.
        // Transcription, diarizer, and Live AI session still run —
        // they're not tied to the LiveAIRecordingView's lifecycle —
        // so the saved Recording ends up identical. For lower-power
        // Macs (MacBook Air) where the live pane competes with
        // whisper for CPU, this trades off live visibility for
        // throughput.
        if liveAISettings.backgroundMode { return false }
        return actions.isRecording && actions.recordingRunsLivePipeline
    }

    /// Compose the wake-up alert body. Always shows the captured length so
    /// the user knows roughly how much audio is now waiting to transcribe.
    /// On battery, adds a one-line "macOS does this on battery" hint —
    /// the recording stopped because the OS forced sleep on lid close,
    /// which apps can't override.
    private func sleepInterruptionMessage(_ info: QuickActionsController.SleepInterruption) -> String {
        let length = formatRecordingLength(info.durationSeconds)
        var lines = ["Mila captured \(length) before your Mac went to sleep — the audio is saved and queued for transcription."]
        if info.wasOnBattery {
            lines.append("On battery, closing the lid forces sleep. macOS doesn't let apps override this; plug into power to keep recording with the lid closed.")
        }
        return lines.joined(separator: "\n\n")
    }

    private func formatRecordingLength(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let m = total / 60, s = total % 60
        if m == 0 { return "\(s)s" }
        return "\(m)m \(s)s"
    }

    private func activeDownloadProgress() -> Double? {
        guard let model = modelManager.selectedModel(),
              let value = modelManager.downloads[model.name] else { return nil }
        return value
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selection ?? .home {
        case .home:
            if shouldShowLiveAIRecordingView {
                // Live transcription is always on during a recording —
                // the AI summarization layer (action items / final
                // summary) only activates when Live AI is enabled +
                // a CLI is configured. The view itself handles the
                // gating; we just route here based on "are we recording".
                //
                // The UI-test flags bypass both the recording AND
                // hardware gates so the live-transcript regression
                // tests can run on any CI machine regardless of how
                // its `hw.model` is reported.
                LiveAIRecordingView()
            } else if !debouncedSearch.trimmingCharacters(in: .whitespaces).isEmpty {
                // Home is a dashboard with no list to filter, so the
                // toolbar search used to silently do nothing here. Route
                // the query to the all-recordings list instead; clearing
                // the field brings the dashboard back. Keyed on the
                // DEBOUNCED query: keyed on `search`, the first keystroke
                // showed the list with an empty filter — the whole library,
                // unfiltered — until the debounce caught up.
                HistoryListView(category: .transcriptions, search: debouncedSearch, selection: $selection)
            } else {
                HomeView(selection: $selection)
            }
        case .queue:
            QueueView(selection: $selection)
        case .more:
            MoreView()
        case .category(let cat):
            HistoryListView(category: cat, search: debouncedSearch, selection: $selection)
        case .defaultFolder:
            DefaultFolderListView(search: debouncedSearch, selection: $selection)
        case .folder(let name):
            FolderListView(folderName: name, search: debouncedSearch, selection: $selection)
        case .recording(let id):
            if let rec = store.recordings.first(where: { $0.id == id }) {
                // .id(rec.id) forces SwiftUI to discard and rebuild the view
                // when the user navigates between recordings. Without it,
                // @State like isEditingTitle / titleDraft survives, and the
                // focus-loss commit on the next view would rename the new
                // recording with the previous one's draft.
                RecordingDetailView(recording: rec)
                    .id(rec.id)
                    .onAppear {
                        print("ContentView.detail: showing recording \(rec.id.uuidString.prefix(8)) status=\(rec.status) segs=\(rec.segments.count) summary=\(rec.summary?.isEmpty == false) items=\(rec.actionItems?.count ?? 0)")
                    }
            } else {
                ContentUnavailableView(
                    "Recording not found",
                    systemImage: "questionmark.folder",
                    description: Text("The recording may have been deleted.")
                )
            }
        }
    }
}

/// The one permanent-delete confirmation, which the bulk bar, the context
/// menu and the Delete key all ask for through `RecordingMultiSelection`.
/// A modifier of its own because it has to observe the selection to present,
/// and `ContentView` must not (see `multiSelection` there).
private struct PermanentDeleteConfirmation: ViewModifier {
    @ObservedObject var multi: RecordingMultiSelection
    let title: (Set<UUID>) -> String
    let onConfirm: (Set<UUID>) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            title(multi.pendingPermanentDelete ?? []),
            isPresented: Binding(
                get: { multi.pendingPermanentDelete != nil },
                set: { if !$0 { multi.pendingPermanentDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                guard let ids = multi.pendingPermanentDelete else { return }
                multi.pendingPermanentDelete = nil
                onConfirm(ids)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The audio files and any transcripts will be permanently deleted. This can't be undone.")
        }
    }
}

private struct ModelDownloadBanner: View {
    let progress: Double
    @EnvironmentObject private var modelManager: ModelManager

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloading \(modelManager.selectedModel()?.displayName ?? "model")…")
                    .font(.callout.weight(.semibold))
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .frame(width: 280)
            }
            Text("\(Int(progress * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }
}

/// Non-modal "Suggesting title…" feedback for a recording auto-saved without
/// a rename sheet (issue #288). Rendered in `ContentView`'s existing top
/// overlay stack, so it sits alongside the download / damaged-profiles
/// banners rather than behind them over the detail pane. It appears while the
/// selected recording is in `PostRecordingCoordinator.autoSuggestingIDs` and
/// disappears on completion, cancel, failure or deletion — the coordinator's
/// existing job state owns the lifetime.
private struct SuggestingTitleBanner: View {
    var body: some View {
        ProgressView("Suggesting title…")
            .controlSize(.small)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Suggesting title…")
            .accessibilityIdentifier("main.autoSuggestingTitle")
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Compact toolbar dropdown that pins the input device used for the next
/// recording / dictation. Mirrors the Settings → Audio "Input source"
/// picker but lives next to the language picker so the user can swap to
/// a different mic without opening Settings. Label is just the mic icon
/// (plus the active device name when there's room) so the toolbar stays
/// narrow.
private struct InputDevicePickerToolbarItem: View {
    @EnvironmentObject private var settings: AudioInputSettings
    @State private var devices: [AudioDeviceManager.Device] = []

    /// Sentinel UID for "follow the system default".
    private static let autoTag = "__auto__"

    var body: some View {
        Menu {
            Picker("Input", selection: binding) {
                Text("Automatic (system default)").tag(Self.autoTag)
                ForEach(devices, id: \.uid) { device in
                    Text(label(for: device)).tag(device.uid)
                }
                if let pinned = settings.preferredUID,
                   devices.first(where: { $0.uid == pinned }) == nil {
                    Text("Saved device (unplugged)").tag(pinned)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("Refresh device list") { refresh() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "mic")
                    .font(.system(size: 14, weight: .medium))
                Text(displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
            // Breathing room so the icon/label aren't flush against the
            // borderless menu's rounded capsule edges.
            .padding(.horizontal, 8)
        }
        .menuStyle(.borderlessButton)
        .help("Microphone used for new recordings and dictation")
        .onAppear(perform: refresh)
    }

    private var binding: Binding<String> {
        Binding(
            get: { settings.preferredUID ?? Self.autoTag },
            set: { settings.preferredUID = ($0 == Self.autoTag) ? nil : $0 }
        )
    }

    /// Short label shown in the closed menu. Picks the pinned device's
    /// name if there is one, else "Auto" so users always see *something*
    /// (an empty-looking toolbar item is easy to miss).
    private var displayName: String {
        guard let uid = settings.preferredUID,
              let device = devices.first(where: { $0.uid == uid }) else {
            return "Auto"
        }
        return device.name
    }

    private func label(for device: AudioDeviceManager.Device) -> String {
        var parts: [String] = [device.name]
        if device.isBuiltIn { parts.append("built-in") }
        if device.isVirtual { parts.append("virtual") }
        return parts.joined(separator: " — ")
    }

    private func refresh() {
        devices = AudioDeviceManager.inputDevices()
    }
}

/// Toolbar dropdown that picks the language used for the next voice memo /
/// app-audio recording. Shows the flag of the active language as the menu
/// label so it stays scannable even when the toolbar is narrow.
private struct LanguagePickerToolbarItem: View {
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings

    var body: some View {
        Menu {
            Picker("Recording language", selection: $languageSettings.current) {
                ForEach(RecordingLanguage.allCases) { lang in
                    Text("\(lang.flagEmoji)  \(lang.displayName)")
                        .tag(lang)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(languageSettings.current.flagEmoji)
                    .font(.system(size: 16))
                Text(languageSettings.current.displayName)
                    .font(.callout.weight(.medium))
            }
            // Breathing room so the flag/label aren't flush against the
            // borderless menu's rounded capsule edges (matches the input
            // device picker next to it).
            .padding(.horizontal, 8)
        }
        .menuStyle(.borderlessButton)
        // Locked by a configuration profile (issue #360): still shows the
        // language, but can't be changed here.
        .disabled(languageSettings.isManaged(.recordingLanguage))
        .help(helpText)
    }

    private var helpText: String {
        languageSettings.isManaged(.recordingLanguage)
            ? "Language used for new recordings — \(ManagedSettings.note.lowercased())"
            : "Language used for new voice memos and app-audio recordings"
    }
}

private struct RecordingChip: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var session: RecordingSession
    /// The clock comes from `meters`, not `session`: the session publishes
    /// only on state transitions now, and this chip is a leaf, so it is the
    /// right place to absorb the 5 Hz elapsed ticks.
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        // One read of the paused state for the whole chip — the dot, the
        // clock and (before macOS 26) the capsule border must agree, or a
        // paused recording still reads as live from one of them.
        let paused = session.state == .paused
        return HStack(spacing: 10) {
            Circle()
                .fill(paused ? Color.orange : Color.red)
                .frame(width: 8, height: 8)
            Text(formatDuration(meters.elapsed))
                .font(.callout.monospacedDigit())
                .foregroundStyle(paused ? .orange : .primary)
            ConnectionDropIndicator()
            SilentMicrophoneIndicator()
            RecordingWarningIndicator()
            // `RecordingPauseButton` applies its own `.buttonStyle(.plain)`
            // internally (closest-to-the-Button wins), so don't restate a
            // style here — it would read as doing something and do nothing.
            RecordingPauseButton(compact: true)
            Button {
                Task { await actions.stopRecording() }
            } label: {
                Image(systemName: "stop.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .help("Stop recording")
        }
        .modifier(RecordingChipChrome(paused: paused))
    }
}

/// The recording chip's capsule, which only older systems need. From macOS 26
/// the toolbar draws its own glass capsule around each item, so a second one
/// inside it would look doubled; the chip just needs a little side padding
/// there to match its neighbours.
private struct RecordingChipChrome: ViewModifier {
    let paused: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.padding(.horizontal, 6)
        } else {
            content
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder((paused ? Color.orange : Color.red).opacity(0.4), lineWidth: 1)
                )
        }
    }
}

/// The toolbar recording chip's half of the "can't reach the transcription
/// server" warning (#355): the full banner lives in `LiveAIRecordingView`,
/// which is only on screen on Home, and the chip is what shows everywhere
/// else. Its own leaf so only this icon observes `LiveTranscriber`, not the
/// chip or anything above it. Renders nothing while the server is reachable.
private struct ConnectionDropIndicator: View {
    @EnvironmentObject private var transcriber: LiveTranscriber
    @EnvironmentObject private var actions: QuickActionsController

    var body: some View {
        // Until the previous recording's Stop hands over the live pipeline
        // (#356), the transcriber's state is that meeting's, not this one's.
        if transcriber.isConnectionInterrupted, !actions.isAwaitingLivePipeline {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.orange)
                .help("Can't reach the transcription server. Recording continues — the live transcript will catch up when the connection is back.")
                .accessibilityLabel("Can't reach the transcription server; recording continues")
                .accessibilityIdentifier("recordingChip.connectionInterrupted")
        }
    }
}

private struct QueueView: View {
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var transcription: TranscriptionService
    @Binding var selection: SidebarSelection?

    /// Active job first (if any), then queued items in FIFO order, then any
    /// other pending recordings (e.g. queued before app launch).
    private var queue: [Recording] {
        var seen = Set<UUID>()
        var ordered: [Recording] = []
        // Only surface the engine's active recording while it's still in a
        // queue state and not trashed. When the user hits Stop,
        // `stopTranscription` flips the store status to `.failed` and moves it
        // to Recently Deleted immediately, but the engine's `activeRecordingID`
        // only clears ~100ms later once `whisper_full` unwinds. Without this
        // guard the cancelled row lingers as "Transcribing" in that window, so
        // Stop looks unresponsive and the user clicks it repeatedly.
        if let activeID = transcription.activeRecordingID,
           let active = store.recordings.first(where: { $0.id == activeID }),
           !active.isTrashed,
           active.status == .running || active.status == .pending {
            ordered.append(active)
            seen.insert(activeID)
        }
        for id in transcription.pendingIDs {
            if !seen.contains(id),
               let rec = store.recordings.first(where: { $0.id == id }) {
                ordered.append(rec)
                seen.insert(id)
            }
        }
        for rec in store.recordings where !rec.isTrashed
            && (rec.status == .running || rec.status == .pending)
            && !seen.contains(rec.id) {
            ordered.append(rec)
        }
        return ordered
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Queue")
                    .font(.title2.weight(.semibold))
                    .padding(.horizontal, 24)
                    .padding(.top, 16)

                if queue.isEmpty {
                    HStack {
                        Spacer()
                        ContentUnavailableView(
                            "Queue is empty",
                            systemImage: "list.bullet.rectangle",
                            description: Text("Active and pending transcriptions will show up here.")
                        )
                        Spacer()
                    }
                    .padding(.top, 60)
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(queue.enumerated()), id: \.element.id) { index, rec in
                            QueueRow(recording: rec, position: index, selection: $selection)
                                .contentShape(Rectangle())
                                .onTapGesture { selection = .recording(rec.id) }
                        }
                    }
                    .padding(.horizontal, 24)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 24)
        }
    }
}

private struct QueueRow: View {
    let recording: Recording
    /// 0 = currently transcribing, 1+ = number of jobs ahead in the queue
    let position: Int
    @Binding var selection: SidebarSelection?
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var transcription: TranscriptionService

    /// Gate before "Remove" wipes the audio + any transcript — there's no
    /// Trash to restore from (same rationale as the context menu's permanent
    /// delete), so a stray click can't silently discard a recording.
    @State private var confirmingRemove = false

    private var isActive: Bool {
        transcription.activeRecordingID == recording.id
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            RecordingSourceBadge(recording: recording, size: 22)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(recording.title)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Text(statusLabel)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.18), in: Capsule())
                        .foregroundStyle(statusColor)
                }

                if isActive {
                    ProgressView(value: transcription.progress)
                        .progressViewStyle(.linear)
                } else {
                    HStack(spacing: 6) {
                        ProgressView(value: 0)
                            .progressViewStyle(.linear)
                            .opacity(0.4)
                        if position > 0 {
                            Text("#\(position) in line")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // Transcribe later (stop, keep the recording in the library),
            // Stop (cancel + move to Recently Deleted) and Remove (cancel +
            // permanently delete). All three take a `.running` item off the
            // CPU immediately. "Later" is shown only while there is a run to
            // stop: a row still being finalized after Stop isn't queued yet.
            if transcription.isQueuedOrActive(recording.id) {
                Button {
                    transcription.deferTranscription(of: recording.id)
                } label: {
                    Image(systemName: "pause.circle")
                }
                .buttonStyle(.borderless)
                .help("Stop transcribing for now and keep the recording — transcribe it later from its page")
                .accessibilityIdentifier("queue.row.later.\(recording.id)")
            }

            Button {
                cancel()
            } label: {
                Image(systemName: "stop.circle")
            }
            .buttonStyle(.borderless)
            .help("Stop transcribing and move to Recently Deleted (restorable)")
            .accessibilityIdentifier("queue.row.stop.\(recording.id)")

            Button(role: .destructive) {
                confirmingRemove = true
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove from queue and delete the recording")
            .accessibilityIdentifier("queue.row.remove.\(recording.id)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .confirmationDialog("Remove “\(recording.title)” from the queue?",
                            isPresented: $confirmingRemove,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Transcription stops and the audio file is permanently deleted. This can't be undone.")
        }
    }

    /// Stop the transcription and move the recording to Recently Deleted so it
    /// leaves the list instead of lingering as a "Failed" row. Trip the engine
    /// abort flag (unwinds `whisper_full` in ~100ms / drops it from the pending
    /// queue), then `stopTranscription` flips the status terminal and soft-
    /// deletes it — the audio survives in the trash, restorable if this was a
    /// misclick (or a re-transcription of an already-completed recording).
    private func cancel() {
        transcription.cancel(recordingID: recording.id)
        store.stopTranscription(recording)
    }

    /// Stop AND delete: abort the run, then remove the recording and its audio
    /// + sidecars via the same `permanentlyDelete` the context menu uses. Move
    /// the selection home if this row was selected so we don't leave a dangling
    /// detail pane.
    private func remove() {
        transcription.cancel(recordingID: recording.id)
        store.permanentlyDelete(recording)
        if case .recording(let id) = selection, id == recording.id {
            selection = .home
        }
    }

    private var statusLabel: String {
        if isActive { return "Transcribing" }
        switch recording.status {
        case .running: return "Transcribing"
        case .pending: return position == 0 ? "Starting…" : "Queued"
        case .completed: return "Done"
        case .failed: return "Failed"
        }
    }

    private var statusColor: Color {
        if isActive { return .blue }
        switch recording.status {
        case .running: return .blue
        case .pending: return .orange
        case .completed: return .green
        case .failed: return .red
        }
    }
}

private struct AppPickerSheet: View {
    @EnvironmentObject private var actions: QuickActionsController

    @State private var pickedAppID: pid_t? = nil
    @State private var includeMic: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Record app audio")
                .font(.title3.weight(.semibold))
            Text("Pick an app to capture, or record everything playing on this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Picker("App", selection: $pickedAppID) {
                Text("Entire system").tag(pid_t?(nil))
                ForEach(actions.availableApps, id: \.processID) { app in
                    Text(app.applicationName).tag(pid_t?(app.processID))
                }
            }
            .pickerStyle(.menu)

            Toggle("Also record microphone", isOn: $includeMic)

            HStack {
                Spacer()
                Button("Cancel") {
                    actions.isAppPickerShown = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Start recording") {
                    let app = actions.availableApps.first { $0.processID == pickedAppID }
                    Task { await actions.startAppRecording(app: app, includeMic: includeMic) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 6)
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Tells the user, once, that their saved voice profiles could not be read
/// (#342). Settings → Speakers has said so since #336, but someone who
/// never opens it would only notice speakers silently going unrecognised.
/// Non-modal: it sits over the detail pane until closed, and
/// `SpeakerProfileStore.damagedProfilesAnnouncement` decides when it shows
/// (once per incident, never for a backup dismissed in Settings, not while
/// voice recognition is off).
private struct DamagedVoiceProfilesBanner: View {
    @EnvironmentObject private var profileStore: SpeakerProfileStore
    @Environment(\.openSettings) private var openSettings
    /// `.key` only while this window is the one in front of the user — built
    /// into the view tree (minimised, behind Settings, Mila in the
    /// background) is not the same as seen.
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        Group {
            if let notice = profileStore.damagedProfilesAnnouncement {
                banner(notice)
                    // In front of the user: this incident is now announced
                    // (#342).
                    .onChange(of: notice, initial: true) { _, _ in noteIfVisible() }
                    .onChange(of: controlActiveState) { _, _ in noteIfVisible() }
            }
        }
        // "Show in Finder" invites the user to fix things by hand; look
        // again when they come back, as Settings does, so the banner does
        // not keep describing a file that is gone or repaired. Only while
        // it is up, so an ordinary activation does no file work.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if profileStore.damagedProfilesAnnouncement != nil {
                profileStore.recheckDamagedProfiles()
            }
        }
        .animation(.easeOut(duration: 0.2), value: profileStore.damagedProfilesAnnouncement)
    }

    private func noteIfVisible() {
        guard controlActiveState == .key else { return }
        profileStore.noteDamagedProfilesAnnouncementShown()
    }

    private func banner(_ notice: SpeakerProfileStore.DamagedProfilesNotice) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text("Saved voices are not being recognised")
                    .font(.callout.weight(.semibold))
                Text(message(notice))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Open Settings") {
                        SettingsNavigation.shared.pendingTab = .speakers
                        SettingsNavigation.shared.pendingAnchor = .voiceRecognition
                        openSettings()
                        profileStore.acknowledgeDamagedProfilesAnnouncement()
                    }
                    .accessibilityIdentifier("main.damagedVoiceProfiles.openSettings")
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([notice.fileURL])
                    }
                    .accessibilityIdentifier("main.damagedVoiceProfiles.showInFinder")
                }
                .controlSize(.small)
            }
            Button {
                profileStore.acknowledgeDamagedProfilesAnnouncement()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("Close")
            .accessibilityLabel("Close")
            .accessibilityIdentifier("main.damagedVoiceProfiles.close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 480, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("main.damagedVoiceProfiles")
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func message(_ notice: SpeakerProfileStore.DamagedProfilesNotice) -> String {
        switch notice {
        case .unreadable(let file):
            return "\(file.lastPathComponent) can't be read, so nobody saved in it will be recognised in new recordings. The file is left untouched. Settings → Speakers → Voice recognition has the details."
        case .setAside(let backup):
            return "Your earlier voice profiles couldn't be read, so speakers saved before then are no longer recognised. The unreadable file was kept as a backup: \(backup.lastPathComponent)."
        }
    }
}

/// Tells the user that `recordings.json` could not be fully read. The
/// unreadable file is kept (copied to a `recordings.damaged-*.json` backup)
/// before anything can overwrite it. A leaf view so `ContentView` does not
/// observe the store for this.
private struct LibraryLoadIssueBanner: View {
    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        if let issue = store.libraryLoadIssue {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title(issue)).font(.callout.weight(.semibold))
                    Text(message(issue))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let backup = issue.backup {
                        Button("Show backup in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([backup])
                        }
                        .controlSize(.small)
                    }
                }
                Button { store.dismissLibraryLoadIssue() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 480, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("main.libraryLoadIssue")
        }
    }

    private func title(_ issue: RecordingStore.LibraryLoadIssue) -> String {
        switch issue.kind {
        case .unreadable: return "Your recordings list can't be read"
        case .undecodable: return "Your recordings list is damaged"
        case .rowsDropped: return "Some recordings couldn't be loaded"
        }
    }

    private func message(_ issue: RecordingStore.LibraryLoadIssue) -> String {
        switch issue.kind {
        case .unreadable:
            return "recordings.json exists but can't be read, so it is left untouched and changes won't be saved this session. Recordings made now stay on disk and come back as \u{201C}Recovered recording\u{201D} entries, without their titles, once the list can be read again."
        case .undecodable:
            return recoveryNote(issue) + backupNote(issue)
        case .rowsDropped:
            let rows = issue.droppedRows == 1 ? "1 entry" : "\(issue.droppedRows) entries"
            return "\(rows) in recordings.json couldn't be read. " + recoveryNote(issue) + backupNote(issue)
        }
    }

    private func recoveryNote(_ issue: RecordingStore.LibraryLoadIssue) -> String {
        let n = issue.recoveredRecordings
        guard n > 0 else { return "No audio files were found to recover." }
        var note = n == 1
            ? "1 audio file was found and re-added as a \u{201C}Recovered recording\u{201D}."
            : "\(n) audio files were found and re-added as \u{201C}Recovered recording\u{201D} entries."
        let trashed = issue.recoveredToTrash
        if trashed > 0 {
            note += trashed == n
                ? (n == 1 ? " It was in Recently Deleted and is back there." : " They were in Recently Deleted and are back there.")
                : " \(trashed) of them were in Recently Deleted and are back there."
        }
        let queued = issue.recoveredForTranscription
        if queued == n {
            note += n == 1 ? " It will be transcribed." : " They will be transcribed."
        } else if queued > 0 {
            note += " Saved transcripts were kept; \(queued == 1 ? "1 recording" : "\(queued) recordings") without one will be transcribed."
        } else if n - trashed > 0 {
            note += " Saved transcripts were kept."
        }
        return note
    }

    private func backupNote(_ issue: RecordingStore.LibraryLoadIssue) -> String {
        issue.backup != nil
            ? " The original file was kept as a backup."
            : " A backup copy couldn't be made, so the file is left untouched and changes won't be saved this session."
    }
}

/// Transient toast for background LLM activity ("Sending to Claude…",
/// "Claude failed: …"). Lives in `ContentView` so it can sit over whatever
/// the user navigated to while the action was running.
private struct LLMActivityBanner: View {
    let message: String
    let isError: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isError ? Color.red : Color.accentColor)
            Text(message)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }
}
