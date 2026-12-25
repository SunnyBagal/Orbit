import AppKit
import ClipCore
import ClipCoreTestSupport
import ObjectiveC

/// Orbit started on a Mac without a screen opens its history once a screen comes, by itself and once.
/// A store that can't be opened is another matter: a change of screens doesn't try that again.
/// AppKit's list of screens is replaced by an empty one for as long as "no screen" lasts. Disposable
/// stores and preferences, and nothing that would listen, ask or show.
@main
@MainActor
enum ScreenAtStartAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  /// Makes `NSScreen.screens` empty and `NSScreen.main` nil, until the answer is called.
  static func withoutScreen() throws -> () -> Void {
    guard let screens = class_getClassMethod(NSScreen.self, NSSelectorFromString("screens")),
          let main = class_getClassMethod(NSScreen.self, NSSelectorFromString("mainScreen")) else { throw Failure(what: "no methods") }
    let none: @convention(block) (AnyObject) -> NSArray = { _ in [] }
    let noMain: @convention(block) (AnyObject) -> NSScreen? = { _ in nil }
    let oldScreens = method_setImplementation(screens, imp_implementationWithBlock(none))
    let oldMain = method_setImplementation(main, imp_implementationWithBlock(noMain))
    return {
      method_setImplementation(screens, oldScreens)
      method_setImplementation(main, oldMain)
    }
  }

  static func run(storeFails: Bool) throws {
    let folder = try makeTemporaryStoreDirectory("screen-at-start"), pasteboard = NSPasteboard.withUniqueName()
    let suite = "orbit-screen-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer {
      try? FileManager.default.removeItem(at: folder)
      pasteboard.releaseGlobally()
      defaults.removePersistentDomain(forName: suite)
    }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    var opened = 0, started: [String] = []
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { AppSettings(defaults: defaults, loginStatus: { .notRegistered }) }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.openStore = {
      opened += 1
      if storeFails { throw POSIXError(.EACCES) }
      return try ClipStore(directory: $0, settings: $1)
    }
    environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
    environment.startCapture = { _ in started.append("capture") }
    environment.startDrops = { _ in started.append("drops") }
    environment.registerHotkey = { _ in started.append("hotkey") }
    environment.requestAccessibility = { started.append("accessibility") }
    environment.explainUnavailable = { _ in false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    let changed = Notification(name: NSApplication.didChangeScreenParametersNotification)
    let launched = Notification(name: NSApplication.didFinishLaunchingNotification)

    if storeFails {
      app.applicationDidFinishLaunching(launched)
      check(opened == 1 && app.indicator.problem == .historyUnavailable(.noPermission), "control: the store itself fails")
      app.applicationDidChangeScreenParameters(changed)
      check(opened == 1, "a change of screens doesn't try a failing store again", "\(opened) tries")
      return
    }
    let bringScreen = try withoutScreen()
    app.applicationDidFinishLaunching(launched)
    check(opened == 0 && started.isEmpty && app.indicator.problem != nil, "control: without a screen the history stays closed")
    app.applicationDidChangeScreenParameters(changed)
    check(opened == 0 && app.indicator.problem != nil, "a change that brings no screen opens nothing")
    bringScreen()
    guard !NSScreen.screens.isEmpty else { throw Failure(what: "this Mac has no screen either") }
    app.applicationDidChangeScreenParameters(changed)
    check(opened == 1 && app.indicator.problem == nil, "a screen comes: the history opens", "\(opened) tries")
    check(started.sorted() == ["accessibility", "capture", "drops", "hotkey"], "…and everything starts", "\(started.count) of 4")
    app.applicationDidChangeScreenParameters(changed)
    check(opened == 1 && started.count == 4, "the next change starts nothing twice", "\(opened) tries, \(started.count) started")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    for storeFails in [false, true] {
      do { try run(storeFails: storeFails) } catch { check(false, "stopped", "\(error)") }
    }
    print(failed == 0 ? "Screen at start: every check passed." : "Screen at start: \(failed) checks failed.")
    exit(failed == 0 ? 0 : 1)
  }
}
