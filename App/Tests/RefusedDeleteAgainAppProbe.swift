import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// The store refuses a Library delete at the moment its time for Undo ends, and refuses to undo it too.
/// The clip stays hidden, and Orbit's own polls delete it once the store works again. An Undo that is
/// still possible, and a clip whose Undo failed, are left alone. Each case has a control.
/// Synthetic text, a private pasteboard, own stores and defaults. Nothing is shown.
@main @MainActor
enum RefusedDeleteAgainAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  /// The polls run 0.5 s apart, or 2 s when nobody is at the Mac, and the pauses between tries grow.
  static func settle(_ seconds: Double = 12, _ ok: () -> Bool) async {
    let end = Date(timeIntervalSinceNow: seconds)
    while !ok(), Date() < end { await pause(20) }
    await pause(200)
  }

  @MainActor final class Rig {
    let suite = "orbit-refused-again-" + UUID().uuidString, defaults: UserDefaults, folder: URL
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, deletes = PendingUserDeletes()
    private var copies = 0, models: [LibraryViewModel] = []
    /// Clips that were gone from the store when the app was told of their delete.
    private(set) var told = Set<ItemID>()
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("refused-again")
      store = try ClipStore(directory: folder)
      capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func add(_ text: String) throws -> ItemID {
      copies += 1
      let snapshot = RecordingSnapshot(changeCount: copies, [(PasteboardTypes.plainText, .text("synthetic " + text))])
      let now = Date(timeIntervalSinceNow: Double(copies) - 100)
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: nil, now: now))
      else { throw Failure(what: "seed") }
      return id
    }
    func library(undo seconds: Double) -> LibraryViewModel {
      let model = LibraryViewModel(
        store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {},
        userDeletes: deletes, onDeleted: { [weak self] in if let self, !isStored($0) { told.insert($0) } }, deleteUndoWindow: seconds)
      models.append(model)
      return model
    }
    /// Another connection, as the store's own would go through its lock.
    func sql(_ sql: String) throws {
      var db: OpaquePointer?
      defer { sqlite3_close(db) }
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
      sqlite3_busy_timeout(db, 5_000)
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
    }
    /// Both the delete and its Undo take the clip off this list, so both are refused.
    func refuse() throws { try sql("CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    func accept() throws { try sql("DROP TRIGGER IF EXISTS refuse") }
    /// In the file, also if it is hidden.
    func isStored(_ id: ItemID) -> Bool { (try? store.missingClips([id.rawValue]))?.isEmpty != false }
    var shown: Set<ItemID> { Set((try? store.page(.text, limit: 20).items.map(\.id)) ?? []) }
    func end() {
      models.forEach { $0.teardown() }
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
  }

  static func time(refuses: Bool, closes: Bool = false) async throws {
    let rig = try Rig(), id = try rig.add("deleted"), kept = try rig.add("kept")
    let name = (refuses ? "refused" : "control: not refused") + (closes ? ", the Library closes" : ", the time for Undo ends")
    let model = rig.library(undo: closes ? 60 : 0.5)
    model.delete(try rig.store.summary(id))
    if refuses { try rig.refuse() }
    if closes { model.teardown() }
    await settle(3) { rig.deletes.isEmpty }
    if refuses {
      check(rig.isStored(id) && rig.shown == [kept], "control: \(name): the clip is hidden, and its text is still on disk")
      if !closes {
        check(model.statusBanner?.isError == true && model.statusBanner?.message.contains("Try again") == false,
              "\(name): the note doesn't ask the person to try again with a clip that isn't there")
      }
      await pause(2_500)
      check(rig.isStored(id) && rig.shown == [kept] && !rig.told.contains(id), "\(name): the same while the store goes on refusing")
      try rig.accept()
    }
    await settle { !rig.isStored(id) && rig.told.contains(id) }
    check(!rig.isStored(id) && rig.shown == [kept], "\(name): the text is gone from the disk by itself")
    check(rig.told.contains(id), "\(name): the app is told, so shelves and the queue let go of it")
    check(!rig.store.hasUnfinishedRemovals && !rig.store.hasPendingDeletes, "\(name): nothing is left to do")
    rig.end()
  }

  /// A newer delete can still be undone while the refused one is tried again.
  static func undoStays() async throws {
    let rig = try Rig(), first = try rig.add("first"), second = try rig.add("second"), name = "another delete waits for Undo"
    let quick = rig.library(undo: 0.5), slow = rig.library(undo: 60)
    quick.delete(try rig.store.summary(first))
    try rig.refuse()
    await settle(3) { rig.deletes.isEmpty }
    slow.delete(try rig.store.summary(second))
    try rig.accept()
    await settle { !rig.isStored(first) }
    check(!rig.isStored(first), "\(name): the refused one goes")
    check(rig.isStored(second) && slow.canUndoDelete, "\(name): the newer one isn't deleted before its time")
    check(slow.undoPendingDelete() && rig.shown == [second], "\(name): Undo brings it back")
    rig.end()
  }

  /// The Undo of one clip failed, and then the delete of another one was refused.
  static func wanted() async throws {
    let rig = try Rig(), wanted = try rig.add("wanted"), other = try rig.add("other"), name = "a clip whose Undo failed"
    let first = rig.library(undo: 60), second = rig.library(undo: 0.5)
    first.delete(try rig.store.summary(wanted))
    try rig.refuse()
    check(!first.undoPendingDelete(), "control: \(name): Undo is refused")
    second.delete(try rig.store.summary(other))
    await pause(1_200)
    check(rig.isStored(other) && rig.shown.isEmpty, "control: \(name): the other delete is refused too")
    try rig.accept()
    await settle { !rig.isStored(other) }
    check(!rig.isStored(other), "\(name): the other clip goes")
    check(rig.isStored(wanted) && first.canUndoDelete, "\(name): the wanted one stays, and Undo can still be tried")
    check(first.undoPendingDelete() && rig.shown == [wanted], "\(name): Undo brings it back")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await time(refuses: false)
      try await time(refuses: true)
      try await time(refuses: true, closes: true)
      try await undoStays()
      try await wanted()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
