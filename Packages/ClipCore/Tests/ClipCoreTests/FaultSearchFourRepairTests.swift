@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// T441: the repairs of four faults that T434's search found. All content is made up.
@Suite("Repairs of fault search 4")
struct FaultSearchFourRepairTests {
  // MARK: Ignored apps

  /// macOS treats bundle identifiers as the same whatever their case. Settings takes them typed by hand.
  @Test("a listed app counts whatever the case of its identifier, in both list modes", arguments: [false, true])
  func listedAppInAnotherCase(onlyListed: Bool) throws {
    var settings = Settings()
    settings.ignoredApps = ["com.example.secrets", "COM.Example.Upper"]
    settings.ignoreAllAppsExceptListed = onlyListed
    let store = try freshStore(settings), clock = Clock()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    for (n, app) in ["com.example.secrets", "com.example.Secrets", "com.example.upper"].enumerated() {
      let front = try store.copyText("in front \(n)", clock: clock, app: app)
      let named = try store.copy([(T.plainText, .text("named \(n)")), (T.source, .text(app))], app: "com.example.front", clock: clock).0
      #expect((front == .skipped(.ignoredApp)) == !onlyListed, "\(app) in front")
      #expect((named == .skipped(.ignoredApp)) == !onlyListed, "\(app) named by the copy")
    }
    let other = try store.copyText("another app", clock: clock, app: "com.example.secrets2")
    #expect((other == .skipped(.ignoredApp)) == onlyListed)
    #expect(store.settings.ignoredApps == ["com.example.secrets", "COM.Example.Upper"], "the list stays as it was typed")
  }

  // MARK: A clock that is far ahead

  private static let start = Date(timeIntervalSince1970: 1_800_000_000), day: TimeInterval = 86_400

  /// Hours that go by without waiting for them.
  private final class Ticks: @unchecked Sendable {
    private let lock = NSLock(), start = ContinuousClock.now
    private var seconds = 0.0
    func pass(_ time: TimeInterval) { lock.withLock { seconds += time } }
    var now: ContinuousClock.Instant { lock.withLock { start + .seconds(seconds) } }
  }

