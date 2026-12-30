import SwiftUI

/// Home: record, or go back to something recent (#502). One primary button,
/// what it will record next to it, and the latest recordings below.
struct HomeView: View {
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var hotkeys: HotkeySettings
    @EnvironmentObject private var calendarEvents: CalendarEvents
    /// Observed so the Record button can show a one-time-setup
    /// spinner while CoreML compiles the encoder mlmodelc (~13s on
    /// M-series the very first time). See
    /// `TranscriptionService.isPreparingModel`.
    @EnvironmentObject private var transcription: TranscriptionService

    @Binding var selection: SidebarSelection?

    /// User's preference for capturing the system's audio mix. Defaults
    /// to ON because the main use case is meeting / content
    /// transcription. Paired with `recordMicrophone` below: together they
    /// select the source (mic+app = meeting, mic-only = microphone,
    /// app-only = system audio). The choice sticks across launches.
    @AppStorage("home.record.withSystemAudio") private var withSystemAudio: Bool = true

    /// User's preference for capturing the microphone. Defaults to ON.
    /// OFF while app audio is ON records system audio only, which is what
    /// you want for a meeting or video you're only listening to.
    @AppStorage("home.record.microphone") private var recordMicrophone: Bool = true

    /// At least one source must be on to record. The menu can't produce
    /// "neither", but the two toggles older versions had could, and that
    /// choice is still in the user's defaults.
    private var canRecord: Bool { recordMicrophone || withSystemAudio }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                VStack(alignment: .leading, spacing: 18) {
                    Text(actions.isRecording ? "Recording" : "Ready to record")
                        .font(Theme.pageTitle)
                        .tracking(-0.4)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                    recordRow
                    if let statusLine {
                        Text(statusLine)
                            .font(Theme.small)
                            .foregroundStyle(Theme.muted)
                    }
                    if actions.isRecording {
                        // Home is the recording screen in Live AI background
                        // mode, or with "Transcribe while recording" off, so
                        // a dead microphone (#451) has to show here too.
                        SilentMicrophoneBanner()
                        RecordingWarningBanner()
                        recordingDestination
                    }
                }
                HomeSetupCard()
                ComingUpSection(join: joinAndRecord, canRecord: actions.canStartMeetingRecording)
                RecentRecordings(selection: $selection)
                dictationHint
            }
            .padding(.horizontal, 28)
            .padding(.top, 6)
            .padding(.bottom, 40)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func joinAndRecord(_ event: CalendarEvent) {
        Task {
            await actions.joinAndRecord {
                calendarEvents.willRecord(event)
                if let link = event.joinLink { NSWorkspace.shared.open(link) }
            }
        }
    }

    // MARK: Record

    /// The menus go below the button when the window is too narrow.
    private var recordRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                recordButtons
                if !actions.isRecording { recordMenus }
                // "Starting…" with its spinner is 26 wider than "Record".
                // Room for it is kept, or a click could move the menus.
                Spacer(minLength: actions.isStartingRecording ? 12 : 38)
                importButton
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    recordButtons
                    Spacer(minLength: 12)
                    importButton
                }
                if !actions.isRecording {
                    // Their icons in line with the page's text.
                    HStack(spacing: 8) { recordMenus }.padding(.leading, -12)
                }
            }
        }
    }

    @ViewBuilder
    private var recordButtons: some View {
        RecordButton(isBig: true)
            .accessibilityIdentifier("home.record.hero")
        if actions.isRecording {
            RecordingPauseButton(prominent: true)
            RecordingClock().padding(.leading, 6)
        }
    }

    private var recordMenus: some View {
        // Frozen from the accepted click onwards, not just from
        // `.recording`: the language and source were chosen at the
        // click, and changing them mid-bring-up would show a choice
        // other than the one actually coming up.
        Group {
            RecordingLanguageMenu()
            RecordingSourceMenu(microphone: $recordMicrophone, appAudio: $withSystemAudio)
        }
        .disabled(actions.isStartingRecording)
    }

    /// Says why the button can't be pressed. Nothing to explain otherwise.
    private var statusLine: String? {
        if actions.modelPreparationBlocksRecordStart {
            return transcription.preparationStatus ?? "One-time setup, about 15 seconds."
        }
        // Keyed off the source actually being started, not the menu: ⌘N and
        // the meeting prompt bring the mic up whatever the menu says (#321).
        switch actions.startingSource {
        case .microphone, .meeting: return "Waiting for the microphone…"
        case .systemAudio, .voiceMemo: return "Setting up audio capture…"
        case nil: break
        }
        if !canRecord { return "Choose what to record first." }
        return nil
    }

    private var importButton: some View {
        Button {
            Task { await actions.openFiles() }
        } label: {
            HStack(spacing: 7) {
                MilaIcon.importFile.view(size: 16)
                Text("Import a file")
            }
        }
        .buttonStyle(.milaPlain)
        .fixedSize()
        .help("Transcribe an audio or video file. To make subtitles for a video, use File → Subtitle a Video.")
        .accessibilityIdentifier("home.import")
    }

    // MARK: Where it goes

    /// Folder and name for the recording in progress, applied when it is
    /// saved. The live recording screen has the same two.
    private var recordingDestination: some View {
        HStack(spacing: 8) {
            Text("Save to")
                .foregroundStyle(Theme.muted)
            NextRecordingFolderPicker(accessibilityID: "home.record.folder.menu")
            Text("as")
                .foregroundStyle(Theme.muted)
            NextRecordingMeetingNameField(placeholder: "Add a name (optional)",
                                          accessibilityID: "home.record.meetingName")
                .textFieldStyle(.plain)
                .frame(maxWidth: 260)
        }
        .font(Theme.small)
    }

    /// Reminder of the two global dictation shortcuts, read live so a rebind
    /// in Settings shows here without a restart.
    private var dictationHint: some View {
        HStack(spacing: 6) {
            Text("Dictate anywhere:")
            Text("English \(hotkeys.binding(for: .dictateEnglish).displayName)")
                .foregroundStyle(Theme.ink)
            Text("·")
            Text("Hebrew \(hotkeys.binding(for: .dictateHebrew).displayName)")
                .foregroundStyle(Theme.ink)
        }
        .font(Theme.small)
        .foregroundStyle(Theme.muted)
        .help("Press these shortcuts anywhere in macOS to dictate. Configure in Settings → General.")
        .accessibilityIdentifier("home.dictation.hint")
    }
}

