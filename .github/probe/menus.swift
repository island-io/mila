import SwiftUI
import AppKit
struct Style: ButtonStyle { func makeBody(configuration: Configuration) -> some View { configuration.label.padding(8).background(Color.gray, in: Capsule()) } }
struct Items: View { var body: some View { Button("one"){}; Button("two"){} } }
final class Anchor: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  var center: NSPoint { convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil) }
  func showMenu() {
    guard let window else { return print("no window") }
    let hit = window.contentView?.accessibilityHitTest(window.convertPoint(toScreen: center))
    let ok = (hit as AnyObject).accessibilityPerformShowMenu?()
    print("  hit", type(of: hit as Any), ok as Any)
  }
  func click() {
    guard let window else { return }
    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      if let e = NSEvent.mouseEvent(with: t, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { window.sendEvent(e) }
    }
  }
}
final class Box { weak var view: Anchor? }
struct AnchorView: NSViewRepresentable { let box: Box
  func makeNSView(context: Context) -> Anchor { let v = Anchor(); box.view = v; return v }
  func updateNSView(_ v: Anchor, context: Context) { box.view = v } }
struct Press: ViewModifier { let clicks: Bool; @State var box = Box()
  func body(content: Content) -> some View { content.background(AnchorView(box: box).accessibilityHidden(true)).accessibilityAction { clicks ? box.view?.click() : box.view?.showMenu() } } }
struct L: View { var body: some View { HStack { Text("val"); Image(systemName:"chevron.down").accessibilityHidden(true) } } }
struct V: View {
  @State var sel = 1
  var body: some View { VStack(spacing: 2) {
    Group {
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(Text("Name")).accessibilityValue(Text("val")).accessibilityIdentifier("A-now")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .accessibilityIdentifier("B-now-without-label")
      Menu { Items() } label: { L().accessibilityLabel(Text("Name")) }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .accessibilityIdentifier("C-label-inside")
      Menu { Items() } label: { L().padding(8).background(Color.gray, in: Capsule()) }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(Text("Name")).accessibilityIdentifier("D-plain")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).fixedSize()
        .accessibilityLabel(Text("Name")).accessibilityIdentifier("E-indicator")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(.bordered).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(Text("Name")).accessibilityIdentifier("F-bordered")
    }
    Group {
      Menu { Items() } label: { Text("val") }.fixedSize().accessibilityLabel(Text("Name")).accessibilityIdentifier("G-default")
      Menu { Items() } label: { L() }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel(Text("Name")).accessibilityIdentifier("H-borderless")
      Picker("Name", selection: $sel) { Text("one").tag(1); Text("two").tag(2) }.pickerStyle(.menu).labelsHidden().fixedSize().accessibilityIdentifier("I-picker")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .accessibilityRepresentation { Menu("Name") { Items() }.accessibilityIdentifier("J-representation-menu") }
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .accessibilityElement(children: .combine).accessibilityLabel(Text("Name")).accessibilityIdentifier("K-combine")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .modifier(Press(clicks: false)).accessibilityLabel(Text("Name")).accessibilityIdentifier("M-press-shows")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .modifier(Press(clicks: true)).accessibilityLabel(Text("Name")).accessibilityIdentifier("N-press-clicks")
      Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize()
        .modifier(Press(clicks: false)).accessibilityLabel(Text("Name")).accessibilityIdentifier("O-disabled").disabled(true)
      ZStack {
        Menu { Items() } label: { L() }.menuStyle(.button).buttonStyle(Style()).menuIndicator(.hidden).fixedSize().accessibilityHidden(true)
        Menu("Name") { Items() }.fixedSize().opacity(0.02).allowsHitTesting(false).accessibilityIdentifier("L-hidden-default")
      }
    }
  }.padding() }
}
MainActor.assumeIsolated {
  let app = NSApplication.shared; app.setActivationPolicy(.accessory)
  app.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
  print(ProcessInfo.processInfo.operatingSystemVersionString)
  func s(_ n: String, _ o: NSObject) -> String { let q = Selector((n)); guard o.responds(to: q) else { return "-" }
    let v = o.perform(q)?.takeUnretainedValue(); return v as? String ?? (v as? NSAttributedString)?.string ?? "nil" }
  var opened = 0
  NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { n in opened += 1; let m = n.object as! NSMenu
    RunLoop.main.perform(inModes: [.common, .eventTracking]) { m.cancelTracking() } }
  for panel in [true, false] {
    let r = NSRect(x: 100, y: 200, width: 300, height: 600)
    let p: NSWindow = panel ? NSPanel(contentRect: r, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
      : NSWindow(contentRect: r, styleMask: [.titled], backing: .buffered, defer: false)
    p.isReleasedWhenClosed = false
    p.contentView = NSHostingView(rootView: V())
    if panel { p.orderFrontRegardless() } else { app.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil) }
    RunLoop.main.run(until: Date().addingTimeInterval(0.7))
    print(panel ? "PANEL" : "WINDOW")
    var seen = Set<String>()
    for o in (p.contentView?.accessibilityChildren() ?? []).compactMap({ $0 as? NSObject }) {
      let id = s("accessibilityIdentifier", o)
      let first = seen.insert(id).inserted
      var line = "\(id)\(first ? "" : " (again)") role=\(s("accessibilityRole", o)) title=\(s("accessibilityTitle", o)) label=\(s("accessibilityLabel", o)) value=\(s("accessibilityValue", o))"
      for (name, sel) in [("press", "accessibilityPerformPress"), ("showMenu", "accessibilityPerformShowMenu")] {
        opened = 0
        let r = sel == "accessibilityPerformPress" ? (o as AnyObject).accessibilityPerformPress?() : (o as AnyObject).accessibilityPerformShowMenu?()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        line += " \(name)=\(r.map(String.init) ?? "nil")/\(opened)"
      }
      print(line)
    }
    p.orderOut(nil)
  }
}
