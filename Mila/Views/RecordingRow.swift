import SwiftUI
import AppKit

/// One recording in a list, with its buttons: ⋯ and delete, or restore and
/// delete in the trash. They show while the pointer is on the row. VoiceOver
/// has them as the row's actions, since it has no pointer.
///
/// Every list uses this, so they can't differ (#62). It also owns the sheets a
/// row's menu opens, which outlive the pointer leaving the row.
struct RecordingRow<Label: View>: View {
    let recording: Recording
    @Binding var selection: SidebarSelection?
    var isSelected = false
    /// The row's own content. It is told when the buttons show, to make room.
    @ViewBuilder let label: (_ showsButtons: Bool) -> Label

    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var multi: RecordingMultiSelection
    @EnvironmentObject private var toasts: ToastCenter

    @State private var isHovering = false
    @State private var isMenuOpen = false
    @State private var shareSelection: SharedSpeakersExportSelection?
    @State private var asksForFolder = false
    @State private var folderName = ""
    /// There is no way back from this one, unlike moving to the trash.
    @State private var confirmsPermanentDelete = false

    private let side: CGFloat = 30
    private let gap: CGFloat = 2
    private let edge: CGFloat = 10
    private var isActive: Bool { isHovering || isMenuOpen }

    var body: some View {
        // With several rows checked, the bar below the list acts on them all.
        let showsButtons = isActive && multi.count < 2
        HStack(spacing: 0) {
            label(showsButtons)
                .accessibilityActions {
                    if recording.isTrashed {
                        Button("Restore", action: restore)
                        Button("Delete Permanently") { confirmsPermanentDelete = true }
                    } else {
                        Button("More") { isMenuOpen = true }
                        Button("Move to Trash", action: moveToTrash)
                    }
                }
            if showsButtons {
                HStack(spacing: gap) { buttons }
                    .padding(.trailing, edge)
                    // Clicks between the buttons shouldn't open the recording.
                    .contentShape(Rectangle())
                    .onTapGesture {}
            }
        }
        .background(isSelected ? Theme.softFill : isActive ? Theme.hover : .clear)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        // Where the ⋯ is, before the trash. Not on the button itself, which is only there once
        // the menu is about to open.
        .background(alignment: .trailing) {
            Color.clear
                .frame(width: side, height: side)
                // Before the padding, or the arrow points at the middle of both.
                .popover(isPresented: $isMenuOpen, arrowEdge: .bottom) {
                    RecordingMenu(recording: recording,
                                  close: { isMenuOpen = false },
                                  newFolder: { folderName = ""; asksForFolder = true },
                                  shareWithVoices: { shareSelection = $0 })
                }
                .padding(.trailing, edge + side + gap)
        }
        .sheet(isPresented: $asksForFolder) {
            FolderNameSheet(title: "New Folder", confirmLabel: "Create", name: $folderName,
                            onConfirm: {
                                if let created = store.createFolder(folderName) {
                                    store.assign(recording, toFolder: created)
                                }
                                asksForFolder = false
                            },
                            onCancel: { asksForFolder = false })
        }
        .recordingShareSheet(selection: $shareSelection, recording: recording, store: store)
        .confirmationDialog("Delete “\(recording.title)” permanently?",
                            isPresented: $confirmsPermanentDelete, titleVisibility: .visible) {
            Button("Delete Permanently", role: .destructive) {
                store.permanentlyDelete(recording)
                if selection == .recording(recording.id) { selection = .category(.recentlyDeleted) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The audio file and any transcript will be permanently deleted. This can't be undone.")
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if recording.isTrashed {
            button(.undo, "Restore", id: "row.restore", action: restore)
            button(.trash, "Delete permanently", id: "row.deletePermanently") { confirmsPermanentDelete = true }
        } else {
            button(.more, "More", id: "row.more") { isMenuOpen.toggle() }
            button(.trash, "Move to Trash", id: "row.delete", action: moveToTrash)
        }
    }

    private func button(_ icon: MilaIcon, _ name: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon.view(size: icon == .more ? 20 : 17) }
            .buttonStyle(RowButtonStyle(side: side))
            .help(name)
            .accessibilityLabel(name)
            .accessibilityIdentifier(id)
    }

    private func restore() { store.restore(recording) }

    private func moveToTrash() {
        toasts.moveToTrash([recording.id], in: store)
        // Where the Delete key goes too.
        if selection == .recording(recording.id) {
            selection = .afterTrashing(recording, folders: store.folders)
        }
    }
}

private struct RowButtonStyle: ButtonStyle {
    let side: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        Chrome(side: side, configuration: configuration)
    }

    private struct Chrome: View {
        let side: CGFloat
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(Theme.muted)
                .frame(width: side, height: side)
                .background(Theme.muted.opacity(configuration.isPressed ? 0.24 : isHovering ? 0.14 : 0),
                            in: RoundedRectangle(cornerRadius: side / 3.6, style: .continuous))
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
        }
    }
}

