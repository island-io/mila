import SwiftUI

/// A labelled field inside a settings group: name above, field, note below.
struct SettingsField<Content: View>: View {
    let label: String
    var note: String?
    var managed: ManagedField?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.ink)
                .accessibilityHidden(true)
            content.disabled(managed != nil)
            if let managed {
                ManagedSettingNote(field: managed)
            } else if let note {
                SettingsNote(note)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Address, model and key of the server that transcribes instead of this Mac.
///
/// The model is a menu of known ones first: most of OpenAI's names fail or
/// lose timestamps, and free text invited them (#178). Any other name goes
/// under "Other model".
struct TranscriptionServerFields: View {
    @ObservedObject var remote: RemoteTranscriptionSettings

    private static let setupGuide = URL(string: "https://github.com/island-io/mila/blob/main/docs/REMOTE_TRANSCRIPTION_SERVER.md")!
    private static let otherModel = "__mila.remote.model.custom__"

    /// Open when the model in use isn't a known one, so it is never hidden.
    @State private var showOther: Bool

    @MainActor
    init(remote: RemoteTranscriptionSettings) {
        self.remote = remote
        _showOther = State(initialValue: remote.selectedPreset == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsWarning("Your audio leaves this Mac. Every recording is sent to this server. Use one you trust.")

            SettingsField(label: "Server address",
                          note: "Choosing a model below fills this in. Change it to use your own server.",
                          managed: managed(.endpoint)) {
                MilaTextField(RemoteTranscriptionSettings.defaultEndpoint, text: $remote.endpoint)
                    .accessibilityLabel("Server address")
            }

            SettingsField(label: "Model", note: modelNote, managed: managed(.model)) {
                SettingsMenu(label: "Model", value: remote.selectedPreset?.displayName ?? "Other model") {
                    Picker("Model", selection: selectedModel) {
                        ForEach(RemoteModelPreset.Group.allCases, id: \.self) { group in
                            Section(group.displayName) {
                                ForEach(RemoteModelPreset.presets(in: group)) { preset in
                                    // Another server's model can't be taken
                                    // while the address is managed (#360).
                                    Text(preset.displayName).tag(preset.id)
                                        .disabled(!remote.canApply(preset))
                                }
                            }
                        }
                        Text("Other model").tag(Self.otherModel)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .accessibilityIdentifier("remote.model.picker")
            }

            // Asked of the engine, not the menu: a typed name can lose
            // timestamps just as a listed one can.
            if RemoteWhisperEngine.ResponseFormat.forModel(remote.model).timestamps.isUntimed {
                SettingsWarning("This model gives plain text without times, so Mila can't tell who said what or export subtitles. It is fine for dictation, not for meetings.")
                    .accessibilityIdentifier("remote.model.noTimestamps")
            }

            if showOther {
                SettingsField(label: "Other model", note: "Any model name your server accepts.",
                              managed: managed(.model)) {
                    MilaTextField(RemoteTranscriptionSettings.defaultModel, text: $remote.model)
                        .accessibilityLabel("Other model")
                        .accessibilityIdentifier("remote.model.custom")
                }
            }

            SettingsField(label: "Model for other languages",
                          note: "For everything except Hebrew. Only needed when the model above knows one language, such as a Hebrew one.",
                          managed: managed(.englishModel)) {
                MilaTextField("Same as above", text: $remote.englishModel)
                    .accessibilityLabel("Model for other languages")
                    .accessibilityIdentifier("remote.model.english")
            }

            SettingsField(label: "Key",
                          note: "Kept in your Mac's Keychain. Leave empty if your server doesn't need one.",
                          managed: managed(.apiKey)) {
                MilaTextField(remote.isManaged(.apiKey) ? "Set by your organization" : "Paste the key",
                              text: $remote.apiKey, isSecure: true)
                    .accessibilityLabel("Key")
            }

            HStack(spacing: 10) {
                Button { Task { await remote.testConnection() } } label: {
                    if remote.testStatus == .testing {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Check the connection")
                    }
                }
                .buttonStyle(.milaNormal)
                .disabled(remote.addressProblem != nil || remote.testStatus == .testing)
                testResult
                Spacer(minLength: 0)
                Link("How to run your own server", destination: Self.setupGuide)
                    .font(Theme.small)
                    .foregroundStyle(Theme.accent)
            }
            if let problem = remote.addressProblem { SettingsWarning(problem) }
        }
        // A model that arrives from a configuration file may not be a known one.
        .onChange(of: remote.model) { _, _ in
            if remote.selectedPreset == nil { showOther = true }
        }
    }

    private func managed(_ field: ManagedField) -> ManagedField? {
        remote.isManaged(field) ? field : nil
    }

    private var modelNote: String {
        remote.selectedPreset?.detail
            ?? "Mila doesn't know this model. Check the connection to see if the server accepts it."
    }

    private var selectedModel: Binding<String> {
        Binding(
            get: { remote.selectedPreset?.id ?? Self.otherModel },
            set: { choice in
                guard let preset = RemoteModelPreset.matching(choice) else {
                    showOther = true
                    return
                }
                // A refused choice changes nothing, so nothing would redraw
                // and the menu would keep showing it.
                if remote.apply(preset) { showOther = false } else { remote.objectWillChange.send() }
            }
        )
    }

    @ViewBuilder
    private var testResult: some View {
        switch remote.testStatus {
        case .idle, .testing:
            EmptyView()
        case .ok(let message):
            HStack(spacing: 5) {
                MilaIcon.check.view(size: 15)
                Text(message).lineLimit(2).textSelection(.enabled)
            }
            .font(Theme.small)
            .foregroundStyle(Theme.accent)
        case .failed(let message):
            Text(message)
                .font(Theme.small)
                .foregroundStyle(.red)
                .lineLimit(3)
                .textSelection(.enabled)
        }
    }
}
