import SwiftUI
import AppKit
import OSLog
import TranscriptionCore

/// Replaces the Home view while a recording is active AND Live AI mode is
/// configured + enabled. Two stacked panes (top: action items, bottom:
/// live transcript) with the recording controls in the header strip.
///
/// The pane heights default to a balanced 50/50 — we use a `VSplitView`
/// rather than fixed fractions so users with very different action-item
/// vs. transcript volumes can drag the divider to fit their preference.
struct LiveAIRecordingView: View {
    @EnvironmentObject private var actions: QuickActionsController
    // NOTE: neither `session` nor `RecordingMeters` is observed here. The
    // meters publish elapsed / micLevel / systemLevel at audio-buffer
    // cadence; holding them here re-evaluated this whole body (including
    // the growing transcript ForEach) on every tick. The elapsed clock
    // lives in the `RecordingElapsedLabel` leaf so only that tiny Text
    // re-renders at audio cadence — not the transcript. (The same storm at
    // the App level — `RecordingSession` is a `@StateObject` on `MilaApp` —
    // is why the readouts moved onto `RecordingMeters` at all; see #280.)
    @EnvironmentObject private var transcriber: LiveTranscriber
    @EnvironmentObject private var diarizer: LiveSpeakerDiarizer
    @EnvironmentObject private var aiSession: LiveAISession
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings
    @EnvironmentObject private var liveAISettings: LiveAISettings
    @EnvironmentObject private var llmSettings: LLMSettings

