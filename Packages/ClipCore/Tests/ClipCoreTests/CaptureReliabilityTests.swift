import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Capture reliability: startup changeCount gating and ingestInitial")
struct CaptureReliabilityTests {
  @Test("StartupCaptureDecision captures only when saved changeCount exists and differs from current")
  func startupCaptureDecisionGating() {
    #expect(StartupCaptureDecision.shouldCapture(savedChangeCount: nil, currentChangeCount: 0) == false)
    #expect(StartupCaptureDecision.shouldCapture(savedChangeCount: nil, currentChangeCount: 42) == false)
    #expect(StartupCaptureDecision.shouldCapture(savedChangeCount: 42, currentChangeCount: 42) == false)
    #expect(StartupCaptureDecision.shouldCapture(savedChangeCount: 42, currentChangeCount: 43) == true)
    #expect(StartupCaptureDecision.shouldCapture(savedChangeCount: 42, currentChangeCount: 0) == true)
  }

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
}
