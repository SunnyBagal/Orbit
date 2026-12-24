import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// The stored files' size, kept without listing them, against what is on disk.
@Suite("Stored size")
struct StoredSizeTests {
  @Test("The running size of the stored files stays equal to what is on disk")
  func runningSizeStaysExact() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    func expectExact(_ step: String) throws {
      let files = try store.diskUsage()
      #expect(store.blobs.totalBytes() == files.blobBytes, "\(step)")
    }
    try expectExact("empty")
    var ids: [ItemID] = []
    for index in 0..<4 {
      let bytes = Synthetic.bytes(count: 20_000 + index, seed: UInt64(index) + 1)
      ids.append(try #require(try store.copy([
        (T.plainText, .text("synthetic size item \(index)")), ("com.example.blob", .bytes(bytes)),
      ], clock: clock).0.itemID))
    }
    try expectExact("copies")
    _ = try store.copy([
      (T.plainText, .text("synthetic size item 0")), ("com.example.blob", .bytes(Synthetic.bytes(count: 20_000, seed: 1))),
    ], clock: clock)
    try expectExact("the same copy again")
    let image = try #require(try store.copy([
      (T.png, .bytes(Synthetic.image(width: 640, height: 480, format: .png, seed: 9)))], clock: clock).0.itemID)
    _ = try await store.waitForThumbnail(image)
    try expectExact("an image and its thumbnail")
    try store.delete(image)
    try store.delete(ids[1])
    try expectExact("deletes")
    try store.clearAll()
    try expectExact("clear all")
  }
}
