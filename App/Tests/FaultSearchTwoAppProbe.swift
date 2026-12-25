import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// The second fault search: cases where Orbit may paste, lose or misplace a clip. Each has a control.
/// Prints BAD where the app is wrong. Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum FaultSearchTwoAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static let hub = OrbitWorkspace.shared

  static func add(_ store: ClipStore, _ text: String, _ n: Int) throws -> ItemID {
    switch try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + text))]),
                            context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "seed")
    }
  }

  // MARK: B. The ⌘V queue and a copy that is completed in place

  enum Order: String { case before = "completed before the mode goes on", poll = "completed by a poll while the mode is on", press = "completed by the look at ⌘V" }

  /// A copy is read half written and queued, then its app writes the rest. ⌘V must paste all of it.
  static func staleQueue(_ order: Order, htmlFirst: Bool) async throws {
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("fault2"))
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    // As `OrbitApp.configurePasteMode` connects them.
    mode.captureNow = { [weak capture] in capture?.captureNow() }
    mode.isCapturing = { [weak capture] in capture?.isSaving == true }
    var notes: [String] = []
    mode.tell = { notes.append($0.title) }
    hub.pasteMode = mode
    defer {
      mode.turnOff(); hub.pasteMode = nil; hub.update { $0.queue = [] }
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
    func look() async { capture.captureNow(); await capture.drain(); await pause(20); await capture.drain() }
    let html = Data("<b>synthetic</b>".utf8), late = htmlFirst ? NSPasteboard.PasteboardType.string : .html
    func complete() { if htmlFirst { board.setString("synthetic", forType: .string) } else { board.setData(html, forType: .html) } }

    board.clearContents()
    if htmlFirst { board.setData(html, forType: .html) } else { board.setString("synthetic", forType: .string) }
    await look()
    guard let half = try store.page(.text, limit: 5).items.first?.id else { throw Failure(what: "no half") }
    if order == .before { complete(); await look() }
    hub.update { $0.queue = [half.rawValue, "next"] }
    mode.turnOn()
    await pause(80) // read now, so ⌘V only has to write it
    if order != .before { complete() }
    if order == .poll { await look() }
    let count = board.changeCount
    let answer = await mode.pressed(claim: { true })
    let clip = try store.page(.text, limit: 5).items.first
    let name = "\(htmlFirst ? "formatting first, then text" : "text first, then formatting"), \(order.rawValue)"
    let whole = clip?.id == half && clip?.representationTypes.contains(late.rawValue) == true
    check(answer == .paste && board.changeCount != count && whole, "control: \(name): ⌘V pastes, and the clip in the history is whole, same ID", "notes \(notes.count)")
    check(board.data(forType: late) != nil, "\(order == .before ? "control: " : "")\(name): ⌘V pastes what came later too",
          "types pasted: \(late == .string ? "text" : "formatting") \(board.data(forType: late) != nil)")
  }

  // MARK: A. An Undo in the Library that fails

  static func sql(_ folder: URL, _ sql: String) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
    sqlite3_busy_timeout(db, 5_000)
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql " + String(cString: sqlite3_errmsg(db))) }
  }

  static func failedUndo(fails: Bool) async throws {
    let folder = try makeTemporaryStoreDirectory("failed-undo")
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let name = fails ? "the store refuses Undo once" : "control: Undo works"
    var clip: ItemID?
    do {
      let store = try ClipStore(directory: folder)
      let id = try add(store, "wanted", 1)
      clip = id
      _ = try add(store, "other", 2)
      let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                   onStoreMutated: {}, onOpenSettings: {}, deleteUndoWindow: 60)
      func isShown() throws -> Bool { try store.page(.text, limit: 10).items.contains { $0.id == id } }
      guard let row = try store.page(.text, limit: 10).items.first(where: { $0.id == id }) else { throw Failure(what: "row") }
      model.delete(row)
      check(try !isShown(), "control: deleted, so not shown")
      if fails { try sql(folder, "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END") }
      let first = model.undoPendingDelete()
      check(first != fails, "\(name): the first Undo \(fails ? "fails" : "succeeds")")
      if fails {
        try sql(folder, "DROP TRIGGER refuse")
        let again = model.undoPendingDelete()
        check(again, "\(name), then works again: “Try again” brings the clip back")
      }
      check(try isShown(), "\(name): the clip is back in the history")
      model.teardown()
      await pause(200)
    }
    let later = try ClipStore(directory: folder)
    check(try later.page(.text, limit: 10).items.contains { $0.id == clip }, "\(name): the clip is there after a restart")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("B", { for html in [false, true] { for order in [Order.before, .poll, .press] { try await staleQueue(order, htmlFirst: html) } } }),
      ("A", { try await failedUndo(fails: false); try await failedUndo(fails: true) }),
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
