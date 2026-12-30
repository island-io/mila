import SwiftUI

/// The voice-profile part of the import sheet: one row per speaker the
/// sender shared, with what Mila suggests and a menu to change it.
///
/// The menu is always complete — every local profile, "Add as new", "Skip" —
/// so the user can merge an unmatched speaker into whoever they really are,
/// or keep a matched one separate. Only a hard blocker (voice recognition
/// off, an incompatible model) removes the menu, because nothing a choice
/// could do would be honoured.
struct SharedSpeakersImportSection: View {
    @Binding var plan: SpeakerProfileImportPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsHeading("Voices")
            SettingsNote(headline)
            if sharedBlocker == nil { choices }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Scrolls past a few speakers: a sheet taller than its window is
            // clipped, not shrunk. No `fixedSize` here, it would ignore the cap.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach($plan.rows) { $row in
                        SharedSpeakerImportRow(row: $row, threshold: plan.similarityThreshold)
                            .padding(14)
                        if row.id != plan.rows.last?.id { Theme.line.frame(height: 1) }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 240, alignment: .leading)
            .groupedList()
            SettingsNote("Merge adds the voice to someone you already have. Skip keeps the name on this transcript only.")
        }
    }

    /// Set when no voice can be used, for one reason. That sentence is then
    /// all there is to say: there is nothing to choose.
    private var sharedBlocker: SpeakerProfileImportPlan.Blocker? {
        guard let blocker = plan.rows.first?.blocker,
              plan.rows.allSatisfy({ $0.blocker == blocker }),
              blocker == .voiceRecognitionOff || blocker == .voiceRecognitionNotReady else { return nil }
        return blocker
    }

    private var headline: String {
        if let sharedBlocker {
            let n = plan.rows.count
            return "This file also has the voice\(n == 1 ? " of 1 person" : "s of \(n) people"). " + sharedBlocker.message
        }
        return "This file has the voices of these people, so Mila can recognize them later. Choose what to do with each."
    }
}

private struct SharedSpeakerImportRow: View {
    @Binding var row: SpeakerProfileImportPlan.Row
    let threshold: Double

    @State private var showingPicker = false

