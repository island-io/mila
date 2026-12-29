import SwiftUI

/// Settings → Storage: where recordings are kept and how much space they take.
struct StorageSettingsPage: View {
    @EnvironmentObject private var storage: RecordingStorageSettings
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var actions: QuickActionsController

    @State private var lastError: String?
    @State private var isCompressing = false
    @State private var compressStatus: String?

    var body: some View {
        SettingsPage(title: SettingsTab.storage.title) {
            SettingsRow(title: "Recordings folder", detail: displayPath(store.recordingsDirectory)) {
                if storage.customDirectory != nil {
                    Button("Use the usual folder") { resetToDefault() }
                        .buttonStyle(.milaPlain)
                        .disabled(actions.isRecording)
                        .accessibilityIdentifier("storage.resetDefault.button")
                }
                Button("Show") { NSWorkspace.shared.open(store.recordingsDirectory) }
                    .buttonStyle(.milaPlain)
                    .accessibilityLabel("Show the folder in Finder")
                Button("Change") { chooseFolder() }
                    .buttonStyle(.milaNormal)
                    .disabled(actions.isRecording)
                    .help(actions.isRecording ? "Stop the recording first" : "Recordings you already have stay where they are")
                    .accessibilityIdentifier("storage.chooseFolder.button")
            }
            if let lastError { SettingsWarning(lastError) }
            if storage.lastResolutionWasStale {
                SettingsWarning("The folder you chose was moved or renamed. Mila found it again. If recordings are missing, choose the folder once more.")
            }
            SettingsRow(title: "Stop recording at",
                        detail: "\(usage) used. Mila never deletes recordings to make room.") {
                SettingsStepper(label: "Stop recording at",
                                value: "\(Int(storage.limitGigabytes.rounded())) GB",
                                number: $storage.limitGigabytes, range: 1...500)
            }
            SettingsRow(title: "Delete accidental recordings",
                        detail: "Only ones shorter than this where nobody spoke.") {
                SettingsStepper(label: "Delete accidental recordings",
                                value: shortestKept,
                                number: $storage.minDuration, range: 0...60)
                    .accessibilityIdentifier("storage.minDuration.stepper")
            }
            SettingsRow(title: "Save space", detail: spaceDetail) {
                if isCompressing {
                    ProgressView().controlSize(.small)
                } else if store.wavRecordingCount() > 0 {
                    Button("Compress") { compressExisting() }
                        .buttonStyle(.milaNormal)
                        .disabled(actions.isRecording)
                        .accessibilityIdentifier("storage.compressExisting.button")
                }
            }
        }
    }

    private var usage: String {
        String(format: "%.1f GB", Double(store.currentUsageBytes()) / 1_073_741_824)
    }

    private var shortestKept: String {
        let seconds = Int(storage.minDuration.rounded())
        return seconds == 0 ? "Never" : seconds == 1 ? "1 second" : "\(seconds) seconds"
    }

    // MARK: Compressing

    private var spaceDetail: String {
        if let compressStatus { return compressStatus }
        let count = store.wavRecordingCount()
        if count == 0 { return "Mila compresses audio after transcribing. Everything is compressed." }
        return "\(count) older recording\(count == 1 ? "" : "s") can be made smaller."
    }

    private func compressExisting() {
        guard !isCompressing, !actions.isRecording else { return }
        isCompressing = true
        compressStatus = "Starting"
        Task { @MainActor in
            let total = await store.compressAllWAVRecordings { done, count in
                compressStatus = "Compressed \(done) of \(count)"
            }
            isCompressing = false
            compressStatus = total > 0 ? "Compressed \(total) recording\(total == 1 ? "" : "s")." : nil
        }
    }

    // MARK: Folder

    private func displayPath(_ url: URL) -> String {
        let home = NSHomeDirectory()
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }

    private func chooseFolder() {
        lastError = nil
        let panel = NSOpenPanel()
        panel.title = "Choose a folder for new recordings"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = storage.customDirectory ?? store.recordingsDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        use(url)
    }

    /// True while a recording owns the folder: during one, and also while one
    /// is still being brought up.
    static func recordingUsesFolder(_ actions: QuickActionsController) -> Bool {
        actions.isRecording || actions.isStartingRecording
    }

    /// The folder must not change under a recording: its audio is written to
    /// the old one and would be looked up in the new one.
    private var isFolderBusy: Bool {
        if Self.recordingUsesFolder(actions) {
            lastError = "Stop the recording before changing the folder."
            return true
        }
        if actions.isWaitingForRecordingsDrive {
            lastError = "One recording isn't saved yet because its drive is missing. Connect the drive, or delete that recording for good, before changing the folder."
            return true
        }
        return false
    }

    private func use(_ url: URL) {
        if isFolderBusy { return }
        // It sits inside Mila's own folder; model files would be picked up as
        // lost recordings.
        if url.path == store.modelsDirectory.path {
            lastError = "Mila keeps its speech models there. Choose another folder."
            return
        }
        // Writes still waiting need the old folder's permission, which
        // `setDirectory` gives up (#406).
        store.waitForPendingWrites()
        guard storage.setDirectory(url) else {
            lastError = "Mila couldn't keep access to that folder. Some network and cloud folders don't allow it. Choose another."
            return
        }
        store.relocateRecordings(to: storage.customDirectory)
    }

    private func resetToDefault() {
        lastError = nil
        if isFolderBusy { return }
        store.waitForPendingWrites()
        storage.clearDirectory()
        store.relocateRecordings(to: nil)
    }
}

/// A value with minus and plus.
struct SettingsStepper: View {
    let label: String
    let value: String
    @Binding var number: Double
    let range: ClosedRange<Double>
    var step: Double = 1

    var body: some View {
        HStack(spacing: 8) {
            Text(value)
                .font(Theme.text)
                .monospacedDigit()
                .foregroundStyle(Theme.ink)
                .accessibilityHidden(true)
            Stepper(label, value: $number, in: range, step: step)
                .labelsHidden()
                .accessibilityLabel(label)
                .accessibilityValue(value)
        }
        .fixedSize()
    }
}
