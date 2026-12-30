import SwiftUI

/// Confirmation sheet shown when the user opens a `.milaconfig` file. Lists the
/// exact settings the file will change (secrets masked) so a double-clicked
/// file can never silently reconfigure the app. Settings not named in the file
/// are left as they are.
struct MilaConfigConfirmationView: View {
    let pending: MilaConfigImporter.PendingImport
    let onApply: () -> Void
    let onCancel: () -> Void

    private var hasChanges: Bool { !pending.changes.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DialogTitle(title: hasChanges ? "Change these settings?" : "Nothing to change",
                        detail: pending.sourceName)
            if hasChanges {
                DialogFacts(rows: pending.changes.map { ($0.label, $0.value) })
                SettingsNote("Everything else stays as it is.")
            } else if pending.managedSkipped.isEmpty, pending.problem == nil {
                SettingsNote("Your settings already match this file.")
            }
            if let problem = pending.problem {
                // Verbatim: part of it comes from the file.
                Text(verbatim: problem)
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("milaconfig.problem")
            }
            // Settings a configuration profile locks outrank a `.milaconfig`;
            // say which of the file's values won't be applied (issue #360).
            if !pending.managedSkipped.isEmpty {
                SettingsNote("Not changed, because your organization manages them: \(pending.managedSkipped.joined(separator: ", ")).")
                    .accessibilityIdentifier("milaconfig.managedSkipped")
            }
            HStack(spacing: 8) {
                Spacer()
                if hasChanges {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.milaPlain)
                        .keyboardShortcut(.cancelAction)
                }
                Button(hasChanges ? "Change settings" : "OK", action: onApply)
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 6)
        }
        .milaDialog(width: 440)
        .onExitCommand(perform: onCancel)
    }
}
