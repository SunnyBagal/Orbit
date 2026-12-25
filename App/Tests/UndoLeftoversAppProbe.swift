import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

/// What was left around Undo in the Library, in the real app with outside services replaced: a panel's
/// delete that waits while the Library deletes another clip, a crash after an Undo that failed, and a
/// delete of a new copy of a clip whose Undo failed. Prints BAD where the app is wrong.
/// Synthetic clips, a private pasteboard, own stores and defaults.
@main @MainActor
enum UndoLeftoversAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static let hub = OrbitWorkspace.shared

  /// Waits up to 5 s. The checks that follow say what is wrong if it doesn't come.
  static func settle(_ ok: () throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: 5)
    while try !ok(), Date() < end { try await Task.sleep(for: .milliseconds(15)) }
    try await Task.sleep(for: .milliseconds(200))
  }

  static func sql(_ folder: URL, _ sql: String) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
    sqlite3_busy_timeout(db, 3_000)
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
  }

  @MainActor final class Rig {
    let app: OrbitApp, folder: URL, suite = "orbit-leftovers-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService

    init(_ name: String) throws {
      folder = try makeTemporaryStoreDirectory("leftovers-" + name)
      defaults = UserDefaults(suiteName: suite)!
      let defaults = defaults, board = board, folder = folder
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
      settings.values.clearOnQuit = false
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
      e.explainUnavailable = { _ in false }; e.runClearAlert = { _ in .alertFirstButtonReturn }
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
    func library() throws -> LibraryViewModel {
      _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
      guard let model = try child("libraryWindow", LibraryWindow.self).activeModel else { throw Failure(what: "library") }
      return model
    }
    var pendingDeletes: PendingUserDeletes { get throws { try child("userDeletes", PendingUserDeletes.self) } }

    /// A copy as the app takes it: from its pasteboard, on its queue.
    func copy(_ name: String) async throws -> ItemID {
      board.clearContents()
      guard board.setString("synthetic " + name, forType: .string) else { throw Failure(what: "board") }
      capture.captureNow()
      await capture.drain()
      try await Task.sleep(for: .milliseconds(100))
      guard let id = try store.page(.text, limit: 1).items.first?.id else { throw Failure(what: "copy") }
      return id
    }
    /// The panel list's own context menu, then its Delete item.
    func panelDelete(_ id: ItemID) throws {
      guard let menu = try child("textList", TextListController.self).table.onContextMenu?(id) else { throw Failure(what: "menu") }
      let index = menu.indexOfItem(withTitle: "Delete")
      guard index >= 0 else { throw Failure(what: "menu item") }
      menu.performActionForItem(at: index)
    }
    func shown() throws -> Set<ItemID> { Set(try store.page(.text, limit: 20).items.map(\.id)) }
    func isStored(_ id: ItemID) throws -> Bool { try store.missingClips([id.rawValue]).isEmpty }
    /// What the next start finds after a crash now: a copy of the folder, opened by another store.
    func afterCrash() throws -> Set<ItemID> {
      let copy = try makeTemporaryStoreDirectory("leftovers-crash").appendingPathComponent("store")
      try FileManager.default.copyItem(at: folder, to: copy)
      return Set(try ClipStore(directory: copy).page(.text, limit: 20).items.map(\.id))
    }
    func end() throws {
      try child("libraryWindow", LibraryWindow.self).close()
      hub.update { $0.shelves[0].ids = [] }
      capture.stop()
      board.releaseGlobally()
      defaults.removePersistentDomain(forName: suite)
    }
  }

  static let refuse = "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END"
  /// A delete that works can have dropped the table, and the trigger with it.
  static let accept = "DROP TRIGGER IF EXISTS refuse"

  /// The panel's delete waits behind another write while the person deletes a clip in the Library.
  static func waiting(undoes: Bool) async throws {
    let rig = try Rig("waiting"), name = undoes ? "a panel's delete waits, then Undo" : "a panel's delete waits, no Undo"
    let kept = try await rig.copy("kept"), clip = try await rig.copy("library"), other = try await rig.copy("panel")
    let model = try rig.library()
    try await settle { model.items.count == 3 }
    rig.capture.workQueue.async { Thread.sleep(forTimeInterval: 0.8) }
    try rig.panelDelete(other)
    model.delete(try rig.store.summary(clip))
    check(try rig.isStored(other) && model.canUndoDelete, "control: \(name): the panel's delete still waits")
    try await settle { try !rig.isStored(other) }
    check(try !rig.isStored(other), "control: \(name): then it is done")
    check(try rig.shown() == [kept], "\(name): the Library's clip stays hidden")
    check(try rig.afterCrash() == [kept], "\(name): a crash now deletes it, as asked")
    if undoes {
      check(model.canUndoDelete && model.undoPendingDelete(), "\(name): Undo says that it worked")
      try await settle { try rig.shown() == [kept, clip] }
      check(try rig.shown() == [kept, clip] && rig.afterCrash() == [kept, clip], "\(name): the clip is back, also after a restart")
    } else {
      try await settle { try !rig.isStored(clip) }
      if try rig.isStored(clip) { try await settle { try !rig.isStored(clip) } }
      check(try !rig.isStored(clip) && rig.pendingDeletes.isEmpty, "\(name): after its time it is gone")
    }
    try rig.end()
  }

  /// Undo is refused once, the store works again, the person copies something, and Orbit crashes.
  static func crash() async throws {
    let rig = try Rig("crash"), wanted = try await rig.copy("wanted")
    let model = try rig.library()
    try await settle { model.items.count == 1 }
    model.delete(try rig.store.summary(wanted))
    try sql(rig.folder, refuse)
    check(!model.undoPendingDelete() && model.statusBanner?.isError == true, "control: Undo is refused")
    let first = try await rig.copy("first")
    check(try rig.shown() == [first] && model.canUndoDelete, "while the store refuses, a copy is saved and Undo can be tried again")
    try sql(rig.folder, accept)
    let second = try await rig.copy("second")
    try await settle { model.containsItem(wanted) }
    check(try rig.shown() == [wanted, first, second], "the next copy brings the clip back")
    check(try rig.afterCrash() == [wanted, first, second], "a crash doesn't lose it")
    check(model.containsItem(wanted) && !model.canUndoDelete && model.statusBanner == nil, "the open Library shows it, and the note is gone")
    check(try rig.pendingDeletes.isEmpty, "a quit has nothing to wait for")
    try rig.end()
  }

  /// Undo of a clip on a shelf fails, the same text is copied again, and the person deletes that copy.
  static func newestWish(inPanel: Bool, works: Bool) async throws {
    let rig = try Rig("newest"), name = (inPanel ? "deleted in a panel" : "deleted in the Library") + (works ? ", the store works again" : ", Undo is still refused")
    let kept = try await rig.copy("kept"), wanted = try await rig.copy("same")
    hub.update { $0.shelves[0].ids = [wanted.rawValue] }
    let model = try rig.library()
    try await settle { model.items.count == 2 }
    model.delete(try rig.store.summary(wanted))
    try sql(rig.folder, refuse)
    check(!model.undoPendingDelete(), "control: \(name): Undo is refused")
    let again = try await rig.copy("same")
    check(again != wanted, "control: \(name): the same text is a new clip")
    try await settle { model.containsItem(again) }
    let copy = try rig.store.summary(again)
    if works { try sql(rig.folder, accept) }
    if inPanel { try rig.panelDelete(again) } else { model.delete(copy) }
    try await settle { try rig.shown() == [kept] }
    check(try rig.shown() == [kept], "\(name): the text is gone from the history")
    check(!model.containsItem(wanted) && !model.containsItem(again), "\(name): and from the open Library")
    // Before the Library's delete is done: one that the store refuses then stays hidden, and the next start deletes it.
    if !works { try sql(rig.folder, accept) }
    if !inPanel { try await Task.sleep(for: .seconds(LibraryWindow.deleteUndoWindow)) }
    try await settle { try !rig.isStored(wanted) && !rig.isStored(again) && hub.data.shelves[0].ids.isEmpty }
    check(try !rig.isStored(wanted) && !rig.isStored(again), "\(name): and from the disk")
    check(hub.data.shelves[0].ids.isEmpty, "\(name): and from its shelf")
    check(try !model.canUndoDelete && rig.pendingDeletes.isEmpty && rig.afterCrash() == [kept], "\(name): nothing is left open, also after a restart")
    try rig.end()
  }

  /// The Library's delete of the new copy has its own Undo, which makes one clip of both.
  static func undoOfTheCopy() async throws {
    let rig = try Rig("copy-undo"), wanted = try await rig.copy("same"), model = try rig.library()
    try await settle { model.items.count == 1 }
    model.delete(try rig.store.summary(wanted))
    try sql(rig.folder, refuse)
    _ = model.undoPendingDelete()
    let again = try await rig.copy("same")
    let copy = try rig.store.summary(again)
    try sql(rig.folder, accept)
    model.delete(copy)
    try await settle { try rig.shown().isEmpty }
    check(try rig.shown().isEmpty && model.canUndoDelete && model.statusBanner?.isError == false, "a deleted copy can be brought back")
    check(model.undoPendingDelete(), "its Undo works")
    try await settle { model.items.count == 1 }
    check(try rig.shown() == [wanted] && rig.store.summary(wanted).numberOfCopies == 2 && model.containsItem(wanted), "it is one clip with both copies")
    try rig.end()
  }

  /// The person deletes a new clip in the Library before its app has written the whole copy.
  static func deletedHalf(undoes: Bool) async throws {
    let rig = try Rig("half"), kept = try await rig.copy("kept"), model = try rig.library()
    let name = undoes ? "a half is deleted, then Undo" : "a half is deleted, no Undo"
    // At once: 100 ms after the first look the app has its last one, and what is written later isn't read.
    rig.board.clearContents()
    guard rig.board.setString("synthetic half", forType: .string) else { throw Failure(what: "board") }
    rig.capture.captureNow(); await rig.capture.drain()
    guard let half = try rig.store.page(.text, limit: 1).items.first?.id, half != kept else { throw Failure(what: "half") }
    model.delete(try rig.store.summary(half))
    rig.board.setData(Data(#"{\rtf1 synthetic \b half}"#.utf8), forType: .rtf)
    rig.capture.captureNow(); await rig.capture.drain()
    try await Task.sleep(for: .milliseconds(100)); await rig.capture.drain()
    check(try rig.shown() == [kept] && model.canUndoDelete, "\(name): the clip stays hidden while its app writes on")
    if undoes {
      check(model.undoPendingDelete(), "control: \(name): Undo works")
      try await settle { try rig.shown() == [kept, half] }
      check(try rig.shown() == [kept, half], "\(name): it is the same clip")
      check(try rig.store.summary(half).representationTypes.contains(PasteboardTypes.rtf), "\(name): and it holds the whole copy")
    } else {
      check(try rig.afterCrash() == [kept], "\(name): a crash now leaves nothing of it")
      try await Task.sleep(for: .seconds(LibraryWindow.deleteUndoWindow))
      try await settle { try !rig.isStored(half) }
      check(try !rig.isStored(half) && rig.shown() == [kept], "\(name): after its time it is gone")
    }
    try rig.end()
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("Waiting", { for undoes in [true, false] { try await waiting(undoes: undoes) } }),
      ("Crash", { try await crash() }),
      ("Newest wish", { for inPanel in [true, false] { for works in [true, false] { try await newestWish(inPanel: inPanel, works: works) } } }),
      ("Undo of the copy", { try await undoOfTheCopy() }),
      ("Half", { for undoes in [true, false] { try await deletedHalf(undoes: undoes) } }),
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