  private func save(_ store: ClipStore, _ text: String, _ date: Date) throws -> ItemID {
    try #require(try store.ingest(RecordingSnapshot(changeCount: 1, [(T.plainText, .text(text))]),
                                  context: CaptureContext(frontmostAppBundleID: "com.example.app", now: date)).itemID)
  }

  /// Five clips and Expire at 30 days. Its limits were checked once, at `start` + 10 s.
  private func storeWithExpire(_ ticks: Ticks) throws -> ClipStore {
    var settings = Settings()
    settings.ageLimit = 30 * Self.day
    let store = try freshStore(settings)
    store.steadyClock.ticks = { ticks.now }
    for n in 0..<5 { _ = try save(store, "clip \(n)", Self.start + Double(n)) }
    #expect(try store.enforceLimits(now: Self.start + 10).isEmpty) // control
    return store
  }

  @Test("a clock that is years ahead for a moment costs no clips, also with a copy or a restart meanwhile")
  func clockAhead() throws {
    let ticks = Ticks()
    var store = try storeWithExpire(ticks)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let wrong = Self.start + 5 * 365 * Self.day
    #expect(try store.enforceLimits(now: wrong).isEmpty)
    ticks.pass(600)
    _ = try save(store, "made meanwhile", wrong + 600)
    #expect(try store.enforceLimits(now: wrong + 600).isEmpty)
    store = try ClipStore(directory: store.directory, settings: store.settings)
    store.steadyClock.ticks = { ticks.now }
    #expect(try store.enforceLimits(now: wrong + 610).isEmpty, "after a restart")
    ticks.pass(1_200)
    #expect(try store.enforceLimits(now: Self.start + 1_810).isEmpty, "the clock is right again")
    // The time ahead doesn't count towards the next one.
    ticks.pass(3_000)
    #expect(try store.enforceLimits(now: wrong + 4_810).isEmpty)
    #expect(try store.allItems(.text).count == 6)
  }

  @Test("a Mac that was off for months expires its clips an hour later")
  func offForMonths() throws {
    let ticks = Ticks()
    var store = try storeWithExpire(ticks)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    store = try ClipStore(directory: store.directory, settings: store.settings)
    store.steadyClock.ticks = { ticks.now }
    let later = Self.start + 90 * Self.day
    #expect(try store.enforceLimits(now: later).isEmpty)
    ticks.pass(3_500)
    #expect(try store.enforceLimits(now: later + 3_500).isEmpty)
    ticks.pass(200)
    #expect(try store.enforceLimits(now: later + 3_700).count == 5)
  }

  @Test("time that really went by, awake or asleep, expires clips at once")
  func timeGoesBy() throws {
    let ticks = Ticks(), store = try storeWithExpire(ticks)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    ticks.pass(40 * Self.day)
    #expect(try store.enforceLimits(now: Self.start + 40 * Self.day).count == 5)
  }

  @Test("the count limit doesn't wait for the clock")
  func countLimitWithAWrongClock() throws {
    let store = try storeWithExpire(Ticks())
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try store.update { $0.historyLimit = 3 }
    #expect(try store.enforceLimits(now: Self.start + 5 * 365 * Self.day).count == 2)
  }

  // MARK: A clock that is behind

  @Test("copies made while the clock is behind go in the order they came", arguments: [false, true])
  func clockBehind(copiedAgain: Bool) throws {
    var settings = Settings()
    settings.historyLimit = 5
    let store = try freshStore(settings), wrong = Self.start - 365 * Self.day
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var clips: [ItemID] = []
    for n in 0..<5 { clips.append(try save(store, "clip \(n)", Self.start + Double(n))) }
    // Copying the oldest clip again makes it the newest.
    let first = try save(store, copiedAgain ? "clip 0" : "wrong 0", wrong)
    #expect(try store.enforceLimits(now: wrong) == (copiedAgain ? [] : [clips[0]]))
    #expect(try store.summary(first).lastCopiedAt == wrong, "the date shown is the clock's")
    let second = try save(store, "wrong 1", wrong + 1)
    #expect(try store.enforceLimits(now: wrong + 1) == [clips[1]])
    // The clock is right again. The clips from before still go first, then these two.
    var gone: [ItemID] = []
    for n in 0..<6 {
      _ = try save(store, "right \(n)", Self.start + 100 + Double(n))
      gone += try store.enforceLimits(now: Self.start + 100 + Double(n))
    }
    #expect(Array(gone.prefix(5)) == [clips[2], clips[3], clips[4], first, second])
  }

  @Test("a copy dated a few ms too early is forgotten once it is in order again, and when it is pinned or deleted")
  func misdatedAreForgotten() throws {
    var settings = Settings()
    settings.historyLimit = 5
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var clips: [ItemID] = []
    for n in 0..<4 { clips.append(try save(store, "clip \(n)", Self.start + Double(n))) }
    let early = try save(store, "early", Self.start + 2.995)
    #expect(store.misdated.map(\.id) == [early.rawValue])
    var gone: [ItemID] = []
    for n in 0..<6 {
      _ = try save(store, "later \(n)", Self.start + 10 + Double(n))
      gone += try store.enforceLimits(now: Self.start + 10 + Double(n))
    }
    #expect(Array(gone.prefix(5)) == clips + [early])
    #expect(store.misdated.isEmpty)

    for pins in [true, false] {
      let other = try save(store, "early again \(pins)", Self.start + 14.5)
      #expect(store.misdated.map(\.id) == [other.rawValue])
      if pins { try store.pin(other) } else { try store.delete(other) }
      for n in 0..<2 { _ = try save(store, "more \(pins) \(n)", Self.start + (pins ? 20 : 30) + Double(n)) }
      _ = try store.enforceLimits(now: Self.start + 40)
      #expect(store.misdated.isEmpty, "pinned: \(pins)")
    }
  }

  @Test("copies made after one from the future go in order, also when that one is deleted")
  func futureClipDeleted() throws {
    var settings = Settings()
    settings.historyLimit = 4
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let future = try save(store, "from the future", Self.start + 365 * Self.day)
    var copies: [ItemID] = []
    for n in 0..<3 { copies.append(try save(store, "copy \(n)", Self.start + Double(n))) }
    #expect(store.misdated.count == 3)
    try store.delete(future)
    var gone: [ItemID] = []
    for n in 3..<12 {
      copies.append(try save(store, "copy \(n)", Self.start + Double(n)))
      gone += try store.enforceLimits(now: Self.start + Double(n))
    }
    #expect(gone == Array(copies.prefix(8)))
    #expect(store.misdated.isEmpty)
  }

  @Test("one misdated copy doesn't make a cut for a lower budget slower")
  func stepsWithAMisdatedCopy() throws {
    func steps(misdated: Bool) throws -> (steps: Int, gone: Int) {
      var settings = Settings()
      settings.historyLimit = 100_000
      let store = try freshStore(settings), count = 12_000, start = Self.start.timeIntervalSince1970
      defer { try? FileManager.default.removeItem(at: store.directory) }
      try store.db.write { db in
        for n in 0..<count {
          let id = "clip \(n)", text = "synthetic clip \(n)", at = start + Double(n)
          try db.execute(sql: """
            INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, contentHash) VALUES (?, 'text', ?, ?, ?, ?)
            """, arguments: [id, text, at, at, "hash \(n)"])
          try db.execute(sql: "INSERT INTO representation (itemId, ord, type, data) VALUES (?, 0, ?, ?)",
                         arguments: [id, T.plainText, Data(repeating: 0x78, count: 3_000)])
          try SearchIndex.write(db, itemID: id, text: text)
        }
      }
      // As after a clock correction of 5 ms, or on time.
      _ = try save(store, "one more", Date(timeIntervalSince1970: start + Double(count) - 1 + (misdated ? -0.005 : 0.005)))
      #expect(store.misdated.count == (misdated ? 1 : 0))
      _ = try store.enforceLimits(now: Self.start + Double(count))
      let budget = try store.libraryStorageBytes() - 24_000_000
      try store.update { $0.diskBudgetBytes = budget }
      var pass = ClipStore.LimitsPass(), steps = 1
      while try store.stepLimits(&pass, now: Self.start + Double(count)) { steps += 1 }
      #expect(try store.libraryStorageBytes() <= budget)
      return (steps, pass.evicted.count)
    }
    let without = try steps(misdated: false), with = try steps(misdated: true)
    #expect(abs(with.steps - without.steps) <= 1, "\(with), \(without)")
    #expect(abs(with.gone - without.gone) <= without.gone / 50, "\(with), \(without)")
    #expect(with.gone > 2_000 && with.steps < 100, "\(with)")
  }

  // MARK: The file with the last time

  @Test("the file holds one time, for the owner only, and a benchmark store with it opens again")
  func lastTimeFile() throws {
    let folder = try makeTemporaryStoreDirectory(), bench = folder.appendingPathComponent("bench")
    defer { try? FileManager.default.removeItem(at: folder) }
    let elsewhere = folder.appendingPathComponent("ordinary")
    do {
      let lease = try BenchStoreLease.seed(at: bench, protecting: elsewhere), store = try ClipStore(directory: bench)
      _ = try save(store, "synthetic", Self.start)
      _ = try store.enforceLimits(now: Self.start)
      try store.clearAll()
      try lease.markReady(itemCount: 0)
    }
    let file = bench.appendingPathComponent(".last-time")
    #expect(try Double(String(contentsOf: file, encoding: .utf8)) == Self.start.timeIntervalSince1970)
    #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    do { _ = try BenchStoreLease.open(at: bench, protecting: elsewhere) }
    _ = try BenchStoreLease.seed(at: bench, protecting: elsewhere)
    #expect(!FileManager.default.fileExists(atPath: file.path), "a new seed starts without it")
  }

  @Test("a clip that is really too old expires before one that isn't, whatever the clock was")
  func expiryUsesTheDate() throws {
    var settings = Settings()
    settings.ageLimit = 30 * Self.day
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let new = try save(store, "dated today", Self.start)
    let old = try save(store, "dated a year ago", Self.start - 365 * Self.day)
    #expect(try store.enforceLimits(now: Self.start + 1) == [old])
    #expect(try store.summary(new).id == new)
  }

  // MARK: Pins and the disk budget

  private static let budget = 10_000_000, share = budget / 10

  /// A clip with files of `kilobytes` in all.
  private func big(_ store: ClipStore, _ clock: Clock, _ kilobytes: Int, seed: Int) throws -> ItemID {
    var entries: [(String, Provider)] = [(T.plainText, .text("big \(seed)"))], left = kilobytes, part = 0
    while left > 0 {
      let size = min(left, 950)
      entries.append(("com.example.big.\(part)", .bytes(Synthetic.bytes(count: size * 1_000, seed: UInt64(seed * 100 + part)))))
      left -= size
      part += 1
    }
    return try #require(try store.copy(entries, clock: clock).0.itemID)
  }

  /// A store with `pinned` kilobytes in pins, 3,800 at most in each.
  private func storeWithPins(_ pinned: Int, _ clock: Clock, budget: Int = Self.budget) throws -> (ClipStore, Set<ItemID>) {
    var settings = Settings(), pins: Set<ItemID> = [], left = pinned
    settings.diskBudgetBytes = budget
    let store = try freshStore(settings)
    while left > 0 {
      let id = try big(store, clock, min(left, 3_800), seed: 1_000 + pins.count)
      try store.pin(id)
      pins.insert(id)
      left -= 3_800
    }
    return (store, pins)
  }

  private func left(_ store: ClipStore) throws -> Set<ItemID> { Set(try store.allItems(.text).map(\.id)) }

  @Test("with pins at or over the disk budget, new copies stay", arguments: [9_500, 12_000])
  func newCopiesBesidePins(pinned: Int) throws {
    let clock = Clock(), (store, pins) = try storeWithPins(pinned, clock)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var copies: Set<ItemID> = []
    for n in 0..<5 {
      copies.insert(try #require(try store.copyText("new copy \(n)", clock: clock).itemID))
      #expect(try store.enforceLimits(now: clock.now).isEmpty, "copy \(n)")
    }
    #expect(try left(store) == pins.union(copies))
    #expect(try store.pinnedBytes() >= pinned * 1_000)
  }

  @Test("beside pins over the budget, the other clips keep to a tenth of it, oldest first")
  func shareHolds() throws {
    let clock = Clock(), (store, pins) = try storeWithPins(12_000, clock)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var copies: [ItemID] = []
    for n in 0..<20 {
      copies.append(try big(store, clock, 100, seed: n))
      _ = try store.enforceLimits(now: clock.now)
    }
    let stay = try left(store).subtracting(pins)
    #expect(try left(store).isSuperset(of: pins))
    #expect(stay == Set(copies.suffix(stay.count)), "the oldest go first")
    #expect((4...9).contains(stay.count), "\(stay.count) of 100 KB each in \(Self.share) bytes")
    #expect(try store.libraryStorageBytes() <= store.pinnedBytes() + Self.share)
    // One clip larger than the share still goes, and only it is too much.
    let huge = try big(store, clock, 1_500, seed: 99)
    #expect(try store.enforceLimits(now: clock.now).contains(huge))
  }

  @Test("with few pins the budget itself is the limit, as before")
  func fewPins() throws {
    let clock = Clock(), (store, pins) = try storeWithPins(1_000, clock)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var copies: [ItemID] = []
    for n in 0..<30 { copies.append(try big(store, clock, 500, seed: n)) }
    _ = try store.enforceLimits(now: clock.now)
    let stay = try left(store).subtracting(pins), used = try store.libraryStorageBytes()
    #expect(used <= Self.budget && used > Self.budget - 550_000, "\(used)")
    #expect(stay == Set(copies.suffix(stay.count)))
  }

  @Test("a budget of 0 keeps only the pins")
  func budgetOfNothing() throws {
    let clock = Clock(), (store, pins) = try storeWithPins(1_000, clock, budget: 0)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try store.copyText("goes", clock: clock)
    _ = try store.enforceLimits(now: clock.now)
    #expect(try left(store) == pins)
  }

  @Test("Pinned bytes are the files once each, their thumbnails and the short texts")
  func pinnedBytes() throws {
    let store = try freshStore(), clock = Clock()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let shared = Synthetic.bytes(count: 50_000, seed: 7)
    func copy(_ text: String) throws -> ItemID {
      try #require(try store.copy([(T.plainText, .text(text)), ("com.example.shared", .bytes(shared))], clock: clock).0.itemID)
    }
    let first = try copy("12345"), second = try copy("1234567")
    _ = try copy("not pinned")
    #expect(try store.pinnedBytes() == 0)
    try store.pin(first)
    try store.pin(second)
    #expect(try store.pinnedBytes() == 50_012)
    #expect(try !store.pinsFillBudget())
    try store.update { $0.diskBudgetBytes = 55_000 }
    #expect(try store.pinsFillBudget())
  }
}
