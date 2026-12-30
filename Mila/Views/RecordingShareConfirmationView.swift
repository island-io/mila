import SwiftUI

/// Confirmation sheet shown when the user opens a `.milashare` file. Says
/// exactly what will land in the library — and whether that replaces a copy
/// already here — so a double-clicked file can never silently change it.
struct RecordingShareConfirmationView: View {
    @ObservedObject var importer: RecordingShareImporter
    let pending: RecordingShareImporter.PendingImport
    let onImport: () -> Void
    let onCancel: () -> Void

    private var recording: ShareManifest.RecordingPayload { pending.manifest.recording }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DialogTitle(title: pending.isUpdate ? "Replace your copy?" : "Add this recording?",
                        detail: pending.sourceName)
            DialogFacts(rows: facts)
            SettingsNote(dispositionText)
                .accessibilityIdentifier("share.import.disposition")
            if let message = importer.refusalMessage {
                // Said here and not in an alert, which would wait behind this
                // sheet and open after Cancel.
                SettingsWarning(message)
                    .accessibilityIdentifier("share.import.error")
            } else if pending.wouldExceedStorageCap {
                SettingsWarning("This would go over your storage limit. Free up space, or raise the limit in Settings → Storage.")
            }
            if !pending.speakerPlan.isEmpty {
                SharedSpeakersImportSection(plan: Binding(
                    get: { importer.pending?.speakerPlan ?? pending.speakerPlan },
                    set: { importer.pending?.speakerPlan = $0 }
                ))
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.milaPlain)
                    .keyboardShortcut(.cancelAction)
                Button(pending.isUpdate ? "Replace" : "Add recording", action: onImport)
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(pending.wouldExceedStorageCap || importer.isImporting)
                    .accessibilityIdentifier("share.import.confirm")
            }
            .padding(.top, 6)
        }
        .milaDialog(width: 480)
    }

    private var facts: [(name: String, value: String)] {
        var rows = [("Name", recording.title),
                    ("Shared by", sharedBy),
                    ("Recorded", recording.createdAt.formatted(date: .abbreviated, time: .shortened)),
                    ("Length", formatDuration(recording.duration))]
        if !speakers.isEmpty { rows.append(("People", speakers)) }
        rows.append(("Transcript", transcriptSummary))
        rows.append(("Size", ByteCountFormatter.string(fromByteCount: pending.bundleByteCount, countStyle: .file)))
        return rows
    }

    private var sharedBy: String {
        let when = pending.manifest.exportedAt.formatted(date: .abbreviated, time: .omitted)
        return "\(pending.manifest.exportedBy.name) · \(when)"
    }

    private var speakers: String {
        recording.speakerDisplayNames
            .map { $0.displaySpeakerName(names: recording.speakerNames, language: recording.language) }
            .joined(separator: ", ")
    }

    private var transcriptSummary: String {
        let n = recording.segments.count
        if n == 0 { return "Plain text" }
        return n == 1 ? "1 line" : "\(n) lines"
    }

    private var dispositionText: String {
        switch pending.disposition {
        case .add:
            return "Will be added to your library."
        case .update(let existing):
            var text = "Will replace your existing copy of “\(existing.title)”. Its title, transcript, speaker names, summary, action items and audio are taken from the shared file, so your local edits to those are overwritten; its folder and drawings are kept."
            if existing.isTrashed {
                text += " It is in the Trash and will be restored."
            }
            return text
        }
    }
}
