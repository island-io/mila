import SwiftUI
import UniformTypeIdentifiers

enum SidebarSelection: Hashable {
    case home
    case queue
    case category(HistoryCategory)
    /// "All recordings": everything that isn't in the trash.
    case defaultFolder
    /// "No folder". A recording dropped on it is taken out of its folder.
    case unfiled
    case folder(String)
    case recording(Recording.ID)
}

extension SidebarSelection {
    /// The row a recording belongs to.
    static func place(of recording: Recording) -> SidebarSelection {
        if recording.isTrashed { return .category(.recentlyDeleted) }
        return recording.folder.map(SidebarSelection.folder) ?? .unfiled
    }

    /// Where the detail pane goes once the open recording is moved to the
    /// trash: the place it was in, or All recordings if that folder is gone.
    static func afterTrashing(_ recording: Recording, folders: [String]) -> SidebarSelection {
        if let folder = recording.folder, !folders.contains(folder) { return .defaultFolder }
        return recording.folder.map(SidebarSelection.folder) ?? .unfiled
    }
}

/// Wire payload for drag-and-drop of recordings from a list row onto a
/// sidebar folder. Transferable-conforming so SwiftUI's `.draggable` /
/// `.dropDestination` can carry it without manual NSItemProvider plumbing.
struct RecordingDragPayload: Codable, Transferable, Hashable {
    /// The row the drag started on.
    let id: UUID
    /// Every recording the drag carries: the whole bulk selection when it
    /// started on one of several checked rows, as in Finder
    /// (`RecordingMultiSelection.dragIDs(for:)`), otherwise just `id`. The
    /// drop targets act on all of them.
    let ids: [UUID]

    init(id: UUID, ids: [UUID]? = nil) {
        self.id = id
        self.ids = ids ?? [id]
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .islandWhisperRecording)
    }
}

extension UTType {
    static let islandWhisperRecording = UTType(exportedAs: "io.island.whisper.recording")
}

struct SidebarView: View {
    @Binding var selection: SidebarSelection?
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var toasts: ToastCenter

    @State private var showingNewFolderSheet = false
    @State private var newFolderName = ""
    @State private var renameTarget: String?
    @State private var renameDraft = ""
    /// Inline error shown in the rename sheet when `store.renameFolder`
    /// rejects the new name (collision). Kept here so the sheet can stay
    /// open instead of silently no-op'ing and closing.
    @State private var renameError: String?

    /// The row drawn as selected. While a recording is open that is the place
    /// it is in.
    private func highlighted(in all: [Recording]) -> SidebarSelection? {
        guard case .recording(let id) = selection,
              let recording = all.first(where: { $0.id == id }) else { return selection }
        return .place(of: recording)
    }

