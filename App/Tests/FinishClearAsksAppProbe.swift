import AppKit
@testable import ClipCore
import ClipCoreTestSupport

/// Soltro ended during a clear on a full disk. The next launch asks, and removes nothing before the answer:
/// - Clear is an ordinary clear, Keep leaves every clip, and neither is asked about again;
/// - it isn't asked if every clear finished, or if nothing is left to clear.
/// Synthetic text, own stores and preferences. No window or alert is shown.
@main
@MainActor
enum FinishClearAsksAppProbe {
  static var failed = 0

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  struct Question { var title = "", message = "", buttons: [String] = [], clipsThen = 0 }

  static func texts(_ store: ClipStore) -> [String] { ((try? store.page(.text).items) ?? []).map(\.title) }

  /// Launches on `folder`, answers every question with `answer`, and returns the questions and what is left then.
  static func launch(_ folder: URL, _ answer: NSApplication.ModalResponse) async throws -> (asked: [Question], left: [String]) {
    let suite = "orbit-finish-clear-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!, pasteboard = NSPasteboard.withUniqueName()
    defer { defaults.removePersistentDomain(forName: suite); pasteboard.releaseGlobally() }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    let settings = AppSettings(defaults: defaults, loginStatus: { .notRegistered })
    var environment = LaunchEnvironment(), asked: [Question] = [], opened: ClipStore?
    environment.makeStatusItem = { nil }
    environment.makeSettings = { settings }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.openStore = { let store = try ClipStore(directory: $0, settings: $1); opened = store; return store }
    environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
    environment.startCapture = { _ in }
    environment.startDrops = { _ in }
    environment.registerHotkey = { _ in }
    environment.registerCollectHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.explainUnavailable = { _ in false }
    environment.runClearAlert = { alert in
      asked.append(Question(title: alert.messageText, message: alert.informativeText, buttons: alert.buttons.map(\.title),
                            clipsThen: opened.map { texts($0).count } ?? -1))
      return answer
    }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard let store = opened else { throw StorageFailure.other }
    // The clear runs beside the main thread. Where none is expected the same time goes by, so a late one is seen.
    for _ in 0..<50 where !(answer == .alertFirstButtonReturn && !asked.isEmpty && texts(store).count < 2) {
      try? await Task.sleep(for: .milliseconds(20))
    }
    try? await Task.sleep(for: .milliseconds(200))
    let left = texts(store)
    app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    return (asked, left)
  }

  /// Three clips, one of them pinned, and the note as a clear leaves it that was killed after its first part.
  static func history(clips: Int = 3, keepsPins: Bool?) throws -> URL {
    let folder = try makeTemporaryStoreDirectory("finish-clear"), store = try ClipStore(directory: folder)
    for n in 0..<clips {
      let saved = try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic clip \(n)"))]),
                                   context: CaptureContext(now: Date()))
      if n == 0, case .stored(let id) = saved { try store.pin(id) }
    }
    if let keepsPins { try store.db.write { try ClipStore.noteClear($0, keepsPins: keepsPins) } }
    return folder
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    NSApplication.shared.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      for keepsPins in [false, true] {
        let name = keepsPins ? "Clear History" : "Clear All", asksAbout = keepsPins ? 2 : 3
        for clears in [true, false] {
          let what = name + (clears ? ", then Clear" : ", then Keep"), folder = try history(keepsPins: keepsPins)
          let first = try await launch(folder, clears ? .alertFirstButtonReturn : .alertSecondButtonReturn)
          check(first.asked.count == 1, "\(what): asked once", "\(first.asked.count)")
          if let question = first.asked.first {
            check(question.title == name + " Did Not Finish", "\(what): the title", question.title)
            check(question.message.contains("\(asksAbout) clips are left"), "\(what): how many are left", question.message)
            check(question.buttons == [name, "Keep"], "\(what): the buttons", question.buttons.joined(separator: ", "))
            check(question.clipsThen == 3, "\(what): nothing is gone before the answer", "\(question.clipsThen) of 3")
          }
          let expected = clears ? (keepsPins ? 1 : 0) : 3
          check(first.left.count == expected, "\(what): what is left", "\(first.left.count), expected \(expected)")
          let second = try await launch(folder, .alertSecondButtonReturn)
          check(second.asked.isEmpty, "\(what): not asked again", "\(second.asked.count)")
          check(second.left.count == expected, "\(what): the same is left later", "\(second.left.count)")
        }
      }
      let finished = try await launch(try history(keepsPins: nil), .alertFirstButtonReturn)
      check(finished.asked.isEmpty && finished.left.count == 3, "control: every clear finished, no question")
      let empty = try history(clips: 1, keepsPins: true) // only the pin, so nothing is left for Clear History
      let nothing = try await launch(empty, .alertFirstButtonReturn)
      check(nothing.asked.isEmpty && nothing.left.count == 1, "nothing left to clear: no question")
      _ = try ClipStore(directory: empty).ingest(
        RecordingSnapshot(changeCount: 9, [(PasteboardTypes.plainText, .text("synthetic clip, later"))]), context: CaptureContext(now: Date()))
      let later = try await launch(empty, .alertFirstButtonReturn)
      check(later.asked.isEmpty && later.left.count == 2, "and none about a clip that is copied later", "\(later.left.count) left")
    } catch { check(false, "stopped", "\(error)") }
    print(failed == 0 ? "A clear that didn't finish: every check passed." : "A clear that didn't finish: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
