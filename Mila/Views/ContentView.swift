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
    @EnvironmentObject private var setup: SetupGuide
    @EnvironmentObject private var toasts: ToastCenter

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
    /// Whether the user hid the sidebar. macOS saves its last state too, but
    /// that is "hidden" for anyone who quit while the live page had it hidden.
    @AppStorage("sidebar.hiddenByUser") private var sidebarHiddenByUser = false

    /// The live page hid the sidebar, so leaving that page shows it again.
    @State private var sidebarHiddenForLive = false
    /// `@State`, so that this view doesn't observe it.
    @State private var toolbarRoom = ToolbarRoom()

    private var recordingNavigation: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(selection: $selection)
                .toolbar(removing: .sidebarToggle)
                .toolbar {
                    if columnVisibility != .detailOnly {
                        SidebarToggleItem(visibility: $columnVisibility)
                    }
                }
                .navigationSplitViewColumnWidth(min: 244, ideal: 244, max: 320)
        } detail: {
            detailContent
                // Exactly the space there is. A page or notice whose text
                // needs more height when narrow must not stretch the window's
                // content past its edges.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .onGeometryChange(for: CGFloat.self) { page in
                    let frame = page.frame(in: .global)
                    return ToolbarRoom.room(from: frame.minX, to: frame.maxX)
                } action: { toolbarRoom.set($0) }
                // Read here, inside the detail column, so the value goes
                // back to false once no recording is open.
                .onPreferenceChange(TranscriptLinesSelectedKey.self) { selected in
                    openRecordingHasLineSelection = selected
                }
                .background(Theme.background)
                .overlay(alignment: .bottomTrailing) {
                    VStack(alignment: .trailing, spacing: 10) {
                        if let progress = activeDownloadProgress() {
                            ModelDownloadBanner(progress: progress)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        // A leaf view, so `ContentView` itself does not observe
                        // the profile store (#342).
                        DamagedVoiceProfilesBanner()
                        LibraryLoadIssueBanner()
                        ToastStack()
                    }
                    .padding(20)
                }
            // The system's toolbar background turns lighter, with a line
            // under it, whenever another app is in front.
            .overlay(alignment: .top) {
                Color.clear.frame(height: 0)
                    .background(Theme.background, ignoresSafeAreaEdges: .top)
            }
            .toolbarBackground(.hidden, for: .windowToolbar)
            .withoutToolbarTitle()
            .toolbar {
                if columnVisibility == .detailOnly {
                    SidebarToggleItem(visibility: $columnVisibility)
                }
                if let open = openRecording {
                    FlatToolbarItem(placement: .navigation) {
                        Breadcrumb(recording: open) { selection = $0 }
                    }
                }
                if isShowingLivePage {
                    FlatToolbarItem(placement: .navigation) { LiveToolbarStatus() }
                }
                // The recording chip lives in the toolbar, where it has a
                // place of its own. It used to float over the top-right of
                // the detail pane, on top of whatever was there: on a
                // recording's page, its header buttons (#462). Home has its
                // own live recording view with a timer and controls, so the
                // chip shows only once the user has navigated away from it.
                if actions.isRecording, (selection ?? .home) != .home {
                    FlatToolbarItem { RecordingChip() }
                }
                // Everything below belongs on the trailing side. Without a
                // search field to push them there, macOS 26 and later start
                // from the leading edge.
                if #available(macOS 26, *) {
                    ToolbarSpacer(.flexible)
                }
                if isShowingLivePage {
                    FlatToolbarItem { LiveToolbarActions().atToolbarEdge() }
                } else if actions.isRecording {
                    // Swapping microphones mid-call is a real need. Before a
                    // recording, Home's source menu has the choice.
                    FlatToolbarItem {
                        InputDevicePickerToolbarItem(isBesideChip: (selection ?? .home) != .home).atToolbarEdge()
                    }
                } else if !isShowingIdleHome {
                    // Only before a recording: the language picks the model
                    // the NEXT one uses, and changing it halfway wouldn't
                    // switch models.
                    FlatToolbarItem { RecordingLanguageMenu() }
                    FlatToolbarItem {
                        RecordButton()
                            .accessibilityIdentifier("toolbar.record")
                            .atToolbarEdge()
                    }
                }
            }
        }

    }

    /// Setup has the window to itself, but never hides a recording that a
    /// shortcut or a meeting started.
    private var setupStep: SetupGuide.Step? { actions.isRecording ? nil : setup.step }

    @ViewBuilder
    private var setupOrNavigation: some View {
        if let step = setupStep {
            SetupView(step: step)
                // Like the pages: no line when another app is in front.
                .toolbarBackground(.hidden, for: .windowToolbar)
                .withoutToolbarTitle()
        } else {
            recordingNavigation
        }
    }

    private var navigationWithAlerts: some View {
        setupOrNavigation
        .mainWindowMinimum(showsSidebar: MainWindowSize.showsSidebar(
            columnVisibility, hiddenByUser: sidebarHiddenByUser, isSetup: setupStep != nil))
        .background(ToolbarItemsMeasurer(isRecording: actions.isRecording))
        .environmentObject(multiSelection)
        .environmentObject(toolbarRoom)
        .background(RecordingListKeyMonitor(handler: handleListKey(_:focus:)))
        // A meeting is about what is being said: the live page has the window
        // to itself, and the sidebar comes back after Stop.
        .onChange(of: isShowingLivePage) { _, isLive in
            withAnimation {
                if isLive {
                    sidebarHiddenForLive = columnVisibility != .detailOnly
                    columnVisibility = .detailOnly
                } else if sidebarHiddenForLive {
                    sidebarHiddenForLive = false
                    columnVisibility = .all
                }
            }
        }
        // Leaving a list (or opening a recording from it) drops the bulk
        // selection, as switching folders does in Finder.
        .onChange(of: selection) { _, _ in multiSelection.clear() }
        // Rows checked in a list that is no longer on screen must not be
        // reached by a bulk action (the sidebar's context menu).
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
            Text("You can restore it from the Trash.")
        }
        .task(id: search) {
            if search.trimmingCharacters(in: .whitespaces).isEmpty {
                debouncedSearch = search
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { debouncedSearch = search }
        }
        .alert(
            transcription.lastErrorTitle,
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
            "There was a problem with the recording",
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
                Text("Mila hasn't heard anything for 10 seconds. If people are talking, check the microphone in Settings, under Recording.")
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
                Text("Turn Mila on in System Settings, under Privacy & Security → Microphone. Then quit Mila and open it again.")
            }
        )
        .alert(
            "Mila can't record app audio yet",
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
                Text("Without it Mila can't hear the other people in a call. Turn Mila on in System Settings, under Privacy & Security → Screen & System Audio Recording. If it is already on, remove it from the list and add it again.")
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
            set: { _ in }
        )) { recording in
            SaveRecordingDialog(recording: recording)
        }
        // Pre-update enticement: when Sparkle's scheduled poll finds a newer
        // version, show the custom "What's New" popup instead of Sparkle's
        // stock window (the standard window still runs for an explicit
        // "Check for Updates…"). "Update Now" hands back to Sparkle's install
        // flow; "Later" / dismiss records the version as seen.
        .sheet(item: Binding(
            // After setup, not on top of it.
            get: { setup.step == nil ? updater.availableUpdate : nil },
            set: { newValue in if newValue == nil { updater.dismissUpdate() } }
        )) { update in
            WhatsNewPopup(
                update: update,
                onUpdateNow: { updater.proceedWithUpdate() },
                onLater: { updater.dismissUpdate() }
            )
        }
        // A just-imported `.milashare` opens itself, the way a just-finished
        // recording does — the user double-clicked a file and expects to
        // see it, not to hunt for it in a list sorted by the SENDER's date.
        .onChange(of: shareImporter.lastImport) { _, completion in
            if let completion { selection = .recording(completion.recordingID) }
        }
        .modifier(OpenSavedRecording(selection: $selection))
        .onAppear { columnVisibility = sidebarHiddenByUser ? .detailOnly : .all }
        .onChange(of: columnVisibility) { _, now in
            if !isShowingLivePage, !sidebarHiddenForLive { sidebarHiddenByUser = now == .detailOnly }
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

    /// True while Home shows its own language and microphone menus next to
    /// Record, so the toolbar doesn't repeat them.
    private var isShowingIdleHome: Bool {
        (selection ?? .home) == .home && !actions.isRecording
    }

    /// True while the detail pane is a recordings list that rows can be
    /// checked in: a folder or a category.
    private var isShowingRecordingList: Bool {
        switch selection ?? .home {
        case .category, .defaultFolder, .unfiled, .folder:
            return true
        case .home, .queue, .recording:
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
    private func handleListKey(_ key: RecordingListKey, focus: NSResponder?) -> Bool {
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
        case .up, .down:
            // The sidebar has these keys until a row is checked.
            guard isShowingRecordingList,
                  !(multiSelection.isEmpty && focus is NSTableView) else { return false }
            return multiSelection.move(down: key == .down)
        case .open:
            guard isShowingRecordingList, multiSelection.count == 1, let id = multiSelection.ids.first else { return false }
            selection = .recording(id)
            return true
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
                toasts.moveToTrash(multiSelection.ids, in: store)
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
        toasts.moveToTrash([id], in: store)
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

    private var openRecording: Recording? {
        selectedRecordingID.flatMap { id in store.recordings.first { $0.id == id } }
    }

    /// True iff the detail pane is currently rendering `LiveRecordingView`
    /// — used to suppress alerts/banners that don't make sense when the
    /// live transcript + action-items pane is doing its own UI.
    private var isInLiveAIRecording: Bool {
        (selection ?? .home) == .home
            && actions.isRecording
            && actions.recordingRunsLivePipeline
    }

    /// Whether the home pane should swap to `LiveRecordingView`.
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
    private var shouldShowLivePage: Bool {
        let uiTestForcesLiveView =
            CommandLine.arguments.contains("--ui-test-rtl-live-hebrew")
        if uiTestForcesLiveView { return true }
        // Background mode keeps the user on HomeView during recording.
        // Transcription, diarizer, and Live AI session still run —
        // they're not tied to the LiveRecordingView's lifecycle —
        // so the saved Recording ends up identical. For lower-power
        // Macs (MacBook Air) where the live pane competes with
        // whisper for CPU, this trades off live visibility for
        // throughput.
        if liveAISettings.backgroundMode { return false }
        return actions.isRecording && actions.recordingRunsLivePipeline
    }

    private var isShowingLivePage: Bool { (selection ?? .home) == .home && shouldShowLivePage }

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
            if shouldShowLivePage {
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
                LiveRecordingView()
            } else {
                HomeView(selection: $selection)
            }
        case .queue:
            QueueView(selection: $selection)
        case .category(let cat):
            HistoryListView(category: cat, searchText: $search, search: debouncedSearch, selection: $selection)
        case .defaultFolder:
            DefaultFolderListView(searchText: $search, search: debouncedSearch, selection: $selection)
        case .unfiled:
            UnfiledListView(searchText: $search, search: debouncedSearch, selection: $selection)
        case .folder(let name):
            FolderListView(folderName: name, searchText: $search, search: debouncedSearch, selection: $selection)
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
                PageMessage(title: "This recording is gone", detail: "It may have been deleted.") { }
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Downloading the speech model, \(modelManager.selectedModel()?.displayName ?? "")")
                    .lineLimit(1)
                Spacer()
                Text("\(Int(progress * 100))%").monospacedDigit().foregroundStyle(Theme.muted)
            }
            .font(Theme.text)
            ProgressView(value: progress).progressViewStyle(.linear).tint(Theme.accent)
        }
        .padding(16)
        .frame(maxWidth: 420)
        .floatingCard()
    }
}

