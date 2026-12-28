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
    /// While words in the text are selected, the menu starts with "Copy
    /// selected text": the standard menu had that entry, and this one
    /// replaces it.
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

struct SecondaryClickLayer: NSViewRepresentable {
    func makeNSView(context: Context) -> LayerView { LayerView() }
    func updateNSView(_ nsView: LayerView, context: Context) {}

    final class LayerView: NSView {
        /// AppKit hit-tests while the click is the app's current event, which
        /// is the only way to tell a right-click from any other hit test.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            print("      [layer.hitTest] point", point, "frame", frame, "type", event.type.rawValue, "would", super.hitTest(point) != nil)
            switch event.type {
            case .rightMouseDown:
                return super.hitTest(point)
            case .leftMouseDown where event.modifierFlags.contains(.control):
                return super.hitTest(point)
            default:
                return nil
            }
        }

        /// AppKit asks this view for a menu first and then the views above it,
        /// where SwiftUI's menu is. SwiftUI doesn't know what is selected, so
        /// the entry for the selection is added here, to the menu SwiftUI
        /// builds anew for each click.
        override func menu(for event: NSEvent) -> NSMenu? {
            guard let text = textWithSelection else { return super.menu(for: event) }
            var ancestor = superview
            while let view = ancestor {
                if let menu = view.menu(for: event) {
                    let copy = NSMenuItem(title: "Copy selected text",
                                          action: #selector(NSText.copy(_:)), keyEquivalent: "")
                    copy.target = text
                    menu.insertItem(copy, at: 0)
                    return menu
                }
                ancestor = view.superview
            }
            return nil
        }

        /// The text view under this layer, if it is focused and has words
        /// selected. A selection in another view doesn't count, so only the
        /// parts on screen are compared: scrolled, this layer's hidden part
        /// lies behind whatever is above the scroll view.
        private var textWithSelection: NSView? {
            guard let text = window?.firstResponder as? NSView,
                  text.accessibilitySelectedText()?.isEmpty == false,
                  shownPart(of: self).intersects(convert(shownPart(of: text), from: text)) else { return nil }
            return text
        }

        /// `visibleRect` alone can reach past the view's own edges.
        private func shownPart(of view: NSView) -> NSRect {
            view.bounds.intersection(view.visibleRect)
        }
    }
}
