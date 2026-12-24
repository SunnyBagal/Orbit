import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// A Library delete that fails brings its clip back. If the same text was copied meanwhile the two
/// become one, and collections and the queue must follow, as they do after Undo. Synthetic text, own store.
@main @MainActor
enum LibraryFailedDeleteAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func add(_ store: ClipStore, _ text: String, _ n: Int) throws -> ItemID {
    switch try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + text))]),
                            context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "seed")
    }
  }

  /// From now on the database refuses to delete this one clip.
  static func protect(_ id: ItemID, in folder: URL) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
    sqlite3_busy_timeout(db, 5_000)
    let sql = "CREATE TRIGGER refuse BEFORE DELETE ON item WHEN OLD.id = '\(id.rawValue)' BEGIN SELECT RAISE(ABORT, 'refused'); END"
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "trigger") }
  }

  static func failedDelete() async throws {
    let folder = try makeTemporaryStoreDirectory("failed-delete")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let hub = OrbitWorkspace.shared
    let first = try add(store, "twice", 1), other = try add(store, "other", 2), last = try add(store, "last", 3)
    try protect(first, in: folder)
    let suite = "orbit-failed-delete-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                 onStoreMutated: {}, onOpenSettings: {}, deleteUndoWindow: 60)
    defer { model.teardown() }
    func row(_ id: ItemID) throws -> ItemSummary {
      guard let row = try store.page(.text, limit: 10).items.first(where: { $0.id == id }) else { throw Failure(what: "row") }
      return row
    }
    let lastRow = try row(last)
    model.delete(try row(first))
    let again = try add(store, "twice", 4)
    let shelf = hub.data.shelves[0].id
    hub.update { $0.queue = [other.rawValue, again.rawValue]; $0.add(again.rawValue, to: shelf) }
    check(again != first, "control: the text copied again is a clip of its own")
    // The next delete ends the first one's time for Undo, and the database refuses it.
    model.delete(lastRow)
    func twice() throws -> [ItemID] { try store.page(.text, limit: 10).items.filter { $0.title == "synthetic twice" }.map(\.id) }
    for _ in 0..<250 where try twice() != [first] { try await Task.sleep(for: .milliseconds(20)) }
    check(try twice() == [first], "control: the refused delete leaves one clip, the first")
    try await Task.sleep(for: .milliseconds(300))
    check(hub.data.queue == [other.rawValue, first.rawValue], "the queue points to that clip, at the same place")
    check(hub.data.shelves[0].ids == [first.rawValue], "so does the collection")
    check(try store.missingClips(Set(hub.data.queue + hub.data.shelves[0].ids)).isEmpty, "nothing points to a clip that is gone")
    hub.update { $0.queue = []; $0.shelves[0].ids = [] }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await failedDelete() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
