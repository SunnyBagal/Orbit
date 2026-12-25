import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

// T58 regression derived from T57. Fresh processes share only a per-run suite and synthetic store.
@MainActor
final class NoticeReplyApplication: NSApplication {
  var replies: [Bool] = []
  var onReply: (() -> Void)?
  override func reply(toApplicationShouldTerminate shouldTerminate: Bool) {
    replies.append(shouldTerminate); onReply?()
  }
  override func terminate(_ sender: Any?) { fatalError("No live termination") }
}

@main
@MainActor
enum QuitFailureNoticeAppProbe {
  struct Failure: Error { let category: String }
  static let modes = ["final-failure", "pending-failure", "pending-off", "success", "rebuild"]
  static let stages = ["quit", "launch", "again"]
  static let key = "OrbitQuitDeletionFailure"
  nonisolated static let instant = Date(timeIntervalSince1970: 1_900_000_000)
  static func require(_ value: Bool, _ category: String) throws {
    if !value { throw Failure(category: category) }
  }
  final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    func finish(_ result: Bool) {
      let pending = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
        guard self.result == nil else { return nil }; self.result = result
        defer { waiter = nil }; return waiter
      }
      pending?.resume(returning: result)
    }
    func value() async -> Bool {
      DispatchQueue.global().asyncAfter(deadline: .now() + 8) { self.finish(false) }
      return await withCheckedContinuation { continuation in
        let ready = lock.withLock { () -> Bool? in
          if result == nil { waiter = continuation }; return result
        }
        if let ready { continuation.resume(returning: ready) }
      }
    }
  }
  @MainActor
  final class Trace {
    var errors: [String] = [], events: [String] = []
    var alerts = 0, onscreen = 0
    var persistedAtReply = false
  }
  static func onlyPinnedSeedRemains(_ folder: URL, _ id: ItemID) -> Bool {
    var db: OpaquePointer?, statement: OpaquePointer?
    defer { sqlite3_finalize(statement); sqlite3_close(db) }
    let sql = "SELECT count(*) = 1 AND count(CASE WHEN id = '\(id.rawValue)' AND pinOrder IS NOT NULL THEN 1 END) = 1 FROM item"
    return sqlite3_open_v2(folder.appendingPathComponent("orbit.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
      && sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK
      && sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1
  }
  static func visibleWindows() -> Int {
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    // A transparent window can disappear from the WindowServer snapshot.
    // Also catch attempted presentation even when Orbit already ordered it out.
    return Int(orbitPresentationRequests()) + rows.filter { ($0[kCGWindowOwnerPID as String] as? Int) == Int(getpid()) }.count
  }
  static func main() async {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      if args.isEmpty { try runAll(); return }
      try require(args.count == 4, "arguments")
      guard let sender = NoticeReplyApplication.shared as? NoticeReplyApplication else { throw Failure(category: "sender") }
      sender.setActivationPolicy(.prohibited); LibraryWindow.benchOffscreen = true
      try await run(mode: args[0], stage: args[1], suite: args[2], folder: URL(fileURLWithPath: args[3]), sender: sender)
    } catch let error as Failure { print("FAIL category=\(error.category)"); exit(1) }
    catch { print("FAIL category=unexpected-\(type(of: error))"); exit(1) }
  }
  /// The ordinary probe runner invokes this with no arguments. Each child is a fresh launch.
  static func runAll() throws {
    let root = try makeTemporaryStoreDirectory("quit-failure-notice-processes")
    var passed = 0
    for mode in modes {
      let suite = "orbit-t58-" + UUID().uuidString
      let folder = root.appendingPathComponent(mode)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for stage in stages {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [mode, stage, suite, folder.path]
        let output = Pipe()
        child.standardOutput = output
        try child.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        if let text = String(data: data, encoding: .utf8) { print(text, terminator: "") }
        try require(child.terminationReason == .exit && child.terminationStatus == 0, "child-" + mode + "-" + stage)
        passed += 1
      }
    }
    let total = modes.count * stages.count
    try require(passed == total, "process-count")
    print("COMPLETE processes=\(total) passed=\(passed) failed=0")
  }
  static func run(mode: String, stage: String, suite: String, folder: URL, sender: NoticeReplyApplication) async throws {
    try require(modes.contains(mode), "mode")
    try require(stages.contains(stage) && suite.hasPrefix("orbit-t58-"), "stage")
    let pending = mode.hasPrefix("pending"), fail = mode.contains("failure") || mode == "pending-off"
    let clearOnQuit = mode != "pending-off" && mode != "rebuild"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(category: "defaults") }
    _ = defaults.synchronize()
    for hasNotch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: hasNotch) }
    let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-t58-probe"))
    if stage == "quit" { settings.values.clearOnQuit = clearOnQuit }
    let expectedNotice = fail && stage != "again"
    if stage != "quit" { try require((defaults.string(forKey: key) != nil) == expectedNotice, "notice-before-launch") }
    let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
    let trace = Trace(), signal = Signal()
    var opened: ClipStore?, capture: CaptureService?, drops: DropToNotchController?
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }; environment.makeSettings = { settings }
    environment.ordinaryStore = folder; environment.openBenchStore = { nil }; environment.isBenchLaunch = { false }
    environment.openStore = { directory, settings in
      let store = try ClipStore(directory: directory, settings: settings); opened = store; return store
    }
    environment.makeCapture = { store, _ in CaptureService(store: store, defaults: defaults, pasteboard: board) }
    environment.startCapture = { capture = $0 }
    environment.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
        screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    environment.startDrops = { drops = $0 }; environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}; environment.dismissAccessibilityWelcome = {}
    environment.explainUnavailable = { _ in false }
    environment.now = { instant }
    environment.runClearAlert = { alert in
      trace.onscreen += visibleWindows()
      if alert.buttons.count == 2 { trace.events.append("confirmed"); return .alertFirstButtonReturn }
      trace.alerts += 1
      if stage == "quit" {
        // Same controlled synchronous return as T57, only reached by the old behavior.
        trace.errors.append("termination-alert")
        Thread.sleep(forTimeInterval: 0.30)
      } else {
        if defaults.string(forKey: key) != StorageFailure.noPermission.rawValue { trace.errors.append("notice-not-retained-through-alert") }
        if alert.messageText != "History Cleanup Did Not Finish" { trace.errors.append("notice-title") }
        if alert.informativeText != "Soltro could not finish clearing history while quitting: \(StorageFailure.noPermission.reason). Some history or clipboard storage may remain." { trace.errors.append("notice-body") }
        if !alert.informativeText.contains(StorageFailure.noPermission.reason) { trace.errors.append("notice-category") }
        if alert.informativeText.contains(folder.path) || alert.informativeText.contains("generated-") { trace.errors.append("notice-payload") }
        trace.events.append("notice-shown")
      }
      return .alertFirstButtonReturn
    }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard let store = opened, let capture, let drops else { throw Failure(category: "launch") }
    defer { capture.stop(); drops.stop() }
    if stage != "quit" {
      try require(trace.alerts == (expectedNotice ? 1 : 0), "launch-alert-count")
      _ = defaults.synchronize()
      try require(defaults.object(forKey: key) == nil, "notice-not-cleared")
      try require(trace.errors.isEmpty, trace.errors.first ?? "notice-error")
      try require(visibleWindows() == 0 && trace.onscreen == 0 && NSApp.windows.allSatisfy { !$0.isVisible }, "visible-window")
      print("PASS case=\(mode) stage=\(stage) alerts=\(trace.alerts) notice-cleared=true onscreen=0")
      return
    }
    var unpinned: ItemID?, pin: ItemID?
    for pinned in [false, true] {
      let body = String(repeating: pinned ? "generated-pin " : "generated-row ", count: 600)
      let outcome = try store.ingest(RecordingSnapshot(changeCount: pinned ? 2 : 1, [(PasteboardTypes.plainText, .text(body))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: instant))
      guard case .stored(let id) = outcome else { throw Failure(category: "seed") }
      if pinned { try store.pin(id); pin = id } else { unpinned = id }
    }
    guard let pin, let unpinned else { throw Failure(category: "missing-seed") }
    let blobs = folder.appendingPathComponent("blobs")
    if mode == "rebuild" {
      try store.delete(unpinned); try require(try store.isSearchRebuildPending(), "rebuild-not-pending")
    }
    if fail { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blobs.path) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path) }
    let hold = DispatchSemaphore(value: 0)
    capture.workQueue.async { hold.wait() }
    if pending {
      let index = app.statusMenu.indexOfItem(withTitle: ClearCommand.clearHistory.menuTitle)
      try require(index >= 0, "menu"); app.statusMenu.performActionForItem(at: index)
    }
    sender.onReply = {
      if mode == "pending-off", !onlyPinnedSeedRemains(folder, pin) { trace.errors.append("pin-at-reply") }
      trace.events.append("reply-true")
      trace.persistedAtReply = defaults.string(forKey: key) == StorageFailure.noPermission.rawValue
      if mode == "rebuild", (try? store.isSearchRebuildPending()) != false { trace.errors.append("rebuild-after-reply") }
      signal.finish(true)
    }
    let first = app.applicationShouldTerminate(sender)
    let second = app.applicationShouldTerminate(sender)
    try require(sender.replies.isEmpty && defaults.object(forKey: key) == nil, "work-not-drained")
    hold.signal()
    try require(await signal.value(), "reply-timeout")
    try require(first == .terminateLater && second == .terminateLater && sender.replies == [true], "reply-contract")
    try require(app.applicationShouldTerminate(sender) == .terminateNow && sender.replies.count == 1, "repeat-after-reply")
    if fail && !trace.persistedAtReply { trace.errors.append("notice-not-persisted-before-reply") }
    if !fail && defaults.object(forKey: key) != nil { trace.errors.append("unexpected-notice") }
    if trace.alerts != 0 { trace.errors.append("alert-before-reply") }
    let rows = try store.page(.text, limit: 10).items.count
    try require(rows == (clearOnQuit ? 0 : 1), "rows")
    app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    try require(sender.replies.count == 1, "extra-reply")
    try require(visibleWindows() == 0 && trace.onscreen == 0 && NSApp.windows.allSatisfy { !$0.isVisible }, "visible-window")
    print("case=\(mode) stage=quit replies=\(sender.replies.count) allowed=true alerts=\(trace.alerts) persisted-before-reply=\(trace.persistedAtReply) rows=\(rows) onscreen=0")
    print("events=" + trace.events.joined(separator: ","))
    try require(trace.errors.isEmpty, trace.errors.joined(separator: ","))
    print("PASS case=\(mode) stage=quit")
  }
}
