import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Image preparation failure drop recording")
struct ImageConversionDropTests {
  @Test("Corrupt TIFF-only copy records conversionFailed drop and skips with noUsableRepresentation")
  func corruptTiffOnlyRecordsConversionFailed() throws {
    let store = try freshStore()
    let corruptTiff = Data("not-a-valid-tiff-payload".utf8)
    let snapshot = RecordingSnapshot(changeCount: 1, [
      (T.tiff, .bytes(corruptTiff)),
    ])

    let outcome = try store.ingest(snapshot, context: CaptureContext())
    #expect(outcome == IngestOutcome.skipped(.noUsableRepresentation))

    let dropped = try store.lastDroppedRepresentations()
    #expect(dropped.count == 1)
    let first = try #require(dropped.first)
    #expect(first.type == T.tiff)
    #expect(first.byteCount == corruptTiff.count)
    #expect(first.reason == .conversionFailed)
  }

  @Test("Corrupt TIFF alongside plain text records conversionFailed while storing the text")
  func corruptTiffWithPlainTextKeepsTextAndRecordsDrop() throws {
    let store = try freshStore()
    let corruptTiff = Data("bad-tiff-bytes".utf8)
    let snapshot = RecordingSnapshot(changeCount: 1, [
      (T.tiff, .bytes(corruptTiff)),
      (T.plainText, .text("fallback plain text")),
    ])

    let outcome = try store.ingest(snapshot, context: CaptureContext())
    let id = try #require(outcome.itemID)
    #expect(try store.summary(id).panel == .text)
    #expect(try store.summary(id).title == "fallback plain text")

    let dropped = try store.lastDroppedRepresentations()
    #expect(dropped.count == 1)
    let first = try #require(dropped.first)
    #expect(first.type == T.tiff)
    #expect(first.byteCount == corruptTiff.count)
    #expect(first.reason == .conversionFailed)
  }
}
