import SwiftUI
import AVKit
import AppKit
import TranscriptionCore
import UniformTypeIdentifiers
import MilaKit

struct RecordingDetailView: View {
    let recording: Recording
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var transcription: TranscriptionService
    @EnvironmentObject private var modelManager: ModelManager
    @EnvironmentObject private var llmSettings: LLMSettings
    @EnvironmentObject private var summarizer: RecordingSummarizer
    @EnvironmentObject private var organizer: RecordingOrganizer
    @EnvironmentObject private var liveAI: LiveAISettings
    @EnvironmentObject private var speakerProfileStore: SpeakerProfileStore
    @EnvironmentObject private var voiceRecognition: VoiceRecognitionSettings
    /// Accepting a suggested speaker name routes it through the directory,
    /// exactly as the rename popover does (issue #348).
    @EnvironmentObject private var speakerDirectory: SpeakerDirectory
    @EnvironmentObject private var visualsHub: VisualsHub

    /// Non-nil while the `.milashare` export sheet is up (see
    /// `recordingShareSheet`).
    @State private var shareSelection: SharedSpeakersExportSelection?

    @State private var player: AVPlayer?
    /// Not observed here: it changes 30 times a second, and each change would
    /// draw the whole page again. Only `PlaybackBar` follows it. Not private,
    /// so a test can move it without playing anything.
    @State var clock = PlaybackClock()
    /// The line being played, and whether playback is somewhere between the
    /// start and the end. Both change only when the answer does.
    @State private var activeLineID: TranscriptSegment.ID?
    @State private var isUnderway = false
    @State private var isAudioMissing = false
    @State var reading = TranscriptReading()
    @State private var timeObserver: Any?
    /// Persisted so a chosen speed carries across recordings and app launches
    /// (the menu in `playbackBar`). Stored as a plain `Double`; the menu reads
    /// it back through `PlaybackSpeed.nearest(to:)`, which snaps anything that
    /// isn't a supported rate.
    @AppStorage("detail.playback.speed") private var playbackSpeed: Double = 1.0
    /// Whether the transcript auto-scrolls to keep the highlighted segment in
    /// view. Deliberately NOT persisted: ContentView applies `.id(rec.id)`, so
    /// every recording opens following, and a manual scroll only disengages it
    /// for that visit.
    @State private var isFollowing = true
    /// Reference type on purpose. The scroll probe and the active-row preference
    /// both write here on every scrolled frame; holding this in `@State` would
    /// re-lay out the whole transcript each time.
    @State private var follow = FollowCoordinator()
    /// Not private, so a test can start with the title editor open.
    @State var isEditingTitle = false
    @State var titleDraft = ""
    /// The title when the editor opened. A suggested title can arrive while
    /// it is open.
    @State var titleBeforeEdit = ""
    /// Set when the user picks a merge target in the speaker popover; drives
    /// the confirmation alert, which is what actually performs the merge.
    @State private var pendingMerge: PendingSpeakerMerge?
    /// Transcript lines picked with click / shift-click / command-click, the
    /// targets of "Delete lines" and ⌘⌫ (#357).
    @State private var selection = TranscriptSelection()
    /// A trim the user asked for and has not yet confirmed. Like a merge,
    /// it is destructive and has no undo, so it is always confirmed.
    @State private var pendingTrim: PendingTranscriptEdit?

    /// The tab the user picked. Until then `shownTab` decides.
    @State private var pickedTab: Tab?
    @State private var justCopied = false

    @FocusState private var titleFieldFocused: Bool

    enum Tab: Hashable { case notes, visuals, transcript }

    /// A recording opens on its notes. One without a usable transcript opens
    /// on the transcript, where the page says what happened and what to do.
    static func openingTab(hasNotes: Bool, isAIConnected: Bool, needsAttention: Bool) -> Tab {
        if hasNotes { return .notes }
        return isAIConnected && !needsAttention ? .notes : .transcript
    }

    private var hasNotes: Bool {
        hasOverviewToCopy || summarizer.isSummarizing(recording.id)
    }

    private var tabs: [(value: Tab, title: String)] {
        let slides = recording.visuals?.latest?.slides.count ?? 0
        guard hasNotes || llmSettings.isConfigured || slides > 0 else { return [(.transcript, "Transcript")] }
        var tabs: [(value: Tab, title: String)] = [(.notes, "Notes")]
        if slides > 0 {
            tabs.append((.visuals, "Visuals \(slides)"))
        } else if visualsHub.canDraw {
            tabs.append((.visuals, "Visuals"))
        }
        return tabs + [(.transcript, "Transcript")]
    }

    private var shownTab: Tab {
        if let pickedTab, tabs.contains(where: { $0.value == pickedTab }) { return pickedTab }
        return Self.openingTab(
            hasNotes: hasNotes,
            isAIConnected: llmSettings.isConfigured,
            needsAttention: recording.isTranscriptionDeferred
                || recording.visibleTranscriptionFailureReason != nil)
    }

