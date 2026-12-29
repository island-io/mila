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

/// The rows under the name field. Return picks the highlighted one and never
/// guesses: "Dan" is not "Daniel", and a wrong name also teaches Mila the
/// wrong voice.
struct SpeakerNameRows {
    enum Row: Hashable {
        case saved(String), add(String)

        var name: String {
            switch self { case .saved(let name), .add(let name): name }
        }
    }

    let rows: [Row]
    /// Highlighted until the arrow keys move it.
    let first: Row?

    init(query: String, names: [String]) {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else {
            (rows, first) = (names.map(Row.saved), nil)
            return
        }
        let isSaved = names.contains { $0.caseInsensitiveCompare(typed) == .orderedSame }
        let same = names.first { $0.caseInsensitiveCompare(typed) == .orderedSame }
            ?? names.first { $0.isSameName(as: typed) }
        rows = names.filter { $0.contains(name: typed) }.map(Row.saved) + (isSaved ? [] : [.add(typed)])
        first = same.map(Row.saved) ?? .add(typed)
    }
}

extension Array where Element: Equatable {
    /// The row an arrow key goes to, going round at the ends.
    func row(from current: Element?, down: Bool) -> Element? {
        guard !isEmpty else { return nil }
        guard let index = current.flatMap(firstIndex(of:)) else { return down ? first : last }
        return self[(index + (down ? 1 : count - 1)) % count]
    }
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
    /// Where the arrow keys went, until the text changes.
    @State private var moved: SpeakerNameRows.Row?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let list = SpeakerNameRows(query: query, names: directory.names)
        let highlighted = moved ?? list.first
        VStack(alignment: .leading, spacing: 0) {
            TextField("Name", text: $query)
                .milaField(isFocused: searchFocused)
                .focused($searchFocused)
                .onSubmit { if let highlighted { assign(highlighted.name) } }
                .onChange(of: query) { moved = nil }
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    moved = list.rows.row(from: highlighted, down: press.key == .downArrow)
                    return .handled
                }
                .padding(12)
            if !list.rows.isEmpty {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(list.rows, id: \.self) { row in
                                nameRow(row, isHighlighted: row == highlighted)
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: highlighted) { _, row in if let row { scroll.scrollTo(row) } }
                }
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

    @ViewBuilder
    private func nameRow(_ row: SpeakerNameRows.Row, isHighlighted: Bool) -> some View {
        switch row {
        case .saved(let name):
            PopoverRow(isChosen: name == currentName, isHighlighted: isHighlighted) { assign(name) } label: { Text(name) }
        case .add(let name):
            PopoverRow(isHighlighted: isHighlighted) { assign(name) } label: { Text("Add “\(name)”") }
        }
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
