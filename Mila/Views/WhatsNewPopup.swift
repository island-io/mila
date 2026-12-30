import SwiftUI

/// Pre-update enticement shown when Sparkle finds a newer version available.
///
/// Presented as a sheet BEFORE the user updates (we suppress Sparkle's own
/// "update available" window for scheduled checks — see `UpdaterViewModel`).
/// The goal is to make the new version feel worth grabbing: the version's
/// highlights up top, a prominent "Update Now" that hands control back to
/// Sparkle's install flow, and a low-key "Later" that dismisses gracefully.
///
/// Content comes entirely from the appcast item's release notes (the
/// installed app can't carry a not-yet-released version's notes), so what
/// shows here is whatever the developer wrote in that release's
/// `<description>`. See `WhatsNewUpdate`.
struct WhatsNewPopup: View {
    let update: WhatsNewUpdate
    let onUpdateNow: () -> Void
    let onLater: () -> Void

    /// Guard against double-firing the callbacks (e.g. Update Now + the
    /// implicit ESC-to-dismiss both landing). First action wins.
    @State private var didAct = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("What's new in Mila \(update.displayVersion)")
                .font(Theme.dialogTitle)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("whatsNew.title")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if update.highlights.isEmpty {
                        // No list to show: the notes as they are written, so
                        // the popup is never empty.
                        Text(update.fullNotes.isEmpty
                             ? "A new version of Mila is ready to install."
                             : update.fullNotes)
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("whatsNew.notes")
                    } else {
                        ForEach(Array(update.highlights.enumerated()), id: \.offset) { index, highlight in
                            highlightRow(highlight)
                                .accessibilityIdentifier("whatsNew.highlight.\(index)")
                        }
                    }
                }
                .font(Theme.text)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            .padding(.top, 14)
            HStack {
                Button("Later") { triggerLater() }
                    .buttonStyle(.milaPlain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("whatsNew.later")
                Spacer()
                Button("Update now") { triggerUpdateNow() }
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("whatsNew.updateNow")
            }
            .padding(.top, 20)
        }
        .milaDialog(width: 440)
        .accessibilityIdentifier("whatsNew.popup")
        // ESC dismisses as "Later" — never block the user behind this sheet.
        .onExitCommand { triggerLater() }
    }

    private func highlightRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(Theme.accent).frame(width: 5, height: 5).offset(y: -3)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func triggerUpdateNow() {
        guard !didAct else { return }
        didAct = true
        onUpdateNow()
    }

    private func triggerLater() {
        guard !didAct else { return }
        didAct = true
        onLater()
    }
}
