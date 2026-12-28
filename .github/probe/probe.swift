import AppKit
import SwiftUI
@main struct Main {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0); NSApplication.shared.setActivationPolicy(.prohibited)
        blockMenus(); sandboxWindowsAndClipboard()
        print(ProcessInfo.processInfo.operatingSystemVersionString)
        let p = NSPoint(x: 60, y: 200 - 8)
        let s = "The team agreed to ship next week and Dana owns the deck."
        let base = Text(s).font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        func mine() -> AnyView { AnyView(base.selectableTextContextMenu { Button("Copy summary") {} }) }
        let variants: [(String, AnyView)] = [("menu first", mine()), ("focus: selectText", mine()), ("focus: click", mine()), ("focus: makeFirstResponder", mine())]
        for (name, v) in variants {
            print("########", name)
            let w = host(v)
            dump(w.contentView!)
            func fire(_ why: String) {
                for (n, k, mod) in [("right", NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()), ("ctrl", .leftMouseDown, .control)] {
                    wouldOpen = []; let e = ev(w, p, k, mod); makeCurrent(e)
                    let h = w.contentView!.hitTest(p)
                    NSApp.postEvent(ev(w, p, k == .rightMouseDown ? .rightMouseUp : .leftMouseUp, mod), atStart: false)
                    k == .rightMouseDown ? h?.rightMouseDown(with: e) : h?.mouseDown(with: e)
                    _ = NSApp.nextEvent(matching: [.leftMouseUp, .rightMouseUp], until: nil, inMode: .default, dequeue: true)
                    print("  ", why, n, "hit", h.map { "\(type(of: $0))" } ?? "nil", "opens", wouldOpen.map { $0.1 }, "for", wouldOpen.map { $0.2 })
                }
            }
            func state(_ why: String) {
                let fr = w.firstResponder as? NSView
                print("--", why, "| fr", fr.map { "\(type(of: $0)) \($0.frame)" } ?? "nil", "| ax", fr?.accessibilitySelectedText() ?? "nil", "ran", (fr as? NSTextView)?.selectedRange() as Any)
                fire(why)
            }
            if name == "menu first" { state("start") }
            let l = ev(w, p, .leftMouseDown); makeCurrent(l); let t = w.contentView!.hitTest(p)!
            print("plain click hits", type(of: t), "afr", t.acceptsFirstResponder)
            switch name {
            case "focus: selectText": (t as? NSTextField)?.selectText(nil)
            case "focus: click":
                NSApp.postEvent(ev(w, p, .leftMouseUp), atStart: false); t.mouseDown(with: l)
                _ = NSApp.nextEvent(matching: [.leftMouseUp], until: nil, inMode: .default, dequeue: true)
            default: print("makeFirstResponder", w.makeFirstResponder(t))
            }
            state("focused")
            (w.firstResponder as? NSView)?.setAccessibilitySelectedTextRange(NSRange(location: 4, length: 4)); state("range")
            dump(w.contentView!)
        }
    }
}
