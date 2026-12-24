import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The Library's counts, `panel_stats` and the stored files' size are kept as running totals. After any
/// mix of copies, second looks, pins, deletes, Undo, clears, limits and writes that fail half way, each
/// must equal a fresh count. The order comes from a seed, so a failure can be repeated.
@Suite("Running totals after any mix of changes")
struct RunningTotalsTests {
  private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }

  private static func reps(_ kind: Int, more: Bool) -> [(String, Provider)] {
    let text = kind % 4 == 0 ? String(repeating: "synthetic \(kind) ", count: 900) : "synthetic \(kind)"
    var reps: [(String, Provider)] = [(PasteboardTypes.plainText, .text(text))]
    if kind % 5 == 0 { reps.append(("com.example.blob", .bytes(Synthetic.bytes(count: 6_000, seed: UInt64(kind) + 1)))) }
    guard more else { return reps }
    switch kind % 3 {
    case 0: reps.append((PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/\(kind).pdf"))))
    case 1: reps.append((PasteboardTypes.rtf, .bytes(Synthetic.rtf("synthetic \(kind)"))))
    default: reps.append((PasteboardTypes.png, .bytes(Synthetic.image(width: 24, height: 24, format: .png, seed: UInt64(kind) + 1))))
    }
    return reps
  }

  private func expectRecount(_ store: ClipStore, _ step: String) throws {
    let known = try store.libraryCategoryCounts(), stats = try store.libraryStats()
    let pending = store.pendingDeleteSnapshot().ids
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: pending) }
    #expect(known == fresh.categories, "\(step): categories")
    // Copies and apps from plain SQL: `LibraryTally` takes staged clips off by the same code each time.
    let staged = Set(pending)
    let rows = try store.db.read { try Row.fetchAll($0, sql: "SELECT id, sourceApp, numberOfCopies FROM item") }
      .filter { !staged.contains($0[0] as String) }
    #expect(stats.totalCopies == rows.reduce(0) { $0 + ($1[2] as Int) }, "\(step): copies")
    #expect(stats.totalItems == fresh.categories.values.reduce(0, +), "\(step): clips")
    #expect(Dictionary(uniqueKeysWithValues: stats.topApps.map { ($0.bundleID, $0.count) }) == Dictionary(grouping: rows) { $0[1] as String }.mapValues(\.count),
            "\(step): apps")
    let (kept, counted) = try store.db.read { db in
      (try Row.fetchAll(db, sql: "SELECT panel, itemCount AS n FROM panel_stats WHERE itemCount <> 0 ORDER BY panel"),
       try Row.fetchAll(db, sql: "SELECT panel, COUNT(*) AS n FROM item GROUP BY panel ORDER BY panel"))
    }
    #expect(kept.map { "\($0[0] as String) \($0[1] as Int)" } == counted.map { "\($0[0] as String) \($0[1] as Int)" }, "\(step): panels")
    // The thumbnails are written later, on a queue of their own, so look until two looks agree.
    var agree = false
    for _ in 0..<50 where !agree {
      let bytes = store.blobs.totalBytes(), again = try store.blobs.usage { $0.map { _ in true } }.bytes
      agree = bytes == again && bytes == store.blobs.totalBytes()
      if !agree { Thread.sleep(forTimeInterval: 0.02) }
    }
    #expect(agree, "\(step): bytes")
  }

  @Test("Equal a recount after every step", arguments: [UInt64(1), 2, 3, 4, 5, 6])
  func equalRecount(seed: UInt64) throws {
    var random = Seeded(state: seed)
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("running-totals-\(seed)"))
    // Stands in for a disk that fills up after the files were written and before the rows are saved.
    try store.db.writeWithoutTransaction { db in
      try db.execute(sql: """
        CREATE TEMP TABLE fault (armed INTEGER NOT NULL);
        INSERT INTO temp.fault VALUES (0);
        CREATE TEMP TRIGGER fail_late AFTER INSERT ON main.item_search WHEN (SELECT armed FROM temp.fault) = 1
          BEGIN SELECT RAISE(ABORT, 'synthetic full disk'); END;
        """)
    }
    func arm(_ on: Bool) throws {
      try store.db.writeWithoutTransaction { try $0.execute(sql: "UPDATE temp.fault SET armed = ?", arguments: [on]) }
    }
    var tokens: [Int] = [], count = 0, failures = 0, joins = 0, evicted = 0
    func ids() throws -> [ItemID] { try store.db.read { try String.fetchAll($0, sql: "SELECT id FROM item ORDER BY rowid").map(ItemID.init) } }
    func copy(_ kind: Int, more: Bool, completing: ItemID? = nil) throws -> ItemID? {
      if completing == nil { count += 1 }
      let context = CaptureContext(frontmostAppBundleID: "com.example.app\(kind % 4)", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(count) * 60))
      return try store.ingest(RecordingSnapshot(changeCount: count, Self.reps(kind, more: more)),
                              polled: PolledCapture(changeCount: count, context: context), completing: completing)?.itemID
    }
    try expectRecount(store, "empty")
    for step in 0..<160 {
      let kind = Int.random(in: 0..<12, using: &random), all = try ids()
      // A clip that waits for its Undo to end can't be pinned or deleted.
      let staged = Set(store.pendingDeleteSnapshot().ids)
      let some = all.filter { !staged.contains($0.rawValue) }.randomElement(using: &random)
      let what: String
      switch Int.random(in: 0..<100, using: &random) {
      case 0..<38: what = "copy"; _ = try copy(kind, more: Bool.random(using: &random))
      case 38..<50:
        what = "second look"
        if let half = try copy(kind, more: false) { _ = try copy(kind, more: true, completing: half) }
      case 50..<58:
        what = "failed copy"
        try arm(true)
        do { _ = try copy(kind, more: true) } catch { failures += 1 }
        try arm(false)
      case 58..<64: what = "pin"; if let some { try store.pin(some) }
      case 64..<67: what = "unpin"; if let some { try store.unpin(some) }
      case 67..<77: what = "stage"; if !all.isEmpty { tokens.append(try store.stageDelete(Array(all.shuffled(using: &random).prefix(3)))) }
      case 77..<86:
        what = "undo"
        if let token = tokens.popLast() { _ = try store.undoStagedDelete(token: token) { joins += $0.count } }
      case 86..<89: what = "commit"; if !tokens.isEmpty { _ = try store.commitStagedDelete(token: tokens.removeFirst()) }
      case 89..<92: what = "delete"; if let some { try store.delete(some) }
      case 92..<97:
        what = "limit"
        let limit = max(4, all.count - 3)
        try store.update { $0.historyLimit = limit }
        let unpinned = try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item WHERE pinOrder IS NULL") } ?? 0
        let gone = try store.enforceLimits(now: Date(timeIntervalSince1970: 1_800_000_000)).count
        #expect(gone == max(0, unpinned - limit), "step \(step): evicted")
        evicted += gone
      case 97..<98: what = "last hour"; try store.deleteLastHour(endingAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(count) * 60))
      case 98..<99: what = "clear"; try store.clearHistory()
      default: what = "clear all"; try store.clearAll()
      }
      try expectRecount(store, "seed \(seed), step \(step), \(what)")
    }
    print("running totals: seed \(seed), \(failures) failed writes, \(joins) joined, \(evicted) evicted")
    #expect(failures > 0 && evicted > 0)
  }
}
