import SwiftUI

/// The messages in `ToastCenter`, newest at the bottom.
struct ToastStack: View {
    @EnvironmentObject private var center: ToastCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(center.toasts) { toast in
                row(toast)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: center.toasts.map(\.id))
        .onChange(of: center.toasts.last?.id) { _, id in
            guard id != nil, let text = center.toasts.last?.text else { return }
            AccessibilityNotification.Announcement(text).post()
        }
    }

    private func row(_ toast: ToastCenter.Toast) -> some View {
        HStack(spacing: 10) {
            toast.icon.view(size: 16).foregroundStyle(Theme.accent)
            Text(toast.text)
                .font(Theme.text)
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
            if toast.undo != nil {
                Button("Undo") { center.undo(toast) }
                    .buttonStyle(MilaButtonStyle(kind: .plain, height: 26))
                    .accessibilityIdentifier("toast.undo")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, toast.undo == nil ? 14 : 9)
        .padding(.vertical, 9)
        .floatingCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toast")
    }
}