private extension View {
    /// Every page has its own heading. The window keeps its title for the
    /// Window menu and VoiceOver.
    @ViewBuilder
    func withoutToolbarTitle() -> some View {
        if #available(macOS 15, *) { toolbar(removing: .title) } else { self }
    }
}

/// Something about the library the user should know, over the page until
/// closed.
private struct FloatingNotice<Actions: View>: View {
    let title: String
    let message: String
    let onClose: () -> Void
    var closeID = ""
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Theme.sectionHeading)
                Text(message)
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) { actions }
                    .buttonStyle(.milaNormal)
                    .padding(.top, 8)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onClose) { MilaIcon.close.view(size: 15) }
                .buttonStyle(.milaIcon)
                .help("Close")
                .accessibilityLabel("Close")
                .accessibilityIdentifier(closeID)
        }
        .padding(.leading, 16)
        .padding([.trailing, .vertical], 8)
        .frame(maxWidth: 420)
        .floatingCard()
        .accessibilityElement(children: .contain)
    }
}

/// Where the open recording is, with a way back to its folder.
private struct Breadcrumb: View {
    let recording: Recording
    let open: (SidebarSelection) -> Void

    @EnvironmentObject private var room: ToolbarRoom
    @EnvironmentObject private var actions: QuickActionsController
    @State private var hovering = false

