import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// The store refuses a write for a moment. A copy that was marked as secret after it was saved still
/// goes, and shows nowhere until then. A copy that couldn't be saved is tried again while it is on the
/// clipboard, unless it isn't to be saved by then. Each case has a control.
/// Synthetic text, private pasteboards, own stores and defaults. Nothing is shown.
@main @MainActor
enum RefusedWritesAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  /// Another connection to the store's file.
  @MainActor final class Other {
    private var db: OpaquePointer?
    init(_ folder: URL) throws {
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
      sqlite3_busy_timeout(db, 5_000)
    }
    func lock() throws { guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure(what: "lock") } }
    func release() { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
    func run(_ sql: String) throws { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") } }
    /// What is really in the file, also what the store hides.
    func rows() -> Int {
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM item", -1, &statement, nil) == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW else { return -1 }
      return Int(sqlite3_column_int(statement, 0))
    }
    func close() { sqlite3_close(db); db = nil }
  }
  /// Stands in for a full disk, and counts the tries.
  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false, count = 0
    var tries: Int { lock.withLock { count } }
    func set(_ value: Bool) { lock.withLock { on = value; count = 0 } }
    func check() throws { if lock.withLock({ count += 1; return on }) { throw POSIXError(.ENOSPC) } }
  }
  final class Front: NSRunningApplication, @unchecked Sendable {
    nonisolated(unsafe) static var bundle: String?
    nonisolated(unsafe) static let one = Front()
    override var bundleIdentifier: String? { Self.bundle }
  }
  static func swapFrontmost() throws {
    guard let old = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.frontmostApplication))
    else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in Front.one }
    method_setImplementation(old, imp_implementationWithBlock(block))
  }

  @MainActor final class Rig {
    let suite = "orbit-refused-" + UUID().uuidString, defaults: UserDefaults, folder: URL
    let board = NSPasteboard.withUniqueName(), fault = Fault(), other: Other
    private(set) var store: ClipStore, capture: CaptureService
    private(set) var failures = 0, saves = 0
    /// What the history held when Orbit emptied the clipboard for its own write.
    private(set) var titlesAtWrite: [String]?
    init() async throws {
      Front.bundle = "org.example.editor"
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("refused")
      store = try ClipStore(directory: folder)
      other = try Other(folder)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      begin()
      await look()
    }
    private func begin() {
      capture.onSaveFailed = { [weak self] _ in self?.failures += 1 }
      capture.onSaved = { [weak self] in self?.saves += 1 }
      capture.start()
    }
    /// What a new process finds: the store, the preferences and the clipboard.
    func relaunch() async throws {
      capture.stop()
      store = try ClipStore(directory: folder)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      begin()
      await capture.drain()
    }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func mark(_ type: String = PasteboardTypes.concealed) { board.setString("", forType: NSPasteboard.PasteboardType(type)) }
    func look() async { capture.captureNow(); await capture.drain(); await RefusedWritesAppProbe.pause(20); await capture.drain() }
    /// The polls that run anyway: 0.5 s apart, or 2 s and a fifth when nobody is at the Mac.
    func polls(_ seconds: Double = 5.2) async { await RefusedWritesAppProbe.pause(Int(seconds * 1_000)); await capture.drain() }
    /// A copy that the store refuses.
    func refused(_ text: String = "wanted") async { fault.set(true); copy(text); await look() }
    var items: [ItemSummary] { (try? store.page(.text, limit: 50).items) ?? [] }
    var titles: [String] { items.map { $0.title.replacingOccurrences(of: "synthetic ", with: "") }.sorted() }
    /// The files at the top of the store's folder, but SQLite's own and the fixed ones. The last time (SteadyClock) is one of these.
    var notes: [URL] {
      ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter {
        !$0.lastPathComponent.hasPrefix("orbit.sqlite") && !["blobs", "thumbnails", ".metadata_never_index", ".last-time"].contains($0.lastPathComponent)
      }
    }
    /// A note's name is a clip's ID, never content.
    var noteNames: String { "\(notes.map(\.lastPathComponent).sorted())" }
    /// Orbit writes the clipboard, as a paste does. Nil: it was refused, because the copy there isn't saved.
    func write() async -> Bool {
      await withCheckedContinuation { done in
        ClipboardDoor.look(board) { pass in
          done.resume(returning: pass.flatMap {
            ClipboardDoor.write($0) {
              self.titlesAtWrite = self.titles // the clipboard is empty now
              // Every write of a clip carries this mark (Paster, PasteQueueMode).
              return $0.setString("synthetic own", forType: .string)
                && $0.setString("synthetic", forType: NSPasteboard.PasteboardType(PasteboardTypes.orbitItemID))
            }
          } != nil)
        }
      }
    }
    func end() { capture.stop(); other.release(); other.close(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  // MARK: Marked as secret after it was saved

  /// A copy that is saved, and marked while the store is locked.
  static func lateSecret(_ rig: Rig, locked: Bool = true) async throws -> ItemID {
    rig.copy("password"); await rig.look(); await pause(150)
    guard rig.titles == ["password"], let id = rig.items.first?.id else { throw Failure(what: "the copy before the mark") }
    if locked { try rig.other.lock() }
    rig.mark(); await rig.look()
    return id
  }

  static func secret() async throws {
    var rig = try await Rig()
    _ = try await lateSecret(rig, locked: false)
    check(rig.other.rows() == 0, "control: no lock: a copy marked late is deleted", "\(rig.other.rows()) rows")
    rig.end()

    rig = try await Rig()
    let id = try await lateSecret(rig)
    check(rig.other.rows() == 1, "control: the locked store refuses the delete")
    check(rig.titles.isEmpty, "refused: the clip isn't in the list", "\(rig.titles.count) clips")
    check((try? rig.store.search("password", in: .text).unpinned.items.isEmpty) == true, "refused: search doesn't find it")
    check((try? rig.store.summary(id)) == nil && (try? rig.store.representations(id)) == nil, "refused: it can't be read")
    check((try? rig.store.writePlan(for: id, mode: .normal)) == nil, "refused: it can't be pasted")
    check(rig.failures == 0, "refused: Orbit doesn't say that a copy wasn't saved", "\(rig.failures)")
    let notes = rig.notes
    check(notes.count == 1 && notes.allSatisfy { $0.lastPathComponent.hasSuffix(id.rawValue) && (try? Data(contentsOf: $0))?.isEmpty == true },
          "refused: a note beside the store holds the clip's ID and nothing else", rig.noteNames)
    rig.other.release()
    await rig.polls()
    check(rig.other.rows() == 0, "the store works again: gone soon after", "\(rig.other.rows()) rows")
    check(rig.notes.isEmpty, "…and so is the note", rig.noteNames)
    rig.copy("next"); await rig.look()
    check(rig.titles == ["next"], "…and the next copy is saved", "\(rig.titles)")
    rig.end()

    rig = try await Rig()
    _ = try await lateSecret(rig)
    rig.capture.stop() // Orbit is gone before the store works again
    rig.other.release()
    try await rig.relaunch()
    check(rig.other.rows() == 0 && rig.titles.isEmpty, "refused, then a new start: gone", "\(rig.other.rows()) rows")
    check(rig.notes.isEmpty, "…and so is the note", rig.noteNames)
    rig.end()

    // A delete in the Library that can still be undone.
    rig = try await Rig()
    rig.copy("kept"); await rig.look()
    guard let kept = rig.items.first?.id else { throw Failure(what: "kept") }
    let token = try rig.store.stageDelete([kept])
    _ = try await lateSecret(rig)
    rig.other.release()
    await rig.polls()
    check(rig.other.rows() == 1, "refused beside a delete with Undo: only the secret goes", "\(rig.other.rows()) rows")
    check((try? rig.store.undoStagedDelete(token: token)) == [kept] && rig.titles == ["kept"], "…and Undo still works")
    rig.end()
  }

  /// Tries that fail don't pile up in front of new copies.
  static func manyLooks() async throws {
    var rig = try await Rig()
    _ = try await lateSecret(rig)
    for _ in 1...20 { rig.capture.captureNow() }
    await rig.polls(8) // the pause between two tries is long by now
    rig.other.release()
    rig.copy("next"); await rig.look()
    check(rig.titles == ["next"], "20 looks while the store is locked: a copy after it is saved", "\(rig.titles)")
    check(rig.other.rows() == 1, "…and once that write worked, the secret goes at once", "\(rig.other.rows()) rows")
    rig.end()

    // Every refused delete takes a while here, so that waiting behind 20 of them shows.
    rig = try await Rig()
    try rig.other.run("""
      CREATE VIEW slow AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000000) SELECT COUNT(*) AS c FROM n;
      CREATE TRIGGER refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused') FROM slow WHERE c > 0; END;
      """)
    _ = try await lateSecret(rig, locked: false)
    check(rig.other.rows() == 1 && rig.titles.isEmpty, "control: a slow store refuses the delete")
    await pause(1_500); await rig.capture.drain()
    // Measured before the looks: behind a pile of tries it would wait for the store itself.
    let one = try oneTry(rig)
    for _ in 1...20 { rig.capture.captureNow() }
    let start = ContinuousClock.now
    rig.copy("next"); rig.capture.captureNow()
    while !rig.titles.contains("next"), ContinuousClock.now - start < .seconds(10) { await pause(5) }
    let took = ContinuousClock.now - start
    check(rig.titles == ["next"] && took < one * 4, "20 looks, then a copy: it doesn't wait behind 20 tries", "\(took), one try \(one)")
    try rig.other.run("DROP TRIGGER refuse")
    rig.copy("later"); await rig.look()
    check(rig.other.rows() == 2, "…and the secret goes once deletes work", "\(rig.other.rows()) rows")
    rig.end()
  }
  /// How long one refused delete takes on this Mac now.
  static func oneTry(_ rig: Rig) throws -> Duration {
    let start = ContinuousClock.now
    guard (try? rig.other.run("DELETE FROM item")) == nil else { throw Failure(what: "the delete worked") }
    return ContinuousClock.now - start
  }

  // MARK: A copy that couldn't be saved

  static func again() async throws {
    var rig = try await Rig()
    try rig.other.lock()
    let before = Date()
    rig.copy("wanted"); await rig.look()
    let after = Date()
    check(rig.titles.isEmpty && rig.failures == 1, "control: a locked store refuses the copy and Orbit says so", "\(rig.failures) times")
    Front.bundle = "org.example.other"
    await pause(1_000)
    rig.other.release()
    await rig.polls()
    let clip = rig.items.first
    check(rig.titles == ["wanted"], "the lock is gone: saved by a later poll", "\(rig.titles)")
    check(rig.saves == 1 && rig.failures == 1, "…the sign goes, and came once", "saved \(rig.saves), failed \(rig.failures)")
    check(clip?.sourceApp == "org.example.editor", "…with the app it was copied in")
    check(clip.map { $0.firstCopiedAt >= before && $0.firstCopiedAt <= after && $0.lastCopiedAt == $0.firstCopiedAt } == true, "…and the time it was copied")
    await rig.polls()
    check(rig.items.map(\.numberOfCopies) == [1] && rig.saves == 1, "…once", "\(rig.items.map(\.numberOfCopies))")
    rig.end()

    rig = try await Rig()
    await rig.refused()
    await rig.polls(8)
    check((3...5).contains(rig.fault.tries), "a store that stays full: a few tries in 8 s, further and further apart", "\(rig.fault.tries)")
    check(rig.failures == 1, "…and Orbit says it once", "\(rig.failures)")
    rig.copy("newer"); rig.fault.set(false); await rig.look(); await rig.polls()
    check(rig.titles == ["newer"], "a newer copy ends the tries", "\(rig.titles)")
    rig.end()

    // The rest of a copy that was read half written.
    rig = try await Rig()
    rig.copy("half"); await rig.look(); await pause(150)
    rig.fault.set(true)
    rig.board.setString("<b>synthetic half</b>", forType: .html); await rig.look()
    check(rig.items.first?.representationTypes == [PasteboardTypes.plainText], "control: the rest of a copy is refused")
    rig.fault.set(false); await rig.polls()
    check(rig.items.map(\.numberOfCopies) == [1] && rig.items.first?.representationTypes.contains(PasteboardTypes.html) == true,
          "the rest of a copy is added later, to the same clip", "\(rig.items.map(\.numberOfCopies))")
    rig.end()

    // The look at launch.
    for isStored in [false, true] {
      rig = try await Rig()
      rig.copy("older"); await rig.look()
      rig.capture.stop()
      rig.copy(isStored ? "older" : "wanted"); rig.fault.set(true)
      try await rig.relaunch()
      rig.fault.set(false); await rig.polls()
      check(rig.titles == (isStored ? ["older"] : ["older", "wanted"]) && rig.items.allSatisfy { $0.numberOfCopies == 1 },
            isStored ? "control: refused at launch, but stored already: not counted again" : "refused at launch: saved later, once", "\(rig.titles)")
      rig.end()
    }
  }

  /// What the person decides between two tries.
  static func unwanted() async throws {
    let cases: [(String, @MainActor (Rig) async throws -> Void)] = [
      ("Pause", { CapturePauseController(store: $0.store, defaults: $0.defaults).pause(.untilResumed) }),
      ("Pause and Resume at once", { let pause = CapturePauseController(store: $0.store, defaults: $0.defaults); pause.pause(.untilResumed); pause.resume() }),
      ("the app is ignored by now", { try $0.store.update { $0.ignoredApps = ["org.example.editor"] } }),
      ("marked as secret by now", { $0.mark() }),
      ("Clear All", { try await clear($0) }),
    ]
    for (name, decide) in cases {
      let rig = try await Rig()
      await rig.refused()
      try await decide(rig)
      rig.fault.set(false); await rig.polls()
      check(rig.titles.isEmpty, "\(name): the refused copy isn't saved", "\(rig.titles)")
      try rig.store.update { $0.paused = false; $0.ignoredApps = [] }
      await rig.polls(2.8); try await rig.relaunch()
      // Un-ignoring an app says nothing about a copy that was judged before.
      check(rig.titles.isEmpty, "\(name): …nor afterwards, nor by the next start", "\(rig.titles)")
      rig.copy("next"); await rig.look()
      check(rig.titles == ["next"], "\(name): control: the next copy is saved", "\(rig.titles)")
      rig.end()
    }

    let rig = try await Rig()
    await rig.refused()
    CapturePauseController(store: rig.store, defaults: rig.defaults).setIgnoreNextCopy(true)
    rig.fault.set(false); await rig.polls()
    check(rig.store.settings.ignoreNextCopy, "Ignore Next Copy isn't spent on the copy before it")
    rig.copy("ignored"); await rig.look()
    rig.copy("next"); await rig.look()
    check(!rig.titles.contains("ignored") && rig.titles.contains("next"), "…but on the next one", "\(rig.titles)")
    rig.end()
  }

  /// Clear All from the menu, confirmed, while the queue is busy: the next try is due before it has run.
  static func clear(_ rig: Rig) async throws {
    var environment = LaunchEnvironment()
    environment.makeCapture = { _, _ in rig.capture }
    environment.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
        screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    let writers = HistoryWriters(environment: environment, store: rig.store, isBench: false, confirm: { _ in true },
                                 onRefresh: { _ in }, onError: { _, _ in })
    let hold = DispatchSemaphore(value: 0)
    rig.capture.workQueue.async { hold.wait() }
    guard writers.clears.run(.clearAll) == .started(.clearAll) else { throw Failure(what: "clear") }
    rig.fault.set(false)
    await pause(3_000)
    hold.signal()
    await writers.clears.drain()
    await rig.capture.drain()
  }

  /// The question T414 left open: Orbit writes the clipboard before the next try.
  static func ownWrite() async throws {
    var rig = try await Rig()
    try rig.other.lock()
    rig.copy("wanted"); await rig.look()
    rig.other.release()
    var wrote = await rig.write()
    if !wrote { wrote = await rig.write() }
    await rig.look()
    check(wrote, "Orbit writes over a copy that was refused")
    check(rig.titlesAtWrite == ["wanted"], "…and it was saved first", "\(rig.titlesAtWrite ?? [])")
    check(rig.titles == ["wanted"], "…and Orbit's own write is no clip of its own", "\(rig.titles)")
    rig.end()

    rig = try await Rig()
    await rig.refused()
    let count = rig.board.changeCount, first = await rig.write()
    check(!first && rig.board.changeCount == count, "the store is still full: the first press leaves the copy there")
    check(await rig.write(), "…and the next one goes through")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try swapFrontmost()
      print("== secret"); try await secret(); try await manyLooks()
      print("== again"); try await again()
      print("== unwanted"); try await unwanted()
      print("== own write"); try await ownWrite()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
