import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import ImageIO
import Testing

@Suite("Copying identical content after clearing history")
struct CopyAfterClearTests {
  enum ClearScenario: CaseIterable {
    case history, allUnpinned, allPinned

    func clear(_ store: ClipStore) throws {
      switch self {
      case .history: try store.clearHistory()
      case .allUnpinned, .allPinned: try store.clearAll()
      }
    }
  }

  @Test("Re-copying cleared text stores a new, searchable item at the top", arguments: ClearScenario.allCases)
  func text(_ scenario: ClearScenario) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let marker = "Synthetic recopy marker"
    let control = try #require(store.copyText("Synthetic control pin", clock: clock).itemID)
    try store.pin(control)

    let original = try #require(store.copyText(marker, clock: clock).itemID)
    if scenario == .allPinned { try store.pin(original) }
    try store.recordOwnWrite(itemID: original, changeCount: clock.tick().0)
    try expectIndex(in: store, for: [control, original])

    try scenario.clear(store)
    let survivors = scenario == .history ? [control] : []
    #expect(try store.page(.text).items.map(\.id) == survivors)
    try expectIndex(in: store, for: survivors)

    let outcome = try store.copyText(marker, clock: clock)
    let fresh = try #require(outcome.itemID)
    #expect(outcome == .stored(fresh))
    #expect(fresh != original)
    #expect(try store.page(.text).items.map(\.id) == [fresh] + survivors)
    #expect(try store.pins(.text).map(\.id) == survivors)
    let summary = try store.summary(fresh)
    #expect(summary.numberOfCopies == 1)
    #expect(summary.firstCopiedAt == clock.now)
    let results = try store.search("recopy", in: .text)
    #expect(results.pins.isEmpty)
    #expect(results.unpinned.items.map(\.id) == [fresh])
    try expectIndex(in: store, for: [fresh] + survivors)
  }

  @Test("Re-copying a cleared PNG restores its blob and a decodable thumbnail", arguments: ClearScenario.allCases)
  func image(_ scenario: ClearScenario) async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let png = Synthetic.image(width: 320, height: 160, format: .png, seed: 139)

    let original = try #require(store.copy([(T.png, .bytes(png))], clock: clock).0.itemID)
    if scenario == .allPinned { try store.pin(original) }
    try await store.drainBackgroundWork()
    let originalThumbnail = try #require(try store.thumbnailURL(original))
    #expect(try store.diskUsage().blobFileCount == 1)
    try expectIndex(in: store, for: [original])

    try scenario.clear(store)
    #expect(try store.page(.images).items.isEmpty)
    let clearedUsage = try store.diskUsage()
    #expect(clearedUsage.blobFileCount == 0)
    #expect(clearedUsage.orphanBlobCount == 0)
    #expect(!FileManager.default.fileExists(atPath: originalThumbnail.path))
    try expectIndex(in: store, for: [])

    let outcome = try store.copy([(T.png, .bytes(png))], clock: clock).0
    try await store.drainBackgroundWork()
    let fresh = try #require(outcome.itemID)
    #expect(outcome == .stored(fresh))
    #expect(fresh != original)
    #expect(try store.page(.images).items.map(\.id) == [fresh])
    #expect(try store.pins(.images).isEmpty)
    let representations = try store.representations(fresh)
    let bytesMatch = representations.first?.data == png
    #expect(representations.map(\.type) == [T.png])
    #expect(bytesMatch)
    let restoredUsage = try store.diskUsage()
    #expect(restoredUsage.blobFileCount == 1)
    #expect(restoredUsage.orphanBlobCount == 0)
    try expectIndex(in: store, for: [fresh])

    let thumbnail = try #require(try store.thumbnailURL(fresh))
    let source = try #require(CGImageSourceCreateWithURL(thumbnail as CFURL, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == 256)
    #expect(decoded.height == 128)
  }

  private func expectIndex(in store: ClipStore, for ids: [ItemID]) throws {
    var configuration = Configuration()
    configuration.readonly = true
    let reader = try DatabaseQueue(
      path: store.directory.appendingPathComponent("orbit.sqlite").path, configuration: configuration
    )
    try reader.read { db in
      // Public search joins back to live items, so it cannot reveal orphan index rows.
      let indexedIDs = try String.fetchAll(db, sql: "SELECT itemId FROM item_search ORDER BY itemId")
      let mappedRows = try Int64.fetchAll(db, sql: "SELECT ftsRowid FROM item_search ORDER BY ftsRowid")
      let indexedRows = try Int64.fetchAll(db, sql: "SELECT rowid FROM item_fts ORDER BY rowid")
      #expect(indexedIDs == ids.map(\.rawValue).sorted())
      #expect(indexedRows == mappedRows)
    }
  }
}
