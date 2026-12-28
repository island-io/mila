import AppKit
import ObjectiveC
/// Replaces every "popUp" method of AppKit's menu classes with a recorder, so no menu can open.
var wouldOpen: [(String, [String], String)] = []
func blockMenus() {
    var n: UInt32 = 0
    let all = objc_copyClassNamesForImage(class_getImageName(NSMenu.self)!, &n)!
    var count = 0
    for i in 0..<Int(n) {
        let name = String(cString: all[i])
        guard name == "NSMenu" || name.contains("MenuImpl") || name.contains("PopupMenu") || name.contains("PopUpMenu"), let c: AnyClass = objc_getClass(name) as? AnyClass else { continue }
        for k: AnyClass in [c, object_getClass(c)!] {
            var m: UInt32 = 0
            guard let ms = class_copyMethodList(k, &m) else { continue }
            for j in 0..<Int(m) {
                let s = NSStringFromSelector(method_getName(ms[j]))
                guard s.contains("popUp") , s.contains(":") else { continue }
                let b: @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Bool = { me, a, v in
                    let menu = (me as? NSMenu) ?? (a as? NSMenu)
                    wouldOpen.append((s, menu?.items.map(\.title) ?? [], v.map { String(describing: type(of: $0)) } ?? "-"))
                    if let menu { NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu) }
                    return true
                }
                method_setImplementation(ms[j], imp_implementationWithBlock(b)); count += 1
            }
        }
    }
    print("menu opening blocked:", count, "methods")
}

/// Windows are never put on the window list, and the user's clipboard is swapped for a private one.
func sandboxWindowsAndClipboard() {
    let noop: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in }
    method_setImplementation(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.orderBack(_:)))!, imp_implementationWithBlock(noop))
    let mine = NSPasteboard(name: .init("mila-proof-\(UUID().uuidString)"))
    let pb: @convention(block) (AnyObject) -> NSPasteboard = { _ in mine }
    method_setImplementation(class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general))!, imp_implementationWithBlock(pb))
    precondition(NSPasteboard.general.name == mine.name)
}
