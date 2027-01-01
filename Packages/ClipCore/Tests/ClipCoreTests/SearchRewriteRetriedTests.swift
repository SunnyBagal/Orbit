@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// The search index still holds the words of a deleted clip until it is rewritten. A rewrite that fails
/// is tried again. All texts are made up, and the waits run on a clock that the tests move.
@Suite("Privacy: a search rewrite that failed is tried again")
struct SearchRewriteRetriedTests {
  private let folder: URL, store: ClipStore
  private let time = MovedTime(), queue = DispatchQueue(label: "test.search-rewrite-retried"), veto = RewriteVeto()
  private let rebuilder: SearchIndexRebuilder

  init() throws {
    folder = try makeTemporaryStoreDirectory()
    store = try ClipStore(directory: folder)
    rebuilder = SearchIndexRebuilder(store: store, queue: queue, schedule: time.schedule)
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
    store.db.add(transactionObserver: veto, extent: .databaseLifetime)
    store.setSearchRebuildClock { [time] in time.uptime }
  }

  private func add(_ letter: String) throws -> ItemID {
    try #require(try store.copyText(String(repeating: letter, count: 3), clock: Clock()).itemID)
  }

  /// The blocks of the index that hold the letter's word.
  private func blocks(with letter: String) throws -> Int {
    try store.db.read {
      try Int.fetchOne($0, sql: "SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0",
                       arguments: [String(repeating: letter, count: 3)]) ?? -1
    }
  }

  /// Moves the clock second by second, and lets the queue finish what came due.
  private func pass(_ seconds: Int) {
    for _ in 0..<seconds {
      time.move(by: 1)
      for _ in 0..<5 { queue.sync {} }
    }
  }

  /// A clip to delete, and an index so large that its rewrite takes many pieces of one page.
  private func addMany() throws -> ItemID {
    let id = try add("q")
    try fill()
    #expect(try blocks(with: "q") > 0, "control: the word can be seen")
    return id
  }

  private func fill() throws {
    for clip in 0..<80 {
      let words = (0..<24).map { String(format: "%04X_%02X_%02X", clip, $0, (clip * 31 + $0) & 0xFF) }
      _ = try store.copyText(words.joined(separator: " "), clock: Clock())
    }
  }

  /// A rebuilder that works in pieces of one page. It takes the place of the usual one.
  private func inSmallPieces() -> SearchIndexRebuilder {
    let small = SearchIndexRebuilder(store: store, queue: queue, pagesPerStep: 1, schedule: time.schedule)
    store.setSingleDeleteHandler { [weak small] in small?.singleDeleteCommitted() }
    return small
  }

  @Test("once another writer is gone, with no other delete and no restart")
  func writerLetsGo() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try add("q")
    #expect(try blocks(with: "q") == 1, "control: the word can be seen")
    try store.delete(id)
    var open = Configuration()
    open.allowsUnsafeTransactions = true
    let writer = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    try writer.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
    pass(2)
    #expect(try store.isSearchRebuildPending() && blocks(with: "q") == 1, "control: the rewrite failed")

