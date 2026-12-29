import SwiftUI

/// Above the recordings without a folder: sorts them, or says why it can't.
struct UnfiledCard: View {
    let recordings: [Recording]

    @EnvironmentObject private var sorter: FolderSorter
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var guide: SetupGuide

    var body: some View {
        let state = UnfiledState(recordings: recordings, sorter: sorter, hasAI: llm.isConfigured)
        HomeCard(icon: recordings.isEmpty ? .folder : .noFolder, title: state.title, detail: state.detail,
                 progress: state.progress) {
            switch state.action {
            case .sort(let count):
                Button("Sort \(count) recording\(count == 1 ? "" : "s")") {
                    if !sorter.isDoubleClick() { sorter.start(.unfiled) }
                }
                    .buttonStyle(.milaPrimary)
                    .accessibilityIdentifier("unfiled.sort")
            case .stop:
                StopSortingButton()
            case .connect:
                Button("Connect AI") { guide.open(at: .ai) }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("unfiled.connect")
            case nil:
                EmptyView()
            }
        }
        .accessibilityIdentifier("unfiled.card")
    }
}

/// What the card says.
struct UnfiledState: Equatable {
    enum Action: Equatable { case sort(Int), stop, connect }

    let title: String
    let detail: String
    var action: Action?
    var progress: Double?

    @MainActor
    init(recordings: [Recording], sorter: FolderSorter, hasAI: Bool) {
        let sortable = sorter.count(.unfiled)
        // They get a folder together with their name. Not one whose
        // transcription failed: nothing happens until the user runs it again.
        let isWaiting = { (recording: Recording) in
            recording.status != .failed && recording.pendingOrganizing.map { $0.wantsFolder && !$0.isGivenUp } == true
        }
        let isTranscribing = { (recording: Recording) in recording.status == .pending || recording.status == .running }
        let others = recordings.count { !isWaiting($0) && !isTranscribing($0) }
        if let going = sorter.progress {
            title = "Sorting your recordings into folders"
            detail = sorter.status ?? ""
            action = .stop
            progress = Double(going.done) / Double(max(going.total, 1))
        } else if recordings.isEmpty {
            title = "Everything is in a folder"
            detail = "Recordings that have no folder show up here."
        } else if !hasAI {
            title = "Your AI can sort these into folders"
            detail = "You can also choose a folder for each one yourself."
            action = .connect
        } else if sortable > 0 {
            if let outcome = sorter.outcome, sorter.foundNoFolderForTheRest {
                title = "Sort these again?"
                detail = [outcome.text + ".", outcome.rest].compactMap { $0 }.joined(separator: " ")
            } else {
                title = "Sort these into folders?"
                let silent = recordings.count { !isWaiting($0) && !isTranscribing($0) && !$0.hasTranscript && $0.summary?.isEmpty != false }
                detail = "Your AI picks a folder for each one, and makes a new one when none fits."
                    + (silent > 0 ? " \(silent) \(silent == 1 ? "has" : "have") no transcript to sort by." : "")
            }
            action = .sort(sortable)
        } else if recordings.allSatisfy(isWaiting) {
            title = "Waiting for a folder"
            detail = "Your AI picks one together with the name. You can also choose it yourself."
        } else if others == 0 {
            title = "Waiting for the transcript"
            detail = "Your AI can sort by it when it is ready. You can also choose a folder yourself."
        } else {
            title = "Choose a folder for \(others < recordings.count ? "\(others) of these" : others == 1 ? "this one" : "these") yourself"
            detail = "There is no transcript to sort by."
        }
    }
}