    private var isRTL: Bool { reading.facts(about: recording).isRTL }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !recording.actionableSpeakerNameSuggestions.isEmpty {
                nameSuggestions.pageColumn().padding(.bottom, 14)
            }
            // The content scrolls inside the space that is left. Sized to its
            // own height, a long transcript pushed the page past the title bar.
            Group {
                switch shownTab {
                case .notes: notes
                case .visuals: PastVisuals(recording: recording)
                case .transcript: transcriptArea
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            playbackBar
        }
        // ContentView applies .id(rec.id) at the call site, so navigating
        // between recordings rebuilds this view and `onAppear` configures
        // the player for the new one.
        .onAppear { configurePlayer() }
        .onReceive(clock.$time) { follow($0) }
        .onChange(of: recording.segments) { follow(clock.time) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            checkAudioFile()
        }
        // It comes back with its drive, or once a cloud folder has it again.
        .task(id: isAudioMissing) {
            while isAudioMissing, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let path = store.audioURL(for: recording).path
                if await Task.detached(operation: { FileManager.default.fileExists(atPath: path) }).value { checkAudioFile() }
            }
        }
        .onDisappear {
            // The page can change by itself while a title is being typed,
            // and then the field never loses focus.
            commitTitle()
            teardownPlayer()
        }
        // Closing the main window only hides it (the menu-bar design), so
        // `onDisappear` does not run and playback would carry on with no
        // window and no pause control. Pause, don't tear down: reopening
        // shows the same position. A paused player also stops the 30 Hz
        // time observer, which fires only while time advances.
        .onReceive(NotificationCenter.default.publisher(for: MenuBarWindowController.didHideMainWindow)) { _ in
            player?.pause()
        }
        // A `.milashare` import that replaces THIS recording keeps its id —
        // so nothing above rebuilds — but swaps the audio file and deletes
        // the old one. Re-point the player or it keeps playing a file that
        // is gone. Compressing a recording changes only the extension: the
        // audio is the same, and it may be playing, so that carries on.
        .onChange(of: recording.audioFileName) { old, new in
            if (old as NSString).deletingPathExtension == (new as NSString).deletingPathExtension {
                continuePlayingFromNewFile()
            } else {
                configurePlayer()
            }
        }
        // "End Conversation Here" swaps in a shorter audio file under the SAME
        // name, and the player still holds the old one open. The store bumps
        // an explicit per-recording revision for exactly that swap — not
        // `duration`, which a transcription pass also changes — so re-point
        // the player at the trimmed file only then.
        .onChange(of: store.audioRevisions[recording.id] ?? 0) { _, _ in
            configurePlayer()
            clock.time = 0
        }
        // Drop selected ids that no longer name a line: after a delete
        // (count changes) or a re-transcription (new ids; status settles).
        .onChange(of: recording.segments.count) { _, _ in pruneSelection() }
        .onChange(of: recording.status) { _, _ in pruneSelection() }
        // Selected lines own the Delete key: ContentView must not take it to
        // move the whole recording to the trash.
        .preference(key: TranscriptLinesSelectedKey.self, value: !selection.isEmpty)
        .recordingShareSheet(selection: $shareSelection, recording: recording, store: store)
        .onChange(of: playbackSpeed) { _, newValue in
            let rate = Float(PlaybackSpeed.nearest(to: newValue).rawValue)
            player?.defaultRate = rate
            // Only touch `rate` while playback is actually running: assigning a
            // non-zero rate to a paused player STARTS it, so without this guard
            // picking a speed from the menu would begin playing on its own.
            if player?.timeControlStatus == .playing {
                player?.rate = rate
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            titleEditor
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { details }
                VStack(alignment: .leading, spacing: 6) { details }
            }
            .font(Theme.text)
            .foregroundStyle(Theme.muted)
            .padding(.top, 6)
            HStack(spacing: 8) {
                MilaTabs(tabs: tabs, selection: Binding(get: { shownTab }, set: { pickedTab = $0 }))
                Spacer(minLength: 12)
                copyTranscriptButton
                moreMenu
            }
            .padding(.top, 20)
            .padding(.bottom, 16)
        }
        .padding(.top, 8)
        .pageColumn()
    }

    @ViewBuilder
    private var details: some View {
        Text(recording.dayAndTime)
        Text(LengthText.length(recording.duration))
            .help(formatDuration(recording.duration))
        if let people = recording.peopleSummary {
            Text(people).lineLimit(1)
        }
        RecordingFolderMenu(recordingID: recording.id, currentFolder: recording.folder)
        if let sharedBy = recording.sharedBy {
            Text("Shared by \(sharedBy)")
                .lineLimit(1)
                .help(recording.sharedAt.map {
                    "Shared \($0.formatted(date: .abbreviated, time: .shortened))"
                } ?? "Shared recording")
                .accessibilityIdentifier("detail.sharedBy")
        }
        if organizer.isNaming(recording) {
            Text("Naming…")
                .lineLimit(1)
                .accessibilityIdentifier("detail.naming")
        }
    }

    private var nameSuggestions: some View {
        SpeakerNameSuggestionsCard(
            suggestions: recording.actionableSpeakerNameSuggestions,
            speakerNames: recording.speakerNames,
            language: recording.transcriptLanguage,
            onAccept: { suggestion in
                // The normal rename path: directory first (canonical
                // spelling, future pick-lists), then `setSpeakerName`.
                _ = store.acceptSpeakerNameSuggestion(forSpeaker: suggestion.speaker,
                                                      recordingID: recording.id,
                                                      canonicalName: { speakerDirectory.add($0) })
            },
            onDismiss: { suggestion in
                store.dismissSpeakerNameSuggestion(forSpeaker: suggestion.speaker,
                                                   recordingID: recording.id)
            }
        )
    }

    private var copyTranscriptButton: some View {
        Button {
            copyTranscript()
            justCopied = true
            AccessibilityNotification.Announcement("Copied").post()
        } label: {
            HStack(spacing: 7) {
                (justCopied ? MilaIcon.check : .copy).view(size: 16)
                Text(justCopied ? "Copied" : "Copy transcript")
            }
            .frame(minWidth: 128)
        }
        .buttonStyle(.milaNormal)
        .disabled(recording.fullText.isEmpty || transcription.hasUnfinishedTranscript(recording))
        .task(id: justCopied) {
            guard justCopied else { return }
            try? await Task.sleep(for: .seconds(2))
            justCopied = false
        }
        .accessibilityIdentifier("detail.copyTranscript")
    }

    /// Why some entries of a menu are gray.
    @ViewBuilder
    private var whyMenuWaits: some View {
        if isTranscriptionBusy {
            Text("Some of this waits for the transcript")
        }
    }

    private var moreMenu: some View {
        let hasAudio = store.hasAudioFile(recording)
        return Menu {
            whyMenuWaits
            if hasNotes || llmSettings.isConfigured {
                Button("Copy summary and action items") { copyOverview() }
                    .disabled(!hasOverviewToCopy)
                if canRegenerateSummary {
                    Button(summarizer.isSummarizing(recording.id) ? "Writing the summary\u{2026}"
                           : hasSummary ? "Write the summary again" : "Write the summary") {
                        summarizer.regenerate(recording)
                    }
                        .disabled(isTranscriptionBusy || summarizer.isSummarizing(recording.id))
                }
                Divider()
            }
            Button("Share with another Mila user\u{2026}") { shareForMila() }
                .disabled(!RecordingShareExporter.canExport(recording) || !hasAudio)
            ShareLink(item: store.audioURL(for: recording)) { Text("Share audio\u{2026}") }
                .disabled(!hasAudio)
            Button("Save subtitles\u{2026}") { exportSRT() }
                .disabled(recording.segments.isEmpty || transcription.hasUnfinishedTranscript(recording))
            Divider()
            Button("Re-process") { reprocess() }
                .disabled(isTranscriptionBusy || !hasAudio)
            reprocessInMenu
            if !hasAudio { Text("The audio file is missing.") }
        } label: {
            MilaIcon.more.menuLabel(size: 18)
        }
        .milaMenu(.milaIcon)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel(Text("More"))
        .accessibilityIdentifier("detail.more.menu")
    }

    private var reprocessInMenu: some View {
        Menu("Re-process in") {
            ForEach(languageSettings.choices(otherThan: recording.language)) { language in
                Button(language.displayName) { reprocess(in: language) }
            }
            Divider()
            MoreLanguagesButton()
        }
        .disabled(isTranscriptionBusy || !store.hasAudioFile(recording))
    }

    private func reprocess(in language: RecordingLanguage? = nil) {
        transcription.reprocess(recording.id, in: language, withAI: llmSettings.isConfigured)
    }

    // MARK: - Notes

    /// What the AI couldn't do for this recording, said once and quietly.
    private var aiProblem: (text: String, retry: () -> Void)? {
        guard llmSettings.isConfigured, !summarizer.isSummarizing(recording.id) else { return nil }
        if let why = summarizer.failures[recording.id] {
            return ("Mila couldn't write the summary. \(why)", { summarizer.regenerate(recording) })
        }
        let id = recording.id
        if let why = organizer.failures[id] {
            return ("Mila couldn't name and file this recording. \(why)", { organizer.retry(id) })
        }
        if recording.pendingOrganizing?.isGivenUp == true {
            return ("Mila couldn't name and file this recording.", { organizer.retry(id) })
        }
        return nil
    }

    /// The notes are of the earlier transcript while a new one is made, so
    /// the page says what is going on and has the button to stop it.
    @ViewBuilder
    private var runningNote: some View {
        let queued = transcription.pendingIDs.contains(recording.id)
        if queued {
            waitingNote
        } else if transcription.stoppingRecordingID == recording.id {
            NoteCard(text: "Stopping\u{2026}") { ProgressView().controlSize(.small) }
        } else if transcription.activeRecordingID == recording.id {
            NoteCard(text: "Writing the transcript") {
                Text("\(Int(transcription.progress * 100))%")
                    .font(Theme.text.monospacedDigit())
                    .foregroundStyle(Theme.muted)
                stopTranscribingButton
            }
            .accessibilityIdentifier("detail.notes.transcribing")
        } else if isPreparingTranscript {
            NoteCard(text: "Getting the transcript ready") { ProgressView().controlSize(.small) }
        }
    }

    private var waitingNote: some View {
        NoteCard(text: recording.hasTranscript ? "Waiting to be transcribed again." : "Waiting to be transcribed.") {
            stopTranscribingButton
        }
    }

    private var notes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                runningNote
                if let aiProblem {
                    NoteCard(text: aiProblem.text) {
                        Button("Try again", action: aiProblem.retry)
                            .buttonStyle(.milaNormal)
                            .accessibilityIdentifier("detail.ai.retry")
                    }
                }
                if hasNotes {
                    AIOverviewSection(
                        summary: recording.summary,
                        items: recording.actionItems ?? [],
                        recordingLanguage: recording.language,
                        onRegenerateSummary: canRegenerateSummary ? { summarizer.regenerate(recording) } : nil,
                        isSummarizing: summarizer.isSummarizing(recording.id),
                        summaryLanguage: recording.summaryLanguageOverride,
                        shownSummaryLanguage: shownSummaryLanguage,
                        globalOutputLanguage: liveAI.outputLanguage,
                        languages: summaryLanguages,
                        onSetSummaryLanguage: canRegenerateSummary
                            ? { summarizer.setSummaryLanguage($0, for: recording.id) }
                            : nil,
                        isTranscribing: isTranscriptionBusy,
                        onToggleItem: { item in
                            store.setActionItem(item.id, done: item.isDone != true, recordingID: recording.id)
                        }
                    )
                } else if summarizer.failures[recording.id] != nil, llmSettings.isConfigured {
                    EmptyView() // The note above says it, with its own button.
                } else if isTranscriptionBusy || transcription.isAwaitingSpeakerFinalization(recording.id) {
                    WritingLabel(text: "The summary is written when the transcript is ready")
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("No summary yet.")
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.muted)
                        if canRegenerateSummary {
                            Button("Write the summary") { summarizer.regenerate(recording) }
                                .buttonStyle(.milaNormal)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                AfterMeetingList(recording: recording)
            }
            .padding(.top, 2)
            .padding(.bottom, 28)
            .pageColumn()
        }
    }

    /// The user's languages, with the one that is ticked and the one asked for.
    private var summaryLanguages: [RecordingLanguage] {
        let languages = languageSettings.choices(with: recording.summaryLanguageOverride)
        guard let shown = shownSummaryLanguage.language, !languages.contains(shown) else { return languages }
        return languages + [shown]
    }

    /// The language to tick. While a summary is being written, the one it
    /// will be in.
    private var shownSummaryLanguage: SummaryLanguageChoice {
        summarizer.isSummarizing(recording.id)
            ? SummaryLanguageChoice(recording.summaryLanguageOverride)
            : reading.summaryLanguage(of: recording, global: liveAI.outputLanguage)
    }

    /// Click-to-edit title. Pressing Return, a click anywhere else or losing
    /// focus commits the new title via `store.rename`. Escape reverts without
    /// saving. The display state intentionally does not look like a TextField
    /// until the user clicks it — we don't want a 20pt input bar dominating the
    /// header.
    private var titleEditor: some View {
        Group {
            if isEditingTitle {
                TextField("Title", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .focused($titleFieldFocused)
                    .onSubmit { commitTitle() }
                    .onExitCommand { cancelTitleEdit() }
                    .onChange(of: titleFieldFocused) { _, focused in
                        if !focused { commitTitle() }
                    }
                    // A click on something that takes no focus leaves the field
                    // focused, so `titleFieldFocused` alone misses it.
                    .background { ClickOutside(action: commitTitle) }
                    .accessibilityIdentifier("detail.title.field")
            } else {
                Text(recording.title.directed(in: isTitleRTL))
                    .lineLimit(2)
                    .contentShape(Rectangle())
                    .onTapGesture { beginTitleEdit() }
                    .help("Click to rename")
                    .accessibilityAddTraits([.isHeader, .isButton])
                    .accessibilityLabel(Text(recording.title))
                    // A tap gesture is not a press for VoiceOver.
                    .accessibilityAction { beginTitleEdit() }
                    .accessibilityIdentifier("detail.title.label")
            }
        }
        .font(.system(size: 28, weight: .semibold))
        .foregroundStyle(Theme.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.layoutDirection, isTitleRTL ? .rightToLeft : .leftToRight)
    }

    /// By its own words: an English title of a Hebrew recording is English.
    private var isTitleRTL: Bool { recording.title.readsRightToLeft(in: isRTL) }

    private func beginTitleEdit() {
        titleDraft = recording.title
        titleBeforeEdit = recording.title
        isEditingTitle = true
        // Defer focus to next runloop tick so the TextField is actually in
        // the view hierarchy before we ask it to grab keyboard focus.
        DispatchQueue.main.async { titleFieldFocused = true }
    }

    private func commitTitle() {
        guard isEditingTitle else { return }
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Not typed into: leave the title alone, it may have changed since.
        if !trimmed.isEmpty, titleDraft != titleBeforeEdit, trimmed != recording.title {
            store.rename(recording, to: trimmed)
        }
        isEditingTitle = false
    }

    private func cancelTitleEdit() {
        isEditingTitle = false
        titleDraft = recording.title
    }

    /// Produce a `.milashare` for a colleague — the voice-profile opt-in
    /// sheet first when there is something to offer, else the save panel.
    private func shareForMila() {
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

    /// Save the SRT file to a user-chosen location. Defaulting the filename
    /// to the recording title makes the common case (drag video in → save
    /// `MyVideo.srt` next to `MyVideo.mp4`) one click.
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

    /// Whether the user can ask for a fresh summary right now. Gates the
    /// "Regenerate summary" entries so
    /// it never shows up for recordings without an LLM CLI configured
    /// or without anything to summarise. Mirrors `RecordingSummarizer`'s
    /// own predicate but adds the "force-allowed even if a summary
    /// exists" piece — that's the whole point of the affordance.
    private var canRegenerateSummary: Bool {
        guard llmSettings.isConfigured else { return false }
        return !recording.fullText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }

    /// The page was opened by a Stop that is still working on the transcript.
    private var isPreparingTranscript: Bool {
        transcription.preparingTranscriptIDs.contains(recording.id)
    }

    /// Queued for or inside a transcription pass, or about to be. One
    /// predicate for the page's menu and the AI overview's
    /// regenerate / summary-language entries, so the two cannot disagree
    /// about whether the transcript is about to change under a summary call.
    private var isTranscriptionBusy: Bool {
        transcription.isBusy(recording.id)
    }

    /// Human-readable name of the whisper model that will run for the
    /// recording's CURRENT language. Prefers `recording.modelName` once
    /// transcription has started writing it back to the store (that's
    /// what the engine actually used), otherwise falls back to the
    /// model selected for the recording's language.
    private var activeTranscriptionModelName: String {
        if let name = recording.modelName, !name.isEmpty { return name }
        if let model = modelManager.model(for: recording.language) {
            return model.displayName
        }
        return modelManager.selectedModel()?.displayName ?? ""
    }

    /// What the transcript area shows while a recording has no segments.
    /// `nil` means no placeholder — the active-transcription progress view
    /// owns that state.
    enum EmptyTranscriptPlaceholder: Equatable {
        /// Queued behind the active transcription — the Transcribe menu is
        /// disabled (`isTranscriptionBusy`), so pointing the user
        /// at it would be a dead end.
        case waitingInQueue
        /// Just stopped: the transcript is still being put together, and
        /// Transcribe is disabled.
        case preparing
        /// Idle: invite the user to start a transcription themselves.
        case clickTranscribe
        /// Idle because the user stopped the transcription to run it later
        /// (`Recording.transcriptionDeferredAt`). Same Transcribe invitation,
        /// but it has to say "stopped": the row is stored as `.failed`, and
        /// "No transcript yet" would leave the user wondering what happened.
        case stopped
        /// Idle because the last pass FAILED, with the reason it failed
        /// (`Recording.visibleTranscriptionFailureReason`, #376) — a server
        /// refusal, a missing model, unusable audio. With the Transcribe
        /// invitation when a retry could work, so the user can try again
        /// once they've fixed the cause — but not for a reason that
        /// describes the audio itself (`Recording.failureCanBeRetried`):
        /// that retry fails the same way, a dead end.
        case failed(reason: String, canRetry: Bool)
    }

    /// Decision for the empty-segments placeholder, split out as a pure
    /// function so RecordingDetailPlaceholderTests can pin the queued
    /// case without building the view.
    static func emptyTranscriptPlaceholder(isActive: Bool,
                                           isQueued: Bool,
                                           isPreparing: Bool = false,
                                           isDeferred: Bool = false,
                                           failureReason: String? = nil) -> EmptyTranscriptPlaceholder? {
        if isActive { return nil }
        if isQueued { return .waitingInQueue }
        if isPreparing { return .preparing }
        if isDeferred { return .stopped }
        if let failureReason {
            return .failed(reason: failureReason,
                           canRetry: Recording.failureCanBeRetried(failureReason))
        }
        return .clickTranscribe
    }

    /// "Stop Transcribing" — take the run off the CPU now, keep the recording,
    /// transcribe it later. Shown only while there is a run to stop (active or
    /// queued); the service decides the rest.
    private var stopTranscribingButton: some View {
        Button("Stop") {
            transcription.deferTranscription(of: recording.id)
        }
        .buttonStyle(.milaNormal)
        .help("Stop for now and keep the recording. You can transcribe it later.")
        .accessibilityIdentifier("recording.stopTranscribing")
    }

    /// Says the transcript is knowingly incomplete — some of the recording
    /// could not be transcribed because the transcription server was
    /// unreachable (or refused it) during the recording and again when it was
    /// saved — and offers to transcribe just those parts now (#355).
    private var missingPartsNote: some View {
        // `untranscribedSeconds` sums only valid spans, so it is finite; the
        // clamp keeps `Int(_:)` safe whatever a hand-edited store holds.
        func clampedSeconds(_ value: Double) -> Int {
            value.isFinite ? Int(min(max(0, value), 24 * 60 * 60).rounded(.up)) : 0
        }
        let retryable = clampedSeconds(recording.retryableUntranscribedSeconds)
        let unreadable = clampedSeconds(recording.untranscribedSeconds - recording.retryableUntranscribedSeconds)
        let isRetrying = transcription.spanRetryIDs.contains(recording.id)
        var message = ""
        if retryable > 0 {
            message = "\(LengthText.length(Double(retryable))) of this recording isn't in the transcript. The transcription server couldn't be reached or refused it."
        }
        if unreadable > 0 {
            if !message.isEmpty { message += " " }
            message += "\(LengthText.length(Double(unreadable))) of audio couldn't be read back, so it can't be transcribed."
        }
        return NoteCard(text: message) {
            if isRetrying {
                ProgressView().controlSize(.small)
            } else if retryable > 0 {
                Button("Try again") {
                    let id = recording.id
                    Task { await transcription.retryUntranscribedSpans(of: id) }
                }
                .buttonStyle(.milaNormal)
                .disabled(isPreparingTranscript)
                .help("Transcribe just the missing parts of the audio and add them to the transcript in place.")
                .accessibilityIdentifier("recording.retryMissingParts")
            }
        }
        .accessibilityIdentifier("recording.untranscribedNote")
    }

    private var transcribeButton: some View {
        Button("Transcribe") { reprocess() }
            .buttonStyle(.milaNormal)
            .disabled(isTranscriptionBusy)
            .accessibilityIdentifier("recording.transcribe")
    }

    /// What the page says above a transcript that is about to change or isn't
    /// the finished one.
    @ViewBuilder
    private var transcriptNote: some View {
        if transcription.pendingIDs.contains(recording.id) {
            waitingNote
        } else if recording.isTranscriptionDeferred {
            NoteCard(text: "You stopped the transcription. This is what was written during the recording.") {
                transcribeButton
            }
            .accessibilityIdentifier("recording.transcriptionStopped")
        } else if let reason = recording.visibleTranscriptionFailureReason {
            NoteCard(text: "Transcription failed: \(reason)") {
                if Recording.failureCanBeRetried(reason) { transcribeButton }
            }
            .accessibilityIdentifier("recording.transcriptionFailed")
        } else if recording.untranscribedSpans?.isEmpty == false {
            missingPartsNote
        }
    }

    @ViewBuilder
    private var transcriptArea: some View {
        // Queued wins over "Stopping…" and over the progress view: a row
        // re-queued with Transcribe while its previous run is still unwinding
        // (`TranscriptionService.enqueue`) is waiting for its NEW run, and
        // that is the run the Stop button here addresses.
        let queuedAgain = transcription.pendingIDs.contains(recording.id)
        if transcription.stoppingRecordingID == recording.id, !queuedAgain {
            // Stop was clicked; the run is unwinding (possibly waiting out a
            // model load nothing can interrupt). No percentage, no second Stop.
            PageMessage(title: "Stopping\u{2026}") { ProgressView().controlSize(.small) }
        } else if transcription.activeRecordingID == recording.id, !queuedAgain {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Writing the transcript")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    Text("\(Int(transcription.progress * 100))%")
                        .font(Theme.text.monospacedDigit())
                        .foregroundStyle(Theme.muted)
                }
                ProgressView(value: transcription.progress)
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
                    .padding(.vertical, 8)
                // The model for THIS recording's language, not the default one.
                Text("Using \(activeTranscriptionModelName)")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                stopTranscribingButton.padding(.top, 14)
            }
            .frame(maxWidth: 420, maxHeight: .infinity, alignment: .topLeading)
            .pageColumn()
        } else if recording.segments.isEmpty || transcription.hasUnfinishedTranscript(recording) {
            // Unfinished: hidden, as in the naming sheet, so nothing is
            // changed here only to be overwritten.
            let placeholder = Self.emptyTranscriptPlaceholder(
                isActive: transcription.activeRecordingID == recording.id && !queuedAgain,
                isQueued: queuedAgain,
                isPreparing: isPreparingTranscript,
                isDeferred: recording.isTranscriptionDeferred,
                failureReason: recording.visibleTranscriptionFailureReason
            )
            switch placeholder {
            case .failed(let reason, let canRetry):
                PageMessage(title: "Transcription failed", detail: reason) {
                    if canRetry { transcribeButton }
                }
                .accessibilityIdentifier("recording.transcriptionFailed")
            case .waitingInQueue:
                PageMessage(title: "Waiting in line",
                            detail: "The transcript starts when the recording ahead of it is done.") {
                    stopTranscribingButton
                }
            case .preparing:
                PageMessage(title: "Getting the transcript ready",
                            detail: "It will appear here when it's done.") { }
            case .stopped:
                PageMessage(title: "Not transcribed",
                            detail: "You stopped the transcription. The recording is saved.") {
                    transcribeButton
                }
            case .clickTranscribe, nil:
                PageMessage(title: "No transcript yet") { transcribeButton }
            }
        } else {
            VStack(spacing: 0) {
                transcriptNote.pageColumn().padding(.bottom, 10)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            // Show the speaker column whenever ANY segment has a
                            // speaker label — that's how the user knows
                            // diarization actually ran for this recording.
                            // Dictation segments have nil speakers, so they
                            // naturally hide the column; a meeting where
                            // pyannote found only 1 speaker still shows
                            // "Speaker A" so the user gets feedback that the
                            // detection ran (vs. silently failing to detect).
                            let facts = reading.facts(about: recording)
                            let hasSpeakers = !facts.speakers.isEmpty
                            // Only color speaker labels once there's more than
                            // one distinct speaker to tell apart — a single-
                            // speaker recording keeps the plain tint color.
                            let hasMultipleSpeakers = facts.speakers.count > 1
                            let isPreparing = isPreparingTranscript
                            // One active id per render drives BOTH the highlight and
                            // the scroll target, so they can never disagree.
                            let activeID = activeLineID
                            // Hoisted for the same reason: the row menus below
                            // are built on every render, so each one may only
                            // do O(1) work.
                            let rowMenu = RowMenuContext(
                                canTrim: canEditTranscript,
                                canSplit: canSplit,
                                firstID: recording.segments.first?.id,
                                lastID: recording.segments.last?.id,
                                lineCount: recording.segments.count,
                                selectionCount: selection.ids.count)
                            ForEach(recording.segments) { seg in
                                SegmentRow(segment: seg,
                                           isActive: seg.id == activeID,
                                           isSelected: selection.contains(seg.id),
                                           showSpeaker: hasSpeakers,
                                           useSpeakerColor: hasMultipleSpeakers,
                                           language: recording.transcriptLanguage,
                                           isRTL: facts.isRTL,
                                           speakerNames: recording.speakerNames,
                                           allSpeakers: facts.speakers,
                                           onTap: { rowClicked(seg) },
                                           onAssignName: { raw, name in
                                               store.setSpeakerName(name, forSpeaker: raw,
                                                                    recordingID: recording.id)
                                           },
                                           // Only when the speaker has another
                                           // line to keep — see `TranscriptReading`.
                                           // None of these three while a pass that
                                           // would undo them is still running.
                                           onSplit: !isPreparing && (seg.speaker.map { facts.lineCounts[$0] ?? 0 } ?? 0) > 1
                                               ? {
                                                   store.splitSegmentSpeaker(segmentID: seg.id,
                                                                             recordingID: recording.id)
                                               }
                                               : nil,
                                           onMoveLine: isPreparing ? nil : { target in
                                               store.reassignSegmentSpeaker(segmentID: seg.id,
                                                                            toSpeaker: target,
                                                                            recordingID: recording.id)
                                           },
                                           onRequestMerge: isPreparing ? nil : { source, target in
                                               pendingMerge = PendingSpeakerMerge(
                                                   source: source,
                                                   target: target,
                                                   sourceName: source.displaySpeakerName(
                                                       names: recording.speakerNames,
                                                       language: recording.transcriptLanguage),
                                                   targetName: target.displaySpeakerName(
                                                       names: recording.speakerNames,
                                                       language: recording.transcriptLanguage))
                                           })
                                .background {
                                    // Only the ACTIVE row publishes its frame: one
                                    // GeometryReader for the whole transcript rather
                                    // than one per segment. Used to decide whether a
                                    // manual scroll ended with the highlight back on
                                    // screen. A row the LazyVStack has unloaded
                                    // publishes nothing -- correctly "not visible".
                                    if seg.id == activeID {
                                        GeometryReader { geo in
                                            Color.clear.preference(
                                                key: ActiveRowFrameKey.self,
                                                value: geo.frame(in: .named(Self.transcriptSpace)))
                                        }
                                    }
                                }
                                // Per-line menu (#357). Takes over from the
                                // transcript-wide menu below when the click
                                // lands on a line, so it repeats that menu's
                                // entries too.
                                .contextMenu {
                                    segmentContextMenu(for: seg.id, context: rowMenu)
                                }
                            }
                        }
                        // The rows' own padding, taken back so that the text
                        // lines up with the title.
                        .padding(.horizontal, -10)
                        .padding(.bottom, 24)
                        .pageColumn()
                        .background {
                            // Must live INSIDE the ScrollView: the probe locates its
                            // NSScrollView via `enclosingScrollView`, which only
                            // resolves from a descendant of the clip view.
                            ScrollActivityProbe(onUserScroll: userDidScroll,
                                                onScrollEnded: userScrollEnded,
                                                onSynthesizedScroll: synthesizedScroll,
                                                follow: follow)
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                        }
                        // RTL from the actual transcript text, not just the
                        // language field: a recording made on "auto"/English
                        // while the speaker talked Hebrew still has `language`
                        // != "he", which left Hebrew transcripts LEFT-aligned.
                        // SegmentRow uses `.leading`, so layoutDirection mirrors
                        // it to the right exactly once. `transcriptLanguage`,
                        // not `language`: while a re-run in the other language
                        // is in flight the text is still the earlier one (#330).
                        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                    }
                    .contextMenu { transcriptMenuItems }
                    .coordinateSpace(name: Self.transcriptSpace)
                    .onPreferenceChange(ActiveRowFrameKey.self) { rect in
                        // Written to the coordinator, not @State: this fires on
                        // every scrolled frame and a @State write would re-lay out
                        // the transcript each time.
                        follow.activeRowFrame = rect
                    }
                    .onChange(of: activeLineID) { _, id in
                        guard isFollowing, let id else { return }
                        scrollToActive(proxy, id: id)
                    }
                    .overlay(alignment: .bottom) { followPill(proxy) }
                    .animation(.easeOut(duration: 0.2), value: isFollowing)
                    .background {
                        // ⌘⌫ deletes the selected lines (after confirming).
                        // Disabled unless there is a selection — and while the
                        // title is being edited — so it never swallows ⌘⌫
                        // ("delete to start of line") meant for a text field.
                        Button("Delete Selected Lines") { requestDelete(selection.ids) }
                            .keyboardShortcut(.delete, modifiers: .command)
                            .disabled(selection.isEmpty || !canEditTranscript || isEditingTitle)
                            .opacity(0)
                            .frame(width: 0, height: 0)
                            .accessibilityHidden(true)
                    }
                    .alert(pendingTrim?.title ?? "",
                           isPresented: Binding(get: { pendingTrim != nil },
                                                set: { if !$0 { pendingTrim = nil } }),
                           presenting: pendingTrim) { edit in
                        Button(edit.confirmLabel, role: .destructive) {
                            pendingTrim = nil
                            perform(edit)
                        }
                        Button("Cancel", role: .cancel) { pendingTrim = nil }
                    } message: { edit in
                        Text(trimConfirmationMessage(for: edit))
                    }
                }
            }
            // Presented HERE, not inside the speaker popover: the tap that
            // asks for a merge also dismisses that popover, and an alert
            // attached to a disappearing view is how the previous attempt at
            // this action ended up doing nothing. Merging is destructive and
            // has no undo, so it is always confirmed.
            .alert("Merge speakers?",
                   isPresented: Binding(get: { pendingMerge != nil },
                                        set: { if !$0 { pendingMerge = nil } }),
                   presenting: pendingMerge) { merge in
                Button("Merge", role: .destructive) {
                    store.mergeSpeakers(from: merge.source, into: merge.target,
                                        recordingID: recording.id)
                    pendingMerge = nil
                }
                Button("Cancel", role: .cancel) { pendingMerge = nil }
            } message: { merge in
                Text("Every line from \(merge.sourceName) becomes \(merge.targetName). This can't be undone.")
            }
        }
    }

    /// A merge the user asked for and has not yet confirmed.
    struct PendingSpeakerMerge: Identifiable {
        let source: String
        let target: String
        let sourceName: String
        let targetName: String
        var id: String { "\(source)->\(target)" }
    }

    /// A transcript trim the user asked for and has not yet confirmed (#357).
    struct PendingTranscriptEdit: Identifiable {
        enum Kind {
            /// Remove these lines; the audio is kept.
            case delete(Set<TranscriptSegment.ID>)
            /// Remove every line after this one and cut the audio at
            /// `audioCut` (nil when this file's audio cannot be trimmed).
            case endHere(TranscriptSegment.ID, audioCut: Double?)
            /// Move this line and every line after it into a new recording
            /// whose audio starts at `newStart`; this recording's audio is
            /// cut at `audioCut`. The two differ only when the lines on
            /// either side overlap (`TranscriptTrim.splitPoint`).
            case split(TranscriptSegment.ID, audioCut: Double, newStart: Double)
        }
        let kind: Kind
        /// How many lines the edit removes.
        let lineCount: Int
        let id = UUID()

        var title: String {
            switch kind {
            case .delete:
                return lineCount == 1 ? "Delete this line?" : "Delete \(lineCount) lines?"
            case .endHere:
                return "End the conversation here?"
            case .split:
                return "Split the conversation here?"
            }
        }

        var confirmLabel: String {
            switch kind {
            case .delete: return "Delete"
            case .endHere: return "End Here"
            case .split: return "Split"
            }
        }
    }

    // MARK: - Transcript selection and trimming (#357)

    /// Whether the transcript can be trimmed right now: not while a
    /// transcription pass is queued or running for it, nor while the
    /// post-stop speaker pass is still to write its labels back — either
    /// would put the deleted lines back — and only with lines to trim.
    /// `isAwaitingSpeakerFinalization` is read here (not only through the
    /// store's blocker) so the published marker re-renders the menus when
    /// it clears.
    private var canEditTranscript: Bool {
        !isTranscriptionBusy
            && !transcription.isAwaitingSpeakerFinalization(recording.id)
            && store.canEditTranscriptNow(recording)
    }

    /// Whether "Split Conversation Here" is offered: an editable transcript,
    /// audio in a format this build can cut, and NOT a recording in Recently
    /// Deleted — the second part is a new live recording, so splitting a
    /// trashed one would bring what the user deleted back. The store refuses
    /// it too.
    ///
    /// Format only, no file check: this is read on every render, and a stat
    /// per render on a network-mounted library would stall the main thread.
    /// `requestSplit` checks the file is there.
    private var canSplit: Bool {
        canEditTranscript && !recording.isTrashed
            && AudioTrimmer.supports(store.audioURL(for: recording))
    }

    /// Everything a row's context menu needs that is the same for every row,
    /// resolved once per render.
    struct RowMenuContext {
        let canTrim: Bool
        /// See `canSplit`.
        let canSplit: Bool
        let firstID: TranscriptSegment.ID?
        let lastID: TranscriptSegment.ID?
        let lineCount: Int
        let selectionCount: Int
    }

    /// Click = select this line (and, as before, seek to it); shift-click =
    /// extend from the anchor; command-click = toggle one line. Only the
    /// plain click moves playback, so building a selection does not make
    /// the audio jump around.
    private func rowClicked(_ seg: TranscriptSegment) {
        let flags = NSEvent.modifierFlags
        let kind: TranscriptSelection.Click
        if flags.contains(.shift) {
            kind = .extend
        } else if flags.contains(.command) {
            kind = .toggle
        } else {
            kind = .plain
        }
        selection = selection.clicking(seg.id, kind: kind, order: recording.segments.map(\.id))
        if kind == .plain {
            // Tapping a line is an explicit "go here", so it re-engages
            // following.
            isFollowing = true
            seek(to: seg.start)
        }
    }

    private func pruneSelection() {
        selection = selection.pruned(to: recording.segments.map(\.id))
    }

    /// A line's context menu. Built on every render for every loaded row, so
    /// it does only O(1) work here: the deletion target (a set) is resolved
    /// inside the action, when the item is actually picked.
    @ViewBuilder
    private func segmentContextMenu(for segmentID: TranscriptSegment.ID,
                                    context: RowMenuContext) -> some View {
        // Right-clicking a line inside the selection acts on the selection;
        // any other line acts on itself (`deletionTarget`).
        let count = selection.contains(segmentID) ? context.selectionCount : 1
        let deleteLabel: String = count > 1 ? "Delete \(count) lines" : "Delete line"
        Button("Split Conversation Here") { requestSplit(at: segmentID) }
            .disabled(!context.canSplit || segmentID == context.firstID)
        Button("End Conversation Here") { requestEndConversation(after: segmentID) }
            .disabled(!context.canTrim || segmentID == context.lastID)
        Button(deleteLabel) {
            requestDelete(selection.deletionTarget(forContextClickOn: segmentID))
        }
        .disabled(!context.canTrim || count >= context.lineCount)
        Divider()
        transcriptMenuItems
    }

    /// The transcript-wide entries, shared by the menu on the transcript's
    /// background and every line's menu (which replaces it under the
    /// pointer). Transcribing again waits for a pass that is queued or running.
    @ViewBuilder
    private var transcriptMenuItems: some View {
        whyMenuWaits
        reprocessInMenu
        Button("Copy transcript") { copyTranscript() }
            .disabled(recording.fullText.isEmpty)
    }

    private func requestDelete(_ ids: Set<TranscriptSegment.ID>) {
        let live = Set(recording.segments.map(\.id))
        let target = ids.intersection(live)
        // Nothing to delete, or everything: emptying the transcript is not a
        // trim (delete the recording instead), and the store refuses it too.
        guard canEditTranscript, !target.isEmpty, target.count < live.count else {
            NSSound.beep()
            return
        }
        pendingTrim = PendingTranscriptEdit(kind: .delete(target), lineCount: target.count)
    }

    private func requestEndConversation(after segmentID: TranscriptSegment.ID) {
        let removed = TranscriptTrim.linesAfter(segmentID, in: recording.segments)
        guard canEditTranscript, removed > 0 else { return }
        let cut = store.canTrimAudio(for: recording)
            ? TranscriptTrim.audioCutTime(endingAt: segmentID, in: recording.segments)
            : nil
        pendingTrim = PendingTranscriptEdit(kind: .endHere(segmentID, audioCut: cut),
                                            lineCount: removed)
    }

    private func requestSplit(at segmentID: TranscriptSegment.ID) {
        let moved = TranscriptTrim.linesMoved(from: segmentID, in: recording.segments)
        // `canSplit` checks the format only; the file itself is checked here,
        // once per click rather than once per render.
        guard canSplit, moved > 0, store.canTrimAudio(for: recording),
              let point = TranscriptTrim.splitPoint(at: segmentID, in: recording.segments) else {
            NSSound.beep()
            return
        }
        pendingTrim = PendingTranscriptEdit(kind: .split(segmentID, audioCut: point.cut,
                                                         newStart: point.newStart),
                                            lineCount: moved)
    }

    /// Whether a trim should regenerate the AI summary + action items: only
    /// when there is one to replace and the user has summaries on. Otherwise
    /// the confirmation says the summary is left as it is.
    private var trimRegeneratesOverview: Bool {
        hasOverviewToCopy && llmSettings.runsByItself
    }

    private func trimConfirmationMessage(for edit: PendingTranscriptEdit) -> String {
        var parts: [String] = []
        switch edit.kind {
        case .delete:
            parts.append(edit.lineCount == 1
                ? "The line is removed from the transcript, its text and subtitle files, and what Mila serves to connected AI tools."
                : "The lines are removed from the transcript, its text and subtitle files, and what Mila serves to connected AI tools.")
            parts.append("The audio is kept, so Re-process brings \(edit.lineCount == 1 ? "it" : "them") back.")
        case .endHere(_, let cut):
            let lines = edit.lineCount == 1 ? "The line after this one is" : "All \(edit.lineCount) lines after this one are"
            if let cut {
                parts.append("\(lines) removed, and the audio is cut at \(formatDuration(cut)).")
            } else {
                parts.append("\(lines) removed. This recording's audio can't be trimmed, so it is kept in full.")
            }
        case .split(_, let cut, let newStart):
            let lines = edit.lineCount == 1 ? "This line moves" : "This line and the \(edit.lineCount - 1) after it move"
            parts.append("\(lines) into a new recording, \"\(Recording.nextPartTitle(after: recording.title))\", with its own audio from \(formatDuration(newStart)) on. This recording keeps everything before it, and its audio is cut at \(formatDuration(cut)).")
        }
        if hasOverviewToCopy {
            parts.append(trimRegeneratesOverview
                ? "The AI summary and action items will be regenerated from what remains."
                : "The AI summary and action items are not updated and may still mention what was removed.")
        }
        if recording.visuals?.isEmpty == false {
            parts.append("The visuals are removed too, and you can draw them again.")
        }
        parts.append("This can't be undone.")
        return parts.joined(separator: " ")
    }

    private func perform(_ edit: PendingTranscriptEdit) {
        let recordingID = recording.id
        let regenerate = trimRegeneratesOverview
        // Captured before any await: an environment object read from a task
        // that outlives this view is not something to rely on.
        let store = self.store
        let summarizer = self.summarizer
        switch edit.kind {
        case .delete(let ids):
            guard let updated = store.deleteSegments(ids, recordingID: recordingID) else { return }
            selection = selection.pruned(to: updated.segments.map(\.id))
            if regenerate { summarizer.regenerate(updated) }
        case .endHere(let segmentID, _):
            selection = TranscriptSelection()
            // Touches no view state, so it is safe to outlive this view. An
            // audio cut that did not happen is reported by the store itself
            // (`trimNotice`, shown by ContentView), not from here.
            Task { @MainActor in
                guard let result = await store.endConversation(afterSegment: segmentID,
                                                               recordingID: recordingID) else { return }
                if regenerate { summarizer.regenerate(result.recording) }
            }
        case .split(let segmentID, _, _):
            selection = TranscriptSelection()
            let summarizeNew = regenerate || llmSettings.runsByItself && !llmSettings.isFromBefore(recording)
            Task { @MainActor in
                guard let result = await store.splitConversation(atSegment: segmentID,
                                                                 recordingID: recordingID) else { return }
                if regenerate { summarizer.regenerate(result.original) }
                // The second part never had a summary of its own; give it one
                // when the user has summaries on.
                if summarizeNew {
                    summarizer.regenerate(result.newRecording)
                }
            }
        }
    }

    @ViewBuilder
    private var playbackBar: some View {
        if let player {
            PlaybackBar(clock: clock, player: player, duration: recording.duration, isAudioMissing: isAudioMissing,
                        seek: seek, reopenFile: continuePlayingFromNewFile, checkFile: checkAudioFile) { speedMenu }
        }
    }

    /// Playback speed picker, labelled with the current rate.
    private var speedMenu: some View {
        // The selection goes through `nearest(to:)` for the same reason the
        // label does: the stored default is a plain `Double`, and one that
        // doesn't match a case exactly matches no `tag` either — leaving the
        // menu with NO row checked while the label and the player both read
        // the snapped rate. Writing back through the raw binding normalises
        // the stored value the first time the user picks a speed.
        let selection = Binding(get: { PlaybackSpeed.nearest(to: playbackSpeed).rawValue },
                                set: { playbackSpeed = $0 })
        return Menu {
            Picker("Playback speed", selection: selection) {
                ForEach(PlaybackSpeed.allCases) { speed in
                    Text(speed.label).tag(speed.rawValue)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            // Fixed width so switching between "1×" and "1.25×" doesn't resize
            // the seek slider next to it.
            Text(PlaybackSpeed.nearest(to: playbackSpeed).label)
                .font(Theme.small.monospacedDigit())
                .foregroundStyle(Theme.muted)
                .frame(width: 44, height: Theme.Height.button)
                .contentShape(Rectangle())
        }
        .milaMenu(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Playback speed")
        .accessibilityIdentifier("detail.playback.speed")
    }

    /// Active line sits 35% down the viewport — close enough to centre to feel
    /// stable, high enough that most of the screen shows what's coming next.
    private static let followAnchor = UnitPoint(x: 0.5, y: 0.35)
    private static let transcriptSpace = "detail.transcript.scroll"

    /// The segment covering `time`, as a pure function so TranscriptFollowTests
    /// can pin the boundary and silence-gap cases without building the view.
    /// Intervals are half-open — `start` inclusive, `end` exclusive — so a pause
    /// between segments correctly yields nil.
    static func activeSegmentID(segments: [TranscriptSegment],
                                at time: Double) -> TranscriptSegment.ID? {
        segments.first { time >= $0.start && time < $0.end }?.id
    }

    /// Between the start and the end: after the last word there is nothing
    /// left to follow.
    static func isUnderway(at time: Double, end: Double?) -> Bool {
        time > 0 && (end.map { $0 - time > 0.1 } ?? true)
    }

    private func follow(_ time: Double) {
        let id = time > 0 ? Self.activeSegmentID(segments: recording.segments, at: time) : nil
        if activeLineID != id { activeLineID = id }
        let underway = Self.isUnderway(at: time, end: player?.currentItem?.length)
        if isUnderway != underway { isUnderway = underway }
    }

    private func scrollToActive(_ proxy: ScrollViewProxy, id: TranscriptSegment.ID) {
        follow.suppress()
        withAnimation(.easeOut(duration: 0.25)) {
            proxy.scrollTo(id, anchor: Self.followAnchor)
        }
    }

    /// Reached from the live-scroll notifications, which AppKit posts ONLY for
    /// user gestures — never for our own `scrollTo`. So no suppression check
    /// here: swallowing these was discarding real scrolls that happened to
    /// start inside the 0.45s window an auto-scroll had just opened (a
    /// mouse-wheel scroll posts no trailing momentum events to recover with,
    /// so the next segment change simply yanked the view back).
    private func userDidScroll() {
        guard isFollowing else { return }
        isFollowing = false
    }

    private func userScrollEnded() {
        guard !isFollowing else { return }
        // A small nudge that left the highlight on screen resumes following;
        // scrolling properly away leaves the pill up. No scroll is issued here —
        // letting the next segment change re-centre is gentler than yanking the
        // view the instant the user lets go.
        if follow.activeRowIsVisible { isFollowing = true }
    }

    /// The bounds fallback's start-and-end-together report. This one CAN fire
    /// for a scroll we started ourselves, so it is the one that consults the
    /// suppression window.
    private func synthesizedScroll() {
        guard !follow.isSuppressed else { return }
        userDidScroll()
        userScrollEnded()
    }

    /// Floating "Follow playback" affordance, shown only while following is off
    /// AND playback is under way. Without that gate, scrolling a transcript you
    /// never played, or played to the end, would pop a button with nothing to
    /// follow.
    @ViewBuilder
    private func followPill(_ proxy: ScrollViewProxy) -> some View {
        if !isFollowing, isUnderway {
            Button {
                isFollowing = true
                if let id = activeLineID { scrollToActive(proxy, id: id) }
            } label: {
                Text("Follow along")
            }
            .buttonStyle(.milaNormal)
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .padding(.bottom, 16)
            .help("Resume following playback in the transcript")
            .accessibilityIdentifier("detail.transcript.followPlayback")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func configurePlayer() {
        teardownPlayer()
        let p = AVPlayer(playerItem: makePlayerItem())
        // `defaultRate` (macOS 13+) is what a bare `play()` resumes at, so
        // PlayPauseButton needs no knowledge of the speed setting.
        p.defaultRate = Float(PlaybackSpeed.nearest(to: playbackSpeed).rawValue)
        observeTime(of: p)
        player = p
        checkAudioFile()
    }

    /// Asked when something could have changed and never while drawing: on a
    /// network drive the answer can take a while.
    @discardableResult
    private func checkAudioFile() -> Bool {
        let isMissing = !FileManager.default.fileExists(atPath: store.audioURL(for: recording).path)
        if isAudioMissing != isMissing { isAudioMissing = isMissing }
        // A file that is already open plays on after it is gone, and the
        // button to stop it is off then.
        if isMissing { player?.pause() }
        return !isMissing
    }

    /// The player itself stays, and with it the speed, playing or paused, and
    /// the button that watches it.
    private func continuePlayingFromNewFile() {
        guard let player else { return }
        let item = makePlayerItem()
        // Before the swap, so nothing plays from the start. `AVPlayer` stops
        // at the end of the file if this is past it.
        item.seek(to: CMTime(seconds: clock.time, preferredTimescale: 600),
                  toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
        // Observed anew: the old observer would report 0:00 during the swap.
        stopObservingTime()
        player.replaceCurrentItem(with: item)
        observeTime(of: player)
        checkAudioFile()
    }

    private func makePlayerItem() -> AVPlayerItem {
        let item = AVPlayerItem(url: store.audioURL(for: recording))
        // `.timeDomain` is Apple's recommended algorithm for voice — it keeps
        // pitch natural at 0.5×/2× and costs less than AVPlayer's `.spectral`
        // default, which smears speech at the higher rates.
        item.audioTimePitchAlgorithm = .timeDomain
        return item
    }

    private func observeTime(of player: AVPlayer) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                      queue: .main) { [clock] time in
            MainActor.assumeIsolated { clock.time = time.seconds.isFinite ? time.seconds : 0 }
        }
    }

    private func stopObservingTime() {
        if let player, let observer = timeObserver {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
    }

    private func teardownPlayer() {
        stopObservingTime()
        player?.pause()
        player = nil
    }

    private func seek(to seconds: Double) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        clock.time = seconds
    }

    private func copyTranscript() {
        let text = TranscriptFormatter.plainText(segments: recording.segments,
                                                 fallback: recording.fullText,
                                                 names: recording.shownSpeakerNames)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Whether there's any AI overview content (summary or action items)
    /// to copy. Gates the header's "Copy summary + action items" button.
    private var hasOverviewToCopy: Bool {
        hasSummary || !(recording.actionItems ?? []).isEmpty
    }

    private var hasSummary: Bool {
        recording.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Copy the AI overview (summary + action items) as plain text: the
    /// summary first, then — separated by a blank line — the action items
    /// as `•\u{00A0}…` lines. Only the parts that actually exist are
    /// included, so a summary-only or items-only recording copies cleanly.
    private func copyOverview() {
        var parts: [String] = []
        if let summary = recording.summary?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            parts.append(summary)
        }
        let items = recording.actionItems ?? []
        if !items.isEmpty {
            parts.append(items.map { "•\u{00A0}\($0.text)" }.joined(separator: "\n"))
        }
        guard !parts.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(parts.joined(separator: "\n\n"), forType: .string)
    }
}

/// Where playback is. An object of its own, so that only the views that show
/// it are drawn again 30 times a second.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var time: Double = 0
}

private extension AVPlayerItem {
    /// Nil until the file has been read.
    var length: Double? { duration.isNumeric ? duration.seconds : nil }
}

/// The player at the bottom of the page.
private struct PlaybackBar<SpeedMenu: View>: View {
    @ObservedObject var clock: PlaybackClock
    let player: AVPlayer
    let duration: Double
    let isAudioMissing: Bool
    let seek: (Double) -> Void
    let reopenFile: () -> Void
    let checkFile: () -> Bool
    @ViewBuilder let speedMenu: SpeedMenu

    var body: some View {
        VStack(spacing: 0) {
            Theme.line.frame(height: 1)
            HStack(spacing: 12) {
                PlayPauseButton(player: player, reopenFile: reopenFile, checkFile: checkFile)
                    .disabled(isAudioMissing)
                if isAudioMissing {
                    Text("The audio file is missing")
                        .font(Theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("detail.playback.missing")
                } else {
                    Text(formatDuration(clock.time))
                        .frame(minWidth: 38, alignment: .trailing)
                    Slider(value: Binding(get: { clock.time }, set: { seek($0) }), in: 0...max(duration, 0.1))
                        .controlSize(.small)
                        .tint(Theme.accent)
                        .accessibilityLabel(Text("Position"))
                    Text(formatDuration(duration))
                    speedMenu
                }
            }
            .font(Theme.small.monospacedDigit())
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 20)
            .frame(height: 56)
        }
    }
}

private struct PlayPauseButton: View {
    let player: AVPlayer
    /// Gives the player a new item for the recording's file.
    let reopenFile: () -> Void
    /// Whether it is there.
    let checkFile: () -> Bool
    /// Stable local state. The previous design wrapped the player in a
    /// `PlayerBridge` ObservableObject and used `@ObservedObject`,
    /// which RE-INSTANTIATED the bridge (and a fresh KVO observer)
    /// on every parent re-render. As soon as playback started, the
    /// time observer in `configurePlayer` fired ~30×/sec and forced
    /// re-renders of the playback bar — each one tore down the old
    /// bridge, briefly read `timeControlStatus == .paused` while the
    /// new bridge was warming up, and flipped the icon back to "play"
    /// for one frame before the KVO callback caught up. Hence the
    /// flicker. Owning a plain @State Bool + a single long-lived
    /// observer in onAppear is enough.
    @State private var isPlaying: Bool = false
    @State private var observer: NSKeyValueObservation?

    var body: some View {
        Button {
            if player.timeControlStatus == .playing {
                player.pause()
            } else {
                guard checkFile() else { return }
                // An item whose file couldn't be read, such as on a drive
                // that was unplugged, stays failed when the file is back.
                if player.currentItem?.status == .failed { reopenFile() }
                // AVPlayer parks at end-of-item when playback finishes and
                // a bare play() there is a no-op — the button looked dead
                // after a memo played to the end until the user dragged the
                // slider back. Rewind first in that case.
                if let length = player.currentItem?.length, length - player.currentTime().seconds <= 0.1 {
                    player.seek(to: .zero)
                }
                player.play()
            }
        } label: {
            (isPlaying ? MilaIcon.pause : .play).view(size: 17)
        }
        .buttonStyle(.milaIcon)
        .accessibilityLabel(Text(isPlaying ? "Pause" : "Play"))
        .onAppear {
            isPlaying = (player.timeControlStatus == .playing)
            // KVO on timeControlStatus is enough — fires on every
            // transition between paused / waiting / playing.
            observer = player.observe(\.timeControlStatus, options: [.new]) { p, _ in
                DispatchQueue.main.async {
                    isPlaying = (p.timeControlStatus == .playing)
                }
            }
        }
        .onDisappear {
            observer?.invalidate()
            observer = nil
        }
    }
}

/// Mutable scroll-following state that must NOT drive view updates.
///
/// The scroll probe and the active-row preference write here on every scrolled
/// frame; routing that through `@State` would re-lay out the whole transcript
/// each time. All access is on the main thread, hence `@unchecked Sendable`.
private final class FollowCoordinator: @unchecked Sendable {
    /// Frame of the highlighted row in the ScrollView's own coordinate space,
    /// or nil when no segment is active or the LazyVStack has unloaded it.
    var activeRowFrame: CGRect?
    var viewportHeight: CGFloat = 0

    private var suppressUntil = Date.distantPast

    /// True while a scroll WE started may still be moving the clip view, so its
    /// bounds changes aren't mistaken for the user scrolling.
    var isSuppressed: Bool { Date() < suppressUntil }

    /// Slightly longer than the 0.25s scroll animation.
    func suppress(for interval: TimeInterval = 0.45) {
        suppressUntil = Date().addingTimeInterval(interval)
    }

    /// Frames are relative to the viewport, so a row scrolled off the top has a
    /// negative maxY and one below the fold has minY past the viewport height.
    var activeRowIsVisible: Bool {
        guard let frame = activeRowFrame, viewportHeight > 0 else { return false }
        return frame.maxY > 0 && frame.minY < viewportHeight
    }
}

/// Carries the highlighted row's frame out of the transcript. Only the active
/// row ever publishes a value, so `reduce` just keeps the non-nil one.
private struct ActiveRowFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = nextValue() ?? value
    }
}

/// Whether a raw clip-bounds change should be reported as a complete manual
/// scroll gesture.
///
/// The live-scroll notifications are the real signal and they bracket a gesture
/// properly: `didLiveScroll` while it moves, `didEndLiveScroll` once, at the end.
/// This fallback exists only for the paths that post NEITHER — Page Up/Down and
/// the arrow keys — and it reports a start AND an end together, because those
/// paths move the view in one jump.
///
/// That is exactly why it has to stay silent during a live scroll. Firing it
/// mid-flick calls `onScrollEnded` while the user is still scrolling, which
/// re-engages following the moment any part of the highlighted row is on screen;
/// the programmatic scroll that the next segment change then issues fights the
/// gesture, and its 0.45s suppression window swallows the user's continuing
/// scroll on top of that.
enum ScrollGesturePolicy {
    /// - Parameters:
    ///   - isLiveScrolling: whether the scroll view is between
    ///     `willStart`/`didLiveScroll` and `didEndLiveScroll`.
    ///   - isLiveResizing: whether the scroll view is inside a live resize —
    ///     AppKit's own signal for "this bounds change is the window or the
    ///     split-view divider being dragged, not the content being scrolled".
    ///   - event: `NSApp.currentEvent?.type`, used to tell a user-driven bounds
    ///     change from a layout-driven one (window resize, the LazyVStack
    ///     loading more rows).
    ///   - eventIsOverScrollView: whether that event's location is inside the
    ///     scroll view. Only consulted for the mouse cases — see below.
    ///
    /// `.scrollWheel` is deliberately absent from the accepted types: a wheel or
    /// trackpad scroll that moves the clip view always goes through the
    /// live-scroll path, so accepting it here only re-opens the window this
    /// guard exists to close — including for the trailing bounds change that
    /// lands just after `didEndLiveScroll`.
    ///
    /// The mouse cases additionally need `eventIsOverScrollView`. A scroller
    /// drag is a `.leftMouseDragged` INSIDE the scroll view; dragging the
    /// window's edge or the split-view divider is the very same event type
    /// OUTSIDE it, and also moves the clip view — AppKit clamps
    /// `bounds.origin.y` as the content re-flows. Accepting those would
    /// disengage following on a window resize, which is precisely the
    /// layout-driven change this guard is meant to ignore. Keyboard scrolling
    /// (Page Up/Down, the arrow keys) has no meaningful location, so it is
    /// judged on the event type alone.
    ///
    /// `isLiveResizing` backs the location test up rather than duplicating it,
    /// because the two have different blind spots. The transcript runs to the
    /// window's right edge, so a right-edge resize CAN put the pointer inside
    /// the scroll view's bounds; conversely a divider drag is comfortably
    /// outside it but may not always raise live resize. Either signal alone
    /// leaves a gap, so a bounds change is a scroll only if neither fires.
    static func shouldSynthesizeGesture(isLiveScrolling: Bool,
                                        isLiveResizing: Bool,
                                        event: NSEvent.EventType?,
                                        eventIsOverScrollView: Bool) -> Bool {
        guard !isLiveScrolling, !isLiveResizing, let event else { return false }
        switch event {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp, .otherMouseDragged:
            return eventIsOverScrollView
        case .keyDown:
            return true
        default:
            return false
        }
    }
}

/// Detects user-driven scrolling in the enclosing `NSScrollView`.
///
/// macOS 14 is the deployment target, so `onScrollGeometryChange` (macOS 15+)
/// is unavailable, and SwiftUI on 14 gives no way to tell our own animated
/// `scrollTo` from a trackpad flick. AppKit does: live-scroll notifications are
/// posted only for user gestures, never for programmatic scrolls.
private struct ScrollActivityProbe: NSViewRepresentable {
    let onUserScroll: () -> Void
    let onScrollEnded: () -> Void
    /// The bounds fallback's start-and-end-together report. Separate from the
    /// live-scroll pair because only this one can fire for a scroll WE started,
    /// so only this one is subject to the suppression window.
    let onSynthesizedScroll: () -> Void
    let follow: FollowCoordinator

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: ProbeView) {
        view.configure(onUserScroll: onUserScroll,
                       onScrollEnded: onScrollEnded,
                       onSynthesizedScroll: onSynthesizedScroll,
                       follow: follow)
    }

    final class ProbeView: NSView {
        private var onUserScroll: (() -> Void)?
        private var onScrollEnded: (() -> Void)?
        private var onSynthesizedScroll: (() -> Void)?
        private var follow: FollowCoordinator?
        private var observers: [NSObjectProtocol] = []
        private var lastOriginY: CGFloat = .nan
        /// True between the start and end of a user's live scroll, so the
        /// bounds fallback can stay out of the way while one is running.
        private var isLiveScrolling = false
        /// The scroll view we attached to, kept so `boundsChanged` can ask
        /// whether the current event happened over it.
        private weak var scrollView: NSScrollView?
        private var attachAttempts = 0
        /// ~1s of retries in total: mounting takes a run loop pass or two, so
        /// anything still unresolved after this is not going to resolve.
        private static let maxAttachAttempts = 20
        private static let attachRetryDelay: TimeInterval = 0.05

        func configure(onUserScroll: @escaping () -> Void,
                       onScrollEnded: @escaping () -> Void,
                       onSynthesizedScroll: @escaping () -> Void,
                       follow: FollowCoordinator) {
            self.onUserScroll = onUserScroll
            self.onScrollEnded = onScrollEnded
            self.onSynthesizedScroll = onSynthesizedScroll
            self.follow = follow
        }

        /// Zero-sized and transparent to clicks — it must never intercept a tap
        /// meant for a transcript row.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        private func attach() {
            guard observers.isEmpty else { return }
            guard let scrollView = enclosingScrollView else {
                // The NSScrollView isn't in the hierarchy on the first pass;
                // retry once SwiftUI has finished mounting.
                //
                // Bounded on purpose. A bare `DispatchQueue.main.async` that
                // re-enqueues itself is a main-thread SPIN, not a poll: if the
                // scroll view never resolves — a SwiftUI ScrollView that isn't
                // NSScrollView-backed on some future macOS, or a probe laid out
                // outside the clip view — it would pin the main thread at 100%
                // for as long as the detail screen is open, with nothing in the
                // logs (the #280 class of regression). Giving up instead costs
                // only follow-on-manual-scroll detection.
                guard window != nil, attachAttempts < Self.maxAttachAttempts else { return }
                attachAttempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.attachRetryDelay) {
                    [weak self] in self?.attach()
                }
                return
            }
            self.scrollView = scrollView
            let center = NotificationCenter.default
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            follow?.viewportHeight = clip.bounds.height
            lastOriginY = clip.bounds.origin.y

            observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification,
                                                object: scrollView, queue: .main) { [weak self] _ in
                self?.isLiveScrolling = true
            })
            observers.append(center.addObserver(forName: NSScrollView.didLiveScrollNotification,
                                                object: scrollView, queue: .main) { [weak self] _ in
                // Momentum phases can post this without a preceding
                // willStart, so set the flag here too rather than assuming
                // the pair always arrives in order.
                self?.isLiveScrolling = true
                self?.onUserScroll?()
            })
            observers.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification,
                                                object: scrollView, queue: .main) { [weak self] _ in
                self?.isLiveScrolling = false
                self?.onScrollEnded?()
            })
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification,
                                                object: clip, queue: .main) { [weak self] _ in
                self?.boundsChanged(clip)
            })
        }

        private func boundsChanged(_ clip: NSClipView) {
            follow?.viewportHeight = clip.bounds.height
            let originY = clip.bounds.origin.y
            defer { lastOriginY = originY }
            guard abs(originY - lastOriginY) > 0.5 else { return }
            let event = NSApp?.currentEvent
            guard ScrollGesturePolicy.shouldSynthesizeGesture(
                    isLiveScrolling: isLiveScrolling,
                    isLiveResizing: scrollView?.inLiveResize ?? false,
                    event: event?.type,
                    eventIsOverScrollView: isOverScrollView(event)) else { return }
            onSynthesizedScroll?()
        }

        /// Whether `event` happened over the scroll view itself — true for a
        /// scroller drag, false for a window-edge or split-view divider drag,
        /// which carry the same event types but move the clip view purely by
        /// re-layout.
        private func isOverScrollView(_ event: NSEvent?) -> Bool {
            guard let event, let scrollView,
                  let window = scrollView.window, event.window === window
            else { return false }
            return scrollView.bounds.contains(scrollView.convert(event.locationInWindow, from: nil))
        }
    }
}
