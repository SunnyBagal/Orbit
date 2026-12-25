import AppKit
import ClipCore
import ClipCoreTestSupport

/// The keyboard stays on Collect in the notch's queue when Collect goes off, or when a copy joins and its spoken name counts on.
/// It must never land on Undo, where a second press of Space would take back an edit. Synthetic clips, nothing is shown.
@main @MainActor
enum CollectKeepsKeyboardAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(ok || seen.isEmpty ? "" : " | " + seen)")
  }

  /// A window whose keyboard the probe gives and takes.
  final class Panel: NSWindow {
    var hasKeyboard = true
    override var isKeyWindow: Bool { hasKeyboard }
  }

  static func buttons(_ page: NSView) -> [StudyButton] { page.subviews.compactMap { $0 as? StudyButton } }
  static func collect(_ page: NSView) -> StudyButton? { buttons(page).first { $0.accessibilityLabel()?.hasPrefix("Collect") == true } }
  static func name(_ window: NSWindow) -> String { (window.firstResponder as? NSView)?.accessibilityLabel() ?? "nothing" }

  static func run() throws {
    let suite = "collect-keyboard-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared, collector = hub.collector
    hub.connect(defaults: defaults)
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("collect-keyboard"))
    var ids: [ItemID] = []
    for i in 1...4 {
      if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("synthetic note \(i)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id) }
    }
    guard ids.count == 4 else { return check(false, "four clips", "\(ids.count)") }
    var copies = 10
    collector.clipboard = { copies }

    let page = NotchShelfPage(store: store, queue: true), size = NSSize(width: 760, height: page.height(for: 760))
    let window = Panel(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    page.frame = NSRect(origin: .zero, size: size)
    window.contentView!.addSubview(page)

    /// Three clips, an edit that Undo can take back, Collect on or off, and the keyboard on its button.
    func start(on: Bool) {
      collector.turnOff()
      hub.update { $0.queue = ids.prefix(3).map(\.rawValue) }
      hub.editQueue { $0.reverse() }
      if on { collector.turnOn() }
      page.refresh()
      window.makeFirstResponder(collect(page))
      check(collector.isOn == on && hub.canUndoQueue && buttons(page).contains { $0.title == "Undo" } && name(window).hasPrefix("Collect"),
            "control: Collect is \(on ? "on" : "off") and has the keyboard, and Undo is there", name(window))
    }

    start(on: true)
    let queue = hub.data.queue
    collect(page)?.performClick(nil)
    page.refresh()
    check(!collector.isOn && name(window) == "Collect", "stopped by keyboard, its button still has the keyboard", name(window))
    check(hub.data.queue == queue && hub.canUndoQueue, "…and the edit is as it was")

    start(on: true)
    copies = 11
    collector.copied(11, ids[3])
    page.refresh()
    check(hub.data.queue.count == 4 && name(window) == "Collect, on, 4 clips", "a copy joins: its button still has the keyboard", "\(hub.data.queue.count) \(name(window))")

    start(on: false)
    collect(page)?.performClick(nil)
    page.refresh()
    check(collector.isOn && name(window) == "Collect, on, 3 clips", "started while the panel keeps the keyboard: its button still has it", name(window))

    // Another button keeps it as before.
    start(on: true)
    window.makeFirstResponder(buttons(page).first { $0.accessibilityLabel() == "Paste with ⌘V" })
    collector.turnOff()
    page.refresh()
    check(name(window) == "Paste with ⌘V", "control: the keyboard on the paste button stays there", name(window))

    // Without the keyboard the page doesn't take it.
    start(on: true)
    window.makeFirstResponder(nil)
    window.hasKeyboard = false
    collector.turnOff()
    page.refresh()
    check((window.firstResponder as? NSView)?.isDescendant(of: page) != true, "control: a panel without the keyboard doesn't take it", name(window))

    collector.clipboard = nil
    hub.update { $0.queue = [] }
    window.contentView = nil
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    try run()
    print("\(good) of \(good + bad) ok")
    guard bad == 0, good > 0 else { print("FAIL"); exit(1) }
    print("PASS Collect keeps the keyboard")
  }
}
