import AppKit
import SwiftUI

/// Export sheet shown before the save panel when the recording's named
/// speakers have voice profiles to offer. Without any, callers skip the
/// sheet and go straight to the save panel (see `RecordingShareExporter
/// .exportSelection`).
struct RecordingShareExportView: View {
    let recording: Recording
    @Binding var selection: SharedSpeakersExportSelection
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DialogTitle(title: "Share recording", detail: recording.title)
            SettingsNote("The file has the audio, the transcript, the names and the summary. Anyone with Mila can open it.")
            SharedSpeakersExportSection(selection: $selection)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.milaPlain)
                    .keyboardShortcut(.cancelAction)
                Button("Save…", action: onSave)
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("share.export.save")
            }
            .padding(.top, 6)
        }
        .milaDialog(width: 480)
    }
}

/// The opt-in for voice profiles. Default off, never persisted — every
/// share starts from the privacy default Settings promised.
struct SharedSpeakersExportSection: View {
    @Binding var selection: SharedSpeakersExportSelection

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow(title: "Include voices", showsLine: false, isOn: $selection.includeProfiles)
                .accessibilityIdentifier("share.export.voiceProfiles.toggle")
            SettingsNote("Mila keeps 256 numbers that describe the voice of each person you named. With this on they go into the file, so the other Mila can recognize these people too. They can't be played back, but they identify a person. Include them only if that is yours to decide.")
            if selection.includeProfiles {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(selection.available) { profile in
                        Toggle(isOn: Binding(
                            get: { selection.isIncluded(profile) },
                            set: { selection.setIncluded($0, for: profile) }
                        )) {
                            HStack(spacing: 6) {
                                Text(profile.name).foregroundStyle(Theme.ink)
                                Text(profile.sampleCount == 1 ? "1 sample" : "\(profile.sampleCount) samples")
                                    .foregroundStyle(Theme.muted)
                            }
                            .font(Theme.text)
                        }
                        .accessibilityIdentifier("share.export.voiceProfiles.row.\(profile.name)")
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .groupedList()
                .padding(.top, 12)
            }
        }
    }
}

extension RecordingShareExporter {
    /// Begin the share flow for a recording. Returns a selection to show in
    /// `RecordingShareExportView` when there are voice profiles to offer;
    /// nil means go straight to the save panel. Nothing is offered unless
    /// voice recognition is on AND a named speaker in this recording has a
    /// profile — a feature with nothing to ship should not advertise itself.
    static func exportSelection(for recording: Recording,
                                profiles: SpeakerProfileStore,
                                voiceRecognition: VoiceRecognitionSettings) -> SharedSpeakersExportSelection? {
        guard voiceRecognition.isEnabled else { return nil }
        let available = SharedSpeakerProfileExporter.availableProfiles(for: recording, store: profiles)
        guard !available.isEmpty else { return nil }
        return SharedSpeakersExportSelection(available: available)
    }

    /// Run the save-panel export and show any failure in an alert. The
    /// one-stop call for a menu item or button.
    static func saveInteractively(_ recording: Recording,
                                  store: RecordingStore,
                                  profiles: [SharedSpeakerProfile]) async {
        do {
            _ = try await exportInteractively(recording, store: store, profiles: profiles)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't share the recording"
            alert.informativeText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
}

extension View {
    /// Attach the export sheet. `selection` non-nil shows it; Save dismisses
    /// it and runs the save panel with the chosen profiles.
    func recordingShareSheet(selection: Binding<SharedSpeakersExportSelection?>,
                             recording: Recording,
                             store: RecordingStore) -> some View {
        sheet(isPresented: Binding(
            get: { selection.wrappedValue != nil },
            set: { if !$0 { selection.wrappedValue = nil } }
        )) {
            if let current = selection.wrappedValue {
                RecordingShareExportView(
                    recording: recording,
                    selection: Binding(
                        get: { selection.wrappedValue ?? current },
                        set: { selection.wrappedValue = $0 }
                    ),
                    onSave: {
                        let profiles = SharedSpeakerProfileExporter.manifestEntries(
                            selection.wrappedValue ?? current)
                        selection.wrappedValue = nil
                        Task { @MainActor in
                            await RecordingShareExporter.saveInteractively(
                                recording, store: store, profiles: profiles)
                        }
                    },
                    onCancel: { selection.wrappedValue = nil }
                )
            }
        }
    }
}
