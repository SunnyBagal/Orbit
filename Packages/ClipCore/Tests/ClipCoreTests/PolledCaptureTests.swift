import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Capture polls `changeCount` and records the frontmost app on the main thread, then
/// takes the snapshot later on its queue. If the pasteboard changed in between, the
/// recorded frontmost app belongs to a different copy, so that snapshot must be dropped:
/// the next poll sees the newer `changeCount` and captures it with its own frontmost app.
@Suite("Capture: a snapshot is ingested only with the poll that saw it")
struct PolledCaptureTests {
  /// Polled at changeCount 1 with an allowed app frontmost.
  let poll1 = PolledCapture(
    changeCount: 1, context: CaptureContext(frontmostAppBundleID: "com.apple.TextEdit", now: Date(timeIntervalSince1970: 1_800_000_000)))

  @Test("a pasteboard change between poll and ingest is dropped: nothing read, nothing stored")
  func changeBetweenPollAndIngestIsDropped() throws {
    let store = try freshStore()
    #expect(Settings().ignoredApps.contains("com.apple.Passwords"))
    // Before the queued ingest runs, the user copies from an ignored app, without a source marker.
    let secret = "synthetic-secret-from-ignored-app"
    let newer = RecordingSnapshot(changeCount: 2, [(T.plainText, .text(secret))])

    let outcome = try store.ingest(newer, polled: poll1)

    #expect(outcome == nil, "a snapshot newer than its poll must not be ingested")
    #expect(newer.reads.isEmpty, "nothing may be read from a dropped snapshot")
    #expect(try store.allItems(.text).isEmpty)
    #expect(!anyFile(under: store.directory, contains: Data(secret.utf8)))

    // The next poll sees changeCount 2 with the ignored app frontmost: skipped as ignored.
    let poll2 = PolledCapture(
      changeCount: 2, context: CaptureContext(frontmostAppBundleID: "com.apple.Passwords", now: Date(timeIntervalSince1970: 1_800_000_001)))
    #expect(try store.ingest(newer, polled: poll2) == .skipped(.ignoredApp))
    #expect(try store.allItems(.text).isEmpty)
  }

  @Test("the newer copy is still captured, by the next poll")
  func newerCopyIsCapturedByTheNextPoll() throws {
    let store = try freshStore()
    let newer = RecordingSnapshot(changeCount: 2, [(T.plainText, .text("second copy"))])
    #expect(try store.ingest(newer, polled: poll1) == nil)

    let poll2 = PolledCapture(
      changeCount: 2, context: CaptureContext(frontmostAppBundleID: "com.apple.Safari", now: Date(timeIntervalSince1970: 1_800_000_001)))
    let outcome = try store.ingest(newer, polled: poll2)

    #expect(outcome?.itemID != nil)
    #expect(try store.allItems(.text).count == 1)
  }

  @Test("a snapshot that matches its poll is ingested as before")
  func matchingSnapshotIsIngested() throws {
    let store = try freshStore()
    let same = RecordingSnapshot(changeCount: 1, [(T.plainText, .text("first copy"))])
    let outcome = try store.ingest(same, polled: poll1)
    #expect(outcome?.itemID != nil)
    #expect(try store.allItems(.text).count == 1)
  }

  @Test("a matching snapshot still goes through the ignored-app rule with the poll's frontmost app")
  func matchingSnapshotUsesThePollsFrontmostApp() throws {
    let store = try freshStore()
    let poll = PolledCapture(
      changeCount: 5, context: CaptureContext(frontmostAppBundleID: "com.apple.keychainaccess", now: Date(timeIntervalSince1970: 1_800_000_000)))
    let snapshot = RecordingSnapshot(changeCount: 5, [(T.plainText, .text("y"))])
    #expect(try store.ingest(snapshot, polled: poll) == .skipped(.ignoredApp))
    #expect(try store.allItems(.text).isEmpty)
  }
}
