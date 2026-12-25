import ClipCoreTestSupport
import Foundation
import Testing

@testable import ClipCore

@Suite("What limits would remove, before they are used")
struct LimitsEffectTests {
  static let now = Date(timeIntervalSince1970: 1_800_000_000), day = 86_400.0

  /// Ten clips, a day apart. The oldest is pinned.
  static func filled() throws -> (store: ClipStore, ids: [ItemID]) {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("limits-effect"))
    var ids: [ItemID] = []
    for n in (0..<10).reversed() {
      let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))])
      if case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(now: now - Double(n) * day)) { ids.append(id) }
    }
    try #require(ids.count == 10)
    try store.pin(ids[0])
    return (store, ids)
  }

  static func limits(keep: Int = 1_000, days: Double? = nil, bytes: Int = 1_000_000_000) -> Settings {
    var limits = Settings()
    (limits.historyLimit, limits.ageLimit, limits.diskBudgetBytes) = (keep, days.map { $0 * day }, bytes)
    return limits
  }

  @Test("The number is what then goes, without pins, and counting removes nothing", arguments: [
    (limits(), 0), (limits(keep: 6), 3), (limits(days: 4.5), 4), (limits(keep: 6, days: 4.5), 4), (limits(keep: 2, days: 4.5), 7),
  ])
  func matchesTheLimits(_ limits: Settings, _ goes: Int) throws {
    let (store, ids) = try Self.filled()
    #expect(try store.effect(of: limits, now: Self.now) == .init(clips: goes))
    #expect(try store.missingClips(Set(ids.map(\.rawValue))).isEmpty)
    try store.update { $0 = limits }
    #expect(try store.evict(now: Self.now).evictedItems.count == goes)
    #expect(try store.effect(of: limits, now: Self.now) == .init())
  }

  @Test("A clip on its way out isn't counted again")
  func skipsPendingDeletes() throws {
    let (store, ids) = try Self.filled()
    _ = try store.stageDelete([ids[1]])
    #expect(try store.effect(of: Self.limits(keep: 6, days: 4.5), now: Self.now).clips == 3)
  }

  @Test("Too old by a clock that just jumped: those clips wait, and aren't promised")
  func waitsForTheClock() throws {
    let (store, _) = try Self.filled()
    _ = try store.evict(now: Self.now) // the clock is known
    let jumped = Self.now + 400 * Self.day, limits = Self.limits(keep: 6, days: 30)
    #expect(try store.effect(of: limits, now: jumped) == .init(clips: 3, waiting: 6))
    try store.update { $0 = limits }
    #expect(try store.evict(now: jumped).evictedItems.count == 3)
  }

  @Test("Over the disk budget is said without a number")
  func overBudget() throws {
    let (store, _) = try Self.filled()
    #expect(try store.effect(of: Self.limits(bytes: 1), now: Self.now) == .init(isOverBudget: true))
  }

  @Test("A history of pins alone has nothing to lose")
  func onlyPins() throws {
    let (store, ids) = try Self.filled()
    for id in ids.dropFirst() { try store.pin(id) }
    #expect(try store.effect(of: Self.limits(keep: 0, days: 0, bytes: 1), now: Self.now) == .init())
  }
}
