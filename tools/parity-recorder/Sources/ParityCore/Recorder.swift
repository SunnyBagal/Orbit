import Foundation

/// A copy one tool stored that hasn't been paired yet. Its bytes stay in memory until the copy
/// is compared, then are dropped.
public struct Pending: Sendable {
  public let item: StoredItem
  public let representations: [Representation]
  public let ownWriteTouch: Bool

  public init(item: StoredItem, representations: [Representation], ownWriteTouch: Bool = false) {
    self.item = item
    self.representations = representations
    self.ownWriteTouch = ownWriteTouch
  }

  var plainText: Data? { representations.first { $0.uti == OrbitTypes.plainText }?.bytes }
}

public enum Pairing {
  /// Pairs Orbit and Maccy copies of the same event: last copied within `window` seconds of
  /// each other, closest first, preferring pairs whose plain text is byte-equal. Each copy
  /// joins at most one pair. Returns index pairs (ours, theirs).
  public static func match(ours: [Pending], theirs: [Pending], window: Double) -> [(Int, Int)] {
    var candidates: [(ours: Int, theirs: Int, sameText: Bool, gap: Double)] = []
    for (i, mine) in ours.enumerated() {
      for (j, other) in theirs.enumerated() {
        let gap = abs(mine.item.lastCopied - other.item.lastCopied)
        guard gap <= window else { continue }
        let sameText = mine.plainText != nil && mine.plainText == other.plainText
        candidates.append((i, j, sameText, gap))
      }
    }
    candidates.sort { ($0.sameText ? 0 : 1, $0.gap, $0.ours, $0.theirs) < ($1.sameText ? 0 : 1, $1.gap, $1.ours, $1.theirs) }
    var usedOurs = Set<Int>()
    var usedTheirs = Set<Int>()
    var pairs: [(Int, Int)] = []
    for candidate in candidates where !usedOurs.contains(candidate.ours) && !usedTheirs.contains(candidate.theirs) {
      usedOurs.insert(candidate.ours)
      usedTheirs.insert(candidate.theirs)
      pairs.append((candidate.ours, candidate.theirs))
    }
    return pairs.sorted { $0.0 < $1.0 }
  }
}

/// The shadow-week loop body: each `pass` reads the copies both stores gained, pairs them,
/// and appends a record per difference. A copy one store gained and the other didn't within
/// `grace` seconds becomes a `keep` record.
public final class Recorder {
  public let window: Double
  public let grace: Double
  private let ours: HistoryStore
  private let theirs: HistoryStore
  private let sink: RecordSink
  private var oursMark: Double
  private var theirsMark: Double
  /// Orbit item IDs and copy counts the recorder has seen (shape only), to tell an own-write
  /// touch (DD-14) from a new copy or a re-copy.
  private var seenCopies: [String: Int]
  private var pendingOurs: [Pending] = []
  private var pendingTheirs: [Pending] = []
  private var sequence = 0
  public private(set) var written = 0

  /// Records copies last copied after `since` (Unix seconds). `knownCopies` is Orbit's
  /// items' copy counts at start, so touches of older items are recognised too.
  public init(ours: HistoryStore, theirs: HistoryStore, sink: RecordSink, since: Double,
              knownCopies: [String: Int] = [:], window: Double = 3, grace: Double = 15) {
    self.ours = ours
    self.theirs = theirs
    self.sink = sink
    oursMark = since
    theirsMark = since
    seenCopies = knownCopies
    self.window = window
    self.grace = grace
  }

  /// One pass at `now` (Unix seconds). Returns the records it appended.
  @discardableResult
  public func pass(now: Double) throws -> Int {
    let before = written
    for item in try fetch(ours, after: &oursMark) {
      let touch = seenCopies[item.key] == item.copies
      seenCopies[item.key] = item.copies
      pendingOurs.removeAll { $0.item.key == item.key }
      pendingOurs.append(Pending(item: item, representations: try ours.representations(of: item), ownWriteTouch: touch))
    }
    for item in try fetch(theirs, after: &theirsMark) {
      pendingTheirs.removeAll { $0.item.key == item.key }
      pendingTheirs.append(Pending(item: item, representations: try theirs.representations(of: item)))
    }

    let pairs = Pairing.match(ours: pendingOurs, theirs: pendingTheirs, window: window)
    for (i, j) in pairs {
      let mine = try capture(pendingOurs[i], in: ours)
      let other = try capture(pendingTheirs[j], in: theirs)
      let id = eventID(min(mine.item.lastCopied, other.item.lastCopied))
      for record in Comparator.records(eventID: id, ours: mine, theirs: other) { try emit(record) }
    }
    let pairedOurs = Set(pairs.map(\.0))
    let pairedTheirs = Set(pairs.map(\.1))
    pendingOurs = try expire(pendingOurs, paired: pairedOurs, now: now, store: ours, isOurs: true)
    pendingTheirs = try expire(pendingTheirs, paired: pairedTheirs, now: now, store: theirs, isOurs: false)
    return written - before
  }

  private func fetch(_ store: HistoryStore, after mark: inout Double) throws -> [StoredItem] {
    var all: [StoredItem] = []
    for _ in 0..<20 {
      let page = try store.items(after: mark)
      all += page
      if let last = page.last { mark = max(mark, last.lastCopied) }
      if page.count < 50 { break }
    }
    return all
  }

  private func capture(_ pending: Pending, in store: HistoryStore) throws -> Capture {
    Capture(item: pending.item, representations: pending.representations,
            position: pending.item.pinned ? 0 : try store.position(of: pending.item), ownWriteTouch: pending.ownWriteTouch)
  }

  /// Drops paired copies; unpaired ones older than `grace` become `keep` records.
  private func expire(_ pending: [Pending], paired: Set<Int>, now: Double, store: HistoryStore, isOurs: Bool) throws -> [Pending] {
    var kept: [Pending] = []
    for (index, entry) in pending.enumerated() where !paired.contains(index) {
      guard now - entry.item.lastCopied > grace else {
        kept.append(entry)
        continue
      }
      let alone = try capture(entry, in: store)
      let id = eventID(entry.item.lastCopied)
      if let record = Comparator.keepRecord(eventID: id, ours: isOurs ? alone : nil, theirs: isOurs ? nil : alone) {
        try emit(record)
      }
    }
    return kept
  }

  private func eventID(_ lastCopied: Double) -> String {
    sequence += 1
    return "\(Int64((lastCopied * 1000).rounded()))-\(sequence)"
  }

  private func emit(_ record: DiffRecord) throws {
    try sink.append(record)
    written += 1
  }
}
