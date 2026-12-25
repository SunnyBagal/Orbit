import AppKit
import ClipCore
import ClipCoreTestSupport

/// Where Tab and Shift-Tab go in the text panel, with keyboard navigation off and on, right after
/// opening and after everything that rebuilds its rows (synthetic store, disposable defaults).
/// Tab goes to the list and Shift-Tab to the search bar; the ring is bar, field, list. With
/// keyboard navigation on, a Tab the list handles itself goes to the selected row's button.
@main
@MainActor
enum PanelTabOrderAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try requireOrbitGuard()
      try await verify()
      print("Panel Tab order: \(walks) walks, each as expected.")
    } catch {
      print("Panel Tab order probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func pump(_ seconds: Double) async {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.004, true) }
      await Task.yield()
    }
  }

  static func until(_ message: String, _ done: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(15)
    while !done() {
      try require(ContinuousClock.now < end, "timeout: " + message)
      await pump(0.01)
    }
  }

  static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
    guard let view else { return nil }
    if let hit = view as? T { return hit }
    for child in view.subviews { if let hit = find(type, in: child) { return hit } }
    return nil
  }

  /// Runs `body` as if the system's keyboard navigation setting were `on`, in this process only.
  static func withKeyboardNavigation<T>(_ on: Bool, _ body: () throws -> T) throws -> T {
    guard let method = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isFullKeyboardAccessEnabled")) else {
      throw Failure(description: "no keyboard navigation setting to stand in for")
    }
    let stand: @convention(block) (AnyObject) -> Bool = { _ in on }
    let original = method_setImplementation(method, imp_implementationWithBlock(stand))
    defer { method_setImplementation(method, original) }
    return try body()
  }

  static var walks = 0

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("panel-tab-order-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-panel-tab-order-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let base = Date().timeIntervalSince1970 - 100_000
    for i in 0..<700 {
      let entry: (String, Provider) = i % 50 == 7
        ? (PasteboardTypes.png, .bytes(Synthetic.image(width: 48, height: 30, format: .png, seed: UInt64(i) + 1)))
        : (PasteboardTypes.plainText, .text("synthetic \(i) \(i % 100 == 0 ? "rare" : "common")"))
      _ = try store.ingest(RecordingSnapshot(changeCount: i + 1, [entry]),
                           context: CaptureContext(frontmostAppBundleID: "com.example.Editor",
                                                   now: Date(timeIntervalSince1970: base + Double(i) * 60)))
    }
    for clip in try store.page(.text, limit: 2).items { try store.pin(clip.id) }

    let settings = AppSettings(defaults: defaults)
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.frontmostApp = { nil }
    let app = OrbitApp(environment: environment) { _, _, _, _ in }
    guard let screen = NSScreen.main else { throw Failure(description: "no screen") }
    let geometry = NotchGeometry(screen: screen, panelSize: NSSize(width: 440, height: 473))
    app.configureHistoryPanels(store: store, geometry: geometry)
    guard let panel = NSApp.windows.first(where: { $0.accessibilityLabel() == "Soltro Text History" }),
          let bar = find(SearchBar.self, in: panel.contentView) else { throw Failure(description: "no text panel") }
    var table: NSTableView { find(NSTableView.self, in: panel.contentView)! }

    func name(_ responder: NSResponder?) -> String {
      if let text = responder as? NSTextView, text.isFieldEditor { return "field" }
      if responder is SearchBar { return "bar" }
      if responder is NSTableView { return "list" }
      if let view = responder as? NSView {
        if let cell = sequence(first: view, next: \.superview).first(where: { $0 is HistoryCell }) as? HistoryCell {
          let row = table.row(for: cell)
          return row >= 0 && row == table.selectedRow ? "selected row's button" : "row \(row)"
        }
        if let label = view.accessibilityLabel(), !label.isEmpty { return label }
      }
      return responder.map { "\(type(of: $0))" } ?? "nothing"
    }
    /// The keys themselves, through the panel, like the person's.
    func press(_ back: Bool) {
      let text = back ? "\u{19}" : "\t"
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: back ? .shift : [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                         context: nil, characters: text, charactersIgnoringModifiers: text,
                                         isARepeat: false, keyCode: 48) else { return }
      panel.sendEvent(event)
    }
    /// The window's own step, which the search bar can't take back: the whole ring.
    func step(_ back: Bool) {
      if let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor {
        editor.doCommand(by: back ? #selector(NSResponder.insertBacktab(_:)) : #selector(NSResponder.insertTab(_:)))
      } else if back { panel.selectPreviousKeyView(nil) } else { panel.selectNextKeyView(nil) }
    }
    /// Tab handed straight to whatever has the keyboard, past the search bar's own rule: the list
    /// passes it on to the buttons in its rows.
    func hand(_ back: Bool) {
      let text = back ? "\u{19}" : "\t"
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: back ? .shift : [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                         context: nil, characters: text, charactersIgnoringModifiers: text,
                                         isARepeat: false, keyCode: 48) else { return }
      panel.firstResponder?.keyDown(with: event)
    }
    func walk(_ count: Int, _ back: Bool, _ move: (Bool) -> Void) -> [String] {
      (0..<count).map { _ in move(back); return name(panel.firstResponder) }
    }
    /// The first key goes first: nothing has laid out, drawn or asked for the order since `state`.
    func check(_ state: String, navigation: Bool, backFirst: Bool = false) throws {
      try withKeyboardNavigation(navigation) {
        for back in [backFirst, !backFirst] {
          @MainActor func same(_ what: String, _ got: [String], _ want: [String]) throws {
            try require(got == want, "\(state), navigation \(navigation ? "on" : "off"), \(back ? "Shift-Tab" : "Tab"), \(what): \(got.joined(separator: ", "))")
            walks += 1
          }
          try same("start", [name(panel.firstResponder)], ["bar"])
          try same("keys", walk(3, back, press), Array(repeating: back ? "bar" : "list", count: 3))
          bar.rest()
          let ring = back ? ["list", "field", "bar"] : ["field", "list", "bar"]
          try same("ring", walk(6, back, step), ring + ring)
          bar.rest()
          let button = navigation && table.numberOfRows > 0 ? "selected row's button" : "list"
          let handed = walk(3, back, hand)
          if back || button != "list" { try same("handed on", handed, back ? ["bar", "bar", "bar"] : ["list", button, button]) }
          bar.rest()
        }
      }
    }
    func close() async throws {
      while panel.isVisible { bar.onAction?(.escape); bar.clearField(); await pump(0.35) }
    }
    func open() async throws {
      try await close()
      app.hotkeyPressed()
      try require(panel.isVisible && panel.firstResponder === bar, "did not open for the keyboard")
    }

    for navigation in [false, true] {
      let on = navigation
      try await open()
      try check("very first open", navigation: on)
      try await open()
      try check("just opened", navigation: on)
      try await open()
      try check("just opened, Shift-Tab first", navigation: on, backFirst: true)
      await pump(0.3)
      try check("open a while", navigation: on)
      for _ in 0..<3 { bar.onAction?(.navigate(125)) }
      try check("three rows down", navigation: on)
      bar.onAction?(.pins(.queue))
      for _ in 0..<2 { bar.onAction?(.navigate(125)) }
      bar.onAction?(.pins(.queue))
      bar.onAction?(.navigate(126))
      try check("two clips queued", navigation: on)
      let before = table.numberOfRows
      bar.onAction?(.pins(.delete))
      try await until("deleted") { table.numberOfRows == before - 1 }
      try check("a clip deleted", navigation: on)
      table.scrollRowToVisible(60)
      panel.contentView?.layoutSubtreeIfNeeded()
      await pump(0.1)
      try check("scrolled", navigation: on)
      bar.onQuery?("rare")
      try await until("few results") { (1...12).contains(table.numberOfRows) }
      try check("few results", navigation: on)
      bar.onQuery?("common")
      try await until("pages of results") { bar.arePagingControlsVisible }
      try check("pages of results", navigation: on)
      bar.onAction?(.page(true))
      await pump(0.3)
      try check("second page", navigation: on)
      bar.onQuery?("nothing has this")
      try await until("no results") { table.numberOfRows == 0 }
      try check("no results", navigation: on)
      bar.onQuery?("")
      try await until("search cleared") { table.numberOfRows > 100 }
      try check("search cleared", navigation: on)
      try await close()
      app.open(.hover, in: geometry)
      bar.onPromote?()
      try check("hover, then a click on search", navigation: on)
    }
    try await close()
    withExtendedLifetime(app) {}
  }
}