    private var place: String { recording.isTrashed ? "Trash" : recording.folder ?? "No folder" }

    var body: some View {
        let width = room.breadcrumbWidth(isRecording: actions.isRecording)
        HStack(spacing: 6) {
            Button(place) { open(.place(of: recording)) }
                .buttonStyle(.plain)
                .foregroundStyle(hovering ? Theme.ink : Theme.muted)
                .onHover { hovering = $0 }
                .layoutPriority(1)
            // Less would be "Folder > …". The page starts with the name.
            if width >= 240 {
                MilaIcon.right.view(size: 13).foregroundStyle(Theme.muted)
                Text(recording.title)
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.ink)
                    .truncationMode(.tail)
            }
        }
        .font(Theme.text)
        .lineLimit(1)
        .frame(maxWidth: width, alignment: .leading)
        .padding(.horizontal, 8)
        // Or the name is read as the folder's (`LiveToolbarStatus`).
        .accessibilityElement(children: .contain)
    }
}

/// A toolbar item without the glass capsule macOS 26 and later put around
/// each one; Mila's buttons bring their own shape.
private struct FlatToolbarItem<Content: View>: ToolbarContent {
    var placement: ToolbarItemPlacement = .primaryAction
    @ViewBuilder var content: Content

    var body: some ToolbarContent {
        if #available(macOS 26, *) {
            ToolbarItem(placement: placement) { content }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: placement) { content }
        }
    }
}

