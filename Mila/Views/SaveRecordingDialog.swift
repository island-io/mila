import SwiftUI

/// Shown when a recording stops: an optional name, Save and Discard (#504).
/// There is nothing to wait for. Closing it any other way saves too.
struct SaveRecordingDialog: View {
    let recording: Recording

    @EnvironmentObject private var coordinator: PostRecordingCoordinator
    @EnvironmentObject private var calendar: CalendarEvents
    @State private var name = ""
    @State private var hasTyped = false
    @State private var isDiscarding = false
    @State private var isDone = false
    @FocusState private var isNameFocused: Bool
    @StateObject private var host = HostWindow()

    var body: some View {
        Group {
            if isDiscarding { confirmation } else { form }
        }
        .milaDialog(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .background(HostWindowReader(host: host))
        .onAppear {
            name = coordinator.typedName
            hasTyped = !name.isEmpty
            showSuggestion()
            if coordinator.pendingFollowsClick { isNameFocused = true }
        }
        .onChange(of: coordinator.suggestedName) { showSuggestion() }
        // Closed from outside, with the window for example.
        .onDisappear { if !isDone { save() } }
    }

    /// How long it is, and the meeting it was in the calendar.
    private var detail: String {
        let length = LengthText.length(recording.duration)
        guard case .one(let event) = calendar.cachedMatch(for: recording) else { return length }
        return "\(length) · \(event.title)"
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            DialogTitle(title: "Save recording", detail: detail)
            MilaTextField("Name (optional)", text: Binding(get: { name }, set: { new in
                if new != name { (name, hasTyped) = (new, true) }
            }))
                .focused($isNameFocused)
                .onSubmit(save)
                .accessibilityLabel("Recording name, optional")
                .accessibilityIdentifier("save.name")
                .padding(.top, 16)
            HStack(spacing: 8) {
                Button("Discard") { isDiscarding = true }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("save.discard")
                Spacer(minLength: 0)
                Button("Save", action: save)
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("save.save")
            }
            .padding(.top, 20)
        }
        .onExitCommand(perform: save)
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 0) {
            DialogTitle(title: "Discard this recording?",
                        detail: "The audio and transcript are deleted. You can't get them back.")
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Keep it") {
                    isDiscarding = false
                    // Or nothing has the keyboard, not even for Esc. Next
                    // turn: the field has to be back first.
                    DispatchQueue.main.async { isNameFocused = true }
                }
                    .buttonStyle(.milaNormal)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("save.keep")
                Button("Discard", role: .destructive) {
                    isDone = true
                    coordinator.discard()
                }
                .buttonStyle(MilaButtonStyle(kind: .normal, isDestructive: true))
                .accessibilityIdentifier("save.discardConfirm")
            }
            .padding(.top, 20)
        }
    }

    /// The name Mila has for it, unless the user got there first. Selected,
    /// so that typing replaces it.
    private func showSuggestion() {
        let editor = isNameFocused ? host.window?.firstResponder as? NSTextView : nil
        guard !hasTyped, !coordinator.suggestedName.isEmpty, editor?.hasMarkedText() != true else { return }
        name = coordinator.suggestedName
        if let editor { DispatchQueue.main.async { editor.selectAll(nil) } }
    }

    private func save() {
        guard !isDone else { return }
        isDone = true
        coordinator.save(name: name)
    }
}
