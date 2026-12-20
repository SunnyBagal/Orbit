import AppKit
import ClipCore
import ClipCoreTestSupport

/// Stale focus rings (owner, round 2): with Filters selected in Settings, the History tab kept a
/// ring, and a sidebar row kept one beside the selected row. Rings now show only during keyboard
/// navigation and only on the focused control:
/// - Tab turns rings on, and the focused tab reports a ring;
/// - a mouse click on another tab selects it and leaves no ring anywhere;
/// - the same holds for the sidebar after a click on another row;
/// - Tab after a click brings the ring back, on the focused control.
@main
@MainActor
enum LibraryFocusRingAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      print("Library focus rings: keyboard-only rings, cleared by clicks, never on an unfocused control passed.")
    } catch {
      print("Library focus ring probe failed: \(error)")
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

  static func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }

  /// The one control drawing a ring right now: AppKit draws only the first responder's ring, so
  /// a ring "on another control" means a ring on a first responder the user no longer sees as
  /// focused (the original bug). Returns its label, or nil when no ring is drawn.
  static func ringOwner(_ window: NSWindow) -> String? {
    guard ringShown(window), let view = window.firstResponder as? NSView else { return nil }
    return view.accessibilityLabel() ?? "\(type(of: view))"
  }

  static func ringShown(_ window: NSWindow) -> Bool {
    guard let view = window.firstResponder as? NSView else { return false }
    return view.focusRingType != .none && view.focusRingMaskBounds != .zero
  }

  static func key(_ window: NSWindow, code: UInt16, chars: String) {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                 windowNumber: window.windowNumber, context: nil, characters: chars,
                                 charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    window.sendEvent(event)
  }

  static func click(_ window: NSWindow, on view: NSView) {
    // Click the label's spot (left of centre), where the original bug lived: the label, not the
    // button, was hit, so focus never moved.
    let local = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
    let point = view.convert(local, to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                     clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
      window.sendEvent(event)
    }
  }

  static func find(_ window: NSWindow, label: String) throws -> NSView {
    guard let root = window.contentView,
          let view = allViews(root).first(where: { view in
            let name = view.accessibilityLabel() ?? ""
            return (name == label || name.hasPrefix(label + ",") || name.hasPrefix(label + " ")) && view.acceptsFirstResponder
          })
    else { throw Failure(description: "No control labelled \(label)") }
    return view
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-focus-ring-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-focus-ring-probe-\(UUID())"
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
    try require(window is OrbitCueWindow, "The Library window does not report keyboard vs mouse focus")
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000)) // never on the owner's screen
    try await eventually("Library did not load") { model.items.count == 3 }

    // 1. Settings tabs: keyboard focus on History shows its ring.
    OrbitSettingsViewController.lastSelectedTab = .general
    model.openSettingsSection()
    func section(_ label: String) -> NSView? {
      window.contentView.flatMap { allViews($0).first { $0.accessibilityLabel() == label && $0 is OrbitPillButton } }
    }
    try await eventually("Settings did not open") { section("History") != nil }
    window.contentView?.layoutSubtreeIfNeeded()
    // The section bar is one key view (arrows move the section), so keyboard focus and its ring live on the bar.
    let bar = try requireValue(window.contentView.flatMap { allViews($0).first { $0.accessibilityLabel() == "Settings sections" } },
                               "No Settings section bar")
    let history = bar
    let filters = try requireValue(section("Filters"), "No Filters tab")
    key(window, code: 48, chars: "\t") // Tab: keyboard navigation
    try require(window.makeFirstResponder(bar), "The section bar cannot take keyboard focus")
    try require(KeyboardFocusCue.isKeyboardNavigating, "Tab did not turn keyboard focus rings on")
    try require(ringShown(window), "The keyboard-focused section bar shows no ring")

    // 2. A mouse click on Filters selects it and leaves no ring on History (or anywhere).
    click(window, on: filters)
    try await eventually("Clicking Filters did not select it") { OrbitSettingsViewController.lastSelectedTab == .filters }
    try require(!ringShown(window), "A ring stayed on \(type(of: window.firstResponder!)) after a mouse click")
    try require(history.focusRingMaskBounds == .zero, "History kept its ring with Filters selected")
    try require(ringOwner(window) == nil, "A ring is drawn on \(ringOwner(window) ?? "") with Filters selected by mouse")

    // 3. Sidebar: keyboard focus on the selected row, then a click on another row.
    model.selectScope(.all)
    try await eventually("Library section did not come back") { (try? find(window, label: "Collections")) != nil }
    window.contentView?.layoutSubtreeIfNeeded()
    let allClips = try requireValue(allViews(window.contentView!).first {
      String(describing: type(of: $0)) == "SidebarNavButton" && $0.isAccessibilitySelected()
    }, "No selected sidebar row")
    key(window, code: 48, chars: "\t")
    try require(window.makeFirstResponder(allClips), "Sidebar row cannot take keyboard focus")
    try require(ringShown(window), "The keyboard-focused sidebar row shows no ring")
    let next = try find(window, label: "Collections") // the row after Clipboard
    click(window, on: next)
    try await eventually("Clicking Collections did not select it") { model.tool == .shelves }
    try require(!ringShown(window), "A sidebar ring stayed after a mouse click")
    try require(ringOwner(window) == nil, "A ring is drawn on \(ringOwner(window) ?? "") after clicking Collections")

    // 4. Keyboard again: the ring comes back, on the focused control.
    key(window, code: 48, chars: "\t")
    try require(KeyboardFocusCue.isKeyboardNavigating && ringOwner(window) != nil,
                "Tab after a click did not bring the ring back on the focused control")
  }

  static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
  }
}
