import SwiftUI

/// One of the *other* speakers in the same transcript, offered as a target
/// for moving a single line or for merging a whole speaker.
struct SpeakerChoice: Identifiable, Equatable {
    /// The raw `SPEAKER_NN` id the store writes.
    let rawID: String
    /// What the transcript shows for them — a user-assigned name, or the
    /// localized "Speaker A" fallback.
    let displayName: String
    var id: String { rawID }
}

/// Popover content for renaming a diarized speaker: type-to-filter over
/// the persistent `SpeakerDirectory`, an "Add" row for new names, and a
/// reset row back to the default "Speaker A" label. Shared by the
/// completed-recording detail view and the live transcript pane — the
/// caller decides where the assignment lands via `onAssign`.
struct SpeakerNamePicker: View {
    /// Resolved default label ("Speaker A" / "דובר א׳") shown in the
    /// reset row when a custom name is currently assigned.
    let defaultLabel: String
    /// Name currently assigned to this speaker, nil when unnamed.
    let currentName: String?
    /// Called with the chosen name, or nil to reset to the default label.
    let onAssign: (String?) -> Void
    /// Split this segment into a new speaker. Nil when not applicable
    /// (live transcript, or segment has no speaker).
    var onSplit: (() -> Void)?
    /// The other speakers in this transcript, as targets for the two
    /// correction actions below. Empty in the live pane.
    var otherSpeakers: [SpeakerChoice] = []
    /// Move just this line to another speaker — the diarizer mis-tagged one
    /// utterance. Receives the target's raw id.
    var onMoveLine: ((String) -> Void)?
    /// **Request** a merge of this speaker into another — the diarizer split
    /// one person in two. Receives the target's raw id.
    ///
    /// A request, not the merge: it is destructive and has no undo, so it is
    /// confirmed by the view that owns the transcript. Confirming here would
    /// mean presenting an alert from inside a popover that the same tap
    /// dismisses, which is what made the previous attempt at this feature
    /// drop the action (island-io/mila#237).
    var onRequestMerge: ((String) -> Void)?

    @EnvironmentObject private var directory: SpeakerDirectory
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var filtered: [String] {
        directory.matches(for: query)
    }

    /// The typed query has no exact (case-insensitive) match in the
    /// directory yet — offer to add it as a brand-new name.
    private var canAddQuery: Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !directory.names.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Name", text: $query)
                .milaField(isFocused: searchFocused)
                .focused($searchFocused)
                .onSubmit(submitQuery)
                .padding(12)
            if !filtered.isEmpty || canAddQuery {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered, id: \.self) { name in
                            PopoverRow(isChosen: name == currentName) { assign(name) } label: { Text(name) }
                        }
                        if canAddQuery {
                            PopoverRow { assign(query) } label: {
                                Text("Add “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”")
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
            }
            if hasCorrections {
                Theme.line.frame(height: 1).padding(.vertical, 6)
                corrections
            }
        }
        .padding(.bottom, 6)
        .foregroundStyle(Theme.ink)
        .frame(width: 260)
        .onAppear { searchFocused = true }
    }

    private var hasCorrections: Bool {
        currentName != nil || onSplit != nil
            || (!otherSpeakers.isEmpty && (onMoveLine != nil || onRequestMerge != nil))
    }

    @ViewBuilder
    private var corrections: some View {
        if currentName != nil {
            PopoverRow {
                onAssign(nil)
                dismiss()
            } label: { Text("Back to \(defaultLabel)") }
        }
        if let onSplit {
            PopoverRow {
                onSplit()
                dismiss()
            } label: { Text("This line is someone else") }
        }
        if !otherSpeakers.isEmpty {
            if let onMoveLine {
                speakerTargetMenu(title: "Move this line to") { target in
                    onMoveLine(target)
                    dismiss()
                }
            }
            if let onRequestMerge {
                speakerTargetMenu(title: "Same person as") { target in
                    onRequestMerge(target)
                    dismiss()
                }
            }
        }
    }

    /// Enter in the search field: exact match wins, otherwise the top
    /// filtered suggestion, otherwise add the typed name.
    private func submitQuery() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let exact = directory.names.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            assign(exact)
        } else if let top = filtered.first {
            assign(top)
        } else {
            assign(trimmed)
        }
    }

    /// Route every assignment through the directory so names typed here
    /// (not just ones picked from the list) persist for future recordings.
    /// "Speaker B" typed here names this speaker and isn't remembered.
    private func assign(_ name: String) {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        onAssign(directory.add(typed) ?? typed)
        dismiss()
    }

    /// The other speakers in a submenu, so a recording with six of them
    /// doesn't push the naming off the popover.
    private func speakerTargetMenu(title: String, pick: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(otherSpeakers) { choice in
                Button(choice.displayName) { pick(choice.rawID) }
            }
        } label: {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 0)
                MilaIcon.right.view(size: 13).foregroundStyle(Theme.muted)
            }
            .font(Theme.text)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
        }
        .milaMenu(.plain)
        .menuIndicator(.hidden)
        .padding(.horizontal, 6)
    }
}