/// Record, or Stop while recording. Home shows it big; every other page has
/// a small one in the toolbar.
///
/// Disabled only while a press can't work: the brief stop that closes the
/// previous recording's WAV (the rest of that recording's work carries on
/// in the background, #356), the capture bring-up, which can take ~6 s on
/// a Bluetooth mic (#291) and must not run twice (#293), and a model load
/// that would leave the recording with no transcript.
struct RecordButton: View {
    var isBig = false

    @EnvironmentObject private var actions: QuickActionsController
    @AppStorage("home.record.withSystemAudio") private var withSystemAudio = true
    @AppStorage("home.record.microphone") private var recordMicrophone = true

    var body: some View {
        Button {
            Task { await actions.toggleRecord(microphone: recordMicrophone, appAudio: withSystemAudio) }
        } label: {
            HStack(spacing: 7) {
                recordIcon
                Text(recordTitle)
            }
        }
        .buttonStyle(MilaButtonStyle(kind: .primary, height: isBig ? Theme.Height.bigButton : Theme.Height.button))
        .disabled(actions.isStoppingRecording || actions.isStartingRecording
                  || actions.modelPreparationBlocksRecordStart || !(recordMicrophone || withSystemAudio))
    }

    /// Same footprint in every state, so the button doesn't jump.
    @ViewBuilder
    private var recordIcon: some View {
        if actions.modelPreparationBlocksRecordStart {
            spinner.accessibilityIdentifier("home.record.preparing.spinner")
        } else if actions.isStartingRecording {
            // Its own identifier so a UI test can tell the two waits apart.
            spinner.accessibilityIdentifier("home.record.starting.spinner")
        } else if actions.isRecording {
            RoundedRectangle(cornerRadius: 3).fill(.white).frame(width: 11, height: 11)
        } else {
            Circle().fill(Theme.recordDot).frame(width: 9, height: 9)
        }
    }

    private var spinner: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .controlSize(.small)
            .environment(\.colorScheme, .dark)
    }

    private var recordTitle: String {
        // Only a load that would refuse the record start shows as
        // "Preparing": in batch-only mode the model loads on demand after
        // every Stop, and recording is allowed meanwhile.
        if actions.modelPreparationBlocksRecordStart { return "Preparing…" }
        if actions.isStoppingRecording { return "Finalizing…" }
        if actions.isStartingRecording { return "Starting…" }
        return actions.isRecording ? "Stop" : "Record"
    }
}

