import Foundation

/// Short messages about things Mila did by itself, shown for a few seconds
/// in the corner of the window.
@MainActor
final class ToastCenter: ObservableObject {
    struct Toast: Identifiable {
        let id = UUID()
        let text: String
        let icon: MilaIcon
        let undo: (@MainActor () -> Void)?
    }

    @Published private(set) var toasts: [Toast] = []

    /// Long enough to read one line and reach for Undo.
    var duration: Duration = .milliseconds(6500)

    @discardableResult
    func show(_ text: String, icon: MilaIcon = .check, undo: (@MainActor () -> Void)? = nil) -> UUID {
        let toast = Toast(text: text, icon: icon, undo: undo)
        toasts.append(toast)
        Task { [weak self, duration] in
            try? await Task.sleep(for: duration)
            self?.dismiss(toast.id)
        }
        return toast.id
    }

    func undo(_ toast: Toast) {
        guard toasts.contains(where: { $0.id == toast.id }) else { return }
        dismiss(toast.id)
        toast.undo?()
    }

    /// Also for one whose Undo has nothing left to do.
    func dismiss(_ id: UUID) {
        toasts.removeAll { $0.id == id }
    }
}

extension ToastCenter {
    /// Every way to delete recordings in the window goes through here, so that
    /// each one can be undone.
    @discardableResult
    func moveToTrash(_ ids: Set<UUID>, in store: RecordingStore) -> Bool {
        let going = Set(store.recordings.filter { ids.contains($0.id) && !$0.isTrashed }.map(\.id))
        guard store.softDelete(ids: going) > 0 else { return false }
        show(going.count == 1 ? "Moved to Trash" : "\(going.count) recordings moved to Trash", icon: .trash) { [weak store] in
            store?.restore(ids: going)
        }
        return true
    }

    func deleteFolder(_ name: String, in store: RecordingStore) {
        guard store.folders.contains(name) else { return }
        let members = store.deleteFolder(name)
        show("Deleted the folder \u{201C}\(name)\u{201D}", icon: .folder) { [weak store] in
            store?.restoreFolder(name, with: members)
        }
    }
}
