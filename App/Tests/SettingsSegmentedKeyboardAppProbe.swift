import AppKit
import ClipCore
import KeyboardShortcuts

/// Hover Preview control (T117): one key view for the group, reached by Tab with Full Keyboard
/// Access off; arrows change `HoverPreviewMode`; Space and Return keep the choice; right-to-left
/// lays options out from the trailing edge and flips Left and Right. Offscreen window only.
@main @MainActor
enum SettingsSegmentedKeyboardAppProbe {
  private struct Failure: Error { let message: String }

  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    do {
      try verify()
      print("Settings segmented keyboard probe passed")
    } catch {
      print("Settings segmented keyboard probe failed: \(error)")
      exit(1)
    }
  }

  private static func require(_ ok: Bool, _ message: String) throws {
    guard ok else { throw Failure(message: message) }
  }

  private static func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }

  private static func key(_ window: NSWindow, _ code: UInt16) {
    let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                             isARepeat: false, keyCode: code)!
    window.sendEvent(e)
  }

  private static func verify() throws {
    let id = "orbit-segmented-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: id) else { throw Failure(message: "no disposable defaults") }
    defer { defaults.removePersistentDomain(forName: id) }
    let name = KeyboardShortcuts.Name(id)
    defer { KeyboardShortcuts.reset(name) }
    let saved = UserDefaults.standard.object(forKey: HoverPreviewMode.defaultsKey)
    defer {
      if let saved { UserDefaults.standard.set(saved, forKey: HoverPreviewMode.defaultsKey) }
      else { UserDefaults.standard.removeObject(forKey: HoverPreviewMode.defaultsKey) }
    }
    HoverPreviewMode.current = HoverPreviewMode.allCases[0]

    OrbitSettingsViewController.lastSelectedTab = .appearance
    let controller = OrbitSettingsViewController(
      settings: AppSettings(defaults: defaults, shortcutName: name), onRevealFolder: { _ in },
      directPaste: DirectPasteAccess(isTrusted: { false }, openSettings: { _ in }))
    let window = OrbitCueWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 720),
                                styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    defer { window.contentViewController = nil; window.contentView = nil }
    controller.view.layoutSubtreeIfNeeded()
    try require(!window.isVisible, "probe window became visible")
    try require(!NSApp.isFullKeyboardAccessEnabled, "probe needs Full Keyboard Access off")

    guard let root = window.contentView,
          let picker = all(root).first(where: { $0.accessibilityRole() == .radioGroup && $0.accessibilityLabel() == "Hover preview" })
    else { throw Failure(message: "Hover preview group not found") }

    // 1. Tab reaches the group with FKA off, and it is the only key view in the group.
    try require(picker.canBecomeKeyView && picker.acceptsFirstResponder, "group is not a key view")
    let inner = all(picker).filter { $0 !== picker && ($0.canBecomeKeyView || $0.acceptsFirstResponder) }
    try require(inner.isEmpty, "\(inner.count) option buttons are separate key views")
    window.makeFirstResponder(nil)
    window.recalculateKeyViewLoop()
    var reached = false
    var current: NSView? = root
    for _ in 0..<120 {
      current = current?.nextValidKeyView
      if current === picker { reached = true; break }
      if current == nil { break }
    }
    try require(reached, "Tab never reached the Hover preview group")
    try require(window.makeFirstResponder(picker), "group refused first responder")

    // 2. Arrows move the choice; ends clamp.
    let modes = HoverPreviewMode.allCases
    try require(HoverPreviewMode.current == modes[0], "unexpected starting mode")
    key(window, 124); try require(HoverPreviewMode.current == modes[1], "Right did not advance")
    key(window, 125); try require(HoverPreviewMode.current == modes[min(2, modes.count - 1)], "Down did not advance")
    key(window, 123); key(window, 126)
    try require(HoverPreviewMode.current == modes[0], "Left/Up did not go back")
    key(window, 123); try require(HoverPreviewMode.current == modes[0], "Left did not clamp")
    key(window, 49); key(window, 36)
    try require(HoverPreviewMode.current == modes[0], "Space/Return changed the choice")

    // 3. Right-to-left: first option at the trailing edge, Left advances.
    picker.userInterfaceLayoutDirection = .rightToLeft
    picker.needsLayout = true
    picker.layoutSubtreeIfNeeded()
    let buttons = all(picker).filter { $0 is OrbitPillButton }.sorted { $0.frame.minX < $1.frame.minX }
    try require(buttons.count == modes.count, "expected \(modes.count) options, found \(buttons.count)")
    let titles = buttons.map { ($0 as? OrbitPillButton)?.accessibilityLabel() ?? "" }
    try require(titles == modes.reversed().map(\.title), "RTL order is not mirrored: \(titles)")
    key(window, 123); try require(HoverPreviewMode.current == modes[1], "RTL Left did not advance")
    key(window, 124); try require(HoverPreviewMode.current == modes[0], "RTL Right did not go back")
  }
}
