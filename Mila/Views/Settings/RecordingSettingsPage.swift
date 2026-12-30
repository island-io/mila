import SwiftUI

/// Settings → Recording: the microphone, what happens when a call starts, and
/// how recordings are transcribed.
struct RecordingSettingsPage: View {
    @EnvironmentObject private var input: AudioInputSettings
    @EnvironmentObject private var storage: RecordingStorageSettings
    @EnvironmentObject private var monitor: InputLevelMonitor
    @EnvironmentObject private var actions: QuickActionsController
    @EnvironmentObject private var speechChunking: SpeechChunkingSettings
    @EnvironmentObject private var remote: RemoteTranscriptionSettings
    @EnvironmentObject private var voiceMemos: VoiceMemosSettings

    @ObservedObject private var microphones = InputDeviceList.shared
    @State private var showAdvanced = false

    /// Stands for "whatever macOS uses", because a menu tag can't be nil.
    private static let automatic = "__auto__"

    var body: some View {
        SettingsPage(title: SettingsTab.recording.title) {
            microphone
            LanguageRows().id(SettingsAnchor.languages)
            MeetingAppRows()
            SettingsSwitchRow(title: "Skip long silences",
                              detail: "Avoids repeated or invented text in long pauses. It can miss a very quiet voice.",
                              isOn: $speechChunking.isOn)
                .accessibilityIdentifier("models.speechChunking.toggle")
            transcribeOn
            SettingsSwitchRow(title: "Save without asking for a name",
                              detail: "Mila saves the recording as soon as you stop. You can rename it any time.",
                              isOn: $storage.skipsNamingSheet)
                .accessibilityIdentifier("recordings.skipNamingSheet.toggle")
            SettingsSwitchRow(title: "Import iPhone Voice Memos",
                              detail: "Transcribes the recordings you make on your phone.",
                              showsLine: !voiceMemos.isEnabled,
                              isOn: $voiceMemos.isEnabled)
                .accessibilityIdentifier("voiceMemos.enable.toggle")
            if voiceMemos.isEnabled {
                VoiceMemosOptions()
                    .padding(.bottom, 14)
                SettingsLine()
            }
            SettingsAdvanced(isExpanded: $showAdvanced) {
                RecordingAdvancedOptions()
            }
        }
        .onAppear { microphones.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            microphones.refresh()
            // They may come from System Settings, where they turned it on.
            retryMicrophone()
        }
        .onChange(of: microphones.devices) {
            Task { if !captureOwnsInput { await monitor.microphonesChanged() } }
        }
        // The meter runs only while this page is open. Settings is its own
        // window, so it can't rely on Home starting or stopping it.
        .task { await refreshMonitor() }
        .onDisappear { Task { await monitor.stop() } }
        .onChange(of: input.preferredUID) { _, newValue in
            monitor.preferredUID = newValue
            Task { await monitor.restart() }
        }
        .onChange(of: captureOwnsInput) { _, _ in
            Task { await refreshMonitor() }
        }
    }

    // MARK: Microphone

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Microphone", detail: meterStatus, showsLine: false) {
                SettingsMenu(label: "Microphone", value: microphoneName) {
                    Picker("Microphone", selection: selectedMicrophone) {
                        Text("Automatic").tag(Self.automatic)
                        ForEach(microphones.devices ?? [], id: \.uid) { device in
                            Text(name(of: device)).tag(device.uid)
                        }
                        if let saved = input.preferredUID, !microphones.isListed(saved) {
                            Text(microphones.isUnplugged(saved) ? "Saved microphone (unplugged)" : "Saved microphone").tag(saved)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .accessibilityIdentifier("audio.input.picker")
            }
            if let problem = monitor.problem, !captureOwnsInput {
                microphoneProblem(problem).padding(.bottom, 6)
            } else {
                MicrophoneLevel(isLive: monitor.isRunning && !captureOwnsInput)
                    .padding(.bottom, 14)
            }
            SettingsLine()
        }
    }

    @ViewBuilder
    private func microphoneProblem(_ problem: InputLevelMonitor.Problem) -> some View {
        switch problem {
        case .notAllowed:
            SettingsWarning(text: "Mila isn't allowed to use the microphone. Turn Mila on in System Settings, under Privacy & Security → Microphone. Then quit Mila and open it again.") {
                Button("Open Privacy Settings") { actions.openMicrophoneSettings() }.buttonStyle(.milaNormal)
            }
        case .noMicrophone:
            SettingsWarning("This Mac has no microphone. Connect one to record.")
        case .failed:
            SettingsWarning(text: "This microphone didn't start. Choose another one, or disconnect it and connect it again.") {
                Button("Try again") { Task { await monitor.restart() } }.buttonStyle(.milaNormal)
            }
        }
    }

    private var selectedMicrophone: Binding<String> {
        Binding(get: { input.preferredUID ?? Self.automatic },
                set: { input.preferredUID = $0 == Self.automatic ? nil : $0 })
    }

