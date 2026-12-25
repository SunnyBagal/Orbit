import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A copy was saved, then capture was paused or told to ignore the next copy, and then its app added to the copy.
@Suite("The rest of a copy while Orbit saves nothing")
struct LateMarkWhileOffTests {
  enum Off: CaseIterable { case paused, ignoresNext }
  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("late-mark")) }

  private func look(_ off: Off?, _ more: [(String, Provider)] = [], completing: ItemID? = nil) throws -> (IngestOutcome?, RecordingSnapshot) {
    try store.update { $0.paused = off == .paused; $0.ignoreNextCopy = off == .ignoresNext; $0.ignoredApps = ["org.example.vault"] }
    let context = CaptureContext(frontmostAppBundleID: "org.example.editor", now: Date(timeIntervalSince1970: 1_800_000_000))
    let snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
    return (try store.ingest(snapshot, polled: PolledCapture(changeCount: 1, context: context), completing: completing), snapshot)
  }

  @Test("Its app turns out to be an ignored one: the store says so", arguments: Off.allCases)
  func ignoredApp(off: Off) throws {
    let half = try #require(try look(nil).0?.itemID)
    let (outcome, snapshot) = try look(off, [(PasteboardTypes.source, .text("org.example.vault"))], completing: half)
    #expect(outcome == .skipped(.ignoredApp))
    #expect(snapshot.recordedTypes == [PasteboardTypes.source], "nothing else is read")
    #expect(store.settings.ignoreNextCopy == (off == .ignoresNext), "the next copy is still to come")
  }

  @Test("Only more of the copy: not saved, not read, and Ignore Next Copy isn't used up", arguments: Off.allCases)
  func rest(off: Off) throws {
    let half = try #require(try look(nil).0?.itemID)
    let (outcome, snapshot) = try look(off, [(PasteboardTypes.rtf, .bytes(Synthetic.rtf("synthetic rich")))], completing: half)
    #expect(outcome == .skipped(off == .paused ? .paused : .ignoreNext))
    #expect(snapshot.recordedTypes.isEmpty)
    #expect(try store.summary(half).representationTypes == [PasteboardTypes.plainText])
    #expect(store.settings.ignoreNextCopy == (off == .ignoresNext))
  }

  @Test("Control: a new copy is judged by the switch, before its app is read", arguments: Off.allCases)
  func newCopy(off: Off) throws {
    let (outcome, snapshot) = try look(off, [(PasteboardTypes.source, .text("org.example.vault"))])
    #expect(outcome == .skipped(off == .paused ? .paused : .ignoreNext))
    #expect(snapshot.recordedTypes.isEmpty && !store.settings.ignoreNextCopy)
  }
}

private extension RecordingSnapshot {
  var recordedTypes: [String] { items.compactMap { $0 as? RecordingItem }.flatMap(\.readTypes) }
}
