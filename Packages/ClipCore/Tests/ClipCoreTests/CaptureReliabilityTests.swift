import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Capture reliability: startup ingest and image format fallback")
struct CaptureReliabilityTests {
  @Test("ingestInitial stores unseen content once and ignores already-stored content without bumping counts or timestamps")
  func ingestInitialDoesNotDuplicateOrTouchExistingItem() throws {
    let store = try freshStore()
    let t1 = Date(timeIntervalSince1970: 1_000)
    let t2 = Date(timeIntervalSince1970: 5_000)

    let first = RecordingSnapshot(changeCount: 1, [
      (T.plainText, .text("copied before relaunch")),
    ])
    let initialOutcome = try store.ingestInitial(first, context: CaptureContext(frontmostAppBundleID: "com.example.a", now: t1))
    let id = try #require(initialOutcome?.itemID)
    #expect(initialOutcome == .stored(id))

    let repeatSnapshot = RecordingSnapshot(changeCount: 2, [
      (T.plainText, .text("copied before relaunch")),
    ])
    let repeatedOutcome = try store.ingestInitial(repeatSnapshot, context: CaptureContext(frontmostAppBundleID: "com.example.b", now: t2))
    #expect(repeatedOutcome == nil)

    let summary = try store.summary(id)
    #expect(summary.numberOfCopies == 1)
    #expect(summary.lastCopiedAt == t1)
    #expect(summary.sourceApp == "com.example.a")
    #expect(try store.page(.text).items.count == 1)
  }

  @Test("ingestInitial respects privacy markers and does not consume ignoreNextCopy")
  func ingestInitialRespectsPrivacyAndIgnoreNext() throws {
    let store = try freshStore()
    let concealed = RecordingSnapshot(changeCount: 1, [
      (T.concealed, .bytes(Data())),
      (T.plainText, .text("secret-value")),
    ])
    #expect(try store.ingestInitial(concealed, context: CaptureContext()) == .skipped(.concealed))
    #expect(try store.page(.text).items.isEmpty)

    try store.update { $0.ignoreNextCopy = true }
    let plain = RecordingSnapshot(changeCount: 2, [(T.plainText, .text("pending"))])
    #expect(try store.ingestInitial(plain, context: CaptureContext()) == .skipped(.ignoreNext))
    #expect(store.settings.ignoreNextCopy == true)
  }

  @Test("Image capture falls back to next offered image type when preferred type is empty or corrupt")
  func imageCaptureFallsBackWhenPreferredImageFails() throws {
    let store = try freshStore()
    let validTiff = Synthetic.image(width: 24, height: 18, format: .tiff, seed: 7)

    // Case 1: Empty PNG alongside valid TIFF falls back to TIFF and stores the image.
    let emptyPngSnapshot = RecordingSnapshot(changeCount: 1, [
      (T.png, .bytes(Data())),
      (T.tiff, .bytes(validTiff)),
    ])
    let outcome1 = try store.ingest(emptyPngSnapshot, context: CaptureContext())
    let id1 = try #require(outcome1.itemID)
    #expect(try store.summary(id1).panel == .images)
    #expect(emptyPngSnapshot.readTypes == [T.png, T.tiff])

    // Case 2: Corrupt PNG alongside valid TIFF records conversionFailed and falls back to TIFF.
    let validTiff2 = Synthetic.image(width: 30, height: 20, format: .tiff, seed: 9)
    let corruptPngSnapshot = RecordingSnapshot(changeCount: 2, [
      (T.png, .bytes(Data("not-a-png".utf8))),
      (T.tiff, .bytes(validTiff2)),
    ])
    let outcome2 = try store.ingest(corruptPngSnapshot, context: CaptureContext())
    let id2 = try #require(outcome2.itemID)
    #expect(try store.summary(id2).panel == .images)
    #expect(corruptPngSnapshot.readTypes == [T.png, T.tiff])
    let dropped = try store.lastDroppedRepresentations()
    #expect(dropped.contains { $0.type == T.png && $0.reason == .conversionFailed })
  }

  @Test("Image capture still reads strictly one image type when preferred type succeeds")
  func imageCaptureReadsOnlyPreferredTypeWhenValid() throws {
    let store = try freshStore()
    let validPng = Synthetic.image(width: 20, height: 20, format: .png, seed: 3)
    let validTiff = Synthetic.image(width: 20, height: 20, format: .tiff, seed: 3)
    let snapshot = RecordingSnapshot(changeCount: 1, [
      (T.png, .bytes(validPng)),
      (T.tiff, .bytes(validTiff)),
    ])
    let outcome = try store.ingest(snapshot, context: CaptureContext())
    let id = try #require(outcome.itemID)
    #expect(try store.summary(id).panel == .images)
    #expect(snapshot.readTypes == [T.png])
  }
}