    try writer.inDatabase { try $0.execute(sql: "ROLLBACK") }
    pass(600)
    #expect(try !store.isSearchRebuildPending())
    #expect(try blocks(with: "q") == 0)
    #expect(time.waits.isEmpty)
  }

  @Test("also after a clear, which rewrites at once", arguments: [ClearCommand.clearHistory, .clearAll, .deleteLastHour])
  func clears(_ command: ClearCommand) throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    _ = try add("q")
    veto.refuse(1)
    #expect(throws: (any Error).self) {
      switch command {
      case .clearHistory: try store.clearHistory()
      case .clearAll: try store.clearAll()
      default: try store.deleteLastHour(endingAt: Clock().now.addingTimeInterval(60))
      }
    }
    #expect(try store.isSearchRebuildPending() && blocks(with: "q") == 1, "control: the rewrite failed")
    pass(600)
    #expect(try !store.isSearchRebuildPending())
    #expect(try blocks(with: "q") == 0)
  }

  @Test("after failed tries the waits grow to ten minutes, and start short again once one succeeded")
  func growingWaits() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = try add("q"), second = try add("w")
    veto.refuse(.max)
    try store.delete(first)
    pass(2 + 5 + 10)
    #expect(time.started == [2, 5, 10, 20], "the first try and two more failed")
    #expect(!store.reserve.isLent)
    pass(3_600 - 15)
    #expect(time.started == [2, 5, 10, 20, 40, 80, 160, 320, 600, 600, 600, 600, 600])
    #expect(time.waits == [600], "one wait at a time")

    veto.refuse(0)
    pass(600)
    #expect(try !store.isSearchRebuildPending())
    #expect(time.waits.isEmpty)

    veto.refuse(1)
    let before = time.started.count
    try store.delete(second)
    pass(2)
    #expect(Array(time.started[before...]) == [2, 5])
  }

  @Test("several failures share one wait")
  func shared() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    for letter in ["q", "w", "x"] {
      _ = try add(letter)
      veto.refuse(1)
      #expect(throws: (any Error).self) { try store.clearHistory() }
    }
    #expect(time.waits == [5])
  }

  @Test("a delete during the wait keeps its own quiet time, and one rewrite does for both")
  func deleteMeanwhile() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = try add("q"), second = try add("w")
    veto.refuse(1)
    try store.delete(first)
    pass(2 + 4)
    try store.delete(second)
    pass(1)
    #expect(time.waits == [2], "the retry came due")
    #expect(try blocks(with: "q") == 1, "and left the rewrite to the newer delete")
    pass(1)
    #expect(try blocks(with: "q") == 0 && blocks(with: "w") == 0)
    #expect(time.waits.isEmpty)
  }

  @Test("a quit while it waits ends it, and nothing starts after")
  func quit() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try add("q")
    veto.refuse(2)
    try store.delete(id)
    pass(2)
    #expect(time.waits == [5])
    rebuilder.stop()
    pass(3_600)
    #expect(throws: (any Error).self) { try store.rebuildSearchIndexIfPending() }
    #expect(time.started == [2, 5])
    #expect(try store.isSearchRebuildPending() && blocks(with: "q") == 1, "no try ran after the stop")
  }
}

