import AppKit
@testable import ClipCore
import ClipCoreTestSupport
import GRDB

/// On a full disk a Library delete of many clips goes in parts, and can be cut short. The app is told of
/// each clip once, when it is really gone, so that shelves and the queue let go of it and nothing else
/// moves. The rest goes on Orbit's own polls, or comes back if Undo works. SQLite's refusals are made up.
/// This disk has room, so the probe borrows the reserve's room, and the delete goes in parts at once. On a
/// full disk one try to delete them all is refused before that, and the store sees that the disk is full:
/// ClipCore's FullDiskTests and RemovalInPartsTests look at those two steps on a small disk.
/// Synthetic text, a private pasteboard, own stores and defaults. Nothing is shown.
@main @MainActor
enum ToldOnceAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func settle(_ seconds: Double = 12, _ ok: () -> Bool) async {
    let end = Date(timeIntervalSinceNow: seconds)
    while !ok(), Date() < end { await pause(20) }
    await pause(300)
  }

  /// Refuses the writes it is asked to, by their number, as a full disk does.
  final class Disk: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0, isFull: (Int) -> Bool = { _ in false }, changed = false
    func fill(_ isFull: @escaping (Int) -> Bool) { lock.withLock { (number, self.isFull) = (0, isFull) } }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    func databaseWillCommit() throws {
      guard changed else { return }
      if lock.withLock({ number += 1; return isFull(number) }) { throw DatabaseError(resultCode: .SQLITE_FULL) }
    }
    func databaseDidCommit(_ db: GRDB.Database) { changed = false }
    func databaseDidRollback(_ db: GRDB.Database) { changed = false }
  }

  @MainActor final class Rig {
    static let hub = OrbitWorkspace.shared
    let suite = "orbit-told-once-" + UUID().uuidString, defaults: UserDefaults, folder: URL, disk = Disk()
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, deletes = PendingUserDeletes()
    private(set) var model: LibraryViewModel!
    let ids: [ItemID], kept: ItemID
    /// How often the app was told of each clip since the time for Undo ended.
    var told: [ItemID: Int] = [:]
    /// While it is lent, removals go in parts, as they do once a full disk refused them.
    var room: DiskReserve.Loan?
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("told-once")
      let store = try ClipStore(directory: folder)
      func add(_ n: Int) throws -> ItemID {
        // Longer than what stays inside the database, so each clip has a file.
        let text = "synthetic \(n) " + String(repeating: "made up ", count: 700)
        guard case .stored(let id) = try store.ingest(
          RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text(text))]),
          context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSinceNow: Double(n) - 1_000)))
        else { throw Failure(what: "seed") }
        return id
      }
      ids = try (1...120).map(add)
      kept = try add(121)
      self.store = store
      store.db.add(transactionObserver: disk, extent: .databaseLifetime)
      capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
      let places = (ids + [kept]).map(\.rawValue)
      Self.hub.update { $0.shelves[0].ids = places; $0.queue = places }
      model = LibraryViewModel(
        store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {},
        userDeletes: deletes, onDeleted: { [weak self] in self?.didDelete($0) }, deleteUndoWindow: 1)
      capture.start()
    }
    /// As OrbitApp.didDeleteItem lets shelves and the queue go of a clip.
    private func didDelete(_ id: ItemID) {
      told[id, default: 0] += 1
      if let gone = try? store.missingClips([id.rawValue]), !gone.isEmpty { Self.hub.forget(gone) }
    }
    var gone: Set<ItemID> { Set(((try? store.missingClips(Set(ids.map(\.rawValue)))) ?? []).map { ItemID($0) }) }
    var shown: Set<ItemID> { Set((try? store.page(.text, limit: 200).items.map(\.id)) ?? []) }
    var files: Int { ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).filter { ($0 as NSString).lastPathComponent.count == 64 }.count }
    /// Shelves and the queue hold what is still stored, at its place.
    var placesFit: Bool {
      let gone = gone, want = (ids + [kept]).filter { !gone.contains($0) }.map(\.rawValue)
      return Self.hub.data.shelves[0].ids == want && Self.hub.data.queue == want
    }
    var toldFits: Bool { Set(told.keys) == gone && told.values.allSatisfy { $0 == 1 } }
    var seen: String { "\(gone.count) gone, \(told.count) told, at most \(told.values.max() ?? 0) times" }
    /// Deletes them all; `isFull` says which of the writes from the end of the time for Undo on are refused.
    func deleteAll(_ isFull: @escaping (Int) -> Bool) async throws {
      model.delete(try ids.map { try store.summary($0) })
      told = [:]
      disk.fill(isFull)
      await ToldOnceAppProbe.settle { deletes.isEmpty }
    }
    func end() {
      model.teardown(); capture.stop(); board.releaseGlobally()
      Self.hub.update { $0.shelves[0].ids = []; $0.queue = [] }
      defaults.removePersistentDomain(forName: suite)
    }
  }

  static func withRoom() async throws {
    let rig = try Rig(), name = "control: there is room"
    try await rig.deleteAll { _ in false }
    await settle { rig.gone.count == 120 }
    check(rig.gone.count == 120 && rig.toldFits && rig.placesFit, name, rig.seen)
    rig.end()
  }

  /// `restarts`: Orbit is killed after the first part.
  static func undoRefused(restarts: Bool = false) async throws {
    let rig = try Rig(), name = restarts ? "killed after a part" : "Undo is refused"
    // A part works, and then nothing does.
    rig.room = rig.store.reserve.borrow()
    try await rig.deleteAll { $0 != 1 }
    check(rig.gone.count == 50 && rig.shown == [rig.kept], "control: \(name): 50 are gone, and none shows", rig.seen)
    if restarts {
      let copy = try makeTemporaryStoreDirectory("told-once-killed").appendingPathComponent("store")
      try FileManager.default.copyItem(at: rig.folder, to: copy)
      let next = try ClipStore(directory: copy)
      check(try next.page(.text, limit: 200).items.map(\.id) == [rig.kept], "\(name): the next start shows none of them")
      // As OrbitApp does when it has opened the history.
      Rig.hub.reconcile(next)
      await settle(3) { Rig.hub.data.queue.count == 1 }
      check(Rig.hub.data.shelves[0].ids == [rig.kept.rawValue] && Rig.hub.data.queue == [rig.kept.rawValue],
            "\(name): and no shelf or queue names one")
      rig.end()
      return
    }
    check(rig.toldFits, "\(name): the app is told of those 50, once", rig.seen)
    check(rig.placesFit, "\(name): shelves and the queue let go of them only")
    rig.disk.fill { $0 != 1 }
    await settle { rig.gone.count == 100 }
    check(rig.gone.count == 100 && rig.shown == [rig.kept], "control: \(name): the next try is cut short too", rig.seen)
    check(rig.toldFits, "\(name): the app is told of the next 50 now, and not again of the first", rig.seen)
    check(rig.placesFit, "\(name): shelves and the queue let go of them too")
    rig.room = nil
    rig.disk.fill { _ in false }
    await settle(20) { rig.gone.count == 120 && !rig.store.hasUnfinishedRemovals }
    check(rig.gone.count == 120 && rig.shown == [rig.kept] && rig.files == 1, "\(name): with room all go, with their files", "\(rig.files) files")
    check(rig.toldFits && rig.placesFit, "\(name): each was told once", rig.seen)
    rig.end()
  }

  static func undoWorks() async throws {
    let rig = try Rig(), name = "Undo works"
    // The second part is refused, and Undo is not.
    rig.room = rig.store.reserve.borrow()
    try await rig.deleteAll { $0 == 2 }
    check(rig.gone.count == 50 && rig.shown.count == 71 && !rig.store.hasUnfinishedRemovals,
          "control: \(name): 50 are gone and the others are back", rig.seen)
    check(rig.toldFits, "\(name): the app is told of those 50, once", rig.seen)
    check(rig.placesFit, "\(name): they leave shelves and the queue, and the others keep their places")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await withRoom()
      try await undoRefused()
      try await undoWorks()
      try await undoRefused(restarts: true)
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
