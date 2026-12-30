import SwiftUI
import AppKit
import TranscriptionCore

/// The leading side of the toolbar while the live page is open: the red dot,
/// the time and the recording's name.
struct LiveToolbarStatus: View {
    var body: some View {
        HStack(spacing: 10) {
            RecordingClock()
            LiveNameField()
        }
        .padding(.horizontal, 8)
        // Without a group the toolbar gives everything in here the first
        // one's label, as it was when the page opened: "Recording, 0:00".
        .accessibilityElement(children: .contain)
    }
}

/// The blinking dot and the running time. A leaf: the meters publish at audio
/// cadence.
struct RecordingClock: View {
    @EnvironmentObject private var session: RecordingSession
    @EnvironmentObject private var meters: RecordingMeters

    var body: some View {
        let paused = session.state == .paused
        HStack(spacing: 8) {
            RecordingDot(isLive: !paused)
            Text(formatDuration(meters.elapsed))
                .font(Theme.text.monospacedDigit())
                .foregroundStyle(paused ? Theme.muted : Theme.ink)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(paused ? "Paused at \(formatDuration(meters.elapsed))"
                                   : "Recording, \(formatDuration(meters.elapsed))")
    }
}

/// Blinks through Core Animation: a SwiftUI animation that repeats forever
/// lays the whole recording page out again on every frame.
struct RecordingDot: NSViewRepresentable {
    var isLive = true
    var size: CGFloat = 9

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let layer = view.layer else { return }
        layer.cornerRadius = size / 2
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = (isLive ? Theme.redNSColor : NSColor.secondaryLabelColor).cgColor
        }
        let blinks = isLive && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !blinks {
            layer.removeAnimation(forKey: "blink")
        } else if layer.animation(forKey: "blink") == nil {
            let blink = CABasicAnimation(keyPath: "opacity")
            blink.fromValue = 1
            blink.toValue = 0.35
            blink.duration = 0.8
            blink.autoreverses = true
            blink.repeatCount = .infinity
            layer.add(blink, forKey: "blink")
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

/// The recording's name; a click edits it. A field that is always there would
/// take the keyboard when the page opens.
private struct LiveNameField: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var calendar: CalendarEvents
    @EnvironmentObject private var room: ToolbarRoom
    @FocusState private var isFocused: Bool
    @State private var isEditing = false
    @State private var hovering = false

    private var name: String { actions.nextRecordingTitle.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The meeting in the calendar, or "New recording".
    private var placeholder: String {
        let start = Date().addingTimeInterval(-actions.elapsed)
        if case .one(let event) = calendar.cachedMatch(start: start) { return event.title }
        return "New recording"
    }

    var body: some View {
        Group {
            if isEditing {
                NextRecordingMeetingNameField(placeholder: placeholder, accessibilityID: "liveAI.meetingName")
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit { isEditing = false }
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in if !focused { isEditing = false } }
                    .onAppear { isFocused = true }
                    .frame(width: room.liveNameWidth)
            } else {
                Button { isEditing = true } label: {
                    Text(name.isEmpty ? placeholder : name)
                        .lineLimit(1)
                        .frame(maxWidth: room.liveNameWidth, alignment: .leading)
                        .fixedSize()
                        .frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Name this recording")
                .accessibilityIdentifier("liveAI.meetingName.edit")
            }
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(isEditing || hovering ? Theme.hover : .clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        .onHover { hovering = $0 }
    }
}

/// The trailing side of the toolbar while the live page is open.
struct LiveToolbarActions: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var room: ToolbarRoom

    var body: some View {
        HStack(spacing: 8) {
            LiveMoreMenu()
            LiveVisualsButton(compact: room.hasShortLiveActions)
            RecordingPauseButton(compact: room.hasShortLiveActions)
            Button("Stop") { Task { await actions.stopRecording() } }
                .buttonStyle(.milaPrimary)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(actions.isStoppingRecording)
                .help("Stop recording")
                .accessibilityIdentifier("liveAI.stop")
        }
    }
}

/// What is needed now and then during a recording: another microphone, the
/// folder, background notes, subtitles.
private struct LiveMoreMenu: View {
    @EnvironmentObject private var transcriber: LiveTranscriber
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var liveAISettings: LiveAISettings
    @EnvironmentObject private var llmSettings: LLMSettings
    @ObservedObject private var microphones = InputDeviceList.shared
    @State private var isEditingNotes = false

    var body: some View {
        Menu {
            Menu("Microphone") {
                InputDeviceMenuItems()
            }
            Picker("Folder", selection: $actions.nextRecordingFolder) {
                Text("No folder").tag(String?.none)
                ForEach(store.folders, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .pickerStyle(.menu)
            if llmSettings.isConfigured {
                Button("Notes for the summary…") { isEditingNotes = true }
            }
            Divider()
            Button("Export subtitles…", action: exportSubtitles)
                .disabled(transcriber.segments.isEmpty)
        } label: {
            MilaIcon.more.menuLabel(size: 16)
        }
        .milaMenu(.milaIcon)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("More")
        .accessibilityIdentifier("liveAI.more")
        .onAppear { microphones.refresh() }
        .popover(isPresented: $isEditingNotes, arrowEdge: .bottom) {
            LiveNotesEditor(notes: $liveAISettings.meetingContext) { isEditingNotes = false }
        }
    }

    /// The transcript so far, without stopping (#65). Taken before the panel
    /// opens: the meeting goes on behind it.
    private func exportSubtitles() {
        let segments = transcriber.transcriptSegments
        guard !segments.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export subtitles"
        panel.allowedContentTypes = [.init(filenameExtension: "srt") ?? .data]
        panel.nameFieldStringValue = "Recording · \(Date().formatted(date: .abbreviated, time: .shortened)).srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try TranscriptExporter.writeSRT(segments: segments, to: url, names: transcriber.shownNames,
                                            language: transcriber.language)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// An agenda, names or acronyms that help the AI understand this meeting.
private struct LiveNotesEditor: View {
    @Binding var notes: String
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Notes for the summary").font(Theme.sectionHeading)
            DraftTextBox(placeholder: "Agenda, names, acronyms", text: $notes, minHeight: 96, takesFocus: true)
                .onKeyPress(.escape) { close(); return .handled }
                .accessibilityIdentifier("liveAI.context.field")
            Text("Only for this recording. They help the AI spell names and follow the topics, and are not summarized.")
                .font(Theme.small)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.ink)
        .padding(16)
        .frame(width: 340)
    }
}

/// Pauses or resumes. Nothing said while paused is recorded. A leaf: only its
/// own label follows the session's state.
struct RecordingPauseButton: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var session: RecordingSession
    /// Just the icon, for the toolbar's recording chip and a narrow window.
    var compact = false
    /// As tall as Home's big Stop button beside it.
    var prominent = false

    var body: some View {
        let paused = session.state == .paused
        Group {
            if compact {
                button(paused) { icon(paused, size: 15) }.buttonStyle(.milaIcon)
            } else {
                button(paused) {
                    HStack(spacing: 7) {
                        icon(paused, size: 15)
                        Text(paused ? "Resume" : "Pause")
                    }
                }
                .buttonStyle(MilaButtonStyle(kind: .normal,
                                             height: prominent ? Theme.Height.bigButton : Theme.Height.button))
            }
        }
        // This recording's own stop, not `isFinalizingRecording`, which can be
        // the previous recording's (#356).
        .disabled(actions.isStoppingRecording)
        .help(paused ? "Resume recording" : "Pause. Nothing said while paused is recorded")
        .accessibilityLabel(paused ? "Resume recording" : "Pause recording")
        .accessibilityIdentifier(paused ? "recording.resume" : "recording.pause")
    }

    private func icon(_ paused: Bool, size: CGFloat) -> some View {
        (paused ? MilaIcon.play : MilaIcon.pause).view(size: size)
    }

    private func button(_ paused: Bool, @ViewBuilder label: () -> some View) -> some View {
        Button { Task { await actions.togglePause() } } label: { label() }
    }
}
