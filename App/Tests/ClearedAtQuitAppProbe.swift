import AppKit
@testable import ClipCore
import ClipCoreTestSupport
import GRDB

/// Clear at quit: what is left on the disk when Orbit answers the system, and after the next start. Looks for the bytes
/// of a short text, a long one, a picture and its thumbnail in every file of the store, and for words in the search index.
/// Something may be left only with a notice. Refused writes are made up: the first one, or all of them.
/// Two limits. The disk has room, so the second try on a disk that is really full isn't seen here: FullDiskTests has it.
/// And the reserve file is only looked at if Orbit has made one, which it does with less than 5 GB free.
/// Synthetic clips, own stores. Nothing is shown.
@main @MainActor
enum ClearedAtQuitAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  enum Kind { case clips, index }

  /// Refuses writes of one kind as a full disk does: those that remove clips, or those that only rewrite the search index.
  final class Disk: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var kind = Kind.clips, left = 0, count = 0, clips = false, index = false
    var refused: Int { lock.withLock { count } }
    func refuse(_ kind: Kind, _ times: Int) { lock.withLock { (self.kind, left, count) = (kind, times, 0) } }
    func observes(eventsOfKind event: DatabaseEventKind) -> Bool {
      lock.withLock {
        if event.tableName == "item" { clips = true }
        if event.tableName.hasPrefix("item_fts") { index = true }
      }
      return true
    }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseWillCommit() throws {
      let refuses = lock.withLock {
        guard left > 0, kind == .clips ? clips : index && !clips else { return false }
        left -= 1; count += 1
        return true
      }
      if refuses { throw DatabaseError(resultCode: .SQLITE_FULL) }
    }
    func databaseDidCommit(_ db: GRDB.Database) { lock.withLock { (clips, index) = (false, false) } }
    func databaseDidRollback(_ db: GRDB.Database) { lock.withLock { (clips, index) = (false, false) } }
  }

  /// What a look finds: the names of the pieces and the files they are in, and how many words the index still holds.
  struct Left {
    var pieces: Set<String> = [], places: [String] = [], words = 0, clips = 0
    var isNothing: Bool { pieces.isEmpty && words == 0 && clips == 0 }
    var text: String { "\(clips) clips, \(words) words, " + (places.isEmpty ? "no bytes" : places.sorted().joined(separator: ", ")) }
  }

  @MainActor final class Rig {
    let folder: URL, disk = Disk(), queue = DispatchQueue(label: "orbit.probe.cleared-at-quit")
    var store: ClipStore, rebuild: SearchIndexRebuilder
    var pieces: [(name: String, bytes: Data)]

    init() throws {
      folder = try makeTemporaryStoreDirectory("cleared-at-quit").appendingPathComponent("store")
      store = try ClipStore(directory: folder)
      rebuild = SearchIndexRebuilder(store: store, queue: queue)
      pieces = [("short text", Data("quillworth marmalade".utf8)), ("long text", Data("brindlewick lanterns".utf8))]
    }

    /// Bytes from the middle of a file, so not a header that many files share.
    static func middle(_ data: Data) -> Data { Data(data.dropFirst(data.count / 2).prefix(48)) }

    func fill() async throws {
      let picture = Synthetic.image(width: 900, height: 600, format: .png, seed: 11)
      // The long text is longer than what stays inside the database, so it has a file.
      let clips: [(String, Provider)] = [
        (PasteboardTypes.plainText, .text("a quillworth marmalade")),
        (PasteboardTypes.plainText, .text(String(repeating: "brindlewick lanterns ", count: 400))),
        (PasteboardTypes.png, .bytes(picture)),
      ]
      for (n, clip) in clips.enumerated() {
        guard case .stored = try store.ingest(RecordingSnapshot(changeCount: n + 1, [clip]),
          context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSinceNow: Double(n) - 100)))
        else { throw Failure(what: "seed") }
      }
      try await store.drainBackgroundWork()
      let thumbnails = folder.appendingPathComponent("thumbnails")
      guard let name = try FileManager.default.contentsOfDirectory(atPath: thumbnails.path).first(where: { BlobStore.isHash($0) })
      else { throw Failure(what: "no thumbnail") }
      pieces.append(("picture", Self.middle(picture)))
      pieces.append(("thumbnail", Self.middle(try Data(contentsOf: thumbnails.appendingPathComponent(name)))))
      store.db.add(transactionObserver: disk, extent: .observerLifetime)
    }

    /// The files are read first, all of them: the database, its log, the reserve, clip files and thumbnails.
    func look() throws -> Left {
      var left = Left()
      for file in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
        let url = folder.appendingPathComponent(file)
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
        let data = try Data(contentsOf: url), place = file.contains("/") ? String(file.prefix { $0 != "/" }) : file
        for piece in pieces where data.range(of: piece.bytes) != nil {
          left.pieces.insert(piece.name)
          left.places.append("\(piece.name) in \(place)")
        }
      }
      try store.db.writeWithoutTransaction { db in
        left.clips = try Int.fetchOne(db, sql: "SELECT count(*) FROM item") ?? -1
        try db.execute(sql: "CREATE VIRTUAL TABLE temp.words USING fts5vocab(main, item_fts, 'row')")
        left.words = try Int.fetchOne(db, sql: "SELECT count(*) FROM temp.words") ?? -1
        try db.execute(sql: "DROP TABLE temp.words")
      }
      return left
    }

    /// Orbit's own quit, with Clear on quit. Returns whether the person will be told, by the rule in OrbitApp's reply.
    func quit() async throws -> Bool {
      let store = self.store
      var rewriteFailed = false, isTold = false, hasReplied = false
      let waits = NormalQuitCoordinator().request(
        isBench: false, clearOnQuit: true, searchRebuild: rebuild, stop: {}, drain: {},
        clear: { try store.clearAllForQuit() },
        onClearFailure: { if $0 is ClearSearchRewriteFailure { rewriteFailed = true } else { isTold = true } },
        reply: {
          if rewriteFailed, (try? store.isSearchRebuildPending()) != false { isTold = true }
          hasReplied = true
        })
      let end = Date(timeIntervalSinceNow: 12)
      while !hasReplied, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
      guard waits, hasReplied else { throw Failure(what: "no reply") }
      return isTold
    }

    /// The next Orbit gets the files as they are now, and first ends an unfinished rewrite as OrbitApp does.
    func startAgain() async throws -> Rig {
      let copy = folder.deletingLastPathComponent().appendingPathComponent("next")
      try FileManager.default.copyItem(at: folder, to: copy)
      return try await Rig(startingOn: copy, pieces: pieces)
    }

    private init(startingOn folder: URL, pieces: [(name: String, bytes: Data)]) async throws {
      self.folder = folder; self.pieces = pieces
      store = try ClipStore(directory: folder)
      rebuild = SearchIndexRebuilder(store: store, queue: queue)
      rebuild.launch()
      await withCheckedContinuation { done in queue.async { done.resume() } }
      await rebuild.drainForQuit()
      store.db.add(transactionObserver: disk, extent: .observerLifetime)
    }
  }

  static func run(_ name: String, refuse kind: Kind = .clips, _ times: Int = 0) async throws {
    let rig = try Rig()
    try await rig.fill()
    let before = try rig.look()
    check(before.pieces.count == 4 && before.words > 0 && before.clips == 3, "control: \(name): before the quit all four are found", before.text)
    rig.disk.refuse(kind, times)
    let isTold = try await rig.quit(), refused = rig.disk.refused
    rig.disk.refuse(kind, 0)
    let atReply = try rig.look()
    check((refused > 0) == (times > 0), "control: \(name): writes were refused as asked", "\(refused)")
    check(atReply.isNothing || isTold, "\(name): nothing is left without a notice", "\(isTold ? "notice" : "no notice"); \(atReply.text)")
    if times == 0 { check(atReply.isNothing && !isTold, "\(name): nothing is left at all, and no notice", atReply.text) }
    let next = try await rig.startAgain(), after = try next.look()
    if times > 0, kind == .clips {
      check(after.clips == 3 && after.pieces.count == 4, "\(name): the next start still has the clips it couldn't clear", after.text)
      let isTold = try await next.quit(), end = try next.look()
      check(end.isNothing && !isTold, "\(name): the next quit clears them", end.text)
    } else {
      check(after.isNothing, "\(name): nothing is left after the next start", after.text)
    }
  }

  static func runAll() async {
    do {
      try await run("room")
      try await run("the clear is refused once", refuse: .clips, 1)
      try await run("the clear is always refused", refuse: .clips, .max)
      try await run("the rewrite is refused once", refuse: .index, 1)
      try await run("the rewrite is always refused", refuse: .index, .max)
    } catch { check(false, "stopped", "\(error)") }
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var done = false
    Task { await runAll(); done = true }
    while !done { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
