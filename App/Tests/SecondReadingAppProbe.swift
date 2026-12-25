import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// Four small faults that the second reading of the 25 December build found.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum SecondReadingAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static let hub = OrbitWorkspace.shared
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func clean() { hub.update { $0.queue = []; $0.shelves[0].ids = [] } }

  @MainActor final class Rig {
    let suite = "orbit-reading-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("reading"))
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func rich(_ text: String) { board.setData(Data("<b>synthetic \(text)</b>".utf8), forType: .html) }
    func plain(_ text: String) { board.setString("synthetic " + text, forType: .string) }
    func look() async { capture.captureNow(); await capture.drain(); await pause(20); await capture.drain() }
    var clips: [ItemSummary] { (try? store.page(.text, limit: 50).items) ?? [] }
    func library() -> LibraryViewModel {
      LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite); clean() }
  }

  // MARK: A drop that ends after the screens changed

  static func lateDrop(cancels: Bool) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("reading-drop"))
    let drops = DropToNotchController(
      store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false },
      frontmostAppBundleID: { nil }, ingest: { ingestor, snapshot, context in
        Thread.sleep(forTimeInterval: 0.2) // a large picture
        return try ingestor.ingest(snapshot, context: context)
      })
    var told: [String] = []
    drops.onShelfDrop = { id, _ in told.append("shelf " + id.rawValue) }
    drops.onSaved = { id, _ in told.append("lists " + id.rawValue) }
    defer { drops.stop() }
    let snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic drop"))])
    check(drops.handleShelfDrop(snapshot: snapshot, target: hub.data.shelves[0]), "control: the drop is taken")
    await pause(50)
    if cancels { drops.cancel() } // as OrbitApp does when the screens change
    await pause(500)
    let id = try store.page(.text, limit: 5).items.first?.id.rawValue ?? "none"
    check(told == ["shelf " + id, "lists " + id],
          cancels ? "the screens change while a drop is saved: the lists hear of it, once" : "control: the lists hear of a drop, once", "\(told.count) calls")
  }

  // MARK: A half that joins an older clip while it is dragged

  static func draggedHalf() async throws {
    let rig = try Rig(), drag = NSPasteboard.withUniqueName()
    defer { ClipDrag.end(); drag.releaseGlobally(); rig.end() }
    rig.board.clearContents(); rig.rich("text"); rig.plain("text"); await rig.look()
    guard let older = rig.clips.first?.id else { throw Failure(what: "older") }
    rig.board.clearContents(); rig.plain("between"); await rig.look()
    rig.board.clearContents(); rig.rich("text"); await rig.look()
    guard let half = rig.clips.first?.id, half != older else { throw Failure(what: "half") }
    drag.clearContents()
    drag.writeObjects([ClipDrag.item(for: [half.rawValue])])
    check(ClipDrag.clips(in: drag) == [half.rawValue], "control: the half is being dragged")
    rig.plain("text"); await rig.look()
    for _ in 0..<100 where rig.store.current(half) == half { await pause(50) }
    await rig.capture.drain()
    check(rig.store.current(half) == older && rig.clips.count == 2, "control: it joined the older clip", "\(rig.clips.count) clips")
    let dropped = ClipDrag.clips(in: drag), shelf = hub.data.shelves[0].id
    hub.update { record in dropped.forEach { record.add($0, to: shelf) } }
    hub.placeInQueue(dropped, before: nil)
    check(hub.data.shelves[0].ids == [older.rawValue], "dropped on a shelf, it is the older clip")
    check(hub.data.queue == [older.rawValue], "…and in the queue")
    ClipDrag.end()
    hub.join([half: older])
    check(ClipDrag.clips(in: drag).isEmpty, "control: a finished drag stays finished")
  }

  // MARK: Collections, hidden while it loads

  static func hiddenCollections() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("reading-hidden"))
    let snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic shelf"))])
    guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: nil, now: Date())) else { throw Failure(what: "seed") }
    hub.update { $0.shelves[0].ids = [id.rawValue] }
    defer { clean() }
    let page = CollectionsPage()
    page.store = store
    page.reload(group: nil)
    page.stop() // while it loads
    hub.completed([ItemID("another")])
    await pause(400)
    check(page.rows.isEmpty, "Collections, left while it loads, stays empty when a clip is completed", "\(page.rows.count) rows")
    page.reload(group: nil)
    await pause(400)
    check(page.rows.count == 1, "control: it loads when it is opened again", "\(page.rows.count) rows")
    page.stop()
  }

  // MARK: What the Library keeps of a clip's text

  static func kept(_ model: LibraryViewModel, _ id: ItemID) throws -> String? {
    guard let cache = Mirror(reflecting: model).children.first(where: { $0.label == "textPreviewCache" })?.value as? NSCache<NSString, NSString>
    else { throw Failure(what: "no preview cache") }
    return cache.object(forKey: id.rawValue as NSString) as String?
  }
  static func loaded(_ model: LibraryViewModel, _ count: Int) async throws {
    model.reloadAll()
    for _ in 0..<100 where model.items.count != count { await pause(20) }
    guard model.items.count == count else { throw Failure(what: "\(model.items.count) rows") }
  }

  /// The half has so much markup that reading its text takes a while. From the control until the app hears of
  /// the whole copy the main thread is never free, so the read's answer always comes after it.
  static func completedWhileHovered() async throws {
    let folder = try makeTemporaryStoreDirectory("reading-hover"), store = try ClipStore(directory: folder)
    let markup = Data(("<b>synthetic half</b>" + String(repeating: "<i></i>", count: 300_000)).utf8)
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.html, .bytes(markup))]), context: CaptureContext(frontmostAppBundleID: nil, now: Date()))
    let suite = "orbit-reading-hover-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }
    try await loaded(model, 1)
    model.selectItem(nil)
    let half = model.items[0]
    func isReading() -> Bool { Mirror(reflecting: model).children.first { $0.label == "hoverLoadPending" }?.value as? Bool ?? false }
    model.hoverItem(half)
    for _ in 0..<500 where !isReading() { await pause(1) }
    // Asked for isn't started: the read begins in a later turn of the main thread, and then has the half's rows.
    await pause(100)
    check(isReading() && model.selectedTextPreview == nil, "control: the preview is being read")
    try addPlainText("synthetic whole", to: half.id, in: folder)
    hub.completed([half.id]) // what the app says after the save
    for _ in 0..<1_000 where model.selectedTextPreview == nil { await pause(20) }
    await pause(500)
    let cached = try kept(model, half.id)
    check(cached == "synthetic whole", "a preview read before its clip was completed isn’t kept", "\(cached?.count ?? 0) characters")
    check(model.selectedID == half.id && model.selectedTextPreview == "synthetic whole", "the pointer gets the preview of the whole copy",
          "\(model.selectedTextPreview?.count ?? 0) characters")
  }

  /// The rest of a copy, written without the app hearing of it.
  static func addPlainText(_ text: String, to id: ItemID, in folder: URL) throws {
    var db: OpaquePointer?, row: OpaquePointer?
    defer { sqlite3_finalize(row); sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK, sqlite3_busy_timeout(db, 5_000) == SQLITE_OK,
          sqlite3_prepare_v2(db, "INSERT INTO representation (itemId, ord, type, data) VALUES (?, 1, ?, CAST(? AS BLOB))", -1, &row, nil) == SQLITE_OK
    else { throw Failure(what: "no plain text") }
    let copies = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (n, value) in [id.rawValue, PasteboardTypes.plainText, text].enumerated() { sqlite3_bind_text(row, Int32(n + 1), value, -1, copies) }
    guard sqlite3_step(row) == SQLITE_DONE else { throw Failure(what: "plain text not written") }
  }

  static func removedAndRefused() async throws {
    let rig = try Rig()
    defer { rig.end() }
    for n in 1...3 { rig.board.clearContents(); rig.plain("\(n)"); await rig.look() }
    rig.board.clearContents(); rig.plain("password"); await rig.look()
    let model = rig.library()
    defer { model.teardown() }
    try await loaded(model, 4)
    let secret = model.items[0], old = model.items[3], stays = model.items[1]
    for item in [secret, old, stays] {
      model.selectItem(item)
      for _ in 0..<100 where try kept(model, item.id) == nil { await pause(10) }
    }
    try check(kept(model, secret.id) != nil && kept(model, old.id) != nil && kept(model, stays.id) != nil, "control: three previews are kept")
    rig.capture.onEviction = { model.scheduleRefresh() } // as the app does
    rig.board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed))
    for _ in 0..<120 where rig.clips.contains(where: { $0.id == secret.id }) { await pause(50) }
    await rig.capture.drain(); await pause(150)
    try check(!rig.clips.contains { $0.id == secret.id } && kept(model, secret.id) == nil, "a clip marked as secret a moment later: its preview goes at once")
    try rig.store.delete(old.id) // as a limit does: only the store and onEviction know
    model.scheduleRefresh()
    await pause(150)
    try check(kept(model, old.id) == nil, "a clip that a limit removed: its preview goes at once")
    try check(kept(model, stays.id) != nil, "control: the others stay")
    await pause(500)
    check(model.items.count == 2 && model.selectedID == stays.id, "control: the list follows", "\(model.items.count) rows")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let cases: [(String, () async throws -> Void)] = [
      ("drop", { try await lateDrop(cancels: false) }), ("late drop", { try await lateDrop(cancels: true) }), ("drag", draggedHalf),
      ("collections", hiddenCollections), ("hover", completedWhileHovered), ("removed", removedAndRefused),
    ]
    for (name, run) in cases {
      do { try await run() } catch { check(false, name, "stopped: \((error as? Failure)?.what ?? String(describing: type(of: error)))") }
    }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
