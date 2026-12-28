import AppKit
import SwiftUI

// Never ordered in: nothing is shown on screen.
@MainActor func host(_ v: some View) -> NSWindow {
    let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 200),
                     styleMask: [.borderless], backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    w.contentView = NSHostingView(rootView: AnyView(v.frame(width: 600, height: 200, alignment: .topLeading)))
    w.contentView!.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    return w
}
@MainActor func ev(_ w: NSWindow, _ p: NSPoint, _ t: NSEvent.EventType, _ m: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(with: t, location: p, modifierFlags: m, timestamp: ProcessInfo.processInfo.systemUptime,
                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
}
@MainActor func makeCurrent(_ e: NSEvent) {
    NSApp.postEvent(e, atStart: true)
    _ = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(1), inMode: .default, dequeue: true)
}
@MainActor func dump(_ v: NSView, _ d: Int = 0) {
    print(String(repeating: "  ", count: d) + "\(type(of: v)) \(v.frame) afr=\(v.acceptsFirstResponder) super=\(String(describing: v.superclass))")
    v.subviews.forEach { dump($0, d + 1) }
}
@MainActor func chain(_ v: NSView?) { var c = v; while let x = c { print("   chain", type(of: x)); c = x.superview } }
@MainActor func menu(_ v: NSView?, _ e: NSEvent) {
    var c = v
    while let x = c {
        if let m = x.menu(for: e) {
            print("   menu from", type(of: x), "delegate", m.delegate as Any, "class", type(of: m))
            for i in m.items { print("     -", i.title, i.action as Any, i.target.map { type(of: $0) } as Any, "enabled", i.isEnabled) }
            return
        }
        c = x.superview
    }
    print("   no menu")
}