    /// Whether the per-meeting notes editor is open. Collapsed by
    /// default so the pane still leads with the AI's output; the toggle
    /// in the header shows a filled icon when notes exist so a user who
    /// pasted an agenda can see that at a glance without opening it.
    @State private var isContextExpanded = false
    /// Debounce handle for the live transcript auto-scroll (see
    /// `scrollToBottom`). Coalesces the per-tick scroll requests.
    @State private var pendingScroll: DispatchWorkItem?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            // Non-blocking, self-clearing: the remote server is unreachable
            // but the recording carries on, and the live transcript catches
            // up once the connection is back (#355). This used to be the
            // modal "Transcription error" alert. Off the Home screen the
            // toolbar recording chip carries the same state
            // (`ConnectionDropIndicator`). Not during the hand-over below:
            // until then the transcriber is still the previous meeting's.
            if transcriber.isConnectionInterrupted, !actions.isAwaitingLivePipeline {
                ConnectionInterruptedBanner()
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            // The microphone is sending nothing at all — usually a MacBook
            // with its lid closed (#451). A leaf that observes the meters
            // itself, so this body still doesn't; it renders nothing while
            // the microphone is fine.
            SilentMicrophoneBanner()
            // Audio that isn't being saved; renders nothing otherwise.
            RecordingWarningBanner()
            // Action items pane is rendered only when Live AI is on +
            // a CLI is configured. When AI is off the live transcript
            // takes the whole detail pane so the user still sees what
            // Mila is hearing in real time.
            //
            // Neither pane is shown while this recording waits for the
            // previous one's Stop to hand over the live pipeline (#356): until
            // then the transcriber and Live AI session still hold the LAST
            // meeting, which is being saved — showing it here would present
            // it as this one, and renaming a speaker, deleting a line or
            // editing the notes would change the recording being saved.
            if actions.isAwaitingLivePipeline {
                livePipelineHandoffPlaceholder
            } else if aiActive {
                VSplitView {
                    actionItemsPane
                        .frame(minHeight: 140)
                    liveTranscriptPane
                        .frame(minHeight: 140)
                }
            } else {
                liveTranscriptPane
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Recording's current language. Drives RTL handling for the
    /// transcript pane + friendly speaker labels.
    private var language: String { languageSettings.current.code }
    private var isRTL: Bool { RecordingLanguage.isRTL(code: language) }
    private var aiActive: Bool {
        liveAISettings.enabled && llmSettings.isConfigured
            && !llmSettings.liveAIDisabledByRemoteOpenAI
    }

    /// Whether the transcript on screen is the one that gets SAVED, rather
    /// than a provisional preview.
    ///
    /// This is the same predicate `QuickActionsController.stopRecording`
    /// calls `vadActive` — deliberately the same expression and not a new
    /// rule, because it decides `liveTranscriptIsAuthoritative` there. With
    /// auto-segment (VAD) off, Stop enqueues the WAV for a full batch
    /// re-transcription that overwrites `segments` + `fullText` wholesale, so
    /// nothing the user does to the live text survives — a deleted line comes
    /// straight back into `recordings.json`, the `.txt` sidecar and the
    /// `.srt`. Editing affordances are hidden in that mode rather than
    /// silently undone (`bugbot-rules/deleted-data-stays-deleted.md`: a
    /// delete must not come back).
    ///
    /// It stays a pure mode check: deleting the *last* line would otherwise
    /// empty `segments` and flip `liveTranscriptIsAuthoritative` by itself, but
    /// that route is closed in `stopRecording` (an emptied transcript stays
    /// authoritative) rather than by refusing the delete here. Emptying the
    /// transcript is a legitimate thing to want.
    private var liveTranscriptIsSaved: Bool { liveAISettings.useVAD }

    /// RTL for the AI pane (summary + action items). The AI output is its
    /// own language setting; for `.auto` we detect from the actual emitted
    /// text — summary + ALL item texts combined — so a short individual
    /// item with an embedded English name ("…ל-Cursor") doesn't mis-detect
    /// while its neighbours are clearly Hebrew. One verdict for the whole
    /// pane keeps every row aligned the same way. Drives EXPLICIT
    /// `.trailing` alignment (never `\.layoutDirection`) — see the live
    /// transcript pane: flipping layoutDirection mis-measured inside the
    /// split view / open sidebar and shoved Hebrew to the left.
    private var aiOutputIsRTL: Bool {
        let output = liveAISettings.outputLanguage
        if !output.isAuto { return RecordingLanguage.isRTL(code: output.rawValue) }
        if RecordingLanguage.isRTL(code: language) { return true }
        let combined = aiSession.summary + " "
            + aiSession.actionItems.map(\.text).joined(separator: " ")
        return combined.isPredominantlyRTL
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 10) {
            controlsRow
            metaRow
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.regularMaterial)
    }

    private var controlsRow: some View {
        HStack(spacing: 12) {
            Button {
                Task { await actions.stopRecording() }
            } label: {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.red)
                        .frame(width: 10, height: 10)
                    Text("Stop")
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            // Stable handle for the audio-loopback E2E to drive Stop (the
            // record-while-finalizing regression test taps this, then polls
            // the Home Record button to confirm it isn't stuck "Finalizing").
            .accessibilityIdentifier("liveAI.stop")

            RecordingPauseButton()

            VStack(alignment: .leading, spacing: 2) {
                Text(aiActive ? "Recording — Live AI" : "Recording")
                    .font(.callout.weight(.semibold))
                RecordingElapsedLabel()
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .foregroundStyle(.secondary)
                Text("\(languageSettings.current.label)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if aiActive {
                ThinkingIndicator(isThinking: aiSession.isThinking)
            }
        }
    }

    /// Meeting name + destination folder for the recording being captured.
    /// Both are editable mid-recording — the name and folder are applied
    /// when the recording is saved (`QuickActionsController.stopRecording`),
    /// so changing them here at any point up to Stop takes effect.
    private var metaRow: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "text.cursor")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                NextRecordingMeetingNameField(placeholder: "Meeting name",
                                              accessibilityID: "liveAI.meetingName")
                    .textFieldStyle(.plain)
                    .font(.callout)
            }

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                NextRecordingFolderPicker(accessibilityID: "liveAI.folder.menu")
                    .font(.callout)
            }
        }
    }

    // MARK: - Live pipeline hand-over

    /// Stands in for both panes for the second or two between this
    /// recording's capture coming up and the previous recording's Stop
    /// releasing the live pipeline (`QuickActionsController.
    /// isAwaitingLivePipeline`). The audio of that window is not lost: it is
    /// held and transcribed the moment the hand-over happens.
    private var livePipelineHandoffPlaceholder: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("Finishing the previous recording…")
                .font(.callout.weight(.semibold))
            Text("This recording is already capturing. Its live transcript appears in a moment, from the start.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("liveTranscript.awaitingPipeline")
    }

    // MARK: - Action items pane

    @ViewBuilder
    private var actionItemsPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "sparkles")
                    .foregroundStyle(.tint)
                Text("Summary & action items")
                    .font(.callout.weight(.semibold))
                Spacer()
                if let err = aiSession.lastError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                contextToggle
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 8)

            if isContextExpanded {
                contextEditor
            }

            // Two bulleted sections, summary on top, action items
            // below. Both are live — the LLM re-emits a refreshed
            // summary on every tick (per the updated default prompt)
            // so the bullets here update as the conversation evolves.
            // The action-items section is hidden when empty so a
            // conversation that hasn't produced concrete tasks yet
            // doesn't show an empty "Action items" header.
            if aiSession.summary.isEmpty && aiSession.actionItems.isEmpty {
                emptyState
            } else {
                let rtl = aiOutputIsRTL
                ScrollView {
                    VStack(alignment: rtl ? .trailing : .leading, spacing: 18) {
                        if !aiSession.summary.isEmpty {
                            summarySection(isRTL: rtl)
                        }
                        if !aiSession.actionItems.isEmpty {
                            actionItemsSection(isRTL: rtl)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: rtl ? .trailing : .leading)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Per-meeting context

    /// Header affordance for the notes editor. Filled icon = notes are
    /// set for this meeting; hollow = none.
    private var contextToggle: some View {
        let hasContext = !liveAISettings.meetingContext
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Button {
            isContextExpanded.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: hasContext ? "doc.text.fill" : "doc.text")
                Text("Context")
                    .font(.caption)
            }
            .foregroundStyle(hasContext ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.plain)
        .help("Notes for THIS meeting only — an agenda, attendees, acronyms. Mila uses them to interpret what it hears, and clears them when the recording stops.")
        .accessibilityIdentifier("liveAI.context.toggle")
    }

    private var contextEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: $liveAISettings.meetingContext)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 90)
                .padding(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.secondary.opacity(0.25))
                )
                .accessibilityIdentifier("liveAI.context.field")
            HStack {
                Text("Background for this meeting only — agenda, attendees, acronyms. Not summarised and never turned into action items; cleared when the recording stops.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Clear") {
                    liveAISettings.meetingContext = ""
                }
                .controlSize(.small)
                .disabled(liveAISettings.meetingContext.isEmpty)
                .accessibilityIdentifier("liveAI.context.clear")
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    /// Render the LLM's rolling summary as a bulleted list. The LLM
    /// usually returns one paragraph (1-3 sentences); we split on
    /// sentence boundaries so each sentence becomes its own bullet
    /// — that's the "summary as bullet points" look the user asked
    /// for, without forcing a prompt change that would risk
    /// breaking JSON parsing.
    private func summarySection(isRTL: Bool) -> some View {
        let bullets = Self.bulletsFromSummary(aiSession.summary)
        return VStack(alignment: isRTL ? .trailing : .leading, spacing: 6) {
            sectionHeader(icon: "text.alignleft", title: "Summary", isRTL: isRTL)
            VStack(alignment: isRTL ? .trailing : .leading, spacing: 4) {
                ForEach(bullets, id: \.self) { line in
                    BulletLine(text: line, isRTL: isRTL)
                }
            }
            // Aggregate accessibility node — the UI test reads this
            // single element's label to verify LLM summary populated.
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("liveAI.summary")
        }
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
    }

    private func actionItemsSection(isRTL: Bool) -> some View {
        VStack(alignment: isRTL ? .trailing : .leading, spacing: 6) {
            sectionHeader(icon: "checklist", title: "Action items", isRTL: isRTL)
            VStack(alignment: isRTL ? .trailing : .leading, spacing: 4) {
                ForEach(aiSession.actionItems) { item in
                    ActionItemRow(item: item, language: language, isRTL: isRTL,
                                  speakerNames: transcriber.speakerNames)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
    }

    /// Section header (icon + label). For RTL the icon sits on the right
    /// of the label and the whole header pins to the trailing edge, so it
    /// reads with the Hebrew content below it.
    private func sectionHeader(icon: String, title: String, isRTL: Bool) -> some View {
        HStack(spacing: 4) {
            if isRTL {
                Text(title).font(.callout.weight(.semibold))
                Image(systemName: icon).foregroundStyle(.tint)
            } else {
                Image(systemName: icon).foregroundStyle(.tint)
                Text(title).font(.callout.weight(.semibold))
            }
        }
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
    }

    /// Split a rolling summary paragraph into one bullet per sentence.
    /// Falls back to the whole string as a single bullet when no
    /// sentence boundary is found — better than showing nothing.
    ///
    /// Uses Foundation's `.bySentences` tokenizer (same as
    /// `AIOverviewSection.summaryAttributed`, so the live pane and the
    /// detail pane split the same summary identically). The previous
    /// naive split on every '.', '!', '?' character turned "Budget is
    /// 3.5 million." into two bullets — and, despite its comment, never
    /// actually included the Hebrew full stop in the separator set.
    static func bulletsFromSummary(_ s: String) -> [String] {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let sourceLines: [String]
        if trimmed.contains("\n") {
            // Already has line structure (often the LLM's own bullets).
            sourceLines = trimmed.components(separatedBy: "\n")
        } else {
            var sentences: [String] = []
            trimmed.enumerateSubstrings(in: trimmed.startIndex..<trimmed.endIndex,
                                        options: [.bySentences, .localized]) { sub, _, _, _ in
                let sentence = (sub ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !sentence.isEmpty { sentences.append(sentence) }
            }
            sourceLines = sentences
        }
        let parts = sourceLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [trimmed] : parts
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "ear")
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text("Listening…")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Action items appear here when something concrete comes up. Say **\"Mila, …\"** to add one yourself.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 24)
    }

    // MARK: - Live transcript pane

    private var liveTranscriptPane: some View {
        // Detect Hebrew from the accumulated transcript text — much
        // more reliable than the language dropdown, which the user
        // may not have flipped before pressing Record.
        let paneIsRTL = transcriber.fullText.isEmpty
            ? RecordingLanguage.isRTL(code: language)
            : transcriber.fullText.isPredominantlyRTL
        // For Hebrew we use explicit `.trailing` frame alignment +
        // `.trailing` text alignment instead of flipping
        // `\.layoutDirection`. Setting layoutDirection here
        // mis-measured the inner ScrollView frame when the sidebar
        // was open — visibly shifted the Hebrew block left away
        // from the right edge by the sidebar's width. With explicit
        // alignment, each Text just stays pinned to whichever edge
        // we name, regardless of how the parent is sized.
        let textAlignment: Alignment = paneIsRTL ? .trailing : .leading
        let multilineAlignment: TextAlignment = paneIsRTL ? .trailing : .leading
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "text.quote")
                    .foregroundStyle(.secondary)
                Text("Live transcript")
                    .font(.callout.weight(.semibold))
                Spacer()
                if transcriber.isTranscribing {
                    ProgressView().controlSize(.small)
                }
                // Mid-recording clipboard copy: same format as the
                // detail view's transcript copy (speaker-prefixed turns
                // once live diarization has labelled anyone) so the two
                // read as one feature.
                Button {
                    let text = transcriber.clipboardText
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .disabled(transcriber.segments.isEmpty)
                .help("Copy transcript")
                // Icon-only button: `help` is the hover tooltip and the
                // identifier is test-only — VoiceOver needs its own
                // user-facing name.
                .accessibilityLabel("Copy transcript")
                .accessibilityIdentifier("liveTranscript.copy")
                // Mid-recording SRT export (issue #65): save whatever the
                // live transcript has accumulated so far, without stopping
                // the recording. The finished recording still gets its
                // authoritative .srt sidecar on Stop as before.
                Button {
                    exportLiveSRT()
                } label: {
                    Label("Export SRT…", systemImage: "square.and.arrow.up")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(transcriber.segments.isEmpty ? Color.secondary : Color.accentColor)
                .disabled(transcriber.segments.isEmpty)
                .help("Save the transcript so far as an .srt subtitles file — recording keeps going.")
                .accessibilityIdentifier("liveAI.exportSRT")
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    // LazyVStack (not VStack): a plain VStack lays out
                    // every segment on each invalidation, so per-tick cost
                    // grew ~linearly with recording length. Lazy keeps it
                    // O(visible) — flat regardless of transcript size.
                    LazyVStack(alignment: .leading, spacing: 6) {
                        // .debug, not .log: this fires on every SwiftUI
                        // body invalidation (hundreds per segment), and at
                        // default persistence it accounted for ~79% of a
                        // real user's diagnostic bundle. Debug entries
                        // stream to Console when attached but aren't
                        // persisted into log collect / diagnostics.
                        let _ = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "LiveAIRecordingView")
                            .debug("render segments.count=\(transcriber.segments.count, privacy: .public)")
                        if transcriber.segments.isEmpty {
                            Text("Listening…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: textAlignment)
                                .accessibilityIdentifier("liveTranscript.listening")
                        } else {
                            // Only color speaker labels once there's more
                            // than one distinct speaker to tell apart — a
                            // single-speaker recording keeps the plain
                            // tint color.
                            let hasMultipleSpeakers = transcriber.segments.hasMultipleSpeakers
                            ForEach(transcriber.segments) { seg in
                                TranscriptLineView(segment: seg, language: language,
                                                   useSpeakerColor: hasMultipleSpeakers,
                                                   speakerNames: transcriber.speakerNames,
                                                   // The live transcriber is the only
                                                   // place this name can go: there is no
                                                   // `Recording` in the store yet
                                                   // (`store.add` happens in
                                                   // `stopRecording`), so
                                                   // `RecordingStore.setSpeakerName` —
                                                   // and the `onSpeakerNamed` hook that
                                                   // persists a voice profile — cannot
                                                   // resolve an id to name.
                                                   //
                                                   // The map is handed to
                                                   // `onRecordingFinalized` at stop and
                                                   // applied through `setSpeakerName`
                                                   // there, so naming a speaker here does
                                                   // learn their voice (island-io/mila#209)
                                                   // — with ONE persistence trigger. Do
                                                   // not add a profile write at this site:
                                                   // a parallel one is what caused the
                                                   // double-merge fixed in #204, and the
                                                   // embeddings for this recording are not
                                                   // final until the diarizer's queue has
                                                   // drained at stop anyway.
                                                   onAssignName: { raw, name in
                                                       if let name {
                                                           transcriber.speakerNames[raw] = name
                                                       } else {
                                                           transcriber.speakerNames.removeValue(forKey: raw)
                                                       }
                                                   },
                                                   onDelete: { id in
                                                       transcriber.removeSegment(id: id)
                                                   },
                                                   canDelete: liveTranscriptIsSaved)
                                    .frame(maxWidth: .infinity, alignment: textAlignment)
                                // Identifier is applied to the inner Text
                                // inside TranscriptLineView (where SwiftUI
                                // actually creates a staticText a11y node).
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id("transcript-body")
                    // Intentionally NOT setting accessibilityIdentifier
                    // here: when this VStack has a single child SwiftUI
                    // collapses the wrapper into the child's a11y
                    // element, and the parent identifier overrides any
                    // identifier set on the child (e.g. on
                    // `Text("Listening…")` or on each
                    // `Text(segment.text)` inside TranscriptLineView).
                    // The XCUITest queries for `liveTranscript.listening`
                    // / `liveTranscript.segment` were silently failing
                    // because both leaves ended up as
                    // `liveTranscript.container` in the tree. The
                    // identifier was only here for diagnostics and isn't
                    // queried in production.
                    Color.clear.frame(height: 1).id("bottom-anchor")
                }
                // Scroll on BOTH a new line (segments.count) and the
                // in-progress last line growing in place (fullText, which is
                // @Published and recomputed as that segment expands). Both
                // route through `scrollToBottom`, which hops to the next
                // runloop so the just-changed content is laid out FIRST —
                // scrolling synchronously here targets the pre-update height
                // and stops short of the newest words (worse under LazyVStack,
                // whose just-appended row isn't measured yet at this instant).
                .onChange(of: transcriber.segments.count) { _, _ in
                    scrollToBottom(proxy)
                }
                .onChange(of: transcriber.fullText) { _, _ in
                    scrollToBottom(proxy)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.02))
    }

    /// Pin the transcript to its newest line. Deferred off the current update
    /// cycle so the segment that just changed (an appended line, or the
    /// in-progress last line that just grew) is laid out BEFORE we scroll —
    /// a synchronous `scrollTo` inside `onChange` runs in the same update
    /// cycle and lands on the stale, pre-update content height, leaving the
    /// latest words below the fold. The
    /// `bottom-anchor` sits after the LazyVStack (non-lazy, always
    /// measured) so it's a stable scroll target once layout settles.
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        // Debounce: `fullText` changes on every partial-transcript tick (many
        // per second as the in-progress line grows). Firing a fresh
        // `withAnimation` scroll per tick stacks animations and adds
        // main-thread work to the transcript re-render storm. Coalesce to one
        // scroll per short window; deferring also lets the just-changed
        // content lay out first so we land on the newest line.
        pendingScroll?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
        }
        pendingScroll = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    /// Save the accumulated live transcript as an SRT to a user-chosen
    /// location — mid-recording, without stopping (issue #65). The
    /// segment list is snapshotted BEFORE the modal save panel runs, so
    /// the exported file reflects the transcript as of the button press
    /// even though the live loop keeps appending while the panel is up.
    /// Mirrors `RecordingContextMenu.exportSRT` (NSSavePanel + NSAlert on
    /// failure); the suggested filename matches the date-stamped default
    /// title a stopped recording would get.
    private func exportLiveSRT() {
        let snapshot = transcriber.transcriptSegments
        guard !snapshot.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export Subtitles"
        panel.allowedContentTypes = [.init(filenameExtension: "srt") ?? .data]
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        panel.nameFieldStringValue = "Recording · \(f.string(from: Date())).srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try TranscriptExporter.writeSRT(segments: snapshot, to: url,
                                            names: transcriber.speakerNames)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// Inline warning shown while the remote transcription server is unreachable
/// mid-recording (`LiveTranscriber.isConnectionInterrupted`, #355). Purely
/// informational — nothing to dismiss: it goes away by itself once the server
/// answers again, or when the recording stops.
private struct ConnectionInterruptedBanner: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.orange)
            Text("Can't reach the transcription server. Recording continues — the live transcript will catch up when the connection is back.")
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("liveTranscript.connectionInterrupted")
    }
}

/// Single line with a leading bullet. RTL-aware so Hebrew text flows
/// right-to-left with the bullet on the right.
private struct BulletLine: View {
    let text: String
    /// Decided by the AI pane (one verdict for all rows), not per-line —
    /// drives EXPLICIT alignment rather than `\.layoutDirection`, which
    /// mis-measured inside the split view and shoved Hebrew left.
    var isRTL: Bool = false

    var body: some View {
        let bullet = Text("•")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
        let label = Text(text)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
            .multilineTextAlignment(isRTL ? .trailing : .leading)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isRTL { label; bullet } else { bullet; label }
        }
    }
}

private struct ActionItemRow: View {
    let item: ActionItem
    let language: String
    /// Decided once by the AI pane for all items (so they align
    /// consistently), driving EXPLICIT `.trailing` alignment. We do NOT
    /// flip `\.layoutDirection` — that mis-measured inside the split view
    /// / open sidebar and shoved Hebrew action items to the left, which
    /// is the bug this replaces.
    var isRTL: Bool = false
    /// Live speaker names so the metadata line shows the same label the
    /// transcript pane does after a mid-recording rename.
    var speakerNames: [String: String] = [:]

    var body: some View {
        let align: Alignment = isRTL ? .trailing : .leading
        let textAlign: TextAlignment = isRTL ? .trailing : .leading
        let bullet = Text("•")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
        let content = VStack(alignment: isRTL ? .trailing : .leading, spacing: 4) {
            Text(item.text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: align)
                .multilineTextAlignment(textAlign)
            if hasMetadata {
                metadataRow
                    .frame(maxWidth: .infinity, alignment: align)
            }
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isRTL { content; bullet } else { bullet; content }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var metadataRow: some View {
        HStack(spacing: 8) {
            if let speaker = item.speaker {
                Text(speaker.displaySpeakerName(names: speakerNames, language: language))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            if item.timestampSeconds > 0 {
                Text(formatTimestamp(item.timestampSeconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if item.source == .voiceCommand {
                Text("(voice command)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var hasMetadata: Bool {
        item.speaker != nil || item.timestampSeconds > 0 || item.source == .voiceCommand
    }

    private func formatTimestamp(_ s: Double) -> String {
        let total = Int(s.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// Leaf that owns the only dependency on `RecordingMeters`, so the meters'
/// high-frequency @Published updates (elapsed at 5 Hz, micLevel/systemLevel
/// at up to ~50 Hz) re-render ONLY this small Text rather than the whole
/// `LiveAIRecordingView` body (which holds the growing transcript). The
/// mm:ss display rounds to whole seconds, so the extra audio-cadence updates
/// here are cheap and invisible. `session` is still observed for the paused
/// state, which changes only on user action.
private struct RecordingElapsedLabel: View {
    @EnvironmentObject private var session: RecordingSession
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        let t = Int(meters.elapsed.rounded())
        let clock = String(format: "%02d:%02d", t / 60, t % 60)
        // Show "Paused" alongside the (frozen) clock so the user gets clear
        // feedback that capture is suspended. This leaf already observes the
        // session, so folding the paused state in here keeps the larger
        // view body from re-rendering.
        Text(session.state == .paused ? "Paused · \(clock)" : clock)
            .font(.caption.monospacedDigit())
            .foregroundStyle(session.state == .paused ? .orange : .secondary)
    }
}

/// Pause / Resume control for the active recording. Isolated as a leaf that
/// observes `RecordingSession` so its paused-state flip doesn't re-render
/// larger views (which the session's high-frequency level updates would
/// otherwise churn). Pausing drops all audio until resume, so nothing said
/// during the pause is recorded. Used by the Live AI header, Home, and the
/// toolbar recording chip.
struct RecordingPauseButton: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var session: RecordingSession
    /// Icon-only rendering for the compact toolbar chip; labeled pill
    /// everywhere else.
    var compact: Bool = false
    /// Hero sizing, for the Home screen where this sits directly under the
    /// large Record/Stop button and would otherwise look like an afterthought.
    ///
    /// A size knob rather than `.controlSize(.large)` at the call site: this
    /// button uses `.buttonStyle(.plain)` with its own hardcoded padding, and
    /// `controlSize` only reaches the *built-in* styles — against a plain
    /// style it silently does nothing. Same trap as restating `.buttonStyle`
    /// here, and worth an explicit parameter rather than a modifier that
    /// reads as doing something and doesn't.
    var prominent: Bool = false

    var body: some View {
        let paused = session.state == .paused
        Button {
            Task { await actions.togglePause() }
        } label: {
            if compact {
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .foregroundStyle(paused ? Color.accentColor : .primary)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                    Text(paused ? "Resume" : "Pause")
                        .font((prominent ? Font.body : Font.callout).weight(.semibold))
                }
                .padding(.horizontal, prominent ? 16 : 10)
                .padding(.vertical, prominent ? 10 : 6)
                .background(Color.primary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: prominent ? 10 : 8))
            }
        }
        .buttonStyle(.plain)
        // This recording's own stop, not `isFinalizingRecording` — since #356
        // that can be the PREVIOUS recording's drain while this one records.
        .disabled(actions.isStoppingRecording)
        .help(paused ? "Resume recording" : "Pause recording (audio during the pause isn't recorded)")
        .accessibilityLabel(paused ? "Resume recording" : "Pause recording")
        .accessibilityIdentifier(paused ? "recording.resume" : "recording.pause")
    }
}

private struct TranscriptLineView: View {
    let segment: LiveSegment
    let language: String
    /// Whether to color the speaker label per-speaker rather than the
    /// default tint — set by the caller once it's seen more than one
    /// distinct speaker across the live transcript.
    var useSpeakerColor: Bool = false
    /// User-assigned live speaker names (raw ID → name).
    var speakerNames: [String: String] = [:]
    /// Persists a rename picked from the label's popover mid-recording:
    /// (raw speaker ID, chosen name or nil-to-reset).
    var onAssignName: (String, String?) -> Void = { _, _ in }
    /// Deletes this line from the live transcript. Wired to
    /// `LiveTranscriber.removeSegment(id:)`.
    var onDelete: (UUID) -> Void = { _ in }
    /// Whether a deletion would actually STICK — i.e. whether the live
    /// transcript is the one that gets saved. See `liveTranscriptIsSaved`
    /// in `LiveAIRecordingView`: with auto-segment (VAD) off, the whole
    /// live transcript is provisional and Stop replaces it wholesale with
    /// a fresh batch pass over the WAV, so a deleted line would come
    /// straight back. Offering a destructive control that silently undoes
    /// itself is worse than not offering it.
    var canDelete: Bool = true

    @State private var hovering = false

    var body: some View {
        // Right-click / control-click also offers delete, for when the
        // hover button is easy to miss. The MODIFIER is conditional, not
        // just its content: an empty `.contextMenu {}` still installs a
        // menu, and a right-click that opens nothing reads as a bug.
        if canDelete {
            line.contextMenu {
                Button(role: .destructive) {
                    onDelete(segment.id)
                } label: {
                    Label("Delete line", systemImage: "trash")
                }
            }
        } else {
            line
        }
    }

    private var line: some View {
        // We rely on the PARENT pane's layoutDirection. That mirrors the
        // HStack (speaker badge ends up on the right in RTL, text fills
        // the remaining space leftward) without us having to flip
        // alignment per child. Per-line we still override layoutDirection
        // when the line's text is the opposite of the pane (mixed-language
        // calls — a single English aside inside a Hebrew conversation
        // should still display LTR within its own line).
        let lineRTL = segment.text.isPredominantlyRTL || RecordingLanguage.isRTL(code: language)
        // Outer HStack stays LTR so the trash control is always the
        // physical trailing child. Inner stack owns lineRTL for speaker
        // + text; putting the button inside that stack would mirror it
        // onto the leading edge. The button stays in layout (opacity
        // only) so rows don't jump, but is removed from hit-testing and
        // VoiceOver until hover.
        return HStack(alignment: .top, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                if let sp = segment.speaker {
                    SpeakerLabelButton(
                        rawID: sp,
                        names: speakerNames,
                        language: language,
                        color: useSpeakerColor ? sp.speakerColor(names: speakerNames) : Color.accentColor,
                        font: .caption.weight(.semibold),
                        onAssign: { name in onAssignName(sp, name) }
                    )
                    .frame(minWidth: 96, alignment: .leading)
                } else {
                    Color.clear.frame(width: 96, height: 1)
                }
                Text(segment.text)
                    .font(.callout)
                    .foregroundStyle(segment.stable ? .primary : .secondary)
                    .italic(!segment.stable)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    // Put the identifier on the leaf Text so XCUITest's
                    // `.staticTexts.matching(identifier:)` finds it. The
                    // outer wrapper-level identifier was a no-op (SwiftUI
                    // didn't materialize an a11y node there).
                    .accessibilityIdentifier("liveTranscript.segment")
            }
            .environment(\.layoutDirection, lineRTL ? .rightToLeft : .leftToRight)
            if canDelete {
                deleteButton
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
                    .accessibilityHidden(!hovering)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var deleteButton: some View {
        Button {
            onDelete(segment.id)
        } label: {
            Image(systemName: "trash")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help("Delete this line from the transcript")
        .accessibilityLabel("Delete line")
        .accessibilityIdentifier("liveTranscript.deleteLine")
    }
}

private struct ThinkingIndicator: View {
    let isThinking: Bool

    var body: some View {
        HStack(spacing: 6) {
            // Use AppKit's indeterminate spinner while thinking instead of a
            // SwiftUI `.repeatForever` scaleEffect. The old pulse animation
            // never stopped (a repeatForever keyed on a @State `pulse` keeps
            // interpolating regardless of the current `isThinking`), which
            // pinned the main thread: SwiftUI re-ran the animation + layout
            // pipeline every frame, cascading into a full re-layout of the
            // whole recording screen — including the transcript ScrollView —
            // at ~60fps even at idle (confirmed via a process sample: a
            // continuous AnimatableAttribute/NSHostingView.layout storm).
            // NSProgressIndicator animates in its own layer and does NOT
            // drive the SwiftUI view graph, so it spins for free.
            if isThinking {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 8, height: 8)
            } else {
                Circle()
                    .fill(Color.gray.opacity(0.5))
                    .frame(width: 8, height: 8)
            }
            Text(isThinking ? "Thinking…" : "Idle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
