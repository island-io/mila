import SwiftUI
import AppKit

/// The set of recordings checked in a recordings list for a bulk action.
///
/// Separate from `SidebarSelection`, which is the one recording (or list)
/// the detail pane shows. A plain click still opens a recording; ⌘-click
/// toggles a row into this set and ⇧-click adds the range from the last
/// toggled row. The list publishes its visible order through `setVisible`,
/// so a row that leaves the list (deleted, moved, filtered out by search)
/// drops out of the set too.
@MainActor
final class RecordingMultiSelection: ObservableObject {
    @Published private(set) var ids: Set<UUID> = []
    /// Ids a permanent delete is waiting on a confirmation for. `ContentView`
    /// hosts the one dialog, so the bulk bar, the context menu and the
    /// Delete key all ask through here.
    @Published var pendingPermanentDelete: Set<UUID>?

    /// Row order as the list shows it, top to bottom.
    private(set) var visibleOrder: [UUID] = []
    /// Where a ⇧-click range starts: the last row toggled with ⌘-click, or
    /// the row a ⇧-click picked when there was none.
    private(set) var anchor: UUID?

    /// The row the arrow keys moved to, for the list to scroll to.
    private(set) var movedTo: UUID?

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }
    func contains(_ id: UUID) -> Bool { ids.contains(id) }
    var allVisibleSelected: Bool { !visibleOrder.isEmpty && ids.isSuperset(of: visibleOrder) }

    func toggle(_ id: UUID) {
        if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
        anchor = id
    }

    /// Add every row between the anchor and `id`, inclusive. With no anchor
    /// (or one that is no longer listed) it adds just that row, which starts
    /// the next range. Never a toggle: ⌘A sets no anchor, and a ⇧-click right
    /// after it would otherwise uncheck the row it was meant to extend to.
    func extend(to id: UUID) {
        guard let anchor,
              let from = visibleOrder.firstIndex(of: anchor),
              let to = visibleOrder.firstIndex(of: id) else {
            ids.insert(id)
            anchor = id
            return
        }
        ids.formUnion(visibleOrder[min(from, to)...max(from, to)])
    }

    /// The arrow keys: check only the next row, or the first or last one when
    /// nothing is checked. False when there is no row to go to.
    @discardableResult
    func move(down: Bool) -> Bool {
        let checked = visibleOrder.indices.filter { ids.contains(visibleOrder[$0]) }
        guard !visibleOrder.isEmpty else { return false }
        let last = visibleOrder.count - 1
        let row: Int
        if let edge = down ? checked.last : checked.first {
            row = min(max(edge + (down ? 1 : -1), 0), last)
        } else {
            row = down ? 0 : last
        }
        let id = visibleOrder[row]
        movedTo = id
        anchor = id
        ids = [id]
        return true
    }

    func selectAllVisible() {
        ids = Set(visibleOrder)
    }

    func clear() {
        ids = []
        anchor = nil
    }

    func setVisible(_ order: [UUID]) {
        let pruned = ids.intersection(order)
        // `allVisibleSelected` (the bar's Select All) depends on the order
        // too, and the order is not published: a row arriving in a fully
        // checked list makes Select All useful again with `ids` unchanged.
        // Publish that flip alone, so a list appearing with nothing checked
        // still costs its rows nothing.
        let allSelectedAfter = !order.isEmpty && pruned.isSuperset(of: order)
        if pruned == ids, allSelectedAfter != allVisibleSelected {
            objectWillChange.send()
        }
        visibleOrder = order
        if pruned != ids { ids = pruned }
        if let anchor, !order.contains(anchor) { self.anchor = nil }
    }

    /// What a drag that starts on `id` carries: every checked row, in list
    /// order, when `id` is one of several checked rows (as in Finder);
    /// otherwise just `id`, checked or not.
    func dragIDs(for id: UUID) -> [UUID] {
        guard ids.count > 1, ids.contains(id) else { return [id] }
        return visibleOrder.filter { ids.contains($0) }
    }

    func requestPermanentDelete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        pendingPermanentDelete = ids
    }
}