/// What the ⋯ on a recording opens.
struct RecordingMenu: View {
    let recording: Recording
    let close: () -> Void
    let newFolder: () -> Void
    let shareWithVoices: (SharedSpeakersExportSelection) -> Void

    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var transcription: TranscriptionService
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var profiles: SpeakerProfileStore
    @EnvironmentObject private var voiceRecognition: VoiceRecognitionSettings

    @EnvironmentObject private var languageSettings: RecordingLanguageSettings

    private enum Page { case main, folders, languages }
    @State private var page = Page.main

    var body: some View {
        switch page {
        case .main: PopoverMenu(items: items, note: note, close: close)
        case .folders: PopoverMenu(items: folderItems, close: close)
        case .languages: PopoverMenu(items: languageItems, close: close)
        }
    }

    /// Why some items are off.
    var note: String? {
        store.hasAudioFile(recording) ? nil : "The audio file is missing."
    }

    var items: [PopoverMenu.Item] {
        let hasAudio = store.hasAudioFile(recording)
        let canReprocess = hasAudio && !transcription.isBusy(recording.id)
        var items: [PopoverMenu.Item] = [
            .init("Move to folder", icon: .folder, detail: .opensMore, staysOpen: true) { page = .folders },
        ]
        if transcription.isQueuedOrActive(recording.id) {
            items.append(.init("Stop transcribing", icon: .close, startsGroup: true) {
                transcription.deferTranscription(of: recording.id)
            })
        }
        items += [
            .init("Re-process", icon: .again, isEnabled: canReprocess, startsGroup: items.count == 1,
                  help: llm.isConfigured ? "Makes the transcript, summary and name again"
                                         : "Makes the transcript again") {
                transcription.reprocess(recording.id, withAI: llm.isConfigured)
            },
            reprocessInAnotherLanguage(isEnabled: canReprocess),
            .init("Share with another Mila user…", icon: .importFile,
                  isEnabled: hasAudio && RecordingShareExporter.canExport(recording), startsGroup: true, action: share),
            .init("Save subtitles…", icon: .list,
                  isEnabled: !recording.segments.isEmpty && !transcription.hasUnfinishedTranscript(recording),
                  action: saveSubtitles),
            .init("Show in Finder", icon: .out, isEnabled: hasAudio) {
                NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(for: recording)])
            },
        ]
        return items
    }

    /// One click while there is only one other language.
    private func reprocessInAnotherLanguage(isEnabled: Bool) -> PopoverMenu.Item {
        let others = languageSettings.choices(otherThan: recording.language)
        if others.count == 1 {
            return .init("Re-process in \(others[0].displayName)", icon: .language, isEnabled: isEnabled) {
                transcription.reprocess(recording.id, in: others[0], withAI: llm.isConfigured)
            }
        }
        return .init("Re-process in", icon: .language, detail: .opensMore, isEnabled: isEnabled, staysOpen: true) {
            page = .languages
        }
    }

    var languageItems: [PopoverMenu.Item] {
        let isBusy = transcription.isBusy(recording.id)
        return [.init("Re-process in", icon: .left, staysOpen: true) { page = .main }]
            + languageSettings.choices(otherThan: recording.language).enumerated().map { index, language in
                .init(language.displayName, isEnabled: !isBusy, startsGroup: index == 0) {
                    transcription.reprocess(recording.id, in: language, withAI: llm.isConfigured)
                }
            }
            + [.init(MoreLanguagesButton.title, startsGroup: true) { SettingsNavigation.shared.show(.languages) }]
    }

    private var folderItems: [PopoverMenu.Item] {
        let folders = store.folders
        return [.init("Move to folder", icon: .left, staysOpen: true) { page = .main },
                .init("No folder", detail: recording.folder == nil ? .checked : nil, startsGroup: true) {
                    store.assign(recording, toFolder: nil)
                }]
            + folders.map { folder in
                .init(folder, icon: .folder, detail: recording.folder == folder ? .checked : nil) {
                    store.assign(recording, toFolder: folder)
                }
            }
            + [.init("New folder…", icon: .plus, startsGroup: true, action: newFolder)]
    }

    /// Asks about voices first when the named speakers have some saved.
    private func share() {
        if let selection = RecordingShareExporter.exportSelection(
            for: recording, profiles: profiles, voiceRecognition: voiceRecognition) {
            return shareWithVoices(selection)
        }
        Task { await RecordingShareExporter.saveInteractively(recording, store: store, profiles: []) }
    }

    /// Named after the recording, so subtitles for `MyVideo.mp4` are
    /// `MyVideo.srt`.
    private func saveSubtitles() {
        let panel = NSSavePanel()
        panel.title = "Save Subtitles"
        panel.allowedContentTypes = [.init(filenameExtension: "srt") ?? .data]
        panel.nameFieldStringValue = recording.title + ".srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try TranscriptExporter.writeSRT(for: recording, to: url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// A menu drawn by Mila, for inside a popover. The arrow keys and Return work
/// as in any menu; the popover itself closes on Escape and outside clicks.
struct PopoverMenu: View {
    struct Item: Identifiable {
        enum Detail { case opensMore, checked }

        let title: String
        var icon: MilaIcon?
        var detail: Detail?
        var isEnabled = true
        /// A line above it.
        var startsGroup = false
        var staysOpen = false
        var help = ""
        let action: () -> Void

        var id: String { title }

        init(_ title: String, icon: MilaIcon? = nil, detail: Detail? = nil, isEnabled: Bool = true,
             startsGroup: Bool = false, staysOpen: Bool = false, help: String = "",
             action: @escaping () -> Void) {
            (self.title, self.icon, self.detail, self.isEnabled) = (title, icon, detail, isEnabled)
            (self.startsGroup, self.staysOpen, self.help, self.action) = (startsGroup, staysOpen, help, action)
        }
    }

    let items: [Item]
    /// A line below the items.
    var note: String?
    let close: () -> Void

    @State private var highlighted: Int?
    @FocusState private var hasFocus: Bool

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                        if item.startsGroup {
                            Theme.line.frame(height: 1).padding(.vertical, 5).padding(.horizontal, 8)
                        }
                        row(item, index).id(index)
                    }
                    if let note {
                        Text(note)
                            .font(Theme.small)
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                    }
                }
                .padding(7)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: 284)
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: true)
            // Past the edges, so the popover's arrow has the same color.
            .background(Theme.surface.padding(-40))
            .focusable()
            .focusEffectDisabled()
            .focused($hasFocus)
            .onAppear { hasFocus = true }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard let next = Self.next(from: highlighted, in: items, down: press.key == .downArrow) else { return .ignored }
                highlighted = next
                scroll.scrollTo(next)
                return .handled
            }
            .onKeyPress(keys: [.return, .space]) { _ in
                guard let highlighted, items.indices.contains(highlighted) else { return .ignored }
                pick(items[highlighted])
                return .handled
            }
        }
    }

    /// The nearest item that can be picked, going round at the ends.
    static func next(from current: Int?, in items: [Item], down: Bool) -> Int? {
        let count = items.count
        guard count > 0 else { return nil }
        let start = current ?? (down ? -1 : count)
        return (1...count).lazy
            .map { ((start + (down ? $0 : -$0)) % count + count) % count }
            .first { items[$0].isEnabled }
    }

    private func pick(_ item: Item) {
        guard item.isEnabled else { return }
        if item.staysOpen {
            highlighted = nil
            return item.action()
        }
        close()
        // A save panel or sheet can't open while the popover is closing.
        DispatchQueue.main.async(execute: item.action)
    }

    private func row(_ item: Item, _ index: Int) -> some View {
        Button { pick(item) } label: {
            HStack(spacing: 10) {
                if let icon = item.icon {
                    icon.view(size: 16).foregroundStyle(Theme.muted)
                } else {
                    Color.clear.frame(width: 16, height: 16)
                }
                Text(item.title).lineLimit(1)
                Spacer(minLength: 8)
                switch item.detail {
                case .opensMore: MilaIcon.right.view(size: 13).foregroundStyle(Theme.muted)
                case .checked: MilaIcon.check.view(size: 15).foregroundStyle(Theme.accent)
                case nil: EmptyView()
                }
            }
            .font(Theme.text)
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(highlighted == index && item.isEnabled ? Theme.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .opacity(item.isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!item.isEnabled)
        .onHover { inside in
            if inside { highlighted = index } else if highlighted == index { highlighted = nil }
        }
        .help(item.help)
        .accessibilityAddTraits(item.detail == .checked ? .isSelected : [])
        .accessibilityIdentifier("menu.\(item.title)")
    }
}
