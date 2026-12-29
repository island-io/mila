import SwiftUI

/// How a sort into folders goes: the bar, a way to stop it, and the folders as
/// they fill up. When it is over, what came of it.
struct SortProgress: View {
    @EnvironmentObject private var sorter: FolderSorter

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let progress = sorter.progress {
                VStack(alignment: .leading, spacing: 8) {
                    if case .running(0, _) = sorter.state {
                        ProgressView().progressViewStyle(.linear).tint(Theme.accent)
                    } else {
                        ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                            .progressViewStyle(.linear).tint(Theme.accent)
                    }
                    HStack(spacing: 8) {
                        Text(sorter.status ?? "")
                            .font(Theme.text)
                            .foregroundStyle(Theme.muted)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        StopSortingButton()
                    }
                }
            } else if let outcome = sorter.outcome {
                SettingsRow(icon: .folder, title: outcome.text, detail: outcome.rest) {
                    if sorter.canUndo {
                        Button("Undo") { sorter.undo() }
                            .buttonStyle(.milaNormal)
                            .accessibilityLabel("Undo sorting")
                            .accessibilityIdentifier("folders.progress.undo")
                    }
                }
            }
            let filled = sorter.filled
            if !filled.isEmpty {
                VStack(spacing: 0) {
                    ForEach(filled, id: \.folder) { folder, count in
                        HStack(spacing: 10) {
                            MilaIcon.folder.view(size: 15).foregroundStyle(Theme.muted)
                            Text(folder).foregroundStyle(Theme.ink).lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(count)").foregroundStyle(Theme.muted).monospacedDigit()
                        }
                        .font(Theme.text)
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(folder), \(count) recording\(count == 1 ? "" : "s")")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folders.progress")
    }
}

/// "Stop", and "Try again" when a problem ended it. What was sorted stays.
struct StopSortingButton: View {
    @EnvironmentObject private var sorter: FolderSorter

    var body: some View {
        HStack(spacing: 4) {
            if case .failed = sorter.state {
                Button("Try again") { sorter.tryAgain() }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("folders.progress.tryAgain")
            }
            Button("Stop") { if !sorter.isDoubleClick() { sorter.stop() } }
                .buttonStyle(.milaNormal)
                .accessibilityLabel("Stop sorting")
                .accessibilityIdentifier("folders.progress.stop")
        }
    }
}
