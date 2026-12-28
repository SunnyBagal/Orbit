import AppKit
import ClipCore
import ClipCoreTestSupport

/// "Clear all history when quitting" can't clear a history that didn't open. The next launch has to say so:
/// - after a normal quit, and after one that skips the question whether to quit;
/// - not if there is no history, if clearing is off, or if the history opened and was cleared.
/// Synthetic text, own stores and preferences. No window or alert is shown.
@MainActor
final class ShutQuitApplication: NSApplication {
  var replies = 0
  override func reply(toApplicationShouldTerminate shouldTerminate: Bool) { replies += 1 }
  override func terminate(_ sender: Any?) { fatalError("No live termination") }
}

@main
@MainActor
enum QuitHistoryShutAppProbe {
  static var failed = 0

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  struct Case {
    var name: String, expectsNotice: Bool
    var clears = true, hasHistory = true, opens = false, asksFirst = true
  }

  /// Launches, quits, and returns the reason that is kept for the next launch.
  static func quit(_ this: Case, _ sender: ShutQuitApplication) async throws -> StorageFailure? {
    let folder = try makeTemporaryStoreDirectory("quit-history-shut"), suite = "orbit-quit-shut-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!, pasteboard = NSPasteboard.withUniqueName()
    defer { defaults.removePersistentDomain(forName: suite); pasteboard.releaseGlobally() }
    if this.hasHistory {
      _ = try ClipStore(directory: folder).ingest(
        RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic clip"))]), context: CaptureContext(now: Date()))
    }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    let settings = AppSettings(defaults: defaults, loginStatus: { .notRegistered })
    settings.values.clearOnQuit = this.clears
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { settings }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.openStore = {
      guard this.opens else { throw StorageFailure.noPermission }
      return try ClipStore(directory: $0, settings: $1)
    }
    environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
    environment.startCapture = { _ in }
    environment.startDrops = { _ in }
    environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.explainUnavailable = { _ in false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    if this.asksFirst {
      let before = sender.replies
      if app.applicationShouldTerminate(sender) == .terminateLater {
        for _ in 0..<250 where sender.replies == before { try? await Task.sleep(for: .milliseconds(20)) }
        check(sender.replies == before + 1, "\(this.name): the quit goes on")
      }
    }
    app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    return settings.quitDeletionFailure
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let sender = ShutQuitApplication.shared as? ShutQuitApplication else { print("FAULT no application"); exit(1) }
    sender.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases = [
      Case(name: "history shut, normal quit", expectsNotice: true),
      Case(name: "history shut, quit without the question", expectsNotice: true, asksFirst: false),
      Case(name: "control: clearing is off", expectsNotice: false, clears: false),
      Case(name: "control: no history yet", expectsNotice: false, hasHistory: false),
      Case(name: "control: history open and cleared", expectsNotice: false, opens: true),
    ]
    for this in cases {
      do {
        let kept = try await quit(this, sender)
        check(kept == (this.expectsNotice ? .noPermission : nil), this.name, kept?.rawValue ?? "nothing kept")
      } catch { check(false, "\(this.name) stopped", "\(error)") }
    }
    print(failed == 0 ? "Quit with a shut history: every check passed." : "Quit with a shut history: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
