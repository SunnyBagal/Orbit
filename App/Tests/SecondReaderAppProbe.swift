import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

/// Faults that a second reader found around late secrets, deletes and Undo, in the real app with outside
/// services replaced. Prints BAD where the app is wrong.
/// Synthetic clips, a private pasteboard, own stores and defaults.
@MainActor
final class ReplyApplication: NSApplication {
  var onReply: (() -> Void)?
  override func reply(toApplicationShouldTerminate shouldTerminate: Bool) { onReply?() }
  override func terminate(_ sender: Any?) { fatalError("No live termination") }
}

@main @MainActor
enum SecondReaderAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static let hub = OrbitWorkspace.shared
  static func pause(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

  /// Waits up to 5 s. The checks that follow say what is wrong if it doesn't come.
  static func settle(_ ok: () throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: 5)
    while try !ok(), Date() < end { try await pause(15) }
    try await pause(200)
  }

  /// Another connection to the store's file.
  static func sql(_ folder: URL, _ sql: String) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
    sqlite3_busy_timeout(db, 3_000)
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
  }
  static func refuse(_ table: String) -> String {
    "CREATE TRIGGER refuse BEFORE DELETE ON \(table) BEGIN SELECT RAISE(ABORT, 'refused'); END"
  }
  static let accept = "DROP TRIGGER IF EXISTS refuse"

  @MainActor final class Rig {
    let app: OrbitApp, folder: URL, suite: String, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    private let said: Said
    @MainActor final class Said { var alerts: [String] = [] }
    /// Titles and texts of the alerts so far.
    var alerts: [String] { said.alerts }

    /// `after`: the next start of Orbit, with that one's history and settings.
    init(_ name: String, after last: Rig? = nil) throws {
      folder = try last?.folder ?? makeTemporaryStoreDirectory("second-" + name)
      suite = last?.suite ?? "orbit-second-" + UUID().uuidString
      defaults = UserDefaults(suiteName: suite)!
      let defaults = defaults, board = board, folder = folder, said = Said()
      self.said = said
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
      settings.values.clearOnQuit = false
      settings.values.ignoredApps = ["org.example.vault"]
      settings.values.ignoredTypes = ["org.example.private"]
      var opened: ClipStore?, made: CaptureService?
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      e.openStore = { let s = try ClipStore(directory: $0, settings: $1); opened = s; return s }
      e.makeCapture = { store, _ in let c = CaptureService(store: store, defaults: defaults, pasteboard: board); made = c; return c }
      e.startCapture = { $0.start() } // on the private pasteboard
      e.makeDrops = { store in
        DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                              isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
      }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.explainUnavailable = { _ in false }
      e.runClearAlert = { said.alerts.append($0.messageText + " / " + $0.informativeText); return .alertFirstButtonReturn }
      app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened, let made else { throw Failure(what: "launch") }
      store = opened; capture = made
    }

    func child<T>(_ name: String, _ type: T.Type) throws -> T {
      guard let value = Mirror(reflecting: app).children
        .first(where: { $0.label == name || $0.label == "$__lazy_storage_$_" + name })?.value as? T else { throw Failure(what: name) }
      return value
    }
    var window: LibraryWindow { get throws { try child("libraryWindow", LibraryWindow.self) } }
    func library() throws -> LibraryViewModel {
      _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
      guard let model = try window.activeModel else { throw Failure(what: "library") }
      return model
    }

    func add(_ type: String, _ text: String = "") { board.setString(text, forType: NSPasteboard.PasteboardType(type)) }
    func addRich() { board.setData(Data(#"{\rtf1 synthetic \b rich}"#.utf8), forType: .rtf) }
    func look() async throws { capture.captureNow(); await capture.drain(); try await pause(20); await capture.drain() }
    /// A copy as the app takes it: from its pasteboard, on its queue.
    func copy(_ name: String, rich: Bool = false) async throws -> ItemID {
      board.clearContents()
      add(NSPasteboard.PasteboardType.string.rawValue, "synthetic " + name)
      if rich { addRich() }
      try await look()
      guard let id = try store.page(.text, limit: 1).items.first?.id else { throw Failure(what: "copy") }
      return id
    }
    func shown() throws -> Set<ItemID> { Set(try store.page(.text, limit: 200).items.map(\.id)) }
    /// What is really in the file, also what the store hides.
    func isStored(_ id: ItemID) throws -> Bool {
      var db: OpaquePointer?, statement: OpaquePointer?
      defer { sqlite3_finalize(statement); sqlite3_close(db) }
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK,
            sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM item WHERE id = '\(id.rawValue)'", -1, &statement, nil) == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW else { throw Failure(what: "count") }
      return sqlite3_column_int(statement, 0) > 0
    }
    func quit() async throws {
      guard let sender = NSApp as? ReplyApplication else { throw Failure(what: "application") }
      var replied = false
      sender.onReply = { replied = true }
      if app.applicationShouldTerminate(sender) == .terminateLater { try await settle { replied } } else { replied = true }
      guard replied else { throw Failure(what: "the quit never ends") }
      try end(forgets: false)
    }
    func end(forgets: Bool = true) throws {
      try? window.close() // there is none if this start never opened the Library
      capture.stop()
      board.releaseGlobally()
      guard forgets else { return }
      hub.update { $0.queue = []; for i in $0.shelves.indices { $0.shelves[i].ids = [] } }
      defaults.removePersistentDomain(forName: suite)
    }
  }

  // MARK: A mark that comes late, while Orbit saves nothing

  static func lateMarks() async throws {
    let marks: [(String, @MainActor (Rig) -> Void)] = [
      ("marked as secret", { $0.add(PasteboardTypes.concealed) }),
      ("marked with an ignored type", { $0.add("org.example.private") }),
      ("from an ignored app", { $0.add(PasteboardTypes.source, "org.example.vault") }),
    ]
    for ignoresNext in [false, true] {
      let off = ignoresNext ? "Ignore Next Copy" : "Pause"
      func turn(_ rig: Rig, _ on: Bool) throws { try rig.store.update { if ignoresNext { $0.ignoreNextCopy = on } else { $0.paused = on } } }
      for (name, mark) in marks {
        let rig = try Rig("mark"), clip = try await rig.copy("password")
        try turn(rig, true)
        mark(rig); try await rig.look()
        check(try !rig.isStored(clip), "\(off), then the copy is \(name): the clip goes")
        check(rig.store.settings.ignoreNextCopy == ignoresNext, "…and Ignore Next Copy is as it was")
        if ignoresNext {
          _ = try? await rig.copy("ignored")
          check(try rig.shown().isEmpty, "…it takes the next copy")
        }
        try rig.end()
      }
      let rig = try Rig("rest"), clip = try await rig.copy("plain")
      try turn(rig, true)
      rig.addRich(); try await rig.look()
      check(try rig.shown() == [clip] && rig.store.summary(clip).representationTypes == [PasteboardTypes.plainText],
            "control: \(off), then the rest of the copy: the clip stays as it was")
      check(rig.store.settings.ignoreNextCopy == ignoresNext, "…and Ignore Next Copy is as it was")
      try rig.end()
    }
  }

  // MARK: A secret that the store refuses to delete

  /// The secret was on show in the Library, on a shelf and in the queue when it was marked.
  static func refusedSecret() async throws {
    for section in [LibrarySection.tool(.shelves), .settings] {
      let rig = try Rig("secret"), name = section == .settings ? "Settings" : "Collections"
      let kept = try await rig.copy("kept"), secret = try await rig.copy("secret"), model = try rig.library()
      try await settle { model.items.count == 2 }
      model.selectItem(model.items.first { $0.id == secret })
      try await settle { model.selectedTextPreview != nil }
      hub.update { $0.shelves[0].ids = [kept.rawValue, secret.rawValue]; $0.queue = [secret.rawValue, kept.rawValue] }
      func previewed() -> Bool { (Mirror(reflecting: model).descendant("previewed") as? Set<String>)?.contains(secret.rawValue) != false }
      check(previewed(), "control: \(name): the secret's text was read for the preview")
      model.selectSection(section)
      try sql(rig.folder, refuse("item"))
      rig.store.removeSecret(secret)
      rig.capture.onEviction?() // as after a look that finds the mark
      try await settle { !hub.data.queue.contains(secret.rawValue) && !previewed() }
      check(try rig.isStored(secret) && rig.store.hasUnfinishedRemovals, "control: \(name): the store refuses the delete")
      check(hub.data.queue == [kept.rawValue] && hub.data.shelves[0].ids == [kept.rawValue], "\(name): the shelf and the queue forget the secret, and only that")
      check(!previewed(), "\(name): its text leaves the preview's memory")
      model.selectSection(.library)
      check(!model.containsItem(secret) && model.selectedID != secret && model.selectedTextPreview?.contains("secret") != true,
            "back from \(name): its row and preview aren't there at once")
      try await settle { model.containsItem(kept) }
      check(model.items.map(\.id) == [kept], "back from \(name): nor afterwards, and the other clip is", "\(model.items.count) rows")
      try sql(rig.folder, accept)
      try rig.end()
    }
  }

  // MARK: A half that has just joined an older clip

  /// The person deletes the half where it is still on show, after it joined the older clip.
  static func joinedHalf() async throws {
    enum Way: String, CaseIterable { case undo = "in the Library, then Undo", library = "in the Library, no Undo", panel = "in a panel" }
    for way in Way.allCases {
      let rig = try Rig("half"), older = try await rig.copy("same", rich: true), kept = try await rig.copy("kept")
      let model = try rig.library(), half = try await rig.copy("same")
      check(half != older && half != kept, "control: \(way.rawValue): the half is a clip of its own")
      let row = try rig.store.summary(half)
      let menu = try rig.child("textList", TextListController.self).table.onContextMenu?(half)
      rig.addRich(); try await rig.look()
      check(try rig.shown() == [older, kept] && rig.store.current(half) == older, "control: \(way.rawValue): then it joins the older clip")
      if way == .panel {
        guard let menu, menu.indexOfItem(withTitle: "Delete") >= 0 else { throw Failure(what: "menu") }
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Delete"))
        try await settle { try !rig.isStored(older) }
      } else {
        model.delete(row)
        check(try rig.shown() == [kept], "deleted \(way.rawValue): the clip is hidden")
        if way == .undo {
          check(model.canUndoDelete && model.undoPendingDelete(), "deleted \(way.rawValue): Undo works")
          try await settle { model.containsItem(older) }
          check(try rig.shown() == [older, kept] && model.containsItem(older), "deleted \(way.rawValue): the clip is back")
        } else {
          try await pause(Int(LibraryWindow.deleteUndoWindow * 1_000))
          try await settle { try !rig.isStored(older) }
        }
      }
      if way != .undo { check(try !rig.isStored(older) && rig.shown() == [kept] && !model.containsItem(older), "deleted \(way.rawValue): the clip is gone for good, and only that") }
      try rig.end()
    }
  }

  // MARK: Undo failed, and Orbit quit

  static func failedUndoAndQuit() async throws {
    for (count, works) in [(1, false), (2, false), (1, true)] {
      let name = "\(count) deleted, " + (works ? "the store works again at the quit" : "the store refuses Undo to the end")
      let rig = try Rig("quit"), kept = try await rig.copy("kept")
      var wanted: [ItemID] = []
      for n in 1...count { wanted.append(try await rig.copy("wanted \(n)")) }
      let model = try rig.library()
      try await settle { model.items.count == count + 1 }
      model.delete(try wanted.map(rig.store.summary))
      try sql(rig.folder, refuse("pending_delete"))
      check(!model.undoPendingDelete(), "control: \(name): Undo is refused")
      if works { try sql(rig.folder, accept) }
      try await rig.quit()
      check(rig.alerts.isEmpty, "\(name): the quit asks nothing")
      let next = try Rig("quit", after: rig), said = next.alerts.joined(separator: " // ")
      check(try next.shown() == (works ? Set(wanted + [kept]) : [kept]), "control: \(name): after the next start the deleted clips are \(works ? "back" : "gone")")
      if works {
        check(next.alerts.isEmpty, "\(name): the next start says nothing", said)
      } else {
        check(next.alerts.count == 1 && said.contains("undo") && said.contains(count == 1 ? "The clip is" : "The 2 clips are"),
              "\(name): the next start says that Undo didn't work and what is gone", said)
        check(!said.contains("clearing") && !said.contains("may remain"), "\(name): …and nothing about a clear")
        check(!said.contains("wanted") && !wanted.contains { said.contains($0.rawValue) }, "\(name): …and nothing of the clip")
      }
      try await next.quit()
      let last = try Rig("quit", after: next)
      check(last.alerts.isEmpty, "\(name): the start after that says nothing")
      try last.end()
    }
  }

  // MARK: Back to Clipboard while the store is busy

  /// Keeps the store at one write for `time`: another connection has the lock, and a pin waits for it.
  static func keepBusy(_ rig: Rig, _ id: ItemID, for time: TimeInterval) async throws {
    let path = rig.folder.appendingPathComponent("orbit.sqlite").path, store = rig.store
    let isLocked = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
      Thread.detachNewThread {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let ok = sqlite3_open(path, &db) == SQLITE_OK && sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK
        done.resume(returning: ok)
        Thread.sleep(forTimeInterval: time)
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
      }
    }
    guard isLocked else { throw Failure(what: "lock") }
    Thread.detachNewThread { try? store.pin(id) }
    try await pause(50)
  }

  static func busyStore() async throws {
    let rig = try Rig("busy")
    var clips: [ItemID] = []
    for n in 1...6 { clips.append(try await rig.copy("row \(n)")) }
    let model = try rig.library()
    try await settle { model.items.count == 6 }
    func draw() throws { let view = try rig.window.activeWindow?.contentView; view?.layoutSubtreeIfNeeded(); view?.displayIfNeeded() }
    for (section, name) in [(LibrarySection.tool(.shelves), "Collections"), (.settings, "Settings"), (.tool(.agents), "Agents")] {
      for busy in [false, true] {
        let dropped = clips.removeLast(), what = "back from \(name), \(busy ? "the store is busy" : "control: it isn't")"
        model.selectSection(section)
        try await pause(200)
        try rig.store.delete(dropped) // as the history limit does: the app then only asks for a refresh
        if busy { try await keepBusy(rig, clips[0], for: 1.2) }
        try rig.window.refreshIfOpen()
        let start = ContinuousClock.now
        model.selectSection(.library)
        try draw()
        let took = ContinuousClock.now - start
        if busy { check(took < .milliseconds(300), "\(what): the main thread doesn't wait for it", "\(took)") }
        else { check(!model.items.isEmpty, "\(what): the rows are there at once") }
        var seen = model.containsItem(dropped)
        let end = ContinuousClock.now + .milliseconds(busy ? 1_800 : 500)
        while ContinuousClock.now < end { try await pause(10); seen = seen || model.containsItem(dropped) }
        check(!seen, "\(what): the row that is gone never shows")
        try await settle { Set(model.items.map(\.id)) == Set(clips) }
        check(Set(model.items.map(\.id)) == Set(clips) && model.selectedID != nil, "\(what): then the others are there, and one is chosen", "\(model.items.count) of \(clips.count)")
      }
      if clips.count < 3 { for n in 7...10 { clips.append(try await rig.copy("row \(n)")) }; try await settle { model.items.count == clips.count } }
    }
    try rig.end()
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = ReplyApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("Late marks", lateMarks),
      ("Refused secret", refusedSecret),
      ("Joined half", joinedHalf),
      ("Failed Undo and quit", failedUndoAndQuit),
      ("Busy store", busyStore),
    ]
    var finished = false
    Task { @MainActor in
      for (name, run) in cases {
        print("== \(name)")
        do { try await run() } catch { check(false, "case \(name) stopped", "\(error)") }
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
