import AppKit
import ClipCore
import ClipCoreTestSupport

/// A history whose preferences are missing, as on a new Mac, isn't cut to limits that nobody chose:
/// - larger than the defaults: no clip goes, also after a restart, and the menu says that the limits wait;
/// - with a trace of Soltro here, one clip over the limit is a copy made while it quit, and goes as ever;
/// - a limit that was saved counts, and a new user has the defaults.
/// Synthetic text, own stores and preferences. Nothing is captured or shown.
@main
@MainActor
enum LimitsNobodyChoseAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0
  static let settingsKey = "OrbitSettings"

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  /// A history of `count` small clips, made under a limit that was large enough.
  static func history(of count: Int) throws -> URL {
    let folder = try makeTemporaryStoreDirectory("limits-nobody-chose")
    var roomy = Settings()
    roomy.historyLimit = 100_000
    let store = try ClipStore(directory: folder, settings: roomy)
    for n in 0..<count {
      _ = try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic clip \(n)"))]),
                           context: CaptureContext(now: Date(timeIntervalSinceNow: Double(n - count))))
    }
    return folder
  }

  /// Launches on this history, runs the limits as the launch does, and returns what is left and whether they wait.
  static func launch(_ folder: URL, _ defaults: UserDefaults) throws -> (left: Int, held: Bool, menuSays: Bool) {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    var opened: ClipStore?, made: AppSettings?
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = {
      let settings = AppSettings(defaults: defaults, loginStatus: { .notRegistered })
      made = settings
      return settings
    }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.openStore = {
      let store = try ClipStore(directory: $0, settings: $1)
      opened = store
      return store
    }
    environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
    environment.startCapture = { _ in }
    environment.startDrops = { _ in }
    environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.explainUnavailable = { _ in false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard let store = opened, let settings = made else { throw Failure(what: "the history didn't open") }
    _ = try store.evict()
    app.menuNeedsUpdate(app.statusMenu)
    let says = app.statusMenu.items.contains { !$0.isHidden && $0.title.hasSuffix("Check your limits and app list.") }
    return (try store.libraryStats().totalItems, settings.values.limitsOnHold, says)
  }

  static func with(_ prepare: (UserDefaults) throws -> Void = { _ in }, _ body: (UserDefaults) throws -> Void) throws {
    let suite = "orbit-unchosen-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    try prepare(defaults)
    try body(defaults)
  }

  static func markOfUse(_ defaults: UserDefaults) { defaults.set(7, forKey: CaptureService.lastHandledChangeCountKey) }

  static func fromElsewhere() throws {
    let folder = try history(of: 1_300)
    try with { defaults in
      let first = try launch(folder, defaults)
      check(first.left == 1_300, "1,300 clips without preferences: none goes", "\(first.left) left")
      check(first.held && first.menuSays, "…and the menu says that the limits wait")
      let second = try launch(folder, defaults)
      check(second.left == 1_300 && second.held, "…also after a restart", "\(second.left) left")
    }
    try with(markOfUse) { defaults in
      let result = try launch(folder, defaults)
      check(result.left == 1_300 && result.held, "put there after a first start: none goes", "\(result.left) left")
    }
    try with { AppSettings(defaults: $0).values.historyLimit = 1_200 } _: { defaults in
      let result = try launch(folder, defaults)
      check(result.left == 1_200 && !result.held, "control: a limit that was chosen counts", "\(result.left) left")
    }
  }

  static func oneOver() throws {
    try with { defaults in
      let result = try launch(try history(of: 1_001), defaults)
      check(result.left == 1_001 && result.held, "one clip over, without a trace of Soltro: it stays", "\(result.left) left")
    }
    try with(markOfUse) { defaults in
      let result = try launch(try history(of: 1_001), defaults)
      check(result.left == 1_000 && !result.held && !result.menuSays, "control: one copy made while Soltro quit is no reason to wait", "\(result.left) left")
    }
  }

  static func small() throws {
    for count in [0, 40] {
      try with { defaults in
        let result = try launch(try history(of: count), defaults)
        check(result.left == count && !result.held && !result.menuSays, "control: \(count) clips keep the default limits")
        check(defaults.object(forKey: settingsKey) == nil, "…and nothing is saved for that")
      }
    }
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () throws -> Void)] = [("From elsewhere", fromElsewhere), ("One over", oneOver), ("Small", small)]
    for (name, run) in cases {
      do { try run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
    print(failed == 0 ? "Limits nobody chose: every check passed." : "Limits nobody chose: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
