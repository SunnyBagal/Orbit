import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

/// T59 gate probe, written without the builders' probes. It launches the real OrbitApp with outside services replaced and
/// covers the paths no app probe had run: a single delete through the app, a launch with the rebuild flag set, a quit with
/// a batch pending, and the deferred quit-failure notice. Every stage is its own process. The store is judged
/// through a second read-only SQLite connection. Generated letters only; output is names, counts and flags.
@MainActor
final class AskedApplication: NSApplication {
  var replies: [Bool] = []
  var onReply: () -> Void = {}
  override func reply(toApplicationShouldTerminate ok: Bool) { replies.append(ok); onReply() }
  override func terminate(_ sender: Any?) { fatalError("live termination is not allowed here") }
}

struct Bad: Error { let stage: String }
func need(_ ok: Bool, _ stage: String) throws { if !ok { throw Bad(stage: stage) } }

/// Raw view of the store file.
struct Disk: Equatable {
  var rows = -1, gone = -1, kept = -1, flag = -1
  var targetRows: Int?
  var providerCopies: Int?
  var text: String { "rows=\(rows) gone=\(gone) kept=\(kept) flag=\(flag)" }
}
func disk(_ folder: URL, target: ItemID? = nil, checkCopy: Bool = false) throws -> Disk {
  var db: OpaquePointer?; defer { sqlite3_close(db) }
  try need(sqlite3_open_v2(folder.appendingPathComponent("orbit.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "disk-open")
  sqlite3_busy_timeout(db, 3_000)
  try need(sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK, "disk-begin")
  defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
  func n(_ sql: String) throws -> Int {
    var s: OpaquePointer?; defer { sqlite3_finalize(s) }
    try need(sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK && sqlite3_step(s) == SQLITE_ROW, "disk-read")
    return Int(sqlite3_column_int64(s, 0))
  }
  func blocks(_ t: String) throws -> Int { try n("SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST('\(t)' AS BLOB)) > 0") }
  var result = Disk(rows: try n("SELECT count(*) FROM item"), gone: try blocks("vvv"), kept: try blocks("kkk"), flag: try n("PRAGMA user_version") & 1)
  if let target {
    result.targetRows = try n("SELECT count(*) FROM item WHERE id = '\(target.rawValue)'")
  }
  if checkCopy {
    // Compare only the generated fixture in SQL. No payload leaves the store.
    let fixture = String(repeating: "m", count: 30)
    result.providerCopies = try n("""
      SELECT count(*) FROM representation r JOIN item i ON i.id = r.itemId
      WHERE r.type = '\(PasteboardTypes.plainText)' AND r.data = CAST('\(fixture)' AS BLOB)
      """)
  }
  return result
}
func execute(_ folder: URL, _ sql: String) throws {
  var db: OpaquePointer?; defer { sqlite3_close(db) }
  try need(sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK, "fault-open")
  try need(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "fault-exec")
}

final class Flag: @unchecked Sendable {
  private let lock = NSLock(); private var on = false
  func set() { lock.withLock { on = true } }
  var value: Bool { lock.withLock { on } }
}

/// Another app that promises text on the private board and takes 1.5 s to deliver it.
final class SlowSource: NSObject, NSPasteboardItemDataProvider {
  func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
    Thread.sleep(forTimeInterval: 1.5); item.setString(String(repeating: "m", count: 30), forType: type)
  }
  @MainActor static func run(_ name: String) {
    let board = NSPasteboard(name: NSPasteboard.Name(name)), item = NSPasteboardItem(), source = SlowSource()
    guard item.setDataProvider(source, forTypes: [.string]) else { _exit(1) }
    board.clearContents()
    guard board.writeObjects([item]) else { _exit(1) }
    let finished = Flag()
    DispatchQueue.global().async {
      if FileHandle.standardInput.readData(ofLength: 1) == Data([1]) { finished.set() }
    }
    print("ready"); fflush(stdout)
    let deadline = Date(timeIntervalSinceNow: 12)
    while !finished.value && Date() < deadline {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    withExtendedLifetime(source) {}
    guard finished.value else { _exit(1) }
    orbitProbeFinished()
    _exit(0)
  }

  static func requireReady(_ pipe: Pipe) throws {
    let ready = Data("ready\n".utf8)
    try need(pipe.fileHandleForReading.readData(ofLength: ready.count) == ready, "source-not-ready")
  }

  static func finish(_ source: Process, _ stop: Pipe) throws {
    try stop.fileHandleForWriting.write(contentsOf: Data([1]))
    source.waitUntilExit()
    try need(source.terminationReason == .exit && source.terminationStatus == 0, "source-finish")
  }
}

@main
@MainActor
enum DeletePathsAppProbe {
  static let noticeKey = "OrbitQuitDeletionFailure"
  static func text(_ c: Character) -> String { String(repeating: c, count: 30) }

  static func seed(_ folder: URL, _ letters: String) throws {
    let store = try ClipStore(directory: folder)
    for (i, c) in letters.enumerated() {
      let outcome = try store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(text(c)))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSinceNow: Double(i) - 100)))
      guard case .stored = outcome else { throw Bad(stage: "seed") }
    }
  }
  static func find(_ store: ClipStore, _ c: Character) throws -> ItemID? {
    let p = try store.search(text(c), in: .text); return (p.pins.map(\.id) + p.unpinned.items.map(\.id)).first
  }
  static func until(_ seconds: Double, _ stage: String, _ ok: () throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: seconds)
    while try !ok() { try need(Date() < end, stage); try await Task.sleep(for: .milliseconds(10)) }
  }

  // MARK: The launched app

  @MainActor final class Rig {
    let app: OrbitApp, sender: AskedApplication, defaults: UserDefaults, board = NSPasteboard.withUniqueName()
    var store: ClipStore!, capture: CaptureService!, drops: DropToNotchController?
    var alerts: [String] = [], alertsBeforeReply = 0, noticeAtReply: String?, noticeDuringAlert = false
    var replyTarget: ItemID?
    var checkCopy = false
    private var replyRead: Result<Disk, Error>?
    var diskAtReply: Disk {
      get throws {
        guard let replyRead else { throw Bad(stage: "no-reply-snapshot") }
        return try replyRead.get()
      }
    }
    init(_ folder: URL, _ suite: String, _ sender: AskedApplication, clearOnQuit: Bool? = nil) throws {
      self.sender = sender
      guard let defaults = UserDefaults(suiteName: suite) else { throw Bad(stage: "suite") }
      self.defaults = defaults
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-t59-probe"))
      if let clearOnQuit { settings.values.clearOnQuit = clearOnQuit }
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      var opened: ClipStore?, made: CaptureService?, madeDrops: DropToNotchController?
      let board = self.board
      e.openStore = { let s = try ClipStore(directory: $0, settings: $1); opened = s; return s }
      e.makeCapture = { store, _ in let c = CaptureService(store: store, defaults: defaults, pasteboard: board); made = c; return c }
      e.startCapture = { _ in }
      e.makeDrops = { store in
        let d = DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
          isMouseButtonDown: { false }, frontmostAppBundleID: { nil }); madeDrops = d; return d
      }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.explainUnavailable = { _ in false }
      var onAlert: (NSAlert) -> Void = { _ in }
      e.runClearAlert = { alert in onAlert(alert); return .alertFirstButtonReturn }
      app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
      onAlert = { [unowned self] alert in
        if alert.buttons.count == 2 { return } // a confirmation, answered yes
        alerts.append(alert.messageText + "|" + alert.informativeText)
        if sender.replies.isEmpty { alertsBeforeReply += 1 }
        noticeDuringAlert = defaults.string(forKey: DeletePathsAppProbe.noticeKey) != nil
      }
      sender.onReply = { [unowned self] in
        replyRead = Result { try disk(folder, target: self.replyTarget, checkCopy: self.checkCopy) }
        noticeAtReply = UserDefaults(suiteName: suite)?.string(forKey: DeletePathsAppProbe.noticeKey)
      }
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened, let made else { throw Bad(stage: "launch") }
      store = opened; capture = made; drops = madeDrops
    }
    func child<T>(_ name: String, _ type: T.Type) throws -> T {
      guard let value = Mirror(reflecting: app).children.first(where: { $0.label == name })?.value as? T else { throw Bad(stage: "member-" + name) }
      return value
    }
    /// The panel list's own context menu, as a right click builds it, then its real Delete item.
    func panelDelete(_ c: Character) throws {
      guard let id = try DeletePathsAppProbe.find(store, c) else { throw Bad(stage: "panel-target") }
      let list = try child("textList", TextListController.self)
      guard let menu = list.table.onContextMenu?(id) else { throw Bad(stage: "context-menu") }
      let index = menu.indexOfItem(withTitle: "Delete"); try need(index >= 0, "delete-item")
      menu.performActionForItem(at: index)
    }
    func commandDelete() throws {
      let bar = try child("searchBar", SearchBar.self)
      guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
        characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: UInt16(kVK_Delete)) else { throw Bad(stage: "key") }
      try need(bar.handleKeyDown(key), "chord-not-handled")
    }
    func libraryDelete(_ c: Character) async throws {
      _ = app.applicationShouldHandleReopen(sender, hasVisibleWindows: false) // the app's own way to open the Library
      guard let window = NSApp.windows.first(where: { $0.title == "Soltro" }), let root = window.contentView else { throw Bad(stage: "library-window") }
      func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
      var menu: NSMenu?
      try await DeletePathsAppProbe.until(6, "library-row") {
        for table in tables(root) {
          // Newest first: rows may include a heading, so take the first row whose right-click menu offers Delete.
          for row in 0..<table.numberOfRows where menu == nil {
            let r = table.rect(ofRow: row), point = table.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            guard let click = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0) else { continue }
            if let m = table.menu(for: click), m.indexOfItem(withTitle: "Delete") >= 0 { menu = m }
          }
        }
        return menu != nil
      }
      menu!.performActionForItem(at: menu!.indexOfItem(withTitle: "Delete"))
    }
    func choose(_ command: ClearCommand) throws {
      let i = app.statusMenu.indexOfItem(withTitle: command.menuTitle); try need(i >= 0, "menu-item"); app.statusMenu.performActionForItem(at: i)
    }
    /// A write already running on the app's one history queue, such as a large capture or a retention pass.
    func busy(_ seconds: Double) { capture.workQueue.async { Thread.sleep(forTimeInterval: seconds) } }
    func checkReply(_ expected: Disk) throws {
      let saved = try diskAtReply
      try need(saved == expected, "at-reply " + saved.text)
    }

    /// What AppKit does with the answer. Returns the decision once the process may exit.
    func quit() async throws -> String {
      let decision = app.applicationShouldTerminate(sender)
      if decision == .terminateLater {
        try await DeletePathsAppProbe.until(20, "reply-lost") { !sender.replies.isEmpty }
        try need(sender.replies == [true], "reply-count")
      }
      app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
      try need(sender.replies.count == (decision == .terminateLater ? 1 : 0), "extra-reply")
      return decision == .terminateLater ? "later" : "now"
    }
  }

  // MARK: Cases

  /// case -> stages. `quit*` stages leave by _exit right after the app allows it, as a real quit does.
  static let cases: [(String, [String])] = [
    ("panel", ["delete", "reopen"]), ("chord", ["delete", "reopen"]), ("library", ["delete", "reopen"]),
    ("burst", ["delete"]), ("busy-main", ["delete"]),
    ("flagged-launch", ["seed", "launch", "again"]), ("unflagged-launch", ["seed", "launch"]),
    ("pending-quit", ["quit", "launch"]), ("pending-clear-quit", ["quit", "launch"]), ("pending-quit-locked", ["quit", "launch"]),
    ("queued-panel-delete-quit", ["quit", "verify"]), ("queued-panel-delete-clear-quit", ["quit", "verify"]),
    ("slow-copy-delete-quit", ["quit", "verify"]), ("slow-copy-delete-wait", ["delete"]), ("idle-panel-delete-quit", ["quit", "launch"]), ("library-delete-pause-quit", ["quit", "launch"]), ("library-delete-quit", ["quit", "verify"]), ("second-delete-queued-quit", ["quit", "launch"]),
    ("launch-rewrite-quit", ["seed", "quit", "launch"]), ("launch-rewrite-delete-quit", ["seed", "quit", "verify"]),
    ("notice-final-precommit", ["quit", "launch", "again"]), ("notice-menu-precommit", ["quit", "launch", "again"]),
    ("notice-none", ["quit", "launch"]), ("ordinary-error", ["menu"]),
  ]

  static func run(_ name: String, _ stage: String, _ suite: String, _ folder: URL, _ sender: AskedApplication) async throws -> String {
    switch (name, stage) {
    case ("panel", "delete"), ("library", "delete"), ("chord", "delete"):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      if name == "chord" {
        guard let screen = NSScreen.main else { throw Bad(stage: "screen") }
        rig.app.open(.keyboard, in: NotchGeometry(screen: screen))
        let list = try rig.child("textList", TextListController.self), target = try find(rig.store, "v")
        try await until(5, "selection") { list.selectedItemID == target }
        try rig.commandDelete()
      } else if name == "panel" { try rig.panelDelete("v") } else {
        try await rig.libraryDelete("v")
        // Library delete holds for the shared undo window before committing; measure commit/settle bounds from then.
        try need(try find(rig.store, "v") == nil, "window-search-hit")
        try await Task.sleep(for: .seconds(LibraryWindow.deleteUndoWindow))
      }
      let begun = Date()
      try await until(5, "row-stays") { try disk(folder).rows == 1 }
      let commit = try disk(folder)
      try need(commit == Disk(rows: 1, gone: 1, kept: 1, flag: 1), "commit " + commit.text)
      try need(try find(rig.store, "v") == nil, "search-hit")
      if name == "chord" {
        let list = try rig.child("textList", TextListController.self), kept = try find(rig.store, "k")
        try await until(5, "panel-refresh") { list.selectedItemID == kept }
      }
      try await until(8, "batch-never-settled") { try disk(folder).flag == 0 }
      let waited = Date().timeIntervalSince(begun), settled = try disk(folder)
      try need(settled == Disk(rows: 1, gone: 0, kept: 1, flag: 0), "settled " + settled.text)
      try need(waited > 1.7 && waited < 4, "settle-time")
      try need(rig.alerts.isEmpty, "alert")
      return "commit[\(commit.text)] settled[\(settled.text)] about2s=true"
    case ("panel", "reopen"), ("chord", "reopen"), ("library", "reopen"), ("flagged-launch", "again"):
      let rig = try Rig(folder, suite, sender)
      try await Task.sleep(for: .milliseconds(300))
      let d = try disk(folder); try need(d == Disk(rows: 1, gone: 0, kept: 1, flag: 0) && rig.alerts.isEmpty, "reopen " + d.text); return d.text
    case ("burst", _):
      try seed(folder, "kvwy")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      try rig.panelDelete("v"); try await until(5, "first") { try disk(folder).rows == 3 }
      try await Task.sleep(for: .milliseconds(1_200)); try rig.panelDelete("w"); try await until(5, "second") { try disk(folder).rows == 2 }
      try await Task.sleep(for: .milliseconds(1_200)); let mid = try disk(folder) // 2.4 s after the first, 1.2 s after the second
      try need(mid.flag == 1 && mid.gone == 1, "wait-not-restarted " + mid.text)
      try rig.panelDelete("y"); try await until(5, "third") { try disk(folder).rows == 1 }
      try await until(6, "burst-settle") { try disk(folder).flag == 0 }
      let end = try disk(folder); try need(end == Disk(rows: 1, gone: 0, kept: 1, flag: 0), end.text); return "mid[\(mid.text)] end[\(end.text)]"
    case ("busy-main", _):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      rig.busy(1); let t = Date(); try rig.panelDelete("v"); let blocked = Date().timeIntervalSince(t)
      try need(blocked < 0.5, "main-blocked"); try need(try disk(folder).rows == 2, "held")
      try await until(5, "after-hold") { try disk(folder).rows == 1 }
      return "mainFree=true"
    case ("flagged-launch", "seed"):
      try seed(folder, "kv")
      let store = try ClipStore(directory: folder); try store.delete(try find(store, "v")!)
      let d = try disk(folder); try need(d == Disk(rows: 1, gone: 1, kept: 1, flag: 1), d.text); return d.text
    case ("flagged-launch", "launch"):
      try need(try disk(folder).flag == 1, "flag-lost")
      let rig = try Rig(folder, suite, sender)
      try await until(5, "launch-rewrite") { try disk(folder).flag == 0 }
      let d = try disk(folder); try need(d == Disk(rows: 1, gone: 0, kept: 1, flag: 0) && rig.alerts.isEmpty, d.text); return d.text
    case ("unflagged-launch", "seed"):
      try seed(folder, "vk") // retention removes the oldest, which must not schedule a rewrite
      let store = try ClipStore(directory: folder); try store.update { $0.historyLimit = 1 }; _ = try store.evict(now: Date())
      let d = try disk(folder); try need(d == Disk(rows: 1, gone: 1, kept: 1, flag: 0), d.text); return d.text
    case ("unflagged-launch", "launch"):
      let rig = try Rig(folder, suite, sender); try await Task.sleep(for: .seconds(3)); _ = rig
      let d = try disk(folder); try need(d == Disk(rows: 1, gone: 1, kept: 1, flag: 0), "rewrote " + d.text); return d.text

    case ("pending-quit", "quit"), ("pending-clear-quit", "quit"), ("pending-quit-locked", "quit"):
      try seed(folder, "kv")
      let clears = name == "pending-clear-quit", locked = name == "pending-quit-locked"
      let rig = try Rig(folder, suite, sender, clearOnQuit: clears)
      try rig.panelDelete("v"); try await until(5, "commit") { try disk(folder).rows == 1 }
      // Let the delete's own checkpoint and callbacks end before the fault or the question.
      try await Task.sleep(for: .milliseconds(150)); try need(try disk(folder).flag == 1, "not-pending")
      var lock: OpaquePointer?
      if locked {
        try need(sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &lock) == SQLITE_OK
          && sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK, "lock")
      }
      let answer = try await rig.quit()
      try need(answer == "later", "permission-with-batch-pending")
      let d = try rig.diskAtReply
      let want = locked ? Disk(rows: 1, gone: 1, kept: 1, flag: 1) : clears ? Disk(rows: 0, gone: 0, kept: 0, flag: 0) : Disk(rows: 1, gone: 0, kept: 1, flag: 0)
      try need(d == want, "at-reply " + d.text); try need(rig.alerts.isEmpty && rig.noticeAtReply == nil, "notice-or-alert")
      if let lock { sqlite3_exec(lock, "ROLLBACK", nil, nil, nil); sqlite3_close(lock) }
      return "answer=later atReply[\(d.text)]"
    case ("pending-quit", "launch"), ("pending-clear-quit", "launch"), ("pending-quit-locked", "launch"), ("notice-none", "launch"):
      let rig = try Rig(folder, suite, sender)
      try await until(5, "flag") { try disk(folder).flag == 0 }
      let d = try disk(folder), empty = name == "pending-clear-quit" || name == "notice-none"
      try need(d == (empty ? Disk(rows: 0, gone: 0, kept: 0, flag: 0) : Disk(rows: 1, gone: 0, kept: 1, flag: 0)), d.text)
      try need(rig.alerts.isEmpty, "alert"); return d.text

    // The user pressed Delete, then quit, while an earlier write still held the queue.
    case ("queued-panel-delete-quit", "quit"), ("queued-panel-delete-clear-quit", "quit"):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: name.contains("clear"))
      try await Task.sleep(for: .milliseconds(300))
      rig.busy(1.5); try rig.panelDelete("v"); try await Task.sleep(for: .milliseconds(300)) // a person's pause before quitting
      let answer = try await rig.quit(), d = try disk(folder)
      let expected = name.contains("clear") ? Disk(rows: 0, gone: 0, kept: 0, flag: 0) : Disk(rows: 1, gone: 0, kept: 1, flag: 0)
      try rig.checkReply(expected)
      try need(answer == "later" && d == expected, "when-allowed " + d.text)
      return "answer=\(answer) whenAllowed[\(d.text)]"
    // The queue is busy with the app's own capture of a copy whose source delivers slowly. No hold in the app.
    case ("slow-copy-delete-quit", "quit"):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false); try await Task.sleep(for: .milliseconds(300))
      let source = Process(), pipe = Pipe(); source.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      source.arguments = ["source", rig.board.name.rawValue]; source.standardOutput = pipe; source.standardError = FileHandle.nullDevice
      let stop = Pipe()
      source.standardInput = stop
      try source.run()
      defer { if source.isRunning { source.terminate(); source.waitUntilExit() } }
      try SlowSource.requireReady(pipe)
      // `submit` is where every clipboard capture enters; the poll timer is not started in a probe.
      rig.capture.submit(PolledCapture(changeCount: rig.board.changeCount, context: CaptureContext(frontmostAppBundleID: nil, now: Date())))
      try await Task.sleep(for: .milliseconds(200))
      try rig.panelDelete("v"); try await Task.sleep(for: .milliseconds(300))
      let idle = Flag(); rig.capture.workQueue.async { idle.set() }; try await Task.sleep(for: .milliseconds(20))
      try need(!idle.value, "stimulus-missing: the capture is not in flight")
      rig.checkCopy = true
      let answer = try await rig.quit(), d = try disk(folder, checkCopy: true)
      let expected = Disk(rows: 2, gone: 0, kept: 1, flag: 0, providerCopies: 1)
      try rig.checkReply(expected)
      try need(answer == "later" && d == expected, "when-allowed " + d.text)
      try SlowSource.finish(source, stop)
      print("PASS case=\(name) stage=source")
      return "captureInFlight=true answer=\(answer) whenAllowed[\(d.text)]"
    // Control: left alone, the same slow copy is stored and the delete lands.
    case ("slow-copy-delete-wait", "delete"):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      let source = Process(), pipe = Pipe(); source.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      source.arguments = ["source", rig.board.name.rawValue]; source.standardOutput = pipe; source.standardError = FileHandle.nullDevice
      let stop = Pipe()
      source.standardInput = stop
      try source.run()
      defer { if source.isRunning { source.terminate(); source.waitUntilExit() } }
      try SlowSource.requireReady(pipe)
      let began = Date()
      rig.capture.submit(PolledCapture(changeCount: rig.board.changeCount, context: CaptureContext(frontmostAppBundleID: nil, now: Date())))
      try await Task.sleep(for: .milliseconds(200)); try rig.panelDelete("v")
      try await until(6, "late-delete") { try find(rig.store, "v") == nil }
      let waited = Int(Date().timeIntervalSince(began) * 10)
      try need(try find(rig.store, "m") != nil && waited >= 12, "slow-copy-not-stored")
      try SlowSource.finish(source, stop)
      print("PASS case=\(name) stage=source")
      return "copyStored=true deleted=true afterTenths=\(waited)"
    // Controls: with nothing else on the queue the same pause is enough, and quit waits for the batch.
    case ("idle-panel-delete-quit", "quit"), ("library-delete-pause-quit", "quit"):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false); try await Task.sleep(for: .milliseconds(300))
      if name.hasPrefix("idle") { try rig.panelDelete("v") } else { try await rig.libraryDelete("v") }
      try await Task.sleep(for: .milliseconds(300))
      let answer = try await rig.quit(), d = try disk(folder)
      let expected = Disk(rows: 1, gone: 0, kept: 1, flag: 0)
      try rig.checkReply(expected)
      try need(answer == "later" && d == expected, "answer=\(answer) " + d.text); return "answer=later atReply[\(d.text)]"
    case ("idle-panel-delete-quit", "launch"), ("library-delete-pause-quit", "launch"):
      _ = try Rig(folder, suite, sender); let d = try disk(folder); try need(d.rows == 1 && d.flag == 0, d.text); return d.text
    case ("library-delete-quit", "quit"):
      try seed(folder, "kv")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      try await rig.libraryDelete("v")
      let answer = try await rig.quit(), d = try disk(folder)
      let expected = Disk(rows: 1, gone: 0, kept: 1, flag: 0)
      try rig.checkReply(expected)
      try need(answer == "later" && d == expected, "when-allowed " + d.text)
      return "answer=\(answer) whenAllowed[\(d.text)]"
    // A batch is already pending and a second delete waits behind a running write.
    case ("second-delete-queued-quit", "quit"):
      try seed(folder, "kvw")
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      try rig.panelDelete("w"); try await until(5, "commit") { try disk(folder).flag == 1 }
      rig.busy(0.8); try rig.panelDelete("v")
      let answer = try await rig.quit(), d = try disk(folder)
      let expected = Disk(rows: 1, gone: 0, kept: 1, flag: 0)
      try rig.checkReply(expected)
      try need(answer == "later" && d == expected, "answer=\(answer) " + d.text); return "answer=later atReply[\(d.text)]"
    case ("second-delete-queued-quit", "launch"):
      _ = try Rig(folder, suite, sender); let d = try disk(folder); try need(d.rows == 1 && d.flag == 0, d.text); return d.text

    // No artificial hold: the app's own launch rewrite of a larger store keeps the queue busy.
    case ("launch-rewrite-quit", "seed"), ("launch-rewrite-delete-quit", "seed"):
      try seed(folder, "wkv")
      let store = try ClipStore(directory: folder); var state: UInt64 = 59
      for i in 0..<950 {
        var words = ""; while words.utf8.count < 60_000 { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; words += String(state >> 20, radix: 20) + " " }
        _ = try store.ingest(RecordingSnapshot(changeCount: 10 + i, [(PasteboardTypes.plainText, .text(words))]), context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSinceNow: Double(i) / 10 - 60)))
      }
      try store.delete(try find(store, "w")!)
      let d = try disk(folder); try need(d.rows == 952 && d.flag == 1, d.text); return d.text
    case ("launch-rewrite-quit", "quit"), ("launch-rewrite-delete-quit", "quit"):
      let before = try disk(folder); try need(before.flag == 1, "flag")
      let target = try find(try ClipStore(directory: folder), "v")!
      let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      if name == "launch-rewrite-delete-quit" {
        rig.replyTarget = target
        let list = try rig.child("textList", TextListController.self)
        guard let menu = list.table.onContextMenu?(target) else { throw Bad(stage: "context-menu") }
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Delete")); try await Task.sleep(for: .milliseconds(300))
      }
      let t = Date(), answer = try await rig.quit()
      if name == "launch-rewrite-delete-quit" {
        let atReply = try rig.diskAtReply
        try need(answer == "later" && atReply.rows == before.rows - 1, "delete-missing-at-reply")
        try need(atReply.targetRows == 0 && atReply.flag == 0, "rewrite-delete-incomplete-at-reply")
      }
      return "answer=\(answer) afterMs=\(Int(Date().timeIntervalSince(t) * 1000))"
    case ("launch-rewrite-quit", "launch"):
      let d = try disk(folder); _ = try Rig(folder, suite, sender)
      try await until(20, "rewrite") { try disk(folder).flag == 0 }; let e = try disk(folder); try need(e.rows == 952, e.text); return "before[\(d.text)] after[\(e.text)]"
    case ("launch-rewrite-delete-quit", "verify"):
      let store = try ClipStore(directory: folder), back = try find(store, "v") != nil, d = try disk(folder)
      try need(!back, "deleted item is back after relaunch: " + d.text); return d.text
    case (_, "verify"):
      let store = try ClipStore(directory: folder), back = try find(store, "v") != nil
      let slow = name == "slow-copy-delete-quit"
      let d = try disk(folder, checkCopy: slow)
      if slow { try need(d.providerCopies == 1, "wrong-copy-on-relaunch") }
      try need(!back && d.rows == (name.contains("clear") ? 0 : name == "slow-copy-delete-quit" ? 2 : 1), "deleted item is back after relaunch: " + d.text); return d.text

    // Precommit failures: SQLite refuses the row delete, so nothing is removed.
    case ("notice-final-precommit", "quit"), ("notice-menu-precommit", "quit"), ("notice-none", "quit"):
      try seed(folder, "kv")
      let menu = name.contains("menu"), fails = name != "notice-none"
      let rig = try Rig(folder, suite, sender, clearOnQuit: !menu)
      if fails { try execute(folder, "CREATE TRIGGER t59_refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'x'); END") }
      if menu { rig.busy(0.5); try rig.choose(.deleteLastHour) }
      let answer = try await rig.quit(); try need(answer == "later", "answer")
      try need(rig.alertsBeforeReply == 0 && rig.alerts.isEmpty, "alert-before-reply")
      try need((rig.noticeAtReply != nil) == fails, "notice-at-reply")
      let d = try rig.diskAtReply; try need(d.rows == (fails ? 2 : 0), "rows " + d.text)
      if fails { try execute(folder, "DROP TRIGGER t59_refuse") }
      return "answer=later noticeAtReply=\(rig.noticeAtReply ?? "none") atReply[\(d.text)]"
    case ("notice-final-precommit", "launch"), ("notice-menu-precommit", "launch"):
      let rig = try Rig(folder, suite, sender)
      try need(rig.alerts.count == 1 && rig.noticeDuringAlert, "notice-shown-\(rig.alerts.count)")
      let body = rig.alerts[0]
      try need(body.contains(StorageFailure.other.reason) && !body.contains(folder.path) && !body.contains("vvv") && !body.contains("kkk"), "notice-text")
      try need(rig.defaults.string(forKey: noticeKey) == nil, "notice-kept"); return "shown=1 category=other cleared=true"
    case ("notice-final-precommit", "again"), ("notice-menu-precommit", "again"):
      let rig = try Rig(folder, suite, sender); try need(rig.alerts.isEmpty, "shown-twice"); return "shown=0"
    case ("ordinary-error", _): // Control: without a quit the same failure still alerts at once and leaves no notice.
      try seed(folder, "kv"); let rig = try Rig(folder, suite, sender, clearOnQuit: false)
      try execute(folder, "CREATE TRIGGER t59_refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'x'); END")
      try rig.choose(.deleteLastHour); try await until(5, "alert") { rig.alerts.count == 1 }
      try need(rig.defaults.string(forKey: noticeKey) == nil, "notice"); return "alerts=1 notice=none"
    default: throw Bad(stage: "unknown")
    }
  }

  static func main() async {
    let a = Array(CommandLine.arguments.dropFirst())
    if a.count == 2, a[0] == "source" { SlowSource.run(a[1]) }
    if a.count != 4 { parent(a.first); return }
    guard let sender = AskedApplication.shared as? AskedApplication, a[2].hasPrefix("orbit-t59-"),
      ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains("orbit-probe-offscreen") == true else { print("FAIL guard"); exit(2) }
    sender.setActivationPolicy(.prohibited); LibraryWindow.benchOffscreen = true
    do {
      let note = try await run(a[0], a[1], a[2], URL(fileURLWithPath: a[3]), sender)
      print("ok \(a[0]) \(a[1]) \(note)"); fflush(stdout); orbitProbeFinished(); _exit(0)
    } catch let e as Bad { print("FAIL \(a[0]) \(a[1]) \(e.stage)") } catch { print("FAIL \(a[0]) \(a[1]) unexpected-\(type(of: error))") }
    fflush(stdout); _exit(1)
  }
  static func parent(_ only: String?) {
    var passed = 0, failed = 0
    for (name, stages) in cases where only == nil || name == only {
      let folder = try! makeTemporaryStoreDirectory("t59-" + name), suite = "orbit-t59-" + UUID().uuidString
      var ok = true
      for stage in stages where ok {
        let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = [name, stage, suite, folder.path]; p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        try! p.run(); let out = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        print(String(decoding: out, as: UTF8.self), terminator: ""); ok = p.terminationStatus == 0
        if !ok && out.isEmpty { print("FAIL \(name) \(stage) exit-\(p.terminationStatus)") }
      }
      if ok { passed += 1 } else { failed += 1 }
      try? FileManager.default.removeItem(at: folder)
    }
    print("COMPLETE cases=\(passed + failed) passed=\(passed) failed=\(failed)")
    if failed != 0 { exit(1) }
  }
}