    var body: some View {
        // Name and sample line take the full width; the control sits on its
        // own line below, so a long speaker name or a long profile name can
        // never squeeze the other into a one-character column.
        VStack(alignment: .leading, spacing: 4) {
            Text(row.incoming.name)
                .font(.system(size: 14, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(Theme.small)
                .foregroundStyle(Theme.muted)
            Text(statusLine)
                .font(Theme.small)
                .foregroundStyle(warns ? Theme.red : Theme.muted)
                .fixedSize(horizontal: false, vertical: true)

            if row.isBlocked {
                Text("Can't import")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
            } else {
                // A button that opens a searchable popover, not a `Menu`: a
                // library with dozens of voice profiles needs type-to-filter,
                // which a menu cannot offer. Same shape as `SpeakerNamePicker`.
                Button {
                    showingPicker = true
                } label: {
                    HStack(spacing: 6) {
                        Text(currentChoiceLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        MilaIcon.chevronDown.view(size: 13)
                    }
                }
                .buttonStyle(.milaNormal)
                .frame(maxWidth: 320, alignment: .leading)
                .padding(.top, 2)
                .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
                    SharedSpeakerTargetPicker(row: $row)
                }
                .accessibilityIdentifier("share.import.voiceProfiles.action.\(row.incoming.name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("share.import.voiceProfiles.row.\(row.incoming.name)")
    }

    /// What the button reads when closed: the choice in effect.
    private var currentChoiceLabel: String {
        switch row.target {
        case .merge:
            if let c = row.selectedCandidate {
                return "Merge into “\(c.profile.name)” (\(c.percent)%)"
            }
            return "Merge"
        case .addAsNew(let name):
            return "Add as “\(name)”"
        case .skip:
            return "Skip"
        }
    }

    private var detail: String {
        let samples = row.incoming.sampleCount == 1 ? "1 sample" : "\(row.incoming.sampleCount) samples"
        if row.rawIDs.isEmpty { return "\(samples) · not in this transcript" }
        return samples
    }

    /// The suggestion while the user hasn't touched the row; once they pick
    /// something else, describe what THAT will do.
    private var statusLine: String {
        if row.isBlocked { return row.suggestionReason }
        if row.target == row.suggested { return row.suggestionReason }
        switch row.target {
        case .merge:
            if let c = row.selectedCandidate {
                return "Will merge into your “\(c.profile.name)” (\(c.percent)% match)."
            }
            return "Will merge."
        case .addAsNew(let name):
            return "Will add a new voice profile called “\(name)”."
        case .skip:
            return "Will skip — the transcript keeps the name, nothing is stored."
        }
    }

    /// Red when the merge in effect is below the user's own threshold:
    /// the resolver's name-only suggestion, or a manual pick of a weak match.
    private var warns: Bool {
        guard case .merge = row.target, let c = row.selectedCandidate else { return false }
        return c.similarity < threshold
    }
}

/// Which voice Return merges into: only one whose name was typed in full, or
/// the one the arrow keys went to. The best match is first in the list, but a
/// merge into the wrong voice can't be taken apart again.
func voiceNamed(_ query: String, in candidates: [SpeakerProfileImportPlan.Candidate]) -> UUID? {
    candidates.first { !query.isEmpty && $0.profile.name.isSameName(as: query) }?.id
}

/// Popover for choosing what happens to one shared voice profile:
/// type-to-filter over every local profile (best voice match first, with
/// its percentage), plus "add as new" and "skip". Mirrors
/// `SpeakerNamePicker`, so the two pickers feel like one control.
struct SharedSpeakerTargetPicker: View {
    @Binding var row: SpeakerProfileImportPlan.Row

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// Where the arrow keys went, until the text changes.
    @State private var moved: UUID?
    @FocusState private var searchFocused: Bool

    private var filtered: [SpeakerProfileImportPlan.Candidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return row.candidates }
        return row.candidates.filter { $0.profile.name.contains(name: trimmed) }
    }

    var body: some View {
        let highlighted = moved ?? voiceNamed(query, in: filtered)
        VStack(alignment: .leading, spacing: 0) {
            TextField("Find a voice profile", text: $query)
                .milaField(isFocused: searchFocused)
                .focused($searchFocused)
                .onSubmit { if let highlighted { choose(.merge(into: highlighted)) } }
                .onChange(of: query) { moved = nil }
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    moved = filtered.map(\.id).row(from: highlighted, down: press.key == .downArrow)
                    return .handled
                }
                .padding(12)
                .accessibilityIdentifier("share.import.voiceProfiles.search")
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered) { candidate in
                            PopoverRow(isChosen: row.target == .merge(into: candidate.id),
                                       isHighlighted: candidate.id == highlighted) {
                                choose(.merge(into: candidate.id))
                            } label: {
                                Text(candidate.profile.name).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text("\(candidate.percent)%")
                                    .font(Theme.small.monospacedDigit())
                                    .foregroundStyle(candidate.nameMatches ? Theme.ink : Theme.muted)
                            }
                        }
                        if filtered.isEmpty {
                            SettingsNote(row.candidates.isEmpty
                                         ? "You have no voice profiles yet."
                                         : "No profile matches “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”.")
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                    }
                }
                .frame(maxHeight: 220)
                .onChange(of: highlighted) { _, id in if let id { scroll.scrollTo(id) } }
            }
            Theme.line.frame(height: 1).padding(.vertical, 6)
            PopoverRow(isChosen: row.target == .addAsNew(name: row.suggestedNewName)) {
                choose(.addAsNew(name: row.suggestedNewName))
            } label: { Text("Add as “\(row.suggestedNewName)”") }
            PopoverRow(isChosen: row.target == .skip) { choose(.skip) } label: { Text("Skip, keep only the name") }
        }
        .padding(.bottom, 6)
        .foregroundStyle(Theme.ink)
        .frame(width: 320)
        .onAppear { searchFocused = true }
    }

    private func choose(_ target: SpeakerProfileImportPlan.Target) {
        row.target = target
        dismiss()
    }
}
