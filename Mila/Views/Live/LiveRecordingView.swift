import SwiftUI
import AppKit
import OSLog
import TranscriptionCore

/// Home while a recording runs: the transcript as it is heard. The controls
/// are in the window's toolbar (`LiveToolbarStatus`, `LiveToolbarActions`).
///
/// Observes neither `RecordingSession` nor `RecordingMeters`: they publish at
/// audio cadence, and this body holds the growing transcript (#280). Leaves
/// read them.
struct LiveRecordingView: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var transcriber: LiveTranscriber
    @EnvironmentObject private var visuals: VisualsHub

    var body: some View {
        VStack(spacing: 0) {
            // Sets the recording's controls apart from the page.
            Theme.line.frame(height: 1)
            LiveNotices()
            // While the previous recording's Stop still owns the live pipeline
            // (#356), the transcriber holds the LAST meeting. Showing it here
            // would present it as this one, and an edit would change it.
            if actions.isAwaitingLivePipeline {
                handover
            } else {
                LiveContent(visuals: visuals.live, hub: visuals)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The transcript, or the drawing with the transcript beside it.
    private struct LiveContent: View {
        @ObservedObject var visuals: VisualsController
        let hub: VisualsHub
        // Read through the hub, observed here.
        @EnvironmentObject private var llmSettings: LLMSettings
        @State private var showsTranscript = true
        /// In a window too narrow for both, the drawing shows until the user
        /// asks for the transcript.
        @State private var showsTranscriptAlone = false

        var body: some View {
            if visuals.isOpen, hub.canDraw {
                GeometryReader { space in
                    let bothFit = space.size.width >= 720
                    let transcript = bothFit ? $showsTranscript : $showsTranscriptAlone
                    HStack(spacing: 0) {
                        if bothFit || !transcript.wrappedValue {
                            LiveCanvas(visuals: visuals, showsTranscript: transcript)
                        }
                        if transcript.wrappedValue {
                            if bothFit { Theme.line.frame(width: 1) }
                            LiveTranscriptPane { transcript.wrappedValue = false }
                                .frame(width: bothFit ? 317 : nil)
                        }
                    }
                }
                .onDisappear { showsTranscriptAlone = false }
            } else {
                LiveTranscriptPane()
            }
        }
    }

    private var handover: some View {
        PageMessage(title: "Finishing the previous recording",
                    detail: "This one is already recording. Its transcript appears in a moment, from the start.") {
            ProgressView().controlSize(.small)
        }
        .padding(.top, 20)
        .accessibilityIdentifier("liveTranscript.awaitingPipeline")
    }
}

/// What is wrong with the recording right now, above the transcript. Renders
/// nothing when all is well.
private struct LiveNotices: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var transcriber: LiveTranscriber

    var body: some View {
        VStack(spacing: 8) {
            if transcriber.isConnectionInterrupted, !actions.isAwaitingLivePipeline {
                RecordingNotice(icon: "wifi.exclamationmark",
                                title: "Can't reach the transcription server",
                                message: "Recording continues. The transcript catches up when the connection is back.")
                    .accessibilityIdentifier("liveTranscript.connectionInterrupted")
            }
            SilentMicrophoneBanner()
            RecordingWarningBanner()
        }
        .pageColumn()
    }
}

/// A problem with the recording that is running, on the page.
struct RecordingNotice: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.ink)
                Text(message)
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.red.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Transcript

/// The live transcript: the whole page, or a panel beside the drawing.
struct LiveTranscriptPane: View {
    /// Set when the transcript is a panel that can be closed.
    var onClose: (() -> Void)?

    @EnvironmentObject private var transcriber: LiveTranscriber
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings
    @EnvironmentObject private var liveAISettings: LiveAISettings
    @State private var pendingScroll: DispatchWorkItem?

    private var language: String { languageSettings.current.rawValue }
    private var isPanel: Bool { onClose != nil }

    /// Whether the transcript on screen is the one that gets saved: the same
    /// check as `vadActive` in `QuickActionsController.stopRecording`. With
    /// auto-segment off, Stop transcribes the whole file again, so a deleted
    /// line would come back. Deleting isn't offered then
    /// (`bugbot-rules/deleted-data-stays-deleted.md`).
    private var isSaved: Bool { liveAISettings.useVAD }