    private var microphoneName: String {
        guard let saved = input.preferredUID else { return "Automatic" }
        if let device = microphones.devices?.first(where: { $0.uid == saved }) { return name(of: device) }
        return microphones.isUnplugged(saved) ? "Unplugged" : "Saved microphone"
    }

    private func name(of device: AudioDeviceManager.Device) -> String {
        device.isVirtual ? "\(device.name) (virtual)" : device.name
    }

    /// True from the click on Record, not only once audio arrives (#321).
    private var captureOwnsInput: Bool { actions.isRecording || actions.isStartingRecording }

    private var meterStatus: String? {
        if captureOwnsInput { return "The level pauses while you record" }
        // Said below, with what to do.
        if monitor.problem != nil { return nil }
        return monitor.isRunning ? "Say something. The bar should move." : "Starting the microphone"
    }

    private func refreshMonitor() async {
        if captureOwnsInput {
            await monitor.stop()
        } else {
            await monitor.start()
        }
    }

    /// Only after a problem: a page that was closed has none, so this never
    /// opens the microphone behind it.
    private func retryMicrophone() {
        guard monitor.problem != nil else { return }
        Task { await refreshMonitor() }
    }

    // MARK: Transcribe on

    private var transcribeOn: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Transcribe on",
                        detail: "Your audio stays here unless you choose a server",
                        managed: remote.isManaged(.backend) ? .backend : nil,
                        showsLine: remote.backend == .local) {
                SettingsMenu(label: "Transcribe on", value: name(of: remote.backend)) {
                    Picker("Transcribe on", selection: $remote.backend) {
                        ForEach(TranscriptionBackend.allCases) { Text(name(of: $0)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .disabled(remote.isManaged(.backend))
                .accessibilityIdentifier("models.backend.picker")
            }
            if remote.backend == .remote {
                TranscriptionServerFields(remote: remote)
                    .padding(.bottom, 16)
                SettingsLine()
            }
        }
    }

    private func name(of backend: TranscriptionBackend) -> String {
        backend == .local ? "This Mac" : "A server"
    }
}

/// The only view here that reads the level, which changes about 47 times a
/// second, so nothing else redraws with it.
private struct MicrophoneLevel: View {
    @EnvironmentObject private var inputLevel: InputLevelMeter
    let isLive: Bool

    var body: some View {
        LevelMeterView(level: inputLevel.level, isLive: isLive)
            .frame(maxWidth: .infinity)
    }
}

/// One row per meeting app: ask, record by itself, or nothing.
private struct MeetingAppRows: View {
    @EnvironmentObject private var meetings: MeetingDetectionSettings

    var body: some View {
        ForEach(MeetingDetector.supportedApps, id: \.bundleID) { app in
            SettingsRow(title: app.displayName, detail: detail(for: app)) {
                SettingsMenu(label: app.displayName, value: name(of: mode(of: app))) {
                    Picker(app.displayName, selection: binding(for: app)) {
                        ForEach(MeetingDetectionSettings.AppMode.allCases, id: \.self) {
                            Text(name(of: $0)).tag($0)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .disabled(isLocked)
                .accessibilityIdentifier("meetings.mode.\(app.bundleID)")
            }
        }
        if meetings.isManaged(.meetingDetectionEnabled) {
            ManagedSettingNote(field: .meetingDetectionEnabled).padding(.vertical, 8)
        } else if meetings.appModesAreManaged {
            ManagedSettingNote(path: "meetingDetection.appModes").padding(.vertical, 8)
        }
    }

    /// An organization that forces detection on still leaves the choice per
    /// app open; one that forces it off leaves nothing to choose.
    private var isLocked: Bool {
        meetings.appModesAreManaged
            || (meetings.isManaged(.meetingDetectionEnabled) && !meetings.enabled)
    }

    private func mode(of app: MeetingDetector.App) -> MeetingDetectionSettings.AppMode {
        meetings.effectiveMode(forBundleID: app.bundleID)
    }

    private func binding(for app: MeetingDetector.App) -> Binding<MeetingDetectionSettings.AppMode> {
        Binding(get: { mode(of: app) },
                set: { meetings.chooseMode($0, forBundleID: app.bundleID,
                                           among: MeetingDetector.supportedApps.map(\.bundleID)) })
    }

    private func name(of mode: MeetingDetectionSettings.AppMode) -> String {
        switch mode {
        case .ask: return "Ask me"
        case .auto: return "Record by itself"
        case .off: return "Off"
        }
    }

    private func detail(for app: MeetingDetector.App) -> String {
        var text = "When a call starts"
        if let more = app.alsoCovers { text += ". Also covers \(more)" }
        if mode(of: app) == .auto {
            text += ". You get 10 seconds to cancel"
            if #unavailable(macOS 14.4) { text += ". On this version of macOS, Mila may ask instead" }
        }
        return text
    }
}

// MARK: - Advanced

private struct RecordingAdvancedOptions: View {
    @EnvironmentObject private var input: AudioInputSettings
    @EnvironmentObject private var liveAI: LiveAISettings
    @EnvironmentObject private var manager: ModelManager

    var body: some View {
        SettingsSwitchRow(title: "Raise a quiet microphone",
                          detail: "Makes low speech louder while you record.",
                          isOn: $input.adaptiveGainEnabled)
        if !liveAI.isHardwareCapable {
            SettingsSwitchRow(title: "Transcribe live on this Mac anyway",
                              detail: "This Mac may be too slow. If the transcript falls behind, turn this off.",
                              isOn: $liveAI.forceLiveAIOnLowEndHardware)
                .accessibilityIdentifier("liveAI.forceOnLowEndHardware.toggle")
        }
        SettingsSwitchRow(title: "Transcribe while recording",
                          detail: "Turn off to keep the Mac quiet during calls. Mila then transcribes after you stop.",
                          isOn: $liveAI.transcribeWhileRecording)
            .disabled(!liveAI.isLiveAIAvailable)
            .accessibilityIdentifier("liveAI.transcribeWhileRecording.toggle")
        SettingsSwitchRow(title: "Stay on Home while recording",
                          detail: "The live transcript stays hidden and is saved when you stop.",
                          isOn: $liveAI.backgroundMode)

        SettingsHeading("Speech models")
        SettingsNote("Hebrew has its own model. The other one is for English and every other language. Both download the first time you open Mila.")
        ForEach(WhisperModel.all) { SpeechModelRow(model: $0) }
        ForEach(manager.lastDownloadErrors.keys.sorted(), id: \.self) { name in
            if let error = manager.lastDownloadErrors[name] {
                SettingsWarning(text: error) {
                    Button("Dismiss") { manager.lastDownloadErrors[name] = nil }
                        .buttonStyle(.milaNormal)
                }
                .accessibilityIdentifier("models.download.error.\(name)")
            }
        }

        SettingsHeading("Live transcript")
        SettingsSwitchRow(title: "Cut at pauses",
                          detail: "Transcribes sentence by sentence instead of on a timer.",
                          isOn: $liveAI.useVAD)
        if liveAI.useVAD {
            SettingsSwitchRow(title: "Ignore background noise",
                              detail: "Skips parts where nobody speaks.",
                              isOn: $liveAI.useNeuralVAD)
        } else {
            SettingsSliderRow(title: "Update every", value: $liveAI.chunkSeconds, range: 15...60, step: 5,
                              readout: "\(Int(liveAI.chunkSeconds)) seconds")
        }
        SettingsSliderRow(title: "How different two voices must be",
                          detail: "Higher keeps similar voices apart.",
                          value: $liveAI.speakerSimilarityThreshold, range: 0.5...0.95, step: 0.01,
                          readout: String(format: "%.2f", liveAI.speakerSimilarityThreshold))
    }
}

struct SettingsSliderRow: View {
    let title: String
    var detail: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let readout: String

    var body: some View {
        SettingsRow(title: title, detail: detail) {
            HStack(spacing: 10) {
                Text(readout)
                    .font(Theme.small)
                    .monospacedDigit()
                    .foregroundStyle(Theme.muted)
                Slider(value: $value, in: range, step: step) { Text(title) }
                    .labelsHidden()
                    .tint(Theme.fill)
                    .frame(width: 160)
            }
        }
    }
}

/// A speech model: size, and download or delete.
private struct SpeechModelRow: View {
    @EnvironmentObject private var manager: ModelManager
    let model: WhisperModel

    /// Models are several gigabytes, so deleting one asks first.
    @State private var confirmingDelete = false
    @State private var deleteError: String?

    var body: some View {
        SettingsRow(title: model.displayName, detail: model.downloadSize) {
            if let progress = manager.downloads[model.name] {
                HStack(spacing: 10) {
                    ProgressView(value: progress).tint(Theme.fill).frame(width: 100)
                    Text("\(Int(progress * 100))%")
                        .font(Theme.small)
                        .monospacedDigit()
                        .foregroundStyle(Theme.muted)
                }
            } else if manager.isInstalled(model) {
                ConnectedLabel(text: "Installed")
                Button("Delete") { confirmingDelete = true }
                    .buttonStyle(.milaPlain)
                    .accessibilityLabel("Delete \(model.displayName)")
            } else {
                Button("Download") { manager.download(model) }
                    .buttonStyle(.milaNormal)
                    .accessibilityLabel("Download \(model.displayName)")
            }
        }
        .confirmationDialog("Delete \(model.displayName)?",
                            isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                do { try manager.delete(model) } catch { deleteError = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("To use it again, Mila has to download \(model.downloadSize).")
        }
        .alert("Couldn't delete the model", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK") { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
    }
}
