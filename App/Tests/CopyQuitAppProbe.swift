import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// Keeps the app's answer to a quit instead of ending the process.
final class CopyQuitApplication: NSApplication {
  var replies: [(allowed: Bool, at: Double)] = []
  override func reply(toApplicationShouldTerminate shouldTerminate: Bool) {
    replies.append((shouldTerminate, ProcessInfo.processInfo.systemUptime))
  }
  override func terminate(_ sender: Any?) { fatalError("No live termination") }
}

/// Someone quits, or logs out, just after a copy or a drop. Orbit saves it first, and never waits long.
/// The real delegate with synthetic text, private pasteboards, own stores and defaults. Nothing is shown.
@main @MainActor
enum CopyQuitAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static let handled = "OrbitLastHandledPasteboardChangeCount"

  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    func check() throws { if lock.withLock({ on }) { throw POSIXError(.ENOSPC) } }
  }

  @MainActor final class Rig {
    let suite = "orbit-quit-copy-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), fault = Fault(), sender: CopyQuitApplication, app: OrbitApp
    private(set) var store: ClipStore!, capture: CaptureService!, drops: DropToNotchController!
    private var asked = 0.0
    init(_ sender: CopyQuitApplication, clearOnQuit: Bool = false) throws {
      self.sender = sender
      sender.replies = []
      let defaults = UserDefaults(suiteName: suite)!, board = board, fault = fault
      self.defaults = defaults
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
      settings.values.clearOnQuit = clearOnQuit
      var opened: ClipStore?, capture: CaptureService?, drops: DropToNotchController?
      let folder = try makeTemporaryStoreDirectory("quit-copy")
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }; environment.makeSettings = { settings }
      environment.ordinaryStore = folder; environment.openBenchStore = { nil }
      environment.isBenchLaunch = { true } // no agents, calendar or saved workspace
      environment.openStore = { directory, settings in
        let store = try ClipStore(directory: directory, settings: settings); opened = store; return store
      }
      environment.makeCapture = { store, _ in
        CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                       beforeIngest: { try fault.check() })
      }
      environment.startCapture = { capture = $0; $0.start() }
      environment.makeDrops = { store in
        DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
          screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
      }
      environment.startDrops = { drops = $0 }; environment.registerHotkey = { _ in }
      environment.requestAccessibility = {}; environment.dismissAccessibilityWelcome = {}
      environment.explainUnavailable = { _ in false }
      app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened, let capture, let drops else { throw Failure(what: "launch") }
      (self.store, self.capture, self.drops) = (opened, capture, drops)
    }
    func copy(_ text: String, _ marker: String? = nil) {
      board.clearContents(); board.setString("synthetic " + text, forType: .string)
      if let marker { board.setString("", forType: NSPasteboard.PasteboardType(marker)) }
    }
    func hold() -> DispatchSemaphore {
      let hold = DispatchSemaphore(value: 0)
      capture.workQueue.async { hold.wait() }
      return hold
    }
    func quit() -> NSApplication.TerminateReply {
      asked = ProcessInfo.processInfo.systemUptime
      return app.applicationShouldTerminate(sender)
    }
    /// Seconds until the app let the quit go on, or nil if it didn't within four.
    func waited(_ answer: NSApplication.TerminateReply) async -> Double? {
      if answer == .terminateNow { return 0 }
      for _ in 0..<800 where sender.replies.isEmpty { await CopyQuitAppProbe.pause(5) }
      return sender.replies.first.map { $0.at - asked }
    }
    var titles: [String] { ((try? store.page(.text, limit: 50).items) ?? []).map { $0.title.replacingOccurrences(of: "synthetic ", with: "") }.sorted() }
    func end() { capture.stop(); drops.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func text(_ seconds: Double?) -> String { seconds.map { String(format: "%.2f s", $0) } ?? "no answer" }

  static func run(_ sender: CopyQuitApplication) async throws {
    var rig = try Rig(sender)
    await rig.capture.drain()
    check(rig.quit() == .terminateNow, "with nothing copied, a quit doesn’t wait")
    rig.end()

    rig = try Rig(sender)
    rig.copy("new"); var hold = rig.hold(); rig.capture.captureNow()
    var answer = rig.quit()
    check(answer == .terminateLater && rig.quit() == .terminateLater, "quit while a copy is being saved: Orbit waits")
    await pause(100)
    check(answer == .terminateLater && sender.replies.isEmpty, "…until it is")
    hold.signal()
    var time = await rig.waited(answer)
    check(rig.titles == ["new"] && time != nil && answer == .terminateLater, "…and the copy is saved when the quit goes on", "\(rig.titles), \(text(time))")
    await pause(50)
    check(sender.replies.map(\.allowed) == [true], "…which is said once", "\(sender.replies.count)")
    rig.end()

    rig = try Rig(sender)
    rig.copy("new"); answer = rig.quit(); time = await rig.waited(answer)
    check(rig.titles == ["new"] && time != nil, "quit before the poll saw the copy: saved", "\(rig.titles), \(text(time))")
    rig.end()

    rig = try Rig(sender)
    hold = rig.hold()
    let dropped = RecordingSnapshot(changeCount: 7, [(PasteboardTypes.plainText, .text("synthetic dropped"))])
    guard rig.drops.handleDrop(snapshot: dropped) else { throw Failure(what: "drop") }
    answer = rig.quit(); await pause(60)
    let early = sender.replies.count
    hold.signal(); time = await rig.waited(answer)
    check(answer == .terminateLater && early == 0 && rig.titles == ["dropped"], "quit while a drop is being saved: saved first", "\(rig.titles), \(text(time))")
    rig.end()

    // A log-out must never hang on a slow disk.
    rig = try Rig(sender)
    hold = rig.hold(); rig.copy("stuck"); rig.capture.captureNow()
    answer = rig.quit(); time = await rig.waited(answer)
    check(time.map { $0 <= 2.5 } == true, "a copy that can’t be saved in time holds the quit up for 2 s at most", text(time))
    check(rig.defaults.integer(forKey: handled) != rig.board.changeCount, "…and the next launch still takes it")
    hold.signal(); await rig.capture.drain(); rig.end()

    rig = try Rig(sender)
    rig.fault.set(true); rig.copy("full"); answer = rig.quit(); time = await rig.waited(answer)
    check(time.map { $0 <= 0.5 } == true, "a full disk doesn’t hold the quit up", text(time))
    rig.end()

    rig = try Rig(sender)
    rig.copy("password", PasteboardTypes.concealed); answer = rig.quit(); time = await rig.waited(answer)
    check(time.map { $0 <= 0.5 } == true && rig.titles.isEmpty, "a secret copy isn’t saved and holds nothing up", text(time))
    rig.end()

    rig = try Rig(sender, clearOnQuit: true)
    rig.copy("cleared"); answer = rig.quit(); time = await rig.waited(answer)
    check(rig.titles.isEmpty && time != nil, "clear on quit still clears", "\(rig.titles), \(text(time))")
    check(rig.defaults.integer(forKey: handled) == rig.board.changeCount, "…and the next launch doesn’t bring the copy back")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let sender = CopyQuitApplication.shared as? CopyQuitApplication else { print("STOPPED application"); exit(2) }
    sender.setActivationPolicy(.prohibited)
    do { try await run(sender) } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
