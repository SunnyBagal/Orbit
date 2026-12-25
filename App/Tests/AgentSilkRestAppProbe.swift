import AppKit

/// The silk behind the Agents charts is drawn only while a chart page shows. On Sessions nobody sees it, so opening, laying out
/// and resizing the page makes no picture of it, in the notch and in the Library.
@main @MainActor
enum AgentSilkRestAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { missed += 1; print("MISS " + what) }
  }
  static func picture(_ pages: AgentPages) -> CGImage? {
    guard let picture = pages.silk.layer?.sublayers?.first?.contents else { return nil }
    return (picture as! CGImage)
  }
  static func host(_ view: NSView) -> NSWindow {
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    return window
  }
  static func fits(_ pages: AgentPages) -> Bool {
    picture(pages)?.width == Int(ceil(pages.silk.bounds.width / AgentSilkView.cell)) && picture(pages)?.height == Int(ceil(pages.silk.bounds.height / AgentSilkView.cell))
  }

  static func walk(_ name: String, _ view: NSView, _ pages: AgentPages, _ size: NSSize, _ go: (Int) -> Void) {
    view.layoutSubtreeIfNeeded()
    check(picture(pages) == nil, "\(name): opened on Sessions, no silk is drawn")
    view.setFrameSize(NSSize(width: size.width + 60, height: size.height + 40))
    view.layoutSubtreeIfNeeded()
    check(picture(pages) == nil, "\(name): nor when Sessions gets another size")
    for tab in [0, 2, 3] {
      go(tab)
      view.layoutSubtreeIfNeeded()
      check(fits(pages), "\(name): page \(tab) has its silk, as big as the page")
      view.setFrameSize(NSSize(width: size.width + CGFloat(tab) * 10, height: size.height))
      view.layoutSubtreeIfNeeded()
      check(fits(pages), "\(name): and after another size")
      go(1)
      view.layoutSubtreeIfNeeded()
      check(picture(pages) == nil, "\(name): back on Sessions it's let go")
      view.setFrameSize(NSSize(width: size.width + 30, height: size.height + 30))
      view.layoutSubtreeIfNeeded()
      check(picture(pages) == nil, "\(name): and stays away")
    }
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    LibraryWindow.benchOffscreen = true
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-silk-" + UUID().uuidString)!)
    let live = AgentLiveStore(nil)
    hub.live = live
    OrbitWorkspace.shared = hub
    AgentMotionView.reduceMotion = { true }
    let notch = AgentDashboard(hub: hub), size = NSSize(width: 760, height: notch.height(for: 760))
    notch.frame = NSRect(origin: .zero, size: size)
    notch.refresh()
    let first = host(notch)
    walk("notch", notch, notch.pages, size) { notch.tabs.picked?($0) }
    let library = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620)), second = host(library)
    library.show(agents: true)
    library.tabs.buttons[1].run?()
    walk("Library", library, library.board, NSSize(width: 900, height: 620)) { library.tabs.buttons[$0].run?() }
    _ = (first, second)
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS the silk is drawn only where it shows")
  }
}