    var body: some View {
        let all = store.recordings(in: .transcriptions)
        let shown = highlighted(in: all)
        let folderCounts = Dictionary(grouping: all.compactMap(\.folder), by: { $0 }).mapValues(\.count)
        let unfiled = all.count { $0.folder == nil }
        let queued = all.count { $0.status == .running || $0.status == .pending }

        VStack(spacing: 0) {
            List(selection: $selection) {
                Section {
                    SidebarLabel(icon: .home, title: "Home", isSelected: selection == .home)
                        .tag(SidebarSelection.home)
                        .sidebarRow(selected: selection == .home)
                    // Only while there is something to see in it, or it is open.
                    if queued > 0 || selection == .queue {
                        SidebarLabel(icon: .wave, title: "Transcribing", count: queued,
                                     isSelected: selection == .queue)
                            .tag(SidebarSelection.queue)
                            .sidebarRow(selected: selection == .queue)
                            .accessibilityIdentifier("sidebar.queue")
                    }
                    SidebarLabel(icon: .tray, title: "All recordings", count: all.count,
                                 isSelected: shown == .defaultFolder)
                        .tag(SidebarSelection.defaultFolder)
                        .sidebarRow(selected: shown == .defaultFolder)
                        .accessibilityIdentifier("sidebar.folder.default")

                    // A plain row, not a Section header: macOS paints sidebar
                    // section headers as decorations and doesn't reliably
                    // send clicks to a button inside one.
                    HStack {
                        Text("Folders")
                            .font(Theme.small.weight(.medium))
                        Spacer()
                        Button {
                            newFolderName = ""
                            showingNewFolderSheet = true
                        } label: {
                            MilaIcon.plus.view(size: 15)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New folder")
                        .accessibilityLabel("New folder")
                        .accessibilityIdentifier("sidebar.folders.new")
                    }
                    .foregroundStyle(Theme.muted)
                    .padding(.top, 16)
                    .padding(.leading, 2)
                    .padding(.trailing, 4)
                    .selectionDisabled()

                    ForEach(store.folders, id: \.self) { name in
                        folderRow(label: name,
                                  count: folderCounts[name] ?? 0,
                                  selection: .folder(name),
                                  isSelected: shown == .folder(name),
                                  identifier: "sidebar.folder.\(name)") { payload in
                            if let ids = payload?.ids {
                                store.assign(ids: Set(ids), toFolder: name)
                            }
                        }
                        .contextMenu {
                            Button("Rename Folder…") {
                                renameDraft = name
                                renameError = nil
                                renameTarget = name
                            }
                            Button("Delete Folder", role: .destructive) {
                                toasts.deleteFolder(name, in: store)
                                if case .folder(let sel) = selection, sel == name {
                                    selection = .defaultFolder
                                }
                            }
                        }
                    }

                    // Last, and only while there is something in it or it is
                    // open: a list whose selected row goes away loses its page.
                    if unfiled > 0 || shown == .unfiled {
                        FolderRow(icon: .noFolder,
                                  label: "No folder",
                                  count: unfiled,
                                  selection: .unfiled,
                                  isSelected: shown == .unfiled,
                                  identifier: "sidebar.unfiled") { payload in
                            if let ids = payload?.ids {
                                store.assign(ids: Set(ids), toFolder: nil)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            // (The sidebar's color used to drift to match whatever was
            // behind the window because macOS draws it with a
            // `.behindWindow`-blended NSVisualEffectView. The fix is in
            // the AppDelegate's applyChrome — it walks the split view's
            // sidebar pane and switches the visual-effect view to
            // `.withinWindow` so the material no longer samples
            // cross-app content. We don't slap a solid SwiftUI background
            // here because that flattens the floating-card look that
            // macOS Tahoe gives the sidebar.)

            // Below the list rather than inset over it: an inset needs a
            // background to hide the rows scrolling under it, and that shows
            // as a darker box in the sidebar.
            SidebarFooter(selection: $selection,
                          trashCount: store.recordings(in: .recentlyDeleted).count)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
        }
        .floatingSidebar()
        // Sorting, or an Undo, removed the folder on screen.
        .onChange(of: store.folders) { _, folders in
            if case .folder(let name) = selection, !folders.contains(name) { selection = .defaultFolder }
        }
        .sheet(isPresented: $showingNewFolderSheet) {
            FolderNameSheet(
                title: "New Folder",
                confirmLabel: "Create",
                name: $newFolderName,
                onConfirm: {
                    if let created = store.createFolder(newFolderName) {
                        selection = .folder(created)
                    }
                    showingNewFolderSheet = false
                },
                onCancel: { showingNewFolderSheet = false }
            )
        }
        .sheet(item: Binding(
            get: { renameTarget.map(FolderRenameTarget.init) },
            set: { if $0 == nil { renameTarget = nil } }
        )) { target in
            FolderNameSheet(
                title: "Rename Folder",
                confirmLabel: "Rename",
                name: $renameDraft,
                errorText: $renameError,
                onConfirm: {
                    // nil = rejected (name collides with an existing
                    // folder). Keep the sheet open with an inline error
                    // instead of silently closing as if it worked.
                    guard let renamed = store.renameFolder(target.name, to: renameDraft) else {
                        renameError = "A folder with that name already exists."
                        return
                    }
                    if case .folder(let sel) = selection, sel == target.name {
                        selection = .folder(renamed)
                    }
                    renameTarget = nil
                },
                onCancel: { renameTarget = nil }
            )
        }
    }
}

private extension View {
    /// Solid green with white text when selected, a soft green while a
    /// recording is dragged over it.
    func sidebarRow(selected: Bool, targeted: Bool = false) -> some View {
        // The list insets its rows a little less than the footer's.
        padding(.leading, 2.5).padding(.trailing, 1)
        .listRowBackground(
            RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                .fill(selected ? Theme.fill : (targeted ? Theme.softFill : .clear))
                .padding(.horizontal, 10)
        )
    }
}

/// Icon, name and count, the same in every sidebar row. Sets its own colors:
/// a `Label` here takes the system's tint, which grays out with the window.
private struct SidebarLabel: View {
    let icon: MilaIcon
    let title: String
    var count = 0
    var isSelected = false

    var body: some View {
        HStack(spacing: 9) {
            icon.view()
                .foregroundStyle(isSelected ? Color.white : Theme.muted)
            Text(title)
                .font(isSelected ? Theme.text.weight(.medium) : Theme.text)
                .foregroundStyle(isSelected ? Color.white : Theme.ink)
                .lineLimit(1)
                .accessibilityValue(count > 0 ? "\(count)" : "")
            Spacer(minLength: 0)
            if count > 0 {
                Text("\(count)")
                    .font(Theme.small.monospacedDigit())
                    .foregroundStyle(isSelected ? Color.white : Theme.muted)
                    // Read as the name's value, not as a second element.
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct FolderRenameTarget: Identifiable {
    let name: String
    var id: String { name }
}

extension SidebarView {
    /// Builds one folder row that's both selectable (drives the detail
    /// view) and a drop destination for dragged recording rows. Tagging
    /// the underlying `Label` is what lets SwiftUI's List selection
    /// recognise it; the `.dropDestination` modifier carries the assign
    /// callback so each folder knows what to do when something lands on
    /// it. The `isTargeted` parameter on `.dropDestination` is wired into
    /// a subtle background tint so the user gets feedback while dragging.
    @ViewBuilder
    func folderRow(label: String,
                   count: Int,
                   selection: SidebarSelection,
                   isSelected: Bool,
                   identifier: String,
                   onDrop: @escaping (RecordingDragPayload?) -> Void) -> some View {
        FolderRow(label: label,
                  count: count,
                  selection: selection,
                  isSelected: isSelected,
                  identifier: identifier,
                  onDrop: onDrop)
    }
}

/// Stateful inner view so each row owns its own `isTargeted` flag — putting
/// the flag on `SidebarView` would make every folder light up at once.
///
/// **Layout note:** SwiftUI's `.dropDestination` on a bare `Label` inside a
/// `List` only registers a hit area the size of the icon + text glyphs,
/// which is impossible to land on with a real drag. Wrapping the label in
/// an HStack with a full-width spacer + an explicit `.contentShape` makes
/// the entire row width the drop target, which is what users expect from
/// a sidebar.
private struct FolderRow: View {
    var icon = MilaIcon.folder
    let label: String
    let count: Int
    let selection: SidebarSelection
    let isSelected: Bool
    let identifier: String
    let onDrop: (RecordingDragPayload?) -> Void

    @State private var isTargeted = false

    var body: some View {
        SidebarLabel(icon: icon, title: label, count: count, isSelected: isSelected)
        .contentShape(Rectangle())
        // A long name is cut off.
        .help(label)
        .dropDestination(for: RecordingDragPayload.self) { items, _ in
            guard let first = items.first else { return false }
            onDrop(first)
            return true
        } isTargeted: { isTargeted = $0 }
        .tag(selection)
        .accessibilityIdentifier(identifier)
        .sidebarRow(selected: isSelected, targeted: isTargeted)
    }
}

/// Shared sheet for both creating and renaming folders. Title and confirm
/// button label are parameterized so the same control serves the sidebar
/// "+ New Folder" flow, the per-recording "Move to Folder → New Folder…"
/// flow, and the folder context-menu "Rename Folder…" flow.
struct FolderNameSheet: View {
    let title: String
    let confirmLabel: String
    @Binding var name: String
    /// Inline validation message (e.g. a rename collision). Owned by the
    /// presenting view — its confirm handler sets it and keeps the sheet
    /// open; the sheet clears it as soon as the user edits the name.
    /// Defaults to a constant nil so the create-folder call sites (which
    /// have no failure mode to surface) don't have to thread state through.
    @Binding var errorText: String?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    init(title: String,
         confirmLabel: String,
         name: Binding<String>,
         errorText: Binding<String?> = .constant(nil),
         onConfirm: @escaping () -> Void,
         onCancel: @escaping () -> Void) {
        self.title = title
        self.confirmLabel = confirmLabel
        self._name = name
        self._errorText = errorText
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold))
            TextField("Folder name", text: $name)
                .textFieldStyle(.roundedBorder)
                // Return must behave like the confirm button below — without
                // the guard it fired onConfirm on a blank name the disabled
                // button was there to prevent.
                .onSubmit {
                    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    onConfirm()
                }
                .onChange(of: name) { _, _ in errorText = nil }
                .accessibilityIdentifier("folder.name.field")
            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("folder.name.error")
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.milaNormal)
                Button(confirmLabel, action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.milaPrimary)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("folder.name.confirm")
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

/// Footer pinned to the bottom-left of the sidebar. Hosts the "Trash"
/// entry (moved out of the main folder list so it's never in the way) and
/// the Settings link. Trash is also a drop destination — dragging a row
/// onto it soft-deletes the recording.
private struct SidebarFooter: View {
    @Binding var selection: SidebarSelection?
    let trashCount: Int

    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var llm: LLMSettings
    @EnvironmentObject private var guide: SetupGuide
    @EnvironmentObject private var toasts: ToastCenter
    @State private var trashTargeted = false

    var body: some View {
        // Settings sits ABOVE Trash now: the user expects Settings as
        // the always-available system anchor (the typical macOS
        // "left bottom" position for app settings) with Trash as a
        // less-frequently-used row beneath it. The previous order
        // (Trash on top, Settings on bottom) put the destructive row
        // higher than the system row, which felt inverted.
        VStack(alignment: .leading, spacing: 0) {
            if !llm.isConfigured {
                Button { guide.open(at: .ai) } label: {
                    SidebarLabel(icon: .star, title: "Connect AI").modifier(FooterRow())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.connectAI")
            }
            SettingsLink {
                SidebarLabel(icon: .gear, title: "Settings")
                    .modifier(FooterRow())
            }
            // GUI tests open Settings through this row rather than through
            // `Cmd+,`: a synthesised menu-key event needs the app to be
            // frontmost and is unreliable on the hosted macOS runners, a
            // click on a real element is not.
            .accessibilityIdentifier("sidebar.settings.link")
            .buttonStyle(.plain)

            Button {
                selection = .category(.recentlyDeleted)
            } label: {
                SidebarLabel(icon: .trash, title: "Trash", count: trashCount, isSelected: isSelectingTrash)
                    .modifier(FooterRow(fill: isSelectingTrash
                                        ? Theme.fill
                                        : (trashTargeted ? Color.red.opacity(0.18) : nil)))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sidebar.trash")
            .dropDestination(for: RecordingDragPayload.self) { items, _ in
                toasts.moveToTrash(Set(items.flatMap(\.ids)), in: store)
            } isTargeted: { trashTargeted = $0 }
        }
    }

    private var isSelectingTrash: Bool {
        if case .category(.recentlyDeleted) = selection { return true }
        return false
    }
}

/// The row shape the list above draws for itself: same height, inset and hover.
private struct FooterRow: ViewModifier {
    var fill: Color?
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .frame(height: 31)
            .background(fill ?? (hovering ? Theme.hover : .clear),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

func formatDuration(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    } else {
        return String(format: "%d:%02d", m, s)
    }
}
