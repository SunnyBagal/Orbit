import AppKit
import ClipCore
import ClipCoreTestSupport

/// Keyboard reachability of the Library (synthetic store, disposable defaults):
/// Tab/Shift-Tab must form a loop through search → sidebar → feed (no mouse needed), the sidebar is
/// one Tab stop on the selected row (roving focus, like a source list) that survives the sidebar
/// rebuild after a selection change, arrow keys move the selection, Space/Return press the row.
@main
@MainActor
enum LibraryKeyboardAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      print("Library keyboard: Tab loop reaches search, sidebar and feed; sidebar roving focus, arrows and Space passed.")
    } catch {
      print("Library keyboard probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  static func kind(_ responder: NSResponder?) -> String {
    guard let responder else { return "nil" }
    if let text = responder as? NSTextView, text.isFieldEditor { return "searchField" }
    if responder is NSTableView { return "feed" }
    let name = String(describing: type(of: responder))
    if name == "SidebarNavButton" { return "sidebar" }
    return name
  }

  static func key(_ window: NSWindow, code: UInt16, chars: String) {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                 windowNumber: window.windowNumber, context: nil, characters: chars,
                                 charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    window.firstResponder?.keyDown(with: event)
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-keyboard-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-keyboard-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    for (index, text) in ["https://example.com/a", "git status", "plain note"].enumerated() {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(index)",
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(index) * 100)))
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    controller.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { controller.close() }
    guard let window = controller.activeWindow, let model = controller.activeModel else {
      throw Failure(description: "Library did not open")
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000)) // never on the owner's screen
    try await eventually("Library did not load") { model.items.count == 3 && model.stats != nil }
    window.layoutIfNeeded()

    func tabCycle(from start: NSResponder?, steps: Int = 40) -> [String] {
      var seen: [String] = []
      for _ in 0..<steps {
        tab(window)
        seen.append(kind(window.firstResponder))
      }
      return seen
    }

    // 1. Tab from the search field reaches the sidebar and the feed.
    let search = try requireSearch(window)
    try require(window.makeFirstResponder(search), "Search field cannot take focus")
    let cycle = tabCycle(from: search)
    try require(cycle.contains("feed"), "Tab never reached the feed: \(Set(cycle))")
    try require(cycle.contains("sidebar"), "Tab never reached the sidebar: \(Set(cycle))")
    try require(cycle.contains("searchField"), "Tab loop never came back to search: \(Set(cycle))")

    // 2. The sidebar is one stop, on the selected row.
    try focusSidebar(window)
    try require((window.firstResponder as? NSView)?.isAccessibilitySelected() == true, "Sidebar Tab stop is not the selected row")
    tab(window)
    try require(kind(window.firstResponder) != "sidebar", "Sidebar has more than one Tab stop (rows are not roving)")

    // 3. Down arrow moves to the next row and focus stays on the (rebuilt) sidebar. Texts, Images and
    // Pinned are in the filter strip (checked in 6), so the row after Clipboard is the first page.
    try focusSidebar(window)
    key(window, code: 125, chars: "\u{F701}")
    try await eventually("Down arrow did not select the next row") { model.tool == .shelves }
    try require(kind(window.firstResponder) == "sidebar" && (window.firstResponder as? NSView)?.isAccessibilitySelected() == true,
                "Focus left the sidebar after the arrow-key rebuild (now \(kind(window.firstResponder)))")
    key(window, code: 126, chars: "\u{F700}")
    try await eventually("Up arrow did not select Clipboard") { model.scope == .all && model.activeSection == .library }

    // 4. After a mouse-style selection (rebuild), Tab still reaches the new selected row.
    try await eventually("The clips did not come back") { !model.items.isEmpty && !model.isLoadingPage }
    guard let facet = model.items.map(LibraryCategory.classify).first(where: { $0 != .images }) else { throw Failure(description: "No text category") }
    model.selectScope(.category(facet))
    try await eventually("The category was not selected") { model.scope == .category(facet) }
    try require(window.makeFirstResponder(search), "Search field cannot take focus")
    try require(tabCycle(from: search).contains("sidebar"), "Tab lost the sidebar after a rebuild")
    try focusSidebar(window)
    try require((window.firstResponder as? NSView)?.accessibilityLabel()?.hasPrefix(facet.displayName) == true,
                "Sidebar Tab stop is not the newly selected row")

    // 5. Space on a focused row presses it (Settings row in the footer included).
    model.selectScope(.all)
    try await eventually("All not selected") { model.scope == .all }
    try focusSidebar(window)
    key(window, code: 125, chars: "\u{F701}")
    try await eventually("Arrow did not move") { model.tool == .shelves }
    key(window, code: 49, chars: " ")
    try require(model.tool == .shelves && kind(window.firstResponder) == "sidebar", "Space did not keep the row it moved to")
    key(window, code: 126, chars: "\u{F700}")
    try await eventually("Up arrow did not come back") { model.scope == .all && model.activeSection == .library }

    // 6. The filter strip: one Tab stop whatever the system's keyboard navigation setting, then the
    // arrows reach All, Text, Images and Pinned, each with its ring, its name and its selected state.
    for on in [false, true] {
      let stops = try withKeyboardNavigation(on) { () -> Int in
        guard window.makeFirstResponder(search) else { throw Failure(description: "Search field cannot take focus") }
        window.recalculateKeyViewLoop()
        // One loop of Tab from the search field, counting each segment of the clipboard filter once.
        var stops = Set<ObjectIdentifier>()
        for _ in 0..<60 {
          tab(window)
          if let view = window.firstResponder as? NSView, view.superview?.accessibilityLabel() == "Clipboard filter" { stops.insert(ObjectIdentifier(view)) }
          if kind(window.firstResponder) == "searchField" { break }
        }
        return stops.count
      }
      try require(stops == 1, "The filter strip is \(stops) Tab stops with keyboard navigation \(on ? "on" : "off"), not one")
    }
    try require(window.makeFirstResponder(search), "Search field cannot take focus")
    for _ in 0..<40 where !((window.firstResponder as? NSView)?.accessibilityLabel() == "All" && kind(window.firstResponder) == "Segment") { tab(window) }
    let wasNavigating = KeyboardFocusCue.isKeyboardNavigating
    KeyboardFocusCue.setNavigating(true)
    defer { KeyboardFocusCue.setNavigating(wasNavigating) }
    let strip: [(String, LibraryScope)] = [("All", .all), ("Text", .texts), ("Images", .images), ("Pinned", .pinned)]
    func requireSegment(_ name: String, _ scope: LibraryScope) async throws {
      try await eventually("The arrows did not choose \(name)") { model.scope == scope }
      guard let view = window.firstResponder as? NSView, kind(view) == "Segment" else { throw Failure(description: "Focus left the strip at \(name)") }
      try require(view.accessibilityLabel() == name && view.isAccessibilitySelected() && view.accessibilityRole() == .radioButton,
                  "\(name) has no name or selected state for VoiceOver")
      try require(view.focusRingMaskBounds == view.bounds && !view.bounds.isEmpty, "\(name) shows no focus ring")
    }
    for (n, (name, scope)) in strip.enumerated() {
      if n > 0 { key(window, code: 124, chars: "\u{F703}") }
      try await requireSegment(name, scope)
    }
    for (name, scope) in strip.dropLast().reversed() {
      key(window, code: 123, chars: "\u{F702}")
      try await requireSegment(name, scope)
    }
    key(window, code: 123, chars: "\u{F702}")
    try await requireSegment("All", .all)
  }

  /// Runs `body` as if the system's keyboard navigation setting were `on`, in this process only.
  static func withKeyboardNavigation<T>(_ on: Bool, _ body: () throws -> T) throws -> T {
    guard let method = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isFullKeyboardAccessEnabled")) else {
      throw Failure(description: "No keyboard navigation setting to stand in for")
    }
    let stand: @convention(block) (AnyObject) -> Bool = { _ in on }
    let original = method_setImplementation(method, imp_implementationWithBlock(stand))
    defer { method_setImplementation(method, original) }
    return try body()
  }

  /// What the Tab key does: a field editor runs its insertTab command (through the delegate);
  /// otherwise NSWindow selects the next key view.
  static func tab(_ window: NSWindow) {
    if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
      editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
    } else {
      window.selectNextKeyView(nil) // what NSWindow does with a Tab no view consumed
    }
  }

  static func requireSearch(_ window: NSWindow) throws -> NSView {
    func find(_ view: NSView) -> NSView? {
      if let field = view as? NSTextField, field.isEditable, field.accessibilityLabel() == "Search clips" { return field }
      for sub in view.subviews { if let hit = find(sub) { return hit } }
      return nil
    }
    guard let root = window.contentView, let field = find(root) else { throw Failure(description: "No search field") }
    return field
  }

  static func focusSidebar(_ window: NSWindow) throws {
    guard let search = try? requireSearch(window) else { return }
    _ = window.makeFirstResponder(search)
    for _ in 0..<40 where kind(window.firstResponder) != "sidebar" { tab(window) }
    try require(kind(window.firstResponder) == "sidebar", "Could not Tab to the sidebar")
  }
}
