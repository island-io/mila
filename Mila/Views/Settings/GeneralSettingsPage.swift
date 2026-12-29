import SwiftUI
import Carbon.HIToolbox

/// Settings → General: dictation shortcuts, sorting into folders, updates, and
/// other apps' access.
struct GeneralSettingsPage: View {
    @EnvironmentObject private var updater: UpdaterViewModel
    @AppStorage(UpdaterViewModel.betaChannelDefaultsKey) private var betaChannel = false

    var body: some View {
        SettingsPage(title: SettingsTab.general.title) {
            DictationShortcutRows()
            SortFoldersRow()
            // Sparkle keeps this choice itself, so Mila stores no copy of it.
            SettingsSwitchRow(title: "Update automatically",
                              detail: "You have version \(version).",
                              isOn: Binding(get: { updater.automaticallyChecksForUpdates },
                                            set: { updater.setAutomaticallyChecksForUpdates($0) }))
                .accessibilityIdentifier("updates.autoCheck.toggle")
            SettingsSwitchRow(title: "Get test versions",
                              detail: "New features earlier, with more bugs.",
                              isOn: $betaChannel)
                .accessibilityIdentifier("updates.beta.toggle")
            OtherAppsAccessRows()
        }
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }
}

// MARK: - Dictation shortcuts

private struct DictationShortcutRows: View {
    @EnvironmentObject private var hotkeys: HotkeySettings

    /// The shortcut being recorded, if any.
    @State private var recordingAction: HotkeyAction?
    @State private var lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(HotkeyAction.allCases) { action in
                SettingsRow(title: action.settingsTitle, detail: detail(for: action)) {
                    if hotkeys.binding(for: action) != HotkeyAction.defaults[action], recordingAction != action {
                        Button("Reset") { reset(action) }
                            .buttonStyle(.milaPlain)
                            .accessibilityLabel("Reset \(action.settingsTitle)")
                    }
                    ShortcutButton(label: hotkeys.binding(for: action).displayName,
                                   isRecording: recordingAction == action,
                                   onStart: { startRecording(action) },
                                   onCaptured: { apply($0, to: action) },
                                   onCancel: stopRecording)
                        .accessibilityLabel(action.settingsTitle)
                }
            }
            if let lastError { SettingsWarning(lastError) }
        }
        // Closed while recording a shortcut: don't leave the others off.
        .onDisappear { if recordingAction != nil { stopRecording() } }
    }

    private func detail(for action: HotkeyAction) -> String {
        // Off while recording a shortcut on purpose, so not a problem then.
        if recordingAction == nil, !HotkeyManager.shared.isRegistered(action) {
            return "Another app uses this shortcut, so it doesn't work. Click it to choose another."
        }
        return "Works in any app. Press it again to stop and paste."
    }

    private func startRecording(_ action: HotkeyAction) {
        recordingAction = action
        // Otherwise pressing a shortcut that is in use starts dictation
        // instead of reaching the button.
        HotkeyManager.shared.suspendAll()
    }

    private func stopRecording() {
        recordingAction = nil
        HotkeyManager.shared.resumeAll()
    }

    private func apply(_ binding: HotkeyBinding, to action: HotkeyAction) {
        stopRecording()
        guard binding.modifiers & UInt32(cmdKey | controlKey | optionKey) != 0 else {
            lastError = "Include at least one of ⌘, ⌃ or ⌥."
            return
        }
        if isFree(binding, for: action) { hotkeys.setBinding(binding, for: action) }
    }

    private func reset(_ action: HotkeyAction) {
        guard let original = HotkeyAction.defaults[action], isFree(original, for: action) else { return }
        hotkeys.resetToDefault(action)
    }

    /// Whether `action` can get this shortcut. Says why when it can't.
    private func isFree(_ binding: HotkeyBinding, for action: HotkeyAction) -> Bool {
        if let other = hotkeys.action(using: binding, besides: action) {
            lastError = "\(binding.displayName) is already used for “\(other.settingsTitle)”. Change that one first."
            return false
        }
        lastError = nil
        guard binding != hotkeys.binding(for: action) else { return false }
        // Checked before saving: a saved shortcut that can't be registered
        // looks fine and does nothing.
        guard HotkeyManager.shared.canRegister(binding) else {
            lastError = "\(binding.displayName) is used by another app or by macOS. Choose another."
            return false
        }
        return true
    }
}

private extension HotkeyAction {
    var settingsTitle: String {
        switch self {
        case .dictateEnglish: return "Dictate in English"
        case .dictateHebrew: return "Dictate in Hebrew"
        }
    }
}

