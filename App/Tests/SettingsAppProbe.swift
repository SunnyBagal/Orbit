import AppKit
import ClipCore
import KeyboardShortcuts

/// Standalone probe. Uses a disposable defaults suite, isolated shortcut name and synthetic store.
@main @MainActor
enum SettingsAppProbe {
  static func main() {
    do {
      try verify()
    } catch {
      print("Settings probe failed: \(error)")
      exit(1)
    }
  }

  private static func verify() throws {
    let identifier = "orbit-settings-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: identifier),
          let relaunchedDefaults = UserDefaults(suiteName: identifier) else {
      throw Failure(message: "Could not create disposable preferences")
    }
    defer { defaults.removePersistentDomain(forName: identifier) }
    let shortcutName = KeyboardShortcuts.Name(identifier)
    defer { KeyboardShortcuts.reset(shortcutName) }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(identifier, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = AppSettings(defaults: defaults, shortcutName: shortcutName)
    try require(original.values.historyLimit == 1_000 && original.values.diskBudgetMB == 1_000 &&
                original.values.expireAfterDays == nil && !original.values.plainTextDefault &&
                !original.values.clearOnQuit && original.values.excludeFromBackup &&
                !original.values.launchAtLogin && original.values.hoverDwellMilliseconds == 200,
                "Fresh settings did not match the product defaults")
    try require(original.hoverOnNotchedDisplay && !original.hoverOnUnnotchedDisplay, "Hover defaults changed")
    try require(Hotkey.defaultShortcut == .init(.v, modifiers: [.control, .command]), "Shadow-week hotkey changed")

    original.values.historyLimit = 5_120
    original.values.diskBudgetMB = 240
    original.values.expireAfterDays = 14
    original.values.plainTextDefault = true
    original.values.ignoredApps = ["com.example.Fixture"]
    original.values.ignoreAllAppsExceptListed = true
    original.values.ignoredTypes = ["com.example.fixture"]
    original.values.regexRules = ["^synthetic$", "["]
    original.values.clearOnQuit = true
    original.values.excludeFromBackup = false
    original.values.launchAtLogin = true
    original.values.hoverDwellMilliseconds = 360
    original.hoverOnNotchedDisplay = false
    original.hoverOnUnnotchedDisplay = true
    let changedShortcut = KeyboardShortcuts.Shortcut(.x, modifiers: [.control, .shift])
    original.shortcut = changedShortcut

    // Simulate a payload written before the dwell preference existed.
    let key = "OrbitSettings"
    guard let saved = defaults.data(forKey: key),
          var earlier = try PropertyListSerialization.propertyList(from: saved, format: nil) as? [String: Any],
          earlier.removeValue(forKey: "hoverDwellMilliseconds") != nil else {
      throw Failure(message: "Could not prepare an older settings payload")
    }
    defaults.set(try PropertyListSerialization.data(fromPropertyList: earlier, format: .binary, options: 0), forKey: key)
    let migrated = AppSettings(defaults: relaunchedDefaults, shortcutName: shortcutName)
    var expected = original.values
    expected.hoverDwellMilliseconds = 200
    try require(migrated.values == expected, "A missing key reset previously saved settings")
    defaults.set(saved, forKey: key)

    let relaunched = AppSettings(defaults: relaunchedDefaults, shortcutName: KeyboardShortcuts.Name(identifier))
    try require(relaunched.values == original.values, "Settings failed to round-trip")
    try require(!relaunched.hoverOnNotchedDisplay && relaunched.hoverOnUnnotchedDisplay, "Hover overrides failed to round-trip")
    let previousHover = HoverPreferences(defaults: defaults)
    try require(!previousHover.isEnabled(hasNotch: true) && previousHover.isEnabled(hasNotch: false),
                "Existing per-display keys no longer reflect Settings changes")
    try require(relaunched.shortcut == changedShortcut, "Global shortcut failed to round-trip")
    relaunched.shortcut = nil
    try require(AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(identifier)).shortcut == nil,
                "Removing a shortcut should persist")

    let store = try ClipStore(directory: directory, settings: relaunched.initialStoreSettings)
    var transient = store.settings
    transient.paused = true
    transient.ignoreNextCopy = true
    store.update(settings: transient)
    let hover = HoverInteraction {}
    relaunched.connect(store: store, hover: hover)
    let applied = store.settings
    try require(applied.historyLimit == 5_120 && applied.diskBudgetBytes == 240_000_000 &&
                applied.ageLimit == 14 * 86_400 && applied.ignoredApps == ["com.example.Fixture"] &&
                applied.ignoreAllAppsExceptListed && applied.ignoredTypes == ["com.example.fixture"] &&
                applied.regexRules == ["^synthetic$", "["] && !applied.excludeFromBackup,
                "Persisted capture and retention settings did not reach ClipStore")
    try require(applied.paused && applied.ignoreNextCopy, "Applying preferences overwrote capture controls")
    try require(hover.dwell == 0.36, "Persisted dwell did not reach the hover controller")
    try require(relaunched.regexStatuses["["] == .invalid, "Invalid regex status did not reach Settings")

    try require(Paster.writeMode(flags: [], plainTextByDefault: relaunched.values.plainTextDefault) == .plainText &&
                Paster.writeMode(flags: [.shift], plainTextByDefault: false) == .plainText &&
                Paster.writeMode(flags: [.shift], plainTextByDefault: true) == .normal &&
                Paster.writeMode(flags: [.command, .shift], plainTextByDefault: true) == .copyOnly &&
                Paster.writeMode(flags: [], plainTextByDefault: false) == .normal,
                "Paste default or explicit modifiers resolved incorrectly")
    try verifyMenuPasteModes()

    relaunched.values.historyLimit = 10
    relaunched.values.diskBudgetMB = 1
    relaunched.values.excludeFromBackup = true
    relaunched.values.hoverDwellMilliseconds = 540
    try require(store.settings.historyLimit == 100 && store.settings.diskBudgetBytes == 100_000_000 &&
                store.settings.excludeFromBackup &&
                store.settings.paused && store.settings.ignoreNextCopy,
                "Live changes or history bounds did not reach ClipStore")
    try require(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true,
                "Changing Time Machine exclusion did not apply to the actual folder")
    try require(hover.dwell == 0.54, "Changing dwell did not apply immediately")
    print("Settings probe passed: defaults, persistence, ClipStore, paste mode, regex status, hover and live backup exclusion.")
  }

  private static func verifyMenuPasteModes() throws {
    let app = NSApplication.shared
    let contextMenu = HistoryContextMenu()
    let id = ItemID("synthetic-settings-menu")
    var received: (ItemID, HistoryContextMenu.Action)?
    contextMenu.onAction = { received = ($0, $1) }
    for plainTextByDefault in [false, true] {
      let menu = contextMenu.menu(for: id, pinned: false, plainTextByDefault: plainTextByDefault)
      let choices: [(String, WriteMode)] = [
        ("Paste", plainTextByDefault ? .plainText : .normal),
        ("Paste as Plain Text", .plainText),
      ]
      for (title, mode) in choices {
        guard let item = menu.item(withTitle: title), let action = item.action else {
          throw Failure(message: "Missing context-menu action")
        }
        received = nil
        try require(app.sendAction(action, to: item.target, from: item) &&
                    received?.0 == id && received?.1 == .paste(mode),
                    "Context-menu paste did not dispatch the required mode")
      }
    }
  }

  private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(message: message) }
  }

  private struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
  }
}