    /// Read from the text: the language menu may not have been set before
    /// pressing Record.
    private var isRTL: Bool {
        transcriber.fullText.isEmpty ? languageSettings.current.isRTL : transcriber.fullText.isPredominantlyRTL
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            transcript
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text("Transcript")
                .font(Theme.sectionHeading)
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !transcriber.segments.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(transcriber.clipboardText, forType: .string)
                } label: { MilaIcon.copy.view(size: 15) }
                    .buttonStyle(.milaIcon)
                    .help("Copy the transcript so far")
                    .accessibilityLabel("Copy transcript")
                    .accessibilityIdentifier("liveTranscript.copy")
            }
            if let onClose {
                Button(action: onClose) { MilaIcon.close.view(size: 15) }
                    .buttonStyle(.milaIcon)
                    .help("Hide transcript")
                    .accessibilityLabel("Hide transcript")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 44)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                lines
                    .padding(.bottom, 20)
                    .padding(.horizontal, isPanel ? 16 : 28)
                    .frame(maxWidth: isPanel ? .infinity : 760)
                    .frame(maxWidth: .infinity)
                Color.clear.frame(height: 1).id("bottom-anchor")
            }
            // A new line, and the last line growing in place.
            .onChange(of: transcriber.segments.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: transcriber.fullText) { _, _ in scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    /// Lazy, so a tick costs what is visible, not the whole meeting. No
    /// accessibility identifier here: with one child SwiftUI merges the two
    /// and the parent's wins.
    private var lines: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            // Debug only: this fires on every update.
            let _ = Logger(subsystem: "io.island.whisper.IslandWhisper", category: "LiveRecordingView")
                .debug("render segments.count=\(transcriber.segments.count, privacy: .public)")
            if transcriber.segments.isEmpty {
                Text("Listening…")
                    .font(Theme.text)
                    .foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
                    .padding(.vertical, 6)
                    .accessibilityIdentifier("liveTranscript.listening")
            } else {
                let hasMultipleSpeakers = transcriber.segments.hasMultipleSpeakers
                let names = transcriber.shownNames
                ForEach(transcriber.segments) { segment in
                    LiveLine(segment: segment,
                             language: language,
                             useSpeakerColor: hasMultipleSpeakers,
                             speakerNames: names,
                             // Only the live transcriber can hold this name:
                             // there is no recording in the store yet. Stop
                             // applies it through `setSpeakerName`, which also
                             // teaches the voice (#209). Don't write a voice
                             // profile here too, that merged it twice (#204).
                             onAssignName: { transcriber.nameSpeaker($0, $1) },
                             onDelete: isSaved ? { transcriber.removeSegment(id: segment.id) } : nil)
                }
            }
        }
    }

    /// One scroll per short window, after the line that changed has its size:
    /// the text changes many times a second.
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        pendingScroll?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) }
        }
        pendingScroll = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }
}

/// One line: who and what, with the time at its end.
private struct LiveLine: View {
    let segment: LiveSegment
    let language: String
    let useSpeakerColor: Bool
    let speakerNames: [String: String]
    /// (raw speaker ID, chosen name or nil to reset)
    let onAssignName: (String, String?) -> Void
    /// Nil when a deletion wouldn't last.
    let onDelete: (() -> Void)?

    @State private var hovering = false
    @State private var isNaming = false

    private static let speakerLink = URL(string: "mila-speaker:rename")!

    /// Per line: one English remark in a Hebrew call still reads left to right.
    private var isRTL: Bool { segment.text.isPredominantlyRTL }

    var body: some View {
        // The modifier is conditional, not its content: an empty context menu
        // still opens, showing nothing.
        if let onDelete {
            line.contextMenu { Button("Delete line", role: .destructive, action: onDelete) }
        } else {
            line
        }
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(content)
                .font(Theme.text)
                .lineSpacing(3)
                .foregroundStyle(segment.stable ? Theme.ink : Theme.muted)
                .tint(segment.speaker.map { useSpeakerColor ? $0.speakerColor(names: speakerNames) : Theme.accent })
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.openURL, OpenURLAction { _ in
                    isNaming = true
                    return .handled
                })
                .popover(isPresented: $isNaming,
                         attachmentAnchor: .point(isRTL ? .topTrailing : .topLeading), arrowEdge: .bottom) {
                    if let raw = segment.speaker {
                        SpeakerNamePicker(defaultLabel: raw.friendlySpeakerLabel(language: language),
                                          currentName: speakerNames[raw],
                                          onAssign: { onAssignName(raw, $0) })
                    }
                }
                .accessibilityActions {
                    if segment.speaker != nil { Button("Rename speaker") { isNaming = true } }
                }
                .accessibilityIdentifier("liveTranscript.segment")
            time
        }
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    /// The trash button takes the time's place on hover, so rows don't move.
    private var time: some View {
        Text(formatDuration(segment.startSeconds))
            .font(Theme.small.monospacedDigit())
            .foregroundStyle(Theme.muted)
            .fixedSize()
            .opacity(hovering && onDelete != nil ? 0 : 1)
            .overlay {
                if let onDelete, hovering {
                    Button(action: onDelete) { MilaIcon.trash.view(size: 15) }
                        .buttonStyle(.milaIcon)
                        .help("Delete this line")
                        .accessibilityLabel("Delete line")
                        .accessibilityIdentifier("liveTranscript.deleteLine")
                }
            }
    }

    private var content: AttributedString {
        guard let raw = segment.speaker else { return AttributedString(segment.text) }
        var name = AttributedString(raw.displaySpeakerName(names: speakerNames, language: language))
        name.font = .system(size: 14, weight: .semibold)
        name.link = Self.speakerLink
        // A Latin name must not turn a Hebrew line around.
        return AttributedString(isRTL ? "\u{200F}" : "") + name + AttributedString("  " + segment.text)
    }
}