extension SearchRewriteRetriedTests {
  @Test("the waits after failures don't use up the ten seconds: the retry still goes in small pieces")
  func waitsAreNoWork() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try addMany(), small = inSmallPieces()
    veto.refuse(2)
    try store.delete(id)
    pass(2 + 5)
    #expect(time.waits == [10], "control: two tries failed")
    veto.countPieces()
    pass(60)
    #expect(veto.pieces > 5, "one piece holds up new copies and pins until all of it is done")
    #expect(try !store.isSearchRebuildPending() && blocks(with: "q") == 0)
    #expect(!small.isPending)
  }

  @Test("ten seconds of work in a retry still end it in one piece")
  func workCounts() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try addMany(), small = inSmallPieces()
    veto.refuse(2)
    try store.delete(id)
    pass(2 + 5)
    veto.countPieces { [time] in time.work(for: 11) }
    pass(60)
    #expect(veto.pieces == 2, "a small piece, and then the rest")
    #expect(try !store.isSearchRebuildPending() && blocks(with: "q") == 0)
    #expect(!small.isPending)
  }

  @Test("a quit between two pieces of a retry doesn't wait for a copy that hangs, and the next launch goes on")
  func quitDuringRetry() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try addMany(), small = inSmallPieces(), seen = Seen(), copy = DispatchSemaphore(value: 0)
    veto.refuse(1)
    try store.delete(id)
    pass(2 + 4)
    veto.countPieces()
    // The retry's first piece, then the copy, then the retry's next piece.
    queue.suspend()
    time.move(by: 1)
    queue.async { [weak small] in
      seen.isPending = small?.isPending
      copy.wait()
    }
    queue.resume()
    for _ in 0..<200 where seen.isPending == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(veto.pieces == 1, "control: the first piece is done")
    #expect(seen.isPending == false, "a quit asks this to know whether it has to wait")

    let quit = Task {
      await small.drainForQuit()
      seen.isOver = true
    }
    for _ in 0..<200 where !seen.isOver { try await Task.sleep(for: .milliseconds(10)) }
    #expect(seen.isOver, "the quit waits for the copy")
    copy.signal()
    await quit.value
    pass(60)
    #expect(veto.pieces == 1, "no piece after the quit")
    #expect(try store.isSearchRebuildPending())
    try launchAgain()
  }

  @Test("a retry whose first piece fails while Orbit quits is left to the next launch")
  func failsDuringQuit() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try addMany(), small = inSmallPieces(), seen = Seen()
    veto.refuse(2)
    try store.delete(id)
    pass(2 + 4)
    veto.countPieces { [weak small] in seen.isPending = small?.isPending }
    pass(1)
    #expect(veto.pieces == 0, "control: the piece failed")
    #expect(seen.isPending == false, "a quit that comes during the piece doesn't wait for it")
    await small.drainForQuit()
    pass(3_600)
    #expect(veto.pieces == 0 && time.waits.isEmpty)
    #expect(try store.isSearchRebuildPending())
    try launchAgain()
  }

  private func launchAgain() throws {
    let next = SearchIndexRebuilder(store: store, queue: queue, schedule: time.schedule)
    next.launch()
    pass(60)
    #expect(try !store.isSearchRebuildPending() && blocks(with: "q") == 0)
  }

  @Test("a stop during the first piece of a retry lets no other piece start")
  func stopDuringRetry() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try addMany(), small = inSmallPieces()
    veto.refuse(1)
    try store.delete(id)
    pass(2 + 4)
    veto.countPieces { [weak small] in small?.stop() }
    pass(60)
    #expect(veto.pieces == 1)
    #expect(try store.isSearchRebuildPending(), "the next launch goes on")
  }

  @Test("a retry that comes due while an earlier one still works takes its place: one piece between two copies, not two")
  func retryDuringRetry() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try addMany(), small = inSmallPieces(), copies = Copies()
    veto.refuse(1)
    try store.delete(id)
    pass(2 + 4)
    veto.countPieces()
    // The first retry's first piece, and then, before its second, another rewrite fails, as a clear's can. The
    // queue stands still until the wait after that is over too.
    queue.suspend()
    time.move(by: 1)
    queue.async { [self] in
      copies.add(veto.pieces)
      veto.refuse(1)
      #expect(throws: (any Error).self) { try store.stepSearchIndexRebuild(pages: 1) }
      #expect(time.waits == [10], "control: a second retry waits")
      time.move(by: 10)
      copyAgain(40, copies)
    }
    queue.resume()
    for _ in 0..<100 { queue.sync {} }
    let pieces = copies.pieces
    #expect(pieces.first == 1 && pieces.count == 41, "control: the first retry had begun")
    // Before the second copy each retry does one piece. From then on only the second one works.
    let between = zip(pieces.dropFirst(), pieces.dropFirst(2)).map { $1 - $0 }
    #expect(between.reduce(0, +) > 3, "control: many pieces were left")
    #expect(between.allSatisfy { $0 <= 1 }, "\(between)")
    pass(60)
    #expect(try !store.isSearchRebuildPending() && blocks(with: "q") == 0)
    #expect(!small.isPending)
  }

  /// Looks at the number of pieces at each turn that a copy would get on the queue.
  private func copyAgain(_ count: Int, _ copies: Copies) {
    guard count > 0 else { return }
    queue.async { [self] in
      copies.add(veto.pieces)
      copyAgain(count - 1, copies)
    }
  }

  @Test("a retry leaves the rest of a Delete Last Hour that failed, and the next launch finishes it")
  func failedHour() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let id = try add("q"), small = inSmallPieces()
    for clip in 0..<150 { _ = try store.copyText("synthetic clip \(clip)", clock: Clock()) }
    veto.refuse(1)
    try store.delete(id)
    pass(2)
    #expect(time.waits == [5], "control: the rewrite failed")

    var hour = store.makeClearBatch(preservingPins: true, hourEnding: Clock().now.addingTimeInterval(60))
    #expect(try store.stepClear(&hour), "control: more than one batch")
    var open = Configuration()
    open.allowsUnsafeTransactions = true
    let writer = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    try writer.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
    #expect(throws: (any Error).self) { try store.stepClear(&hour) }
    try writer.inDatabase { try $0.execute(sql: "ROLLBACK") }
    #expect(try clips() == 50, "control: the second batch failed")

    // Copied after the hour was chosen, so they stay. They give the retry many pieces.
    try fill()
    veto.countPieces()
    pass(60)
    #expect(veto.pieces > 5, "control: the later pieces are looked at too")
    #expect(try clips() == 50 + 80, "the person was told that it failed")
    #expect(try !store.isSearchRebuildPending() && blocks(with: "q") == 0, "the retry still does the index")
    #expect(try store.hasPendingDeleteLastHour())

    small.launch()
    pass(60)
    #expect(try clips() == 80)
    #expect(try !store.hasPendingDeleteLastHour() && !store.isSearchRebuildPending())
  }

  private func clips() throws -> Int { try store.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM item") ?? -1 } }
}

