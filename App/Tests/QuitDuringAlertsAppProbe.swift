import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// The app's older alerts don't hold up Quit either, and one that ends because of Quit counts as No.
/// The real app with outside services replaced. No alert is shown: stand-ins note it and answer.
@main @MainActor
enum QuitDuringAlertsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  /// The app with one clip. `answer` gets each alert.
  static func app(_ name: String, failed: Bool = false, answer: @escaping (NSAlert) -> NSApplication.ModalResponse,
                  _ body: (OrbitApp, ClipStore) async throws -> Void) async throws {
    let folder = try makeTemporaryStoreDirectory("quit-alerts-" + name), suite = "orbit-quit-alerts-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!, board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
    let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
    settings.values.clearOnQuit = false
    if failed { _ = settings.recordQuitDeletionFailure(.other) }
    var opened: ClipStore?
    var e = LaunchEnvironment()
    e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
    e.openBenchStore = { nil }; e.isBenchLaunch = { false }
    e.openStore = { let s = try ClipStore(directory: $0, settings: $1); opened = s; return s }
    e.makeCapture = { store, _ in CaptureService(store: store, defaults: defaults, pasteboard: board) }
    e.startCapture = { _ in }
    e.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                            isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
    e.explainUnavailable = { _ in false }; e.runClearAlert = answer
    let app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard let opened else { throw Failure(what: "launch") }
    _ = try opened.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic"))]), context: CaptureContext(now: Date()))
    try await body(app, opened)
  }

  static func clear() async throws {
    // How the question ends, and whether Quit has begun by then.
    for (name, answer, quits, isCleared) in [
      ("Clear", NSApplication.ModalResponse.alertFirstButtonReturn, false, true), ("Cancel", .alertSecondButtonReturn, false, false),
      ("ended by Quit (abort)", .abort, true, false), ("ended by Quit (stop)", .stop, true, false), ("Clear, pressed after Quit began", .alertFirstButtonReturn, true, false),
    ] {
      var asked: [Bool] = [], running: OrbitApp?
      try await app("clear", answer: { alert in
        asked.append(alert.window.preventsApplicationTerminationWhenModal)
        if quits { running?.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        return answer
      }) { app, store in
        running = app
        app.menuNeedsUpdate(app.statusMenu)
        app.statusMenu.performActionForItem(at: app.statusMenu.indexOfItem(withTitle: ClearCommand.clearAll.menuTitle))
        let end = Date(timeIntervalSinceNow: isCleared ? 5 : 0.4)
        while Date() < end, try !isCleared || !store.page(.text, limit: 5).items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let left = try store.page(.text, limit: 5).items.count
        check(asked.count == 1, "control: \(name): one question", "\(asked.count)")
        check(left == (isCleared ? 0 : 1), "\(name): the history is \(isCleared ? "cleared" : "kept")", "\(left) clips")
        if answer == .alertFirstButtonReturn, !quits { check(asked == [false], "the question before a clear doesn't hold up Quit") }
      }
    }
  }

  /// What an earlier Quit left to say.
  static func notices() async throws {
    var asked: [Bool] = []
    try await app("notice", failed: true, answer: { asked.append($0.window.preventsApplicationTerminationWhenModal); return .abort }) { _, _ in }
    check(asked == [false], "the notice of a clean-up that didn't finish doesn't hold up Quit", "\(asked)")
  }

  static func unavailable() {
    var asked: [Bool] = [], answer = NSApplication.ModalResponse.alertFirstButtonReturn
    let run: @convention(block) (NSAlert) -> Int = { alert in
      MainActor.assumeIsolated { asked.append(alert.window.preventsApplicationTerminationWhenModal); return answer.rawValue }
    }
    let activate: @convention(block) (NSApplication) -> Void = { _ in }
    let runModal = class_getInstanceMethod(NSAlert.self, #selector(NSAlert.runModal))!, front = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("activate"))!
    let before = (method_setImplementation(runModal, imp_implementationWithBlock(run)), method_setImplementation(front, imp_implementationWithBlock(activate)))
    defer { method_setImplementation(runModal, before.0); method_setImplementation(front, before.1) }
    let alert = HistoryUnavailableAlert(.other)
    check(alert.run(), "control: Try Again tries again")
    for ended in [NSApplication.ModalResponse.abort, .stop] { answer = ended; check(!alert.run(), "ended by Quit, it doesn't try again") }
    check(asked == [false, false, false], "Soltro can't open its history: doesn't hold up Quit", "\(asked)")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); unavailable(); try await notices(); try await clear() } catch { check(false, "stopped", "\(error)") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
