import AppKit
import SwiftUI

extension View {
    /// `.contextMenu` for a `Text` that also has `.textSelection(.enabled)`.
    ///
    /// Selectable text is drawn with an AppKit text view on top, and that view
    /// answers a right-click with the standard Cut / Copy / Font menu, so a
    /// plain `.contextMenu` on the same `Text` never opens over the glyphs
    /// (seen on macOS 27). Attaching the menu to a wrapper doesn't help
    /// either: the text view is still hit first.
    ///
    /// This puts the menu on a clear layer above the text that takes ONLY
    /// right-clicks and control-clicks. Everything else falls through to
    /// the text, so drag-selection keeps working. The layer spans
    /// the view's whole frame, so the empty end of a short line opens the menu
    /// too.
    ///
    /// The text keeps the plain `.contextMenu` as well: the layer is not an
    /// accessibility element, so that one is what gives VoiceOver its
    /// "show menu" action. `SummaryContextMenuTests` pins all of this.
    func selectableTextContextMenu<MenuItems: View>(
        @ViewBuilder menuItems: () -> MenuItems
    ) -> some View {
        contextMenu(menuItems: menuItems)
            .overlay { SecondaryClickLayer().contextMenu(menuItems: menuItems) }
    }
}

private struct SecondaryClickLayer: NSViewRepresentable {
    func makeNSView(context: Context) -> LayerView { LayerView() }
    func updateNSView(_ nsView: LayerView, context: Context) {}

    final class LayerView: NSView {
        /// AppKit hit-tests while the click is the app's current event, which
        /// is the only way to tell a right-click from any other hit test.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown:
                return super.hitTest(point)
            case .leftMouseDown where event.modifierFlags.contains(.control):
                return super.hitTest(point)
            default:
                return nil
            }
        }
    }
}