/// Shows a shortcut; click it, then press the new one. An `NSView` because
/// SwiftUI doesn't give the raw key code Carbon needs.
private struct ShortcutButton: View {
    let label: String
    let isRecording: Bool
    let onStart: () -> Void
    let onCaptured: (HotkeyBinding) -> Void
    let onCancel: () -> Void

    var body: some View {
        Text(isRecording ? "Press a shortcut" : label)
            .font(Theme.text)
            .foregroundStyle(isRecording ? Theme.accent : Theme.ink)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 14)
            .frame(height: Theme.Height.button)
            .background(isRecording ? Theme.softFill : Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(isRecording ? Theme.accent : Theme.line))
            .overlay {
                ShortcutCapture(isRecording: isRecording, onStart: onStart,
                                onCaptured: onCaptured, onCancel: onCancel)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(Text(isRecording ? "Press a shortcut" : label))
            .accessibilityAction { onStart() }
    }
}

private struct ShortcutCapture: NSViewRepresentable {
    let isRecording: Bool
    let onStart: () -> Void
    let onCaptured: (HotkeyBinding) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> ShortcutCaptureView { ShortcutCaptureView() }

    func updateNSView(_ view: ShortcutCaptureView, context: Context) {
        view.isRecording = isRecording
        view.onStart = onStart
        view.onCaptured = onCaptured
        view.onCancel = onCancel
        if isRecording {
            view.window?.makeFirstResponder(view)
        } else if view.window?.firstResponder === view {
            view.window?.makeFirstResponder(nil)
        }
    }
}

final class ShortcutCaptureView: NSView {
    var isRecording = false
    var onStart: (() -> Void)?
    var onCaptured: ((HotkeyBinding) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if isRecording { onCancel?() } else { onStart?() }
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { super.keyDown(with: event); return }
        if event.keyCode == kVK_Escape {
            onCancel?()
            return
        }
        // Carbon has its own modifier flags.
        var modifiers: UInt32 = 0
        if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
        if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        onCaptured?(HotkeyBinding(keyCode: UInt32(event.keyCode), modifiers: modifiers))
    }

    /// ⌘ shortcuts arrive here, before the menus see them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }
}

// MARK: - Other apps

/// Lets AI apps on this Mac read recordings through Mila's own helper. Off
/// until the user turns it on, and saving files is a second yes.
private struct OtherAppsAccessRows: View {
    @EnvironmentObject private var settings: MCPAccessSettings
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow(title: "Let other AI apps read recordings",
                              detail: settings.enabled
                                ? "AI apps on this Mac that you connect, such as Claude, can list, search and read your transcripts, also while you record. Mila sends nothing. The app decides what it does with the text."
                                : "Off until you turn it on",
                              showsLine: !settings.enabled,
                              isOn: $settings.enabled)
                .accessibilityIdentifier("mcp.enabled.toggle")
            if settings.enabled {
                SettingsSwitchRow(title: "Also let them save transcripts as files",
                                  detail: settings.fileExportEnabled
                                    ? "They choose where. Mila refuses its own data and files in your recordings folder."
                                    : "Off. They can read, and can't create or replace files.",
                                  showsLine: false,
                                  isOn: $settings.fileExportEnabled)
                    .accessibilityIdentifier("mcp.fileExport.toggle")
                connectClaude
                SettingsLine()
            }
            problems
        }
    }

    private var connectClaude: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsNote("To connect Claude Code, run this once in Terminal. It keeps working after updates.")
            HStack(alignment: .top, spacing: 10) {
                // The one place code-style letters help: it is a command.
                Text(command)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
                .buttonStyle(.milaNormal)
                .accessibilityIdentifier("mcp.copyCommand.button")
            }
        }
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private var problems: some View {
        if settings.revocationFailed {
            // The switch is back on because access is still on.
            SettingsWarning("Mila couldn't turn this off, so other apps can still read your recordings. Check that \(settings.gateFilePath) can be changed, then try again.")
        } else if let error = settings.mirrorError {
            SettingsWarning("Mila couldn't save this (\(error)). Other apps stay locked out until it can.")
        }
        if settings.storeUnreachable {
            SettingsWarning("Other apps are paused: Mila couldn't note where your recordings are, so they would read an old copy. Reopening Mila usually fixes it. If not, choose the recordings folder again under Storage.")
        }
    }

    private var command: String {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/mila-mcp").path
        // Quoted for the shell: the app may sit in a folder with spaces.
        return "claude mcp add mila -- '" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