private extension View {
    /// Room between the last toolbar button and the window's edge. macOS 26
    /// and later leave 4 points, too tight against the rounded corner.
    @ViewBuilder
    func atToolbarEdge() -> some View {
        if #available(macOS 26, *) { padding(.trailing, 10) } else { self }
    }
}

/// Shows or hides the sidebar. Replaces the system's button, whose glass
/// circle doesn't match Mila's own flat ones.
private struct SidebarToggleItem: ToolbarContent {
    @Binding var visibility: NavigationSplitViewVisibility

    var body: some ToolbarContent {
        if #available(macOS 26, *), !isHidden {
            ToolbarSpacer(.flexible)
        }
        FlatToolbarItem(placement: isHidden ? .navigation : .automatic) { button }
    }

    private var isHidden: Bool { visibility == .detailOnly }

    private var button: some View {
        Button {
            withAnimation { visibility = isHidden ? .all : .detailOnly }
        } label: {
            MilaIcon.sidebar.view()
                .foregroundStyle(Theme.muted)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isHidden ? "Show sidebar" : "Hide sidebar")
        .accessibilityLabel(isHidden ? "Show sidebar" : "Hide sidebar")
    }
}

/// Swaps the microphone during a recording, without opening Settings.
private struct InputDevicePickerToolbarItem: View {
    let isBesideChip: Bool
    @EnvironmentObject private var room: ToolbarRoom
    @EnvironmentObject private var settings: AudioInputSettings
    @ObservedObject private var microphones = InputDeviceList.shared

    var body: some View {
        Menu {
            InputDeviceMenuItems()
        } label: {
            MenuLabel(icon: .mic, text: isBesideChip && room.hasShortMicrophone ? nil : displayName)
        }
        .milaMenu(.milaPlain)
        .fixedSize()
        .help("Microphone used for new recordings and dictation")
        .accessibilityLabel("Microphone, \(displayName)")
        .onAppear { microphones.refresh() }
    }

    /// Short label shown in the closed menu. Picks the pinned device's
    /// name if there is one, else "Auto" so users always see *something*
    /// (an empty-looking toolbar item is easy to miss).
    private var displayName: String {
        guard let uid = settings.preferredUID, !microphones.isUnplugged(uid) else { return "Auto" }
        return microphones.devices?.first { $0.uid == uid }?.name ?? "Saved microphone"
    }
}

/// The microphone choices, shared by the toolbar item and Home's source menu.
/// The owner asks for the devices when it comes up.
struct InputDeviceMenuItems: View {
    @EnvironmentObject private var settings: AudioInputSettings
    @ObservedObject private var microphones = InputDeviceList.shared

    /// Sentinel UID for "follow the system default".
    private static let autoTag = "__auto__"

