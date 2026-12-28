import AppKit
import SwiftUI
import ObjectiveC
@main struct Main {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0); NSApplication.shared.setActivationPolicy(.prohibited)
        blockMenus(); sandboxWindowsAndClipboard()
        print(ProcessInfo.processInfo.operatingSystemVersionString)
        let p = NSPoint(x: 60, y: 200 - 8)
        let s = "The team agreed to ship next week and Dana owns the deck."
        for layered in [false, true] {
            print("######## layered", layered)
            let base = Text(s).font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            let w = layered ? host(base.selectableTextContextMenu { Button("Copy summary") {} }) : host(base.contextMenu { Button("Copy summary") {} })
            dump(w.contentView!)
            func hit(_ e: NSEvent) -> NSView { makeCurrent(e); return w.contentView!.hitTest(p)! }
            let t = hit(ev(w, p, .leftMouseDown))
            if !layered {
                var cls: AnyClass? = type(of: t)
                while let c = cls, c != NSView.self {
                    var n: UInt32 = 0
                    if let ms = class_copyMethodList(c, &n) { print(c, (0..<Int(n)).map { NSStringFromSelector(method_getName(ms[$0])) }) }
                    cls = class_getSuperclass(c)
                }
            }
            func state(_ why: String) {
                let fr = w.firstResponder as? NSView
                let m = NSMenu(); let i = NSMenuItem(title: "c", action: #selector(NSText.copy(_:)), keyEquivalent: ""); i.target = fr; m.addItem(i); m.update()
                print("--", why, "| fr", fr.map { "\(type(of: $0))" } ?? "nil", "is hit view", fr === t, "| ax", fr?.accessibilitySelectedText() ?? "nil", fr?.accessibilitySelectedTextRange() as Any, "| copy: valid", i.isEnabled, "responds", fr?.responds(to: i.action!) as Any)
                let pb = NSPasteboard(name: .init("x-\(UUID())")); print("   requestor", fr?.validRequestor(forSendType: .string, returnType: nil) as Any, "writes", (fr as AnyObject?)?.writeSelection?(to: pb, types: [.string]) as Any, pb.string(forType: .string) as Any); pb.releaseGlobally()
                for (n, k, mod) in [("right", NSEvent.EventType.rightMouseDown, NSEvent.ModifierFlags()), ("ctrl", .leftMouseDown, .control)] {
                    wouldOpen = []; let e = ev(w, p, k, mod); let h = hit(e); k == .rightMouseDown ? h.rightMouseDown(with: e) : h.mouseDown(with: e)
                    print("  ", n, "hit", type(of: h), "opens", wouldOpen.map { $0.1 })
                }
            }
            state("start")
            print("makeFirstResponder", w.makeFirstResponder(t)); state("focused")
            t.setAccessibilitySelectedTextRange(NSRange(location: 4, length: 4)); RunLoop.main.run(until: Date().addingTimeInterval(0.2)); state("ax range")
            if t.responds(to: #selector(NSText.selectAll(_:))) { t.perform(#selector(NSText.selectAll(_:)), with: nil); RunLoop.main.run(until: Date().addingTimeInterval(0.2)); state("selectAll") } else { print("no selectAll") }
            if (w.firstResponder as? NSView)?.responds(to: #selector(NSText.copy(_:))) == true { NSPasteboard.general.clearContents(); (w.firstResponder as? NSView)?.perform(#selector(NSText.copy(_:)), with: nil); print("copy: gives", NSPasteboard.general.string(forType: .string) as Any) }
            w.makeFirstResponder(nil); state("unfocused")
            // A drag, as events.
            let down = ev(w, NSPoint(x: 30, y: p.y), .leftMouseDown)
            for x in stride(from: 40, through: 120, by: 20) { NSApp.postEvent(ev(w, NSPoint(x: Double(x), y: p.y), .leftMouseDragged), atStart: false) }
            NSApp.postEvent(ev(w, NSPoint(x: 120, y: p.y), .leftMouseUp), atStart: false)
            makeCurrent(down); w.makeFirstResponder(t); t.mouseDown(with: down)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3)); state("dragged")
        }
    }
}
