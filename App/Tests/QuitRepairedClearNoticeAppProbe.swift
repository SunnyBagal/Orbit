import AppKit
import ClipCore
import ClipCoreTestSupport
import GRDB
import KeyboardShortcuts

@MainActor
final class RepairedNoticeApplication: NSApplication {
  var replies: [Bool] = []
  var onReply: () -> Void = {}
  override func reply(toApplicationShouldTerminate ok: Bool) { replies.append(ok); onReply() }
  override func terminate(_ sender: Any?) { fatalError("No live termination") }
}

/// Real delegate, disposable store and per-run preferences, with every outside service inert.
/// Each quit, next launch and second launch is a separate process. No actual input or error UI.
@main @MainActor
enum QuitRepairedClearNoticeAppProbe {
  struct Failure: Error { let category: String }
  static let key = "OrbitQuitDeletionFailure"
  static let modes = ["repaired", "pending", "still-pending", "transaction", "sweep", "both", "menu", "single", "mixed"]
  static func need(_ ok: Bool, _ category: String) throws { if !ok { throw Failure(category: category) } }
  static func until(_ condition: () -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: 12)
    while !condition() {
      try need(Date() < end, "timeout")
      try await Task.sleep(for: .milliseconds(5))
    }
  }
  static func child<T>(_ owner: Any, _ label: String, _: T.Type) throws -> T {
    guard let value = Mirror(reflecting: owner).children.first(where: { $0.label == label })?.value as? T else {
      throw Failure(category: "fixture-seam")
    }
    return value
  }
  static func seed(_ store: ClipStore, _ letter: String, _ change: Int) throws -> ItemID {
    let outcome = try store.ingest(RecordingSnapshot(changeCount: change,
      [(PasteboardTypes.plainText, .text(String(repeating: letter, count: 6_000)))]),
      context: CaptureContext(frontmostAppBundleID: nil))
    guard case .stored(let id) = outcome else { throw Failure(category: "seed") }
    return id
  }
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    do {
      if args.count < 4 { try parent(args.first); return }
      try need(args.count == 4 && modes.contains(args[0]) && args[2].hasPrefix("orbit-t65-"), "arguments")
      try need(ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains("orbit-probe-offscreen") == true, "offscreen-guard")
      guard let sender = RepairedNoticeApplication.shared as? RepairedNoticeApplication else { throw Failure(category: "sender") }
      sender.setActivationPolicy(.prohibited); LibraryWindow.benchOffscreen = true
      try await run(args[0], args[1], args[2], URL(fileURLWithPath: args[3]), sender)
      fflush(stdout); orbitProbeFinished(); _exit(0)
    } catch let e as Failure { print("FAIL category=\(e.category)") }
    catch { print("FAIL category=unexpected-\(type(of: error))") }
    fflush(stdout); _exit(1)
  }
  static func parent(_ only: String?) throws {
    var failed = 0, cases = 0, processes = 0
    for mode in modes where only == nil || only == mode {
      cases += 1
      let folder = try makeTemporaryStoreDirectory("repaired-notice")
      defer { try? FileManager.default.removeItem(at: folder) }
      let suite = "orbit-t65-" + UUID().uuidString
      for stage in ["quit", "launch", "again"] {
        let p = Process(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = [mode, stage, suite, folder.path]; p.standardOutput = output
        try p.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); processes += 1
        print(String(decoding: data, as: UTF8.self), terminator: "")
        if p.terminationStatus != 0 { failed += 1; break }
      }
    }
    print("COMPLETE cases=\(cases) processes=\(processes) failed=\(failed)")
    try need(failed == 0, "cases")
  }
  static func run(_ mode: String, _ stage: String, _ suite: String, _ folder: URL, _ sender: RepairedNoticeApplication) async throws {
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(category: "defaults") }
    _ = defaults.synchronize()
    let expectsNotice = mode != "repaired"
    let expected: StorageFailure = ["sweep", "both", "mixed"].contains(mode) ? .noPermission : .diskFull
    if stage == "quit" {
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
    }
    let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-t65-probe"))
    if stage == "quit" { settings.values.clearOnQuit = mode != "single" }
    if stage != "quit" {
      try need((defaults.string(forKey: key) != nil) == (expectsNotice && stage == "launch"), "notice-before-launch")
    }
    let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
    var opened: ClipStore?, capture: CaptureService?, drops: DropToNotchController?
    var alerts = 0, invalidNotice = false
    var env = LaunchEnvironment()
    env.makeStatusItem = { nil }; env.makeSettings = { settings }
    env.ordinaryStore = folder; env.openBenchStore = { nil }; env.isBenchLaunch = { false }
    env.openStore = { directory, settings in
      let value = try ClipStore(directory: directory, settings: settings); opened = value; return value
    }
    env.makeCapture = { store, _ in CaptureService(store: store, defaults: defaults, pasteboard: board) }
    env.startCapture = { capture = $0 }
    env.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
        screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    env.startDrops = { drops = $0 }; env.registerHotkey = { _ in }
    env.requestAccessibility = {}; env.dismissAccessibilityWelcome = {}; env.explainUnavailable = { _ in false }
    env.runClearAlert = { alert in
      if alert.buttons.count == 2 { return .alertFirstButtonReturn }
      alerts += 1
      invalidNotice = invalidNotice || defaults.string(forKey: key) != expected.rawValue
        || alert.messageText != "History Cleanup Did Not Finish"
        || alert.informativeText != "Soltro could not finish clearing history while quitting: \(expected.reason). Some history or clipboard storage may remain."
        || !alert.informativeText.contains(expected.reason) || alert.informativeText.contains(folder.path)
      return .alertFirstButtonReturn
    }
    let app = OrbitApp(environment: env, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard let store = opened, let capture, let drops else { throw Failure(category: "launch") }
    defer { capture.stop(); drops.stop() }
    // All initial launch work, including its marker retry, finishes before arming the fault.
    await withCheckedContinuation { c in capture.workQueue.async { c.resume() } }
    if stage != "quit" {
      try need(alerts == (expectsNotice && stage == "launch" ? 1 : 0) && !invalidNotice, "launch-notice")
      try need(defaults.object(forKey: key) == nil, "notice-not-cleared")
      try need(try !store.isSearchRebuildPending(), "launch-retry")
      if stage == "again" { defaults.removePersistentDomain(forName: suite); _ = defaults.synchronize() }
      print("PASS case=\(mode) stage=\(stage) alerts=\(alerts) notice=false pending=false")
      return
    }
    let remaining = try seed(store, "s", 1)
    let hasBatch = !["pending", "transaction", "single"].contains(mode)
    if hasBatch { let gone = try seed(store, "t", 2); try store.delete(gone) }
    let rebuilder = try child(app, "searchRebuild", Optional<SearchIndexRebuilder>.self)
    try need(rebuilder?.isPending == hasBatch, "batch-setup")
    let db = try child(store, "db", DatabaseQueue.self)
    let veto = NoticeStageVeto(rewrites: mode == "still-pending" ? 100 : (["repaired", "pending", "both", "menu", "mixed"].contains(mode) ? 1 : 0),
      delete: ["transaction", "single", "mixed"].contains(mode), permission: mode == "mixed")
    db.add(transactionObserver: veto, extent: .observerLifetime)
    let blobs = folder.appendingPathComponent("blobs")
    if mode == "sweep" || mode == "both" { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blobs.path) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path) }
    let hold = DispatchSemaphore(value: 0)
    capture.workQueue.async { _ = hold.wait(timeout: .now() + 10) }
    defer { hold.signal() }
    if mode == "menu" {
      let index = app.statusMenu.indexOfItem(withTitle: ClearCommand.clearHistory.menuTitle)
      try need(index >= 0, "menu"); app.statusMenu.performActionForItem(at: index)
    }
    if mode == "single" || mode == "mixed" {
      let tracker = try child(app, "userDeletes", PendingUserDeletes.self), token = tracker.begin()
      capture.workQueue.async {
        let failure: StorageFailure?
        do { try store.delete(remaining); failure = nil } catch { failure = StorageFailure(error) }
        Task { @MainActor in _ = tracker.end(token, failure: failure) }
      }
    }
    var replyNotice: String?, replyPending: Bool?, replied = false
    sender.onReply = {
      _ = defaults.synchronize()
      replyNotice = defaults.string(forKey: key); replyPending = try? store.isSearchRebuildPending(); replied = true
    }
    let first = app.applicationShouldTerminate(sender), second = app.applicationShouldTerminate(sender)
    try need(first == .terminateLater && second == .terminateLater && sender.replies.isEmpty, "quit-pending")
    hold.signal()
    try await until { replied }
    try need(sender.replies == [true] && alerts == 0, "one-reply-no-ui")
    let expectedPending = mode == "pending" || mode == "still-pending"
    print("BOUNDARY case=\(mode) replies=\(sender.replies.count) notice=\(replyNotice ?? "nil") pending=\(replyPending ?? true) vetoed=\(veto.refused)")
    try need(replyPending == expectedPending, "marker-at-reply")
    try need(replyNotice == (expectsNotice ? expected.rawValue : nil), "notice-at-reply")
    let rows = try store.page(.text, limit: 10).items.count
    try need(rows == (["transaction", "single"].contains(mode) ? 1 : 0), "rows-at-reply")
    try need(app.applicationShouldTerminate(sender) == .terminateNow && sender.replies == [true], "repeat-reply")
    app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    try need(sender.replies == [true] && NSApp.windows.allSatisfy { !$0.isVisible }, "fallback-or-window")
    print("PASS case=\(mode) stage=quit replies=1 alerts=0 rows=\(rows)")
  }
}

private final class NoticeStageVeto: TransactionObserver, @unchecked Sendable {
  private let lock = NSLock()
  private var rewrites: Int, delete: Bool
  private let permission: Bool
  private var item = false, index = false, count = 0
  var refused: Int { lock.withLock { count } }
  init(rewrites: Int, delete: Bool, permission: Bool) { self.rewrites = rewrites; self.delete = delete; self.permission = permission }
  func observes(eventsOfKind kind: DatabaseEventKind) -> Bool {
    lock.withLock { if kind.tableName == "item" { item = true }; if kind.tableName.hasPrefix("item_fts") { index = true } }
    return true
  }
  func databaseDidChange(with event: DatabaseEvent) {}
  func databaseWillCommit() throws {
    let failure: StorageFailure? = lock.withLock {
      if delete && item { delete = false; count += 1; return permission ? .noPermission : .diskFull }
      if rewrites > 0 && index && !item { rewrites -= 1; count += 1; return .diskFull }
      return nil
    }
    if let failure { throw failure }
  }
  func databaseDidCommit(_ db: Database) { reset() }
  func databaseDidRollback(_ db: Database) { reset() }
  private func reset() { lock.withLock { item = false; index = false } }
}