    var body: some View {
        Picker("Input", selection: binding) {
            Text("Automatic (system default)").tag(Self.autoTag)
            ForEach(microphones.devices ?? [], id: \.uid) { device in
                Text(label(for: device)).tag(device.uid)
            }
            if let pinned = settings.preferredUID, !microphones.isListed(pinned) {
                Text(microphones.isUnplugged(pinned) ? "Saved device (unplugged)" : "Saved microphone").tag(pinned)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
        Divider()
        Button("Refresh device list") { microphones.refresh() }
    }

    private var binding: Binding<String> {
        Binding(
            get: { settings.preferredUID ?? Self.autoTag },
            set: { settings.preferredUID = ($0 == Self.autoTag) ? nil : $0 }
        )
    }

    private func label(for device: AudioDeviceManager.Device) -> String {
        var parts: [String] = [device.name]
        if device.isBuiltIn { parts.append("built-in") }
        if device.isVirtual { parts.append("virtual") }
        return parts.joined(separator: " — ")
    }
}

/// The language choices, shared by the toolbar item and Home's language menu.
struct RecordingLanguagePicker: View {
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings

    var body: some View {
        Picker("Recording language", selection: $languageSettings.current) {
            ForEach(languageSettings.choices) { lang in
                Text("\(lang.displayName)")
                    .tag(lang)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
        MoreLanguagesButton()
    }
}

extension RecordingLanguageSettings {
    var recordingLanguageHelp: String {
        isManaged(.recordingLanguage)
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
        return HStack(spacing: 8) {
            RecordingDot(isLive: !paused, size: 8)
            Text(formatDuration(meters.elapsed))
                .font(Theme.text.monospacedDigit())
                .foregroundStyle(paused ? Theme.muted : Theme.ink)
            ConnectionDropIndicator()
            SilentMicrophoneIndicator()
            RecordingWarningIndicator()
            RecordingPauseButton(compact: true)
            Button("Stop") { Task { await actions.stopRecording() } }
                .buttonStyle(.milaPrimary)
                .help("Stop recording")
        }
        .padding(.leading, 12)
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.line))
    }
}

/// The toolbar recording chip's half of the "can't reach the transcription
/// server" warning (#355): the full banner lives in `LiveRecordingView`,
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
                .foregroundStyle(Theme.red)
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
        // queue state and not trashed. A stop settles the row at once, but the
        // engine's `activeRecordingID` only clears ~100ms later once
        // `whisper_full` unwinds. Without this guard the stopped row lingers as
        // "Transcribing" in that window, so Stop looks unresponsive and the
        // user clicks it repeatedly.
        if let activeID = transcription.activeRecordingID,
           let active = store.recordings.first(where: { $0.id == activeID }),
           !active.isTrashed,
           active.status == .running || active.status == .pending {
            ordered.append(active)
            seen.insert(activeID)
        }
        for id in transcription.pendingIDs {
            if !seen.contains(id),
               let rec = store.recordings.first(where: { $0.id == id }), !rec.isTrashed {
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
        let queue = queue
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Transcribing")
                    .font(Theme.pageTitle)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 18)
                if queue.isEmpty {
                    Text("Nothing is being transcribed.")
                        .font(Theme.text)
                        .foregroundStyle(Theme.muted)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(queue.enumerated()), id: \.element.id) { index, rec in
                            if index > 0 { Theme.line.frame(height: 1) }
                            QueueRow(recording: rec, position: index, selection: $selection)
                                .contentShape(Rectangle())
                                .onTapGesture { selection = .recording(rec.id) }
                        }
                    }
                    .groupedList()
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 28)
            .pageColumn()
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
    @EnvironmentObject private var toasts: ToastCenter

    /// Gate before "Remove" wipes the audio + any transcript — there's no
    /// Trash to restore from (same rationale as the context menu's permanent
    /// delete), so a stray click can't silently discard a recording.
    @State private var confirmingRemove = false

    private var isActive: Bool {
        transcription.activeRecordingID == recording.id
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(recording.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if isActive {
                    HStack(spacing: 10) {
                        ProgressView(value: transcription.progress)
                            .progressViewStyle(.linear)
                            .tint(Theme.accent)
                            .frame(maxWidth: 220)
                        Text("\(Int(transcription.progress * 100))%").monospacedDigit()
                    }
                } else {
                    Text(statusLabel)
                }
            }
            .font(Theme.small)
            .foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)

