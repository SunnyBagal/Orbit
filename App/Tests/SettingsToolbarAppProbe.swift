import AppKit
import ClipCore
import KeyboardShortcuts

/// Standalone probe for the Settings window toolbar. The window is built but never ordered in;
/// disposable preferences only. With `ORBIT_PROBE_PNG_DIR` set it saves one content PNG per section.
@main @MainActor
enum SettingsToolbarAppProbe {
  private struct Failure: Error { let message: String }

  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    do {
      try verify()
      print("Settings toolbar probe passed")
    } catch {
      print("Settings toolbar probe failed: \(error)")
      exit(1)
    }
  }

  private static func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw Failure(message: message) }
  }

  private static func verify() throws {
    let identifier = "orbit-settings-toolbar-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: identifier) else { throw Failure(message: "no defaults") }
    defer { defaults.removePersistentDomain(forName: identifier) }
    let name = KeyboardShortcuts.Name(identifier)
    defer { KeyboardShortcuts.reset(name) }
    let settings = AppSettings(defaults: defaults, shortcutName: name)

    OrbitSettingsViewController.lastSelectedTab = .general
    let controller = SettingsWindow()
    controller.prepareWindow(settings: settings)
    guard let window = controller.window else { throw Failure(message: "no window") }
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))

    try require(window.styleMask.contains(.miniaturizable), "no Minimize")
    try require(window.toolbarStyle == .preference, "not preference style")
    guard let toolbar = window.toolbar else { throw Failure(message: "no toolbar") }
    let tabs = OrbitSettingsViewController.Tab.allCases
    let ids = toolbar.delegate?.toolbarSelectableItemIdentifiers?(toolbar) ?? []
    try require(ids.count == tabs.count, "selectable item count \(ids.count)")
    for (i, id) in ids.enumerated() {
      let item = toolbar.delegate?.toolbar?(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: true)
      try require(item?.label == tabs[i].title, "label \(i)")
      try require(item?.image != nil, "image \(i)")
      try require(item?.image?.accessibilityDescription == tabs[i].title, "VoiceOver label \(i)")
    }
    try require(window.title == "General", "title general: \(window.title)")
    try require(toolbar.selectedItemIdentifier == ids[0], "initial selection")

    guard let vc = window.contentViewController as? OrbitSettingsViewController else { throw Failure(message: "no vc") }
    window.contentView?.layoutSubtreeIfNeeded()
    let dir = ProcessInfo.processInfo.environment["ORBIT_PROBE_PNG_DIR"]
    for (i, tab) in tabs.enumerated() {
      // Cmd-N goes through the content view's key-equivalent path.
      if i > 0 {
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "\(i + 1)",
          charactersIgnoringModifiers: "\(i + 1)", isARepeat: false, keyCode: 0)
        try require(vc.view.performKeyEquivalent(with: event!), "Cmd-\(i + 1) not handled")
      }
      window.contentView?.layoutSubtreeIfNeeded()
      try require(OrbitSettingsViewController.lastSelectedTab == tab, "tab \(tab.title) not selected")
      try require(window.title == tab.title, "title follows \(tab.title): \(window.title)")
      try require(toolbar.selectedItemIdentifier == ids[i], "toolbar selection \(tab.title)")
      if let dir, let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(
          to: URL(fileURLWithPath: dir).appendingPathComponent("settings-toolbar-\(i + 1)-\(tab.title.lowercased()).png"))
      }
    }
    // Library-embedded controller keeps its own chrome.
    let embedded = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in })
    _ = embedded.view
    try require(!embedded.usesWindowToolbar, "embedded flag")
    window.close()
  }
}
