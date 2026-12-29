import SwiftUI

/// Settings → General: sorts the recordings the user already has.
struct SortFoldersRow: View {
    @EnvironmentObject private var sorter: FolderSorter
    /// Only so that the counts follow it.
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var llm: LLMSettings
    @State private var isConfirming = false

    var body: some View {
        // Counted once here: each count looks at every recording.
        let unfiled = sorter.count(.unfiled), all = sorter.count(.everything)
        SettingsRow(title: "Sort recordings into folders", detail: detail(all)) {
            if sorter.isActive {
                if case .failed = sorter.state {
                    Button("Try again") { sorter.tryAgain() }
                        .buttonStyle(.milaNormal)
                        .accessibilityIdentifier("folders.sort.tryAgain")
                } else if case .running = sorter.state {
                    ProgressView().controlSize(.small)
                }
                Button("Stop") { sorter.stop() }
                    .buttonStyle(.milaPlain)
                    .accessibilityLabel("Stop sorting")
                    .accessibilityIdentifier("folders.sort.stop")
            } else {
                if sorter.canUndo {
                    Button("Undo") { sorter.undo() }
                        .buttonStyle(.milaPlain)
                        .accessibilityLabel("Undo sorting")
                        .accessibilityIdentifier("folders.sort.undo")
                }
                if llm.isConfigured {
                    SettingsMenu(label: "Sort recordings into folders", value: "Sort") {
                        Button("Only the ones without a folder (\(unfiled))") { sorter.start(.unfiled) }
                            .disabled(unfiled == 0)
                        Button("All recordings (\(all))…") { isConfirming = true }
                    }
                    .disabled(all == 0)
                    .accessibilityIdentifier("folders.sort")
                } else {
                    Button("Connect AI") { SettingsNavigation.shared.pendingTab = .ai }
                        .buttonStyle(.milaNormal)
                        .accessibilityIdentifier("folders.sort.connect")
                }
            }
        }
        .sheet(isPresented: $isConfirming) {
            SortAllDialog(count: all,
                          onConfirm: { isConfirming = false; sorter.start(.everything) },
                          onCancel: { isConfirming = false })
        }
    }

    private func detail(_ all: Int) -> String {
        let done = sorter.progress.map { $0.done == 0 ? "" : " \($0.done) of \($0.total) done." } ?? ""
        switch sorter.state {
        case .running(0, let total): return "Looking at \(total) recording\(total == 1 ? "" : "s")"
        case .running(let done, let total): return "\(done) of \(total) done. You can close this window."
        case .waiting(let why): return why + done
        case .failed(let why): return why + done
        case .idle: break
        }
        if let outcome = sorter.outcome { return outcome.text + "." }
        if !llm.isConfigured { return "Your AI picks the folders. Connect one first." }
        return all == 0 ? "You have no recordings to sort yet" : "Your AI picks the folders. For recordings you already have."
    }
}

/// The user's own folders are about to change, so this says so first.
struct SortAllDialog: View {
    let count: Int
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DialogTitle(title: count == 1 ? "Sort your recording again?" : "Sort all \(count) recordings again?")
            VStack(alignment: .leading, spacing: 10) {
                Text("All your folders will change. Mila picks a new set and moves recordings into it, also the ones you filed yourself. Folders that end up empty are removed.")
                Text("This uses your AI allowance. You can undo it here in Settings until you sort again.")
                    .foregroundStyle(Theme.muted)
            }
            .font(Theme.text)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel)
                    .buttonStyle(.milaNormal)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("folders.sortAll.cancel")
                // No Return key: this one has to be meant.
                Button("Change all folders", action: onConfirm)
                    .buttonStyle(.milaPrimary)
                    .accessibilityIdentifier("folders.sortAll.confirm")
            }
            .padding(.top, 20)
        }
        .milaDialog(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
