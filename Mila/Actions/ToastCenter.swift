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

    func show(_ text: String, icon: MilaIcon = .check, undo: (@MainActor () -> Void)? = nil) {
        let toast = Toast(text: text, icon: icon, undo: undo)
        toasts.append(toast)
        Task { [weak self, duration] in
            try? await Task.sleep(for: duration)
            self?.dismiss(toast.id)
        }
    }

    func undo(_ toast: Toast) {
        guard toasts.contains(where: { $0.id == toast.id }) else { return }
        dismiss(toast.id)
        toast.undo?()
    }

    private func dismiss(_ id: UUID) {
        toasts.removeAll { $0.id == id }
    }
}