private final class Copies: @unchecked Sendable {
  private let lock = NSLock()
  private var _pieces: [Int] = []
  /// The rewrite's pieces that were done when each copy had its turn.
  var pieces: [Int] { lock.withLock { _pieces } }
  func add(_ pieces: Int) { lock.withLock { _pieces.append(pieces) } }
}

private final class Seen: @unchecked Sendable {
  private let lock = NSLock()
  private var _isPending: Bool?, _isOver = false
  var isPending: Bool? {
    get { lock.withLock { _isPending } }
    set { lock.withLock { _isPending = newValue } }
  }
  var isOver: Bool {
    get { lock.withLock { _isOver } }
    set { lock.withLock { _isOver = newValue } }
  }
}

/// Refuses the next commits that change the search index but no clip: the rewrites.
private final class RewriteVeto: TransactionObserver, @unchecked Sendable {
  struct Refused: Error {}
  private let lock = NSLock()
  private var left = 0, item = false, index = false
  private var _pieces = 0, onFirst: (@Sendable () -> Void)?
  func refuse(_ count: Int) { lock.withLock { left = count } }

  /// The rewrite's pieces since `countPieces`, without refused ones. `onFirst` runs while the first try does.
  var pieces: Int { lock.withLock { _pieces } }
  func countPieces(onFirst: (@Sendable () -> Void)? = nil) {
    lock.withLock { _pieces = 0; self.onFirst = onFirst }
  }

  func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
  func databaseDidChange(with event: DatabaseEvent) {
    lock.withLock {
      if event.tableName == "item" { item = true }
      if event.tableName.hasPrefix("item_fts") { index = true }
    }
  }
  func databaseWillCommit() throws {
    let (refuses, first): (Bool, (@Sendable () -> Void)?) = lock.withLock {
      guard index, !item else { return (false, nil) }
      defer { onFirst = nil }
      guard left > 0 else {
        _pieces += 1
        return (false, onFirst)
      }
      left -= 1
      return (true, onFirst)
    }
    first?()
    if refuses { throw Refused() }
  }
  func databaseDidCommit(_ db: Database) { reset() }
  func databaseDidRollback(_ db: Database) { reset() }
  private func reset() { lock.withLock { item = false; index = false } }
}

private final class MovedTime: @unchecked Sendable {
  private let lock = NSLock()
  private var now: TimeInterval = 0, worked: TimeInterval = 0
  private var waiting: [(delay: TimeInterval, due: TimeInterval, work: @Sendable () -> Void)] = []
  private var _started: [TimeInterval] = []

  /// The waits that run now, and all that were ever started.
  var waits: [TimeInterval] { lock.withLock { waiting.map(\.delay) } }
  var started: [TimeInterval] { lock.withLock { _started } }
  var schedule: SearchIndexRebuilder.Schedule {
    { [self] delay, work in
      lock.withLock {
        _started.append(delay)
        waiting.append((delay, now + delay, work))
      }
    }
  }
  /// The clock of the rewrite's deadline: it moves with the waits.
  var uptime: TimeInterval { lock.withLock { now + worked } }
  /// Time that a step took. No wait comes due by it.
  func work(for seconds: TimeInterval) { lock.withLock { worked += seconds } }
  func move(by seconds: TimeInterval) {
    let due = lock.withLock {
      now += seconds
      defer { waiting.removeAll { $0.due <= now } }
      return waiting.filter { $0.due <= now }
    }
    for entry in due { entry.work() }
  }
}