/// Language of the next recording.
struct RecordingLanguageMenu: View {
    @EnvironmentObject private var languageSettings: RecordingLanguageSettings

    var body: some View {
        Menu {
            RecordingLanguagePicker()
        } label: {
            MenuLabel(icon: .language, text: languageSettings.current.displayName)
        }
        .milaMenu(.milaPlain)
        .fixedSize()
        .disabled(languageSettings.isManaged(.recordingLanguage))
        .help(languageSettings.recordingLanguageHelp)
        .accessibilityIdentifier("home.record.language.menu")
    }
}

/// What the next recording captures, and which microphone it uses.
private struct RecordingSourceMenu: View {
    @Binding var microphone: Bool
    @Binding var appAudio: Bool

    @EnvironmentObject private var inputSettings: AudioInputSettings
    @ObservedObject private var microphones = InputDeviceList.shared

    private enum Source: String, CaseIterable, Identifiable {
        case both = "Mic and app audio"
        case microphone = "Microphone only"
        case appAudio = "App audio only"
        var id: String { rawValue }
    }

    private var source: Binding<Source?> {
        Binding {
            switch (microphone, appAudio) {
            case (true, true): return .both
            case (true, false): return .microphone
            case (false, true): return .appAudio
            case (false, false): return nil
            }
        } set: { new in
            guard let new else { return }
            microphone = new != .appAudio
            appAudio = new != .microphone
        }
    }

    var body: some View {
        Menu {
            Picker("Record", selection: source) {
                ForEach(Source.allCases) { Text($0.rawValue).tag(Source?.some($0)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Menu("Microphone") {
                InputDeviceMenuItems()
            }
            .disabled(!microphone)
        } label: {
            MenuLabel(icon: .mic, text: source.wrappedValue?.rawValue ?? "Choose what to record")
        }
        .milaMenu(.milaPlain)
        .fixedSize()
        .help("App audio is everything playing on this Mac, such as the other people in a meeting.")
        .accessibilityIdentifier("home.record.source.menu")
        .onAppear { microphones.refresh() }
    }
}

/// The latest recordings, grouped by day. Its own view so the recording and
/// model state Home observes doesn't rebuild the list.
private struct RecentRecordings: View {
    @Binding var selection: SidebarSelection?
    @EnvironmentObject private var store: RecordingStore

    private static let limit = 10

    var body: some View {
        // Newest first already; stop at the limit instead of filtering the
        // whole library on every store change.
        let recent = Array(store.recordings.lazy.filter { !$0.isTrashed }.prefix(Self.limit))
        if recent.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("No recordings yet")
                    .font(Theme.sectionHeading)
                    .foregroundStyle(Theme.ink)
                Text("Press Record, or import a file. Your recordings show up here.")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
            }
        } else {
            VStack(alignment: .leading, spacing: 30) {
                ForEach(bucketByDate(recent), id: \.label) { bucket in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(bucket.label)
                            .font(Theme.sectionHeading)
                            .foregroundStyle(Theme.ink)
                            .accessibilityAddTraits(.isHeader)
                        VStack(spacing: 0) {
                            ForEach(bucket.items) { rec in
                                RecentRow(recording: rec, selection: $selection)
                                if rec.id != bucket.items.last?.id {
                                    Theme.line.frame(height: 1)
                                }
                            }
                        }
                        .groupedList()
                    }
                }
                Button("Show all recordings") { selection = .defaultFolder }
                    .buttonStyle(.milaPlain)
                    // The plain button's side padding would push its text
                    // off the column's left edge.
                    .padding(.leading, -12)
                    .padding(.top, -14)
                    .accessibilityIdentifier("home.recent.showAll")
            }
        }
    }
}

private struct RecentRow: View {
    let recording: Recording
    @Binding var selection: SidebarSelection?

    var body: some View {
        RecordingRow(recording: recording, selection: $selection) { showsButtons in
            RecordingRowLabel(recording: recording, showsFolder: !showsButtons)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { selection = .recording(recording.id) }
                .accessibilityIdentifier("home.recent.\(recording.title)")
        }
        .onTapGesture { selection = .recording(recording.id) }
        .draggable(RecordingDragPayload(id: recording.id))
    }
}
