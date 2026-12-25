import AppKit
import ClipCore
import ClipCoreTestSupport

/// Saved settings that are there but can't be read must not cost anyone clips:
/// - no limit removes a clip until the person has set the limits again, also after another restart;
/// - what can be read counts, and ignored apps keep at least the defaults;
/// - Settings and the menu say it, and the unreadable data is kept;
/// - a new user, and settings of an earlier version, are as before.
/// Disposable preferences and stores. The real preferences and the pasteboard are never used.
@main
@MainActor
enum UnreadableSettingsAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0
  static let key = "OrbitSettings", keptKey = "OrbitSettingsUnreadable"
  static let passwords = "com.apple.Passwords", button = "Use These Limits"
  static let menuLine = "Saved settings couldn’t be read. Check your limits and app list."

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  static func views(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + views($0) } }

  static func plist(_ values: [String: Any]) -> Data {
    try! PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
  }

  static func withDefaults(_ saved: Any?, _ body: (UserDefaults) throws -> Void) rethrows {
    let suite = "orbit-unreadable-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    if let saved { defaults.set(saved, forKey: key) }
    try body(defaults)
  }

  /// Starts with these preferences on a store of 130 clips, runs the limits as a copy does, and counts what is left.
  static func clipsLeft(_ settings: AppSettings) throws -> Int {
    let folder = try makeTemporaryStoreDirectory("unreadable-settings")
    defer { try? FileManager.default.removeItem(at: folder) }
    var roomy = Settings()
    roomy.historyLimit = 100_000
    let seeding = try ClipStore(directory: folder, settings: roomy)
    for index in 1...130 { try ingest(index, into: seeding) }
    let store = try ClipStore(directory: folder, settings: settings.initialStoreSettings)
    _ = try store.evict()
    return try store.libraryStats().totalItems
  }

  static func ingest(_ index: Int, into store: ClipStore) throws {
    _ = try store.ingest(
      RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("synthetic clip \(index)"))]),
      context: CaptureContext(now: Date(timeIntervalSinceNow: -400 * 86_400 + Double(index))))
  }

  static func limits() throws {
    // The whole value is damaged, or isn't data at all.
    for (what, saved) in [("damaged", Data("not a property list".utf8) as Any), ("of another type", "text")] {
      withDefaults(saved) { defaults in
        let start = AppSettings(defaults: defaults).initialStoreSettings
        check(start.historyLimit > 100_000 && start.diskBudgetBytes > 1_000_000_000_000 && start.ageLimit == nil,
              "settings \(what): no limit")
        check(start.ignoredApps.contains(passwords) && !start.permitsCapture(from: passwords), "settings \(what): passwords stay ignored")
      }
    }
    // One limit can't be read; the lowest history limit and 30 days can. 130 old clips.
    try withDefaults(plist(["historyLimit": 100, "expireAfterDays": 30, "diskBudgetMB": "many", "plainTextDefault": true])) { defaults in
      let settings = AppSettings(defaults: defaults)
      check(settings.values.plainTextDefault && settings.values.historyLimit == 100 && settings.values.expireAfterDays == 30,
            "one value unreadable: the others are read")
      let left = try clipsLeft(settings)
      check(left == 130, "one limit unreadable: no clip goes", "\(left) of 130 left")
    }
    try withDefaults(plist(["historyLimit": 100])) { defaults in
      let settings = AppSettings(defaults: defaults)
      let left = try clipsLeft(settings)
      check(left == 100, "control: readable settings of an earlier version keep their limit", "\(left) of 130 left")
      check(settings.initialStoreSettings.ignoredApps == Settings().ignoredApps, "control: …and the default ignored apps")
    }
    withDefaults(nil) { defaults in
      let start = AppSettings(defaults: defaults).initialStoreSettings
      check(start.historyLimit == 1_000 && start.diskBudgetBytes == 1_000_000_000 && start.ageLimit == nil
              && start.ignoredApps == Settings().ignoredApps, "control: a new user gets the defaults")
    }
  }

  static func apps() {
    withDefaults(plist(["ignoredApps": ["org.example.one"], "ignoreAllAppsExceptListed": "perhaps"])) { defaults in
      let start = AppSettings(defaults: defaults).initialStoreSettings
      check(!start.permitsCapture(from: passwords) && !start.permitsCapture(from: "org.example.one"),
            "which way the list counts can't be read: its apps and the defaults are ignored")
    }
    withDefaults(plist(["ignoredApps": 5, "ignoreAllAppsExceptListed": true])) { defaults in
      let start = AppSettings(defaults: defaults).initialStoreSettings
      check(!start.permitsCapture(from: passwords) && !start.permitsCapture(from: "org.example.one"),
            "the allowed apps can't be read: nothing is allowed, passwords least of all")
    }
  }

  /// The unreadable data outlives a change, the hold outlives a restart, and the button ends it.
  static func holdAndEnd() throws {
    let damaged = Data("not a property list".utf8)
    try withDefaults(damaged) { defaults in
      let first = AppSettings(defaults: defaults)
      check(defaults.data(forKey: key) == damaged, "a start alone leaves the data where it is")
      first.values.plainTextDefault = true
      check(defaults.array(forKey: keptKey) as? [Data] == [damaged], "a change keeps the unreadable data")
      first.values.clearOnQuit = true
      check(defaults.array(forKey: keptKey)?.count == 1, "…once")

      let second = AppSettings(defaults: defaults)
      check(second.values.plainTextDefault && second.initialStoreSettings.historyLimit > 100_000, "after a restart there is still no limit")

      OrbitSettingsViewController.lastSelectedTab = .history
      let owner = SettingsWindow()
      owner.prepareWindow(settings: second)
      guard let window = owner.window, let content = window.contentView else { throw Failure(what: "no Settings window") }
      defer { window.close() }
      window.layoutIfNeeded()
      @MainActor func says() -> Bool { views(content).contains { ($0 as? NSTextField)?.stringValue.hasPrefix("Soltro couldn’t read its saved settings.") == true } }
      @MainActor func use() -> OrbitPillButton? { views(content).compactMap { $0 as? OrbitPillButton }.first { $0.accessibilityLabel() == button } }
      check(says() && use() != nil, "Settings says so, beside the limits")
      second.values.historyLimit = 250
      check(second.initialStoreSettings.historyLimit > 100_000, "one limit typed: the others don't start to delete")
      // No history is open here, so it asks without a number: see HoldAndExpireAppProbe.
      (window.contentViewController as? OrbitSettingsViewController)?.askOnSheet = { _, _ in .alertSecondButtonReturn }
      use()?.onPress?()
      let end = Date() + 3
      while Date() < end, second.values.limitsOnHold { RunLoop.main.run(until: Date() + 0.02) }
      window.layoutIfNeeded()
      check(second.initialStoreSettings.historyLimit == 250 && second.initialStoreSettings.diskBudgetBytes == 1_000_000_000,
            "the button: the limits count again")
      check(!says() && use() == nil, "…and the line goes")
      check(AppSettings(defaults: defaults).initialStoreSettings.historyLimit == 250, "…also after a restart")
      check(defaults.array(forKey: keptKey) as? [Data] == [damaged], "…and the unreadable data is still kept")
    }
  }

  static func menu() throws {
    for saved in [Data("not a property list".utf8), plist(["historyLimit": 500])] {
      let folder = try makeTemporaryStoreDirectory("unreadable-menu"), pasteboard = NSPasteboard.withUniqueName()
      defer { try? FileManager.default.removeItem(at: folder); pasteboard.releaseGlobally() }
      try withDefaults(saved) { defaults in
        HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
        var environment = LaunchEnvironment()
        environment.makeStatusItem = { nil }
        environment.makeSettings = { AppSettings(defaults: defaults, loginStatus: { .notRegistered }) }
        environment.ordinaryStore = folder
        environment.openBenchStore = { nil }
        environment.isBenchLaunch = { false }
        environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
        environment.startCapture = { _ in }
        environment.startDrops = { _ in }
        environment.registerHotkey = { _ in }
        environment.requestAccessibility = {}
        environment.explainUnavailable = { _ in false }
        let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
        app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        app.menuNeedsUpdate(app.statusMenu)
        let shown = app.statusMenu.items.contains { !$0.isHidden && $0.title == menuLine }
        let readable = saved.count != Data("not a property list".utf8).count
        check(shown != readable, readable ? "control: the menu says nothing when all is well" : "the menu says that settings couldn't be read")
      }
    }
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () throws -> Void)] = [
      ("Limits", limits), ("Apps", { apps() }), ("Hold", holdAndEnd), ("Menu", menu),
    ]
    for (name, run) in cases {
      do { try run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
    print(failed == 0 ? "Unreadable settings: every check passed." : "Unreadable settings: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
