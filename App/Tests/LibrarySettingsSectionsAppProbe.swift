import AppKit
import ClipCore
import KeyboardShortcuts

/// Standalone probe (T87): the Library's embedded Settings page and its section bar.
/// - Five section buttons with the toolbar's titles, read by VoiceOver as radio buttons in a
///   "Settings sections" tab group, exactly one selected, following ⌘1…⌘5.
/// - ⌘1…⌘5 answer only while the page is shown (not hidden).
/// - "Open in Window" reports the section shown; absent without an action and in the toolbar window.
/// - Frosted gives the bar its own blur layer, other designs none (nor Frosted's opaque fallback).
/// Disposable preferences only; nothing is ordered in. With `ORBIT_PROBE_PNG_DIR` set it saves
/// the page in two designs.
@main @MainActor
enum LibrarySettingsSectionsAppProbe {
  private struct Failure: Error { let message: String }

  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    do {
      try verify()
      print("Library settings sections probe passed")
    } catch {
      print("Library settings sections probe failed: \(error)")
      exit(1)
    }
  }

  private static func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw Failure(message: message) }
  }

  private static func walk(_ view: NSView, _ visit: (NSView) -> Void) {
    visit(view)
    view.subviews.forEach { walk($0, visit) }
  }

  private static func command(_ n: Int, on view: NSView) -> Bool {
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
      context: nil, characters: "\(n)", charactersIgnoringModifiers: "\(n)", isARepeat: false, keyCode: 0)
    return event.map { view.performKeyEquivalent(with: $0) } ?? false
  }

  private static func openButton(in view: NSView) -> OrbitPillButton? {
    var found: OrbitPillButton?
    walk(view) { if let b = $0 as? OrbitPillButton, b.accessibilityLabel() == "Open in Window" { found = b } }
    return found
  }

  private static func verify() throws {
    let suite = "orbit-library-settings-sections-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(message: "no defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let name = KeyboardShortcuts.Name(suite)
    defer { KeyboardShortcuts.reset(name) }
    let settings = AppSettings(defaults: defaults, shortcutName: name)
    let tabs = OrbitSettingsViewController.Tab.allCases
    let dir = ProcessInfo.processInfo.environment["ORBIT_PROBE_PNG_DIR"]

    func page(openInWindow: ((OrbitSettingsViewController.Tab) -> Void)?) -> (OrbitSettingsViewController, NSWindow) {
      let vc = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in })
      vc.onOpenInWindow = openInWindow
      let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 640),
                            styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = vc
      window.setContentSize(NSSize(width: 900, height: 640))
      window.contentView?.layoutSubtreeIfNeeded()
      return (vc, window)
    }

    // The five buttons and the group.
    OrbitSettingsViewController.lastSelectedTab = .general
    var opened: [OrbitSettingsViewController.Tab] = []
    let (vc, window) = page { opened.append($0) }
    var radios: [OrbitPillButton] = []
    var groups: [NSView] = []
    walk(vc.view) { v in
      if v.accessibilityRole() == .tabGroup { groups.append(v) }
      if let b = v as? OrbitPillButton, b.accessibilityRole() == .radioButton { radios.append(b) }
    }
    try require(groups.count == 1 && groups[0].accessibilityLabel() == "Settings sections", "tab group")
    try require(radios.count == tabs.count, "section buttons: \(radios.count)")
    let ordered = radios.sorted { $0.frame.minX < $1.frame.minX }
    for (i, tab) in tabs.enumerated() {
      try require(ordered[i].accessibilityLabel() == tab.title, "label \(i): \(ordered[i].accessibilityLabel() ?? "nil")")
    }
    guard let open = openButton(in: vc.view) else { throw Failure(message: "no Open in Window button") }
    try require(open.accessibilityRole() == .button, "Open in Window is a button")
    try require(!open.isHidden, "Open in Window shown")
    try require(open.superview === groups[0], "button is on the bar")
    try require(open.frame.maxX <= groups[0].bounds.width, "button inside the bar")
    try require(open.frame.minX >= ordered[tabs.count - 1].frame.maxX, "button clear of the sections")

    // ⌘1…⌘5 and the selected state.
    for (i, tab) in tabs.enumerated() {
      if i > 0 { try require(command(i + 1, on: vc.view), "Cmd-\(i + 1) not handled") }
      window.contentView?.layoutSubtreeIfNeeded()
      try require(OrbitSettingsViewController.lastSelectedTab == tab, "section \(tab.title)")
      let selected = ordered.enumerated().filter { ($0.element.accessibilityValue() as? Int) == 1 }.map(\.offset)
      try require(selected == [i], "selected state after Cmd-\(i + 1): \(selected)")
    }
    try require(!command(6, on: vc.view), "Cmd-6 handled")

    // Open in Window reports the section shown.
    try require(open.accessibilityPerformPress(), "press")
    try require(opened == [.filters], "Open in Window reported \(opened.map(\.title))")
    _ = command(2, on: vc.view)
    _ = open.accessibilityPerformPress()
    try require(opened.last == .appearance, "second report \(opened.last?.title ?? "nil")")

    // A hidden page ignores ⌘N.
    vc.view.isHidden = true
    try require(!command(3, on: vc.view), "Cmd-3 handled while hidden")
    try require(OrbitSettingsViewController.lastSelectedTab == .appearance, "section changed while hidden")
    vc.view.isHidden = false
    window.close()

    // No action wired: no button. Toolbar window: no button, shortcuts still work.
    let (bare, bareWindow) = page(openInWindow: nil)
    try require(openButton(in: bare.view)?.isHidden == true, "button hidden without an action")
    bareWindow.close()
    let toolbar = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in })
    toolbar.usesWindowToolbar = true
    toolbar.onOpenInWindow = { _ in }
    _ = toolbar.view
    try require(openButton(in: toolbar.view)?.isHidden == true, "button hidden in the toolbar window")
    try require(command(4, on: toolbar.view), "toolbar window Cmd-4")

    // The bar's own glass: Frosted only, and only while glass is on.
    let original = LibraryTheme.current.design
    defer { LibraryTheme.select(original, defaults: defaults, persist: false) }
    for design in LibraryDesign.allCases {
      LibraryTheme.select(design, defaults: defaults, persist: false)
      OrbitSettingsViewController.lastSelectedTab = .general
      let (v, w) = page(openInWindow: { _ in })
      var layers: [NSVisualEffectView] = []
      var barFrame: NSRect?
      walk(v.view) {
        if let e = $0 as? NSVisualEffectView { layers.append(e) }
        if $0.accessibilityRole() == .tabGroup { barFrame = $0.frame }
      }
      let glass = LibraryTheme.current.isGlass
      try require(layers.count == (glass ? 1 : 0), "\(design.displayName): \(layers.count) glass layers, glass \(glass)")
      if let layer = layers.first {
        try require(layer.blendingMode == .behindWindow && layer.state == .active, "glass layer behind the window")
        try require(barFrame == layer.frame && layer.frame.width > 300, "glass layer matches the bar")
      }
      print("  \(design.displayName): \(glass ? "own glass layer" : "no glass layer")")
      if let dir, design == .graphite || design == .frosted, let view = w.contentView,
         let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(
          to: URL(fileURLWithPath: dir).appendingPathComponent("library-settings-sections-\(design.displayName.lowercased()).png"))
      }
      w.close()
    }
  }
}
