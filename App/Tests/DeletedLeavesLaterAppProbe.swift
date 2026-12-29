import AppKit
import ClipCore
import ClipCoreTestSupport
import GRDB

/// Deleted text that something kept on the disk leaves it later, with no copy, delete or restart in between.
/// In the app as it launches, on its real waits of 5 and 10 seconds:
/// - the database's log, kept by another connection that reads;
/// - the words in the search index, kept because another connection was writing;
/// - after a quit neither is tried again: that is left to the next launch.
/// Synthetic texts, own stores and preferences. No window or alert is shown.
@main
@MainActor
enum DeletedLeavesLaterAppProbe {
  static var failed = 0

  static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAULT ") + what)
    if !ok { failed += 1 }
  }

  static func wait(_ seconds: Double, until done: () -> Bool = { false }) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
      if done() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return done()
  }

  /// An app with a history of its own, and a second connection to it.
  @MainActor
  final class Launched {
    let folder: URL, suite = "orbit-leaves-later-" + UUID().uuidString, pasteboard = NSPasteboard.withUniqueName()
    let app: OrbitApp, store: ClipStore, other: DatabaseQueue
    private var copies = 0

    init() throws {
      folder = try makeTemporaryStoreDirectory("deleted-leaves-later")
      let defaults = UserDefaults(suiteName: suite)!, pasteboard = pasteboard, folder = folder
      HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
      let settings = AppSettings(defaults: defaults, loginStatus: { .notRegistered })
      var opened: ClipStore?
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { settings }
      environment.ordinaryStore = folder
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { false }
      environment.openStore = {
        let store = try ClipStore(directory: $0, settings: $1)
        opened = store
        return store
      }
      environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
      environment.startCapture = { _ in }  // Nothing but the waits tries again.
      environment.startDrops = { _ in }
      environment.registerHotkey = { _ in }
      environment.requestAccessibility = {}
      environment.explainUnavailable = { _ in false }
      app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened else { throw StorageFailure.other }
      store = opened
      var open = Configuration()
      open.allowsUnsafeTransactions = true
      other = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    }

    func add(_ text: String) throws -> ItemID {
      copies += 1
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: copies, [(PasteboardTypes.plainText, .text(text))]), context: CaptureContext(now: Date()))
      guard case .stored(let id) = outcome else { throw StorageFailure.other }
      return id
    }
    func read() throws {
      try other.inDatabase { db in
        try db.execute(sql: "BEGIN")
        _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item")
      }
    }
    func write() throws { try other.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") } }
    func letGo() throws { try other.inDatabase { try $0.execute(sql: "ROLLBACK") } }
    var logHoldsText: Bool {
      let log = try? Data(contentsOf: folder.appendingPathComponent("orbit.sqlite-wal"))
      return log?.range(of: Data(DeletedLeavesLaterAppProbe.text.utf8)) != nil
    }
    var indexHoldsWords: Bool { (try? store.isSearchRebuildPending()) != false }

    func quit() { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
    func end() {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      pasteboard.releaseGlobally()
    }
  }

  static let text = "synthetic text that was deleted"

  static func log() async throws {
    let launched = try Launched()
    defer { launched.quit(); launched.end() }
    let id = try launched.add(text)
    try launched.read()
    try launched.store.delete(id)
    let isRewritten = await wait(4) { !launched.indexHoldsWords }
    check(isRewritten && launched.logHoldsText, "control: a reader keeps the text in the log")
    try launched.letGo()
    let isGone = await wait(20) { !launched.logHoldsText }
    check(isGone, "log: the text is gone once the reader is")
  }

  static func index() async throws {
    let launched = try Launched()
    defer { launched.quit(); launched.end() }
    try launched.store.delete(try launched.add(text))
    try launched.write()
    _ = await wait(4)
    check(launched.indexHoldsWords, "control: a writer makes the search rewrite fail")
    try launched.letGo()
    let isGone = await wait(20) { !launched.indexHoldsWords }
    check(isGone, "search index: the words are gone once the writer is")
  }

  static func quit() async throws {
    // The reader's app and the writer's app side by side: they wait for the same seconds.
    let kept = try Launched(), refused = try Launched()
    defer { kept.end(); refused.end() }
    let id = try kept.add(text)
    try kept.read()
    try kept.store.delete(id)
    try refused.store.delete(try refused.add(text))
    try refused.write()
    let isRewritten = await wait(4) { !kept.indexHoldsWords }
    _ = await wait(1)
    check(isRewritten && kept.logHoldsText && refused.indexHoldsWords, "control: both wait")
    kept.quit()
    refused.quit()
    try kept.letGo()
    try refused.letGo()
    _ = await wait(20)
    check(kept.logHoldsText, "quit: the log isn't tried again")
    check(refused.indexHoldsWords, "quit: the search rewrite isn't tried again")
  }

  final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _isSet = false
    var isSet: Bool { lock.withLock { _isSet } }
    func set() { lock.withLock { _isSet = true } }
  }

  /// The quit as the app runs it, on a store of its own, with a retry in pieces of one page.
  static func quitBetweenPieces() async throws {
    let folder = try makeTemporaryStoreDirectory("deleted-leaves-later")
    let store = try ClipStore(directory: folder), queue = DispatchQueue(label: "orbit.probe.retry-at-quit")
    var ids: [ItemID] = []
    for clip in 0..<80 {
      let words = (0..<24).map { String(format: "%04X_%02X_%02X", clip, $0, (clip * 31 + $0) & 0xFF) }.joined(separator: " ")
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: clip + 1, [(PasteboardTypes.plainText, .text(words))]), context: CaptureContext(now: Date()))
      if case .stored(let id) = outcome { ids.append(id) }
    }
    // The waits end when the probe says so.
    let waits = Flags()
    let rebuilder = SearchIndexRebuilder(store: store, queue: queue, pagesPerStep: 1, schedule: { _, work in waits.add(work) })
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
    var open = Configuration()
    open.allowsUnsafeTransactions = true
    let other = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    try store.delete(ids[0])
    try other.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
    waits.end()
    queue.sync {}
    try other.inDatabase { try $0.execute(sql: "ROLLBACK") }

    // The retry's first piece, a copy whose app never answers, then the retry's next piece.
    let hangs = Flag(), replied = Flag(), copy = DispatchSemaphore(value: 0)
    queue.suspend()
    waits.end()
    queue.async {
      hangs.set()
      copy.wait()
    }
    queue.resume()
    _ = await wait(3) { hangs.isSet }
    check(hangs.isSet && (try? store.isSearchRebuildPending()) == true, "control: the retry has more to do, behind a copy that hangs")
    let began = ContinuousClock.now
    let waitsForSave = NormalQuitCoordinator().request(
      isBench: false, clearOnQuit: false, searchRebuild: rebuilder, isSaving: { true },
      stop: {}, drain: {}, clear: {}, onClearFailure: { _ in }, reply: { replied.set() })
    _ = await wait(8) { replied.isSet }
    let took = ContinuousClock.now - began
    check(waitsForSave && replied.isSet && took < .seconds(NormalQuitCoordinator.saveLimit + 1), "quit: a retry doesn't make it wait longer than for the copy")
    rebuilder.stop()
    copy.signal()
    _ = await wait(1)
    check((try? store.isSearchRebuildPending()) == true, "quit: the retry's next piece doesn't start")
    let next = SearchIndexRebuilder(store: store, queue: queue)
    next.launch()
    let isGone = await wait(10) { (try? store.isSearchRebuildPending()) == false }
    check(isGone, "launch: the search rewrite is finished")
  }

  final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    func add(_ work: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(work) } }
    func end() {
      let due = lock.withLock {
        defer { waiting = [] }
        return waiting
      }
      for work in due { work() }
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    NSApplication.shared.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    for (name, run) in [("log", log), ("index", index), ("quit", quit), ("quit between pieces", quitBetweenPieces)] {
      do { try await run() } catch { check(false, "\(name) stopped: \(type(of: error))") }
    }
    print(failed == 0 ? "Deleted text leaves later: every check passed." : "Deleted text leaves later: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
