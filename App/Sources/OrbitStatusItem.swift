import AppKit

/// Creates Orbit's menu-bar item, or none at all in a bench off-screen run.
///
/// Bench runs use the same bundle ID, so they share the owner's defaults. AppKit persists a status
/// item's visibility per autosave name (`NSStatusItem VisibleCC <name>`), so a bench run that hid
/// its item also hid the owner's. A bench off-screen run therefore never creates the item, and the
/// item has a fixed name rather than AppKit's positional default (`Item-0`).
@MainActor
enum OrbitStatusItem {
  static let autosaveName: NSStatusItem.AutosaveName = "OrbitStatusItem"

  /// `-OrbitBenchHooks YES -OrbitBenchOffscreen YES`: a measurement run that must not touch the screen.
  static func isBenchOffscreen(_ defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: "OrbitBenchHooks") && defaults.bool(forKey: "OrbitBenchOffscreen")
  }

  /// Returns `nil` in a bench off-screen run without calling `create`.
  static func make(
    defaults: UserDefaults = .standard,
    create: () -> NSStatusItem = { NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) }
  ) -> NSStatusItem? {
    guard !isBenchOffscreen(defaults) else { return nil }
    let item = create()
    item.autosaveName = autosaveName
    return item
  }
}
