import AppKit

/// App-level behaviour, checked without touching the real menu bar, Dock or activation:
/// - the status item has a fixed autosave name, and a bench off-screen run creates none at all;
/// - the activation policy goes regular when the Library opens and back to accessory (handing
///   focus back) only when the last app window has closed;
/// - the main menu has ⌘Q, ⌘W, ⌘M, ⌘, and Edit, and none of the notch panels' own shortcuts.
/// The policy and focus effects are recorded by fakes; the test window sits off-screen.
@main
@MainActor
enum AppPresenceAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func spin(_ seconds: TimeInterval = 0.1) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
  }

  static func makeWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 200),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.orderFront(nil)
    return window
  }

  static func statusItem() throws {
    try require(OrbitStatusItem.autosaveName == "OrbitStatusItem",
                "status item autosave name is \(OrbitStatusItem.autosaveName), not OrbitStatusItem")
    let suite = "orbit.probe.status.\(ProcessInfo.processInfo.processIdentifier)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no scratch defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }

    try require(!OrbitStatusItem.isBenchOffscreen(defaults), "plain launch counted as a bench off-screen run")
    defaults.set(true, forKey: "OrbitBenchHooks")
    try require(!OrbitStatusItem.isBenchOffscreen(defaults), "bench hooks alone counted as off-screen")
    defaults.set(true, forKey: "OrbitBenchOffscreen")
    try require(OrbitStatusItem.isBenchOffscreen(defaults), "bench off-screen run not recognised")
    var created = 0
    // Never builds a real item: a failure stops here instead of touching the menu bar.
    let item = OrbitStatusItem.make(defaults: defaults, create: {
      created += 1
      preconditionFailure("a bench off-screen run asked for a status item")
    })
    try require(item == nil && created == 0, "a bench off-screen run created a status item")
  }

  static func activationPolicy() throws {
    var applied: [NSApplication.ActivationPolicy] = []
    var focused: [NSRunningApplication?] = []
    let presence = AppPresence(apply: { applied.append($0) }, returnFocus: { focused.append($0) })
    let other = NSWorkspace.shared.runningApplications.first {
      $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }
    try require(presence.policy == .accessory, "starts as \(presence.policy.rawValue), not accessory")

    // Open, then close: regular, then accessory with focus handed back to where the user was.
    presence.willOpenWindow(frontmost: other)
    try require(applied == [.regular], "opening the Library applied \(applied.map(\.rawValue))")
    let first = makeWindow()
    presence.didOpenWindow(first)
    presence.didOpenWindow(first)
    try require(presence.openWindowCount == 1, "the same window was tracked \(presence.openWindowCount) times")
    first.close()
    spin()
    try require(applied == [.regular, .accessory], "closing the Library applied \(applied.map(\.rawValue))")
    try require(focused.count == 1 && focused[0] === other, "focus did not go back to the previous app")

    // Reopen while open (⌘O again, a Dock click): no extra switches, and still regular until the
    // last window is gone.
    applied = []
    focused = []
    let second = makeWindow()
    presence.willOpenWindow(frontmost: other)
    presence.didOpenWindow(second)
    let third = makeWindow()
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    presence.didOpenWindow(third)
    try require(applied == [.regular], "a second window re-applied \(applied.map(\.rawValue))")
    second.close()
    spin()
    try require(applied == [.regular], "closing one of two windows left regular: \(applied.map(\.rawValue))")
    third.close()
    spin()
    try require(applied == [.regular, .accessory], "closing the last window applied \(applied.map(\.rawValue))")
    try require(focused.count == 1 && focused[0] === other,
                "focus went to \(String(describing: focused)), not the app the user first came from")

    // A window that never opened (no store) must not leave a Dock icon behind.
    applied = []
    focused = []
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    presence.didOpenWindow(nil)
    try require(applied == [.regular, .accessory], "a failed open left \(applied.map(\.rawValue))")
    try require(focused.count == 1 && focused[0] == nil, "Orbit itself was remembered as the app to return to")
  }

  static func mainMenu() throws {
    let main = OrbitMainMenu(openSettings: {})
    let titles = main.menu.items.map(\.title)
    try require(titles == ["Orbit", "File", "Edit", "Window"], "menu bar is \(titles)")
    var keys: [String: NSMenuItem] = [:]
    for top in main.menu.items {
      for item in top.submenu?.items ?? [] where !item.keyEquivalent.isEmpty {
        let mods = item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control])
        try require(mods == .command, "\(item.title) uses modifiers \(mods.rawValue)")
        try require(keys[item.keyEquivalent] == nil, "⌘\(item.keyEquivalent) is used twice")
        keys[item.keyEquivalent] = item
      }
    }
    let expected = ["q": "Quit Orbit", "w": "Close", "m": "Minimize", ",": "Settings…",
                    "c": "Copy", "v": "Paste", "x": "Cut", "a": "Select All", "z": "Undo"]
    for (key, title) in expected {
      try require(keys[key]?.title == title, "⌘\(key) is \(keys[key]?.title ?? "missing"), not \(title)")
    }
    // The notch panels handle ⌘1–9, ⌘P, ⌘Y and ⌘⌫ themselves; a menu item would take them first.
    for key in ["p", "y", "\u{8}", "\u{7f}"] + (1...9).map(String.init) {
      try require(keys[key] == nil, "the main menu takes ⌘\(key), a notch panel shortcut")
    }
    // With no window to act on, ⌘W and ⌘M are disabled; Quit and Settings are not.
    for (key, enabled) in [("w", false), ("m", false), ("q", true), (",", true)] {
      guard let item = keys[key] else { continue }
      try require(main.validateMenuItem(item) == enabled, "⌘\(key) enabled = \(!enabled) with no window")
    }
  }

  static func main() {
    do {
      try statusItem()
      try activationPolicy()
      try mainMenu()
      print("PASS AppPresenceAppProbe: status item autosave + bench guard, activation policy, main menu")
      exit(EXIT_SUCCESS)
    } catch {
      print("FAIL AppPresenceAppProbe: \(error)")
      exit(EXIT_FAILURE)
    }
  }
}
