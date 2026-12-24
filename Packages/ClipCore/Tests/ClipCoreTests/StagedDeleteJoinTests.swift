@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Undo of a staged delete joins clips copied again meanwhile")
struct StagedDeleteJoinTests {
  private func add(_ store: ClipStore, _ text: String, _ n: Int) throws -> ItemID {
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text(text))]),
      context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n))))
    switch outcome {
    case .stored(let id), .merged(let id): return id
    default: throw ClipCoreError.notImplemented("expected a clip")
    }
  }

  @Test("The restored clip keeps its ID and first time, and takes the later time and the copies")
  func joins() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("staged-join"))
    // Large enough to be a file on disk, which both clips share.
    let text = String(repeating: "synthetic ", count: 20_000)
    let first = try add(store, text, 1), other = try add(store, "synthetic other", 2)
    let token = try store.stageDelete([first])
    let again = try add(store, text, 3)
    _ = try add(store, text, 4)
    var joined: [ItemID: ItemID] = [:]
    #expect(try store.undoStagedDelete(token: token) { joined = $0 } == [first])
    #expect(joined == [again: first])
    let rows = try store.page(.text).items
    #expect(rows.map(\.id) == [first, other])
    #expect(rows.first?.numberOfCopies == 3)
    #expect(rows.first?.firstCopiedAt == Date(timeIntervalSince1970: 1_800_000_001))
    #expect(rows.first?.lastCopiedAt == Date(timeIntervalSince1970: 1_800_000_004))
    let usage = try store.diskUsage()
    #expect(usage.orphanBlobCount == 0 && usage.blobFileCount == 1)
    #expect(try store.writePlan(for: first, mode: .normal).itemID == first)
    #expect(try store.search("synthetic", in: .text).unpinned.items.count == 2)
  }

  @Test("The pin of the restored clip wins; without one it takes the newer clip's")
  func pins() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("staged-join-pins"))
    let a = try add(store, "synthetic a", 1), b = try add(store, "synthetic b", 2), c = try add(store, "synthetic c", 3)
    try store.pin(a); try store.pin(c)
    let token = try store.stageDelete([a, b])
    _ = try add(store, "synthetic a", 4)
    try store.pin(add(store, "synthetic b", 5))
    _ = try store.undoStagedDelete(token: token)
    #expect(try store.pins(.text).map(\.id) == [a, c, b])
    #expect(try store.page(.text).items.count == 3)
  }

  @Test("Without an equal clip nothing changes, and a clip in another undo window is left alone")
  func leavesOthers() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("staged-join-none"))
    let first = try add(store, "synthetic a", 1)
    let token = try store.stageDelete([first])
    let again = try add(store, "synthetic a", 2)
    let second = try store.stageDelete([again])
    #expect(try store.undoStagedDelete(token: token) { _ in Issue.record("joined") } == [first])
    #expect(try store.page(.text).items.map(\.numberOfCopies) == [1])
    #expect(try store.commitStagedDelete(token: second))
    #expect(try store.page(.text).items.map(\.id) == [first])
  }
}