/// The keys the recordings lists respond to. Pure, so tests can pin which
/// key and modifier combinations count.
enum RecordingListKey: Equatable {
    case delete
    case commandDelete
    case selectAll
    case clearSelection
    case up
    case down
    case open

    static let deleteKeyCode: UInt16 = 51
    static let forwardDeleteKeyCode: UInt16 = 117
    static let escapeKeyCode: UInt16 = 53
    static let returnKeyCode: UInt16 = 36
    static let enterKeyCode: UInt16 = 76
    static let downKeyCode: UInt16 = 125
    static let upKeyCode: UInt16 = 126

    static func classify(_ event: NSEvent) -> RecordingListKey? {
        classify(keyCode: event.keyCode, characters: event.characters, modifiers: event.modifierFlags)
    }

    /// `characters` is the event's `characters`, which macOS produces with
    /// the modifiers applied. Delete and Esc are matched by key code (they sit
    /// in the same place on every layout); ⌘A by the character the key types
    /// WITH ⌘ held:
    /// - Key code 0 is A only on QWERTY. On AZERTY it types Q, and ⌘Q there
    ///   must still quit rather than select every row.
    /// - Hebrew and Russian type their own letter on that key (ש, ф), and
    ///   `charactersIgnoringModifiers` reports that letter. With ⌘ held those
    ///   layouts type "a", so matching `characters` keeps ⌘A working there.
    static func classify(keyCode: UInt16,
                         characters: String?,
                         modifiers: NSEvent.ModifierFlags) -> RecordingListKey? {
        // Caps Lock, and the fn/keypad bits the forward-delete key carries on
        // some keyboards, don't change what the user meant.
        let mods = modifiers.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .function, .numericPad])
        switch keyCode {
        case deleteKeyCode, forwardDeleteKeyCode:
            if mods.isEmpty { return .delete }
            return mods == .command ? .commandDelete : nil
        case escapeKeyCode:
            return mods.isEmpty ? .clearSelection : nil
        case returnKeyCode, enterKeyCode:
            return mods.isEmpty ? .open : nil
        case downKeyCode:
            return mods.isEmpty ? .down : nil
        case upKeyCode:
            return mods.isEmpty ? .up : nil
        default:
            return mods == .command && characters?.lowercased() == "a" ? .selectAll : nil
        }
    }
}

/// Whether the open recording has transcript lines selected (#357). A click
/// on a line selects it, and while any is selected a Delete is about those
/// lines, never about the recording: `ContentView` leaves the key alone.
struct TranscriptLinesSelectedKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Installs a local key-down monitor while its window is key and hands the
/// recordings-list keys to `handler`. The handler returns whether it used the
/// key; an unused key goes on to the responder chain as usual.
///
/// Keys are left alone while the user types: when the first responder is an
/// editable text view (a text field's field editor, the transcript editor),
/// Delete and ⌘A belong to the text. A sheet or another window being key also
/// leaves them alone.
struct RecordingListKeyMonitor: NSViewRepresentable {
    /// Also gets what has the keyboard's focus.
    let handler: (RecordingListKey, NSResponder?) -> Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = handler
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    func makeCoordinator() -> Coordinator { Coordinator(handler: handler) }

    @MainActor
    final class Coordinator {
        var handler: (RecordingListKey, NSResponder?) -> Bool
        weak var view: NSView?
        private var monitor: Any?

        init(handler: @escaping (RecordingListKey, NSResponder?) -> Bool) {
            self.handler = handler
        }

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let handled = MainActor.assumeIsolated { self.handle(event) }
                return handled ? nil : event
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window = view?.window,
                  event.window === window,
                  window.isKeyWindow,
                  window.attachedSheet == nil,
                  !Self.isEditingText(window.firstResponder),
                  let key = RecordingListKey.classify(event)
            else { return false }
            return handler(key, window.firstResponder)
        }

        static func isEditingText(_ responder: NSResponder?) -> Bool {
            if let textView = responder as? NSTextView { return textView.isEditable }
            if let field = responder as? NSTextField { return field.isEditable }
            return false
        }
    }
}

