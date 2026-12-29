import SwiftUI

extension View {
    /// For every menu that has Mila's own look. Before macOS 27 such a menu
    /// ignores VoiceOver's press (VO-Space) and only answers "show menu", so
    /// this passes the press on.
    func milaMenu(_ style: some ButtonStyle) -> some View {
        menuStyle(.button).buttonStyle(style).modifier(OpensOnPress())
    }

    /// The same for `.plain`, which is another kind of style to SwiftUI.
    func milaMenu(_ style: some PrimitiveButtonStyle) -> some View {
        menuStyle(.button).buttonStyle(style).modifier(OpensOnPress())
    }
}

private struct OpensOnPress: ViewModifier {
    @State private var place = Place()

    func body(content: Content) -> some View {
        if #available(macOS 27, *) {
            content
        } else {
            content
                .background(PlaceView(place: place).accessibilityHidden(true))
                .accessibilityAction { place.view?.showMenu() }
        }
    }

    private final class Place { weak var view: PlaceNSView? }

    private struct PlaceView: NSViewRepresentable {
        let place: Place

        func makeNSView(context: Context) -> PlaceNSView { PlaceNSView() }
        func updateNSView(_ view: PlaceNSView, context: Context) { place.view = view }
    }

    /// Knows where the menu is on screen.
    private final class PlaceNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func showMenu() {
            guard let window else { return }
            let center = window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil))
            // Up from here, not down from the window's content: a menu in the
            // toolbar isn't in that.
            var view: NSView? = self
            while let around = view {
                let menu = around.accessibilityHitTest(center) as AnyObject
                if menu.accessibilityPerformShowMenu?() == true { return }
                view = around.superview
            }
        }
    }
}