            // "Later" only while there is a run to stop: a row still being
            // finalized after Stop isn't queued yet.
            if transcription.isQueuedOrActive(recording.id) {
                Button("Later") { transcription.deferTranscription(of: recording.id) }
                    .buttonStyle(.milaNormal)
                    .help("Stop for now and keep the recording. Transcribe it later from its page.")
                    .accessibilityIdentifier("queue.row.later.\(recording.id)")
            }
            Menu {
                Button("Stop and move to Trash") { cancel() }
                    .accessibilityIdentifier("queue.row.stop.\(recording.id)")
                Button("Delete permanently\u{2026}", role: .destructive) { confirmingRemove = true }
                    .accessibilityIdentifier("queue.row.remove.\(recording.id)")
            } label: {
                MilaIcon.more.menuLabel(size: 18)
            }
            .milaMenu(.milaIcon)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text("More"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(minHeight: 62)
        .confirmationDialog("Delete “\(recording.title)” permanently?",
                            isPresented: $confirmingRemove,
                            titleVisibility: .visible) {
            Button("Delete Permanently", role: .destructive) { remove() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Transcription stops and the audio file is permanently deleted. This can't be undone.")
        }
    }

    /// Moving it to the trash is what stops the transcription. Nothing
    /// happens when it finished just before the click.
    private func cancel() {
        guard let status = store.recordings.first(where: { $0.id == recording.id })?.status,
              status == .pending || status == .running else { return }
        toasts.moveToTrash([recording.id], in: store)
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
        switch recording.status {
        case .running: return "Transcribing"
        case .pending: return position == 0 ? "Starting" : "Waiting, \(position) ahead"
        case .completed: return "Done"
        case .failed: return "Failed"
        }
    }
}

private struct AppPickerSheet: View {
    @EnvironmentObject private var actions: QuickActionsController

    @State private var pickedAppID: pid_t? = nil
    @State private var includeMic: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Record app audio").font(Theme.dialogTitle)
            Text("Pick one app, or record everything playing on this Mac.")
                .font(Theme.text)
                .foregroundStyle(Theme.muted)
                .padding(.top, 4)
                .padding(.bottom, 14)
            SettingsRow(title: "App") {
                SettingsMenu(label: "App", value: pickedAppName) {
                    Picker("App", selection: $pickedAppID) {
                        Text("Everything on this Mac").tag(pid_t?(nil))
                        ForEach(actions.availableApps, id: \.processID) { app in
                            Text(app.applicationName).tag(pid_t?(app.processID))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            SettingsSwitchRow(title: "Record my microphone too", isOn: $includeMic)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { actions.isAppPickerShown = false }
                    .buttonStyle(.milaPlain)
                    .keyboardShortcut(.cancelAction)
                Button("Record") {
                    let app = actions.availableApps.first { $0.processID == pickedAppID }
                    Task { await actions.startAppRecording(app: app, includeMic: includeMic) }
                }
                .buttonStyle(.milaPrimary)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 20)
        }
        .milaDialog(width: 420)
    }

    private var pickedAppName: String {
        actions.availableApps.first { $0.processID == pickedAppID }?.applicationName
            ?? "Everything on this Mac"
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
        FloatingNotice(title: "Saved voices are not being recognized",
                       message: message(notice),
                       onClose: { profileStore.acknowledgeDamagedProfilesAnnouncement() },
                       closeID: "main.damagedVoiceProfiles.close") {
            Button("Open Settings") {
                SettingsNavigation.shared.show(.voiceRecognition)
                profileStore.acknowledgeDamagedProfilesAnnouncement()
            }
            .accessibilityIdentifier("main.damagedVoiceProfiles.openSettings")
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([notice.fileURL])
            }
            .accessibilityIdentifier("main.damagedVoiceProfiles.showInFinder")
        }
        .accessibilityIdentifier("main.damagedVoiceProfiles")
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func message(_ notice: SpeakerProfileStore.DamagedProfilesNotice) -> String {
        switch notice {
        case .unreadable(let file):
            return "\(file.lastPathComponent) can't be read, so nobody saved in it will be recognized in new recordings. The file is left untouched. Settings → Speakers has the details."
        case .setAside(let backup):
            return "Your earlier voice profiles couldn't be read, so speakers saved before then are no longer recognized. The unreadable file was kept as a backup: \(backup.lastPathComponent)."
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
            FloatingNotice(title: title(issue), message: message(issue),
                           onClose: { store.dismissLibraryLoadIssue() }) {
                if let backup = issue.backup {
                    Button("Show the backup in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([backup])
                    }
                }
            }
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
                ? (n == 1 ? " It was in the Trash and is back there." : " They were in the Trash and are back there.")
                : " \(trashed) of them were in the Trash and are back there."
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