/// Bottom bar over a recordings list while rows are checked: how many, and
/// what can be done to all of them at once.
struct RecordingBulkActionBar: View {
    /// The list is "Recently Deleted": offer Restore and a permanent delete
    /// instead of Move to Folder and Move to Trash.
    let inTrash: Bool

    @EnvironmentObject private var multi: RecordingMultiSelection
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var toasts: ToastCenter

    @State private var promptForNewFolder = false
    @State private var newFolderDraft = ""

    var body: some View {
        // The sheet hangs off this VStack, which exists with or without the
        // bar: filing into a new folder clears the selection, which removes
        // the bar while the sheet is still closing, and a background change
        // (rows leaving the list) can uncheck every row while the user is
        // still typing. Not a `Group`, whose modifiers go to its children:
        // with nothing checked there would be no view to host the sheet.
        VStack(spacing: 0) {
            if !multi.isEmpty { bar }
        }
        .sheet(isPresented: $promptForNewFolder) {
            FolderNameSheet(
                title: "New Folder",
                confirmLabel: "Create",
                name: $newFolderDraft,
                onConfirm: {
                    if let created = store.createFolder(newFolderDraft) {
                        store.assign(ids: multi.ids, toFolder: created)
                        multi.clear()
                    }
                    promptForNewFolder = false
                },
                onCancel: { promptForNewFolder = false }
            )
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Text("\(multi.count) selected")
                .font(Theme.text.weight(.medium))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
                .fixedSize()
                .accessibilityIdentifier("bulk.count")
            Button("Select all") { multi.selectAllVisible() }
                .buttonStyle(.milaPlain)
                .disabled(multi.allVisibleSelected)
                .help("Select every recording in this list (⌘A)")
                .accessibilityIdentifier("bulk.selectAll")
            Spacer(minLength: 0)
            if inTrash {
                Button {
                    store.restore(ids: multi.ids)
                    multi.clear()
                } label: {
                    label("Restore", .undo)
                }
                .buttonStyle(.milaNormal)
                .accessibilityIdentifier("bulk.restore")
                Button(role: .destructive) {
                    multi.requestPermanentDelete(multi.ids)
                } label: {
                    label("Delete permanently…", .trash)
                }
                .buttonStyle(MilaButtonStyle(kind: .normal, isDestructive: true))
                .accessibilityIdentifier("bulk.deletePermanently")
            } else {
                Menu {
                    BulkFolderMenuItems(ids: multi.ids) {
                        newFolderDraft = ""
                        promptForNewFolder = true
                    }
                } label: {
                    MenuLabel(icon: .folder, text: "Move to folder")
                }
                .milaMenu(.milaNormal)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityIdentifier("bulk.moveToFolder")
                Button(role: .destructive) {
                    toasts.moveToTrash(multi.ids, in: store)
                    multi.clear()
                } label: {
                    label("Move to Trash", .trash)
                }
                .buttonStyle(.milaNormal)
                .help("Move the selected recordings to the trash (⌫)")
                .accessibilityIdentifier("bulk.trash")
            }
            Button {
                multi.clear()
            } label: {
                MilaIcon.close.view(size: 16)
            }
            .buttonStyle(.milaIcon)
            .help("Clear the selection (Esc)")
            .accessibilityLabel("Clear the selection")
            .accessibilityIdentifier("bulk.clear")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(Theme.background)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
    }

    private func label(_ text: String, _ icon: MilaIcon) -> some View {
        HStack(spacing: 7) {
            icon.view(size: 16)
            Text(text)
        }
    }
}

/// "No folder", every folder, then "New Folder…", applied to a set of recordings.
/// Shared by the bulk bar's menu and the multi-row context menu.
struct BulkFolderMenuItems: View {
    let ids: Set<UUID>
    let onNewFolder: () -> Void

    @EnvironmentObject private var multi: RecordingMultiSelection
    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        Button("No folder") {
            store.assign(ids: ids, toFolder: nil)
            multi.clear()
        }
        if !store.folders.isEmpty {
            Divider()
            ForEach(store.folders, id: \.self) { folder in
                Button(folder) {
                    store.assign(ids: ids, toFolder: folder)
                    multi.clear()
                }
            }
        }
        Divider()
        Button("New Folder…", action: onNewFolder)
    }
}
