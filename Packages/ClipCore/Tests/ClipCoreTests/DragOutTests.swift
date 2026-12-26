import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Dragging a clip out of Orbit")
struct DragOutTests {
  private let clock = Clock()
  private let png = Synthetic.image(width: 8, height: 8, format: .png, seed: 1)

  private func add(_ items: [[(String, Provider)]], to store: ClipStore) throws -> ItemID {
    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, items: items.map(RecordingItem.init))
    return try #require(try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.example.app", now: now)).itemID)
  }

  @Test("a text, a picture, a file and a copy of several parts are told apart by their types")
  func kinds() throws {
    let store = try freshStore()
    let text = try add([[(T.plainText, .text("synthetic")), (T.rtf, .bytes(Synthetic.rtf("synthetic")))]], to: store)
    let picture = try add([[(T.png, .bytes(png))]], to: store)
    let file = try add([[(T.fileURL, .bytes(Synthetic.fileURL("/tmp/a.txt"))), (T.plainText, .text("a.txt"))]], to: store)
    let files = try add([[(T.fileURL, .bytes(Synthetic.fileURL("/tmp/a.txt")))], [(T.fileURL, .bytes(Synthetic.fileURL("/tmp/b.txt")))]], to: store)
    let parts = try add([[(T.plainText, .text("one"))], [(T.plainText, .text("two"))]], to: store)
    #expect(try store.dragKind(of: text) == .text([T.plainText, T.rtf]))
    #expect(try store.dragKind(of: file) == .file)
    #expect(try store.dragKind(of: files) == .severalParts)
    #expect(try store.dragKind(of: parts) == .severalParts)
    guard case .picture(let type, let stored, let copied) = try store.dragKind(of: picture) else { Issue.record("no picture"); return }
    #expect(type == T.png && stored == [T.png])
    #expect(copied == (try store.summary(picture).lastCopiedAt))
  }

  @Test("a clip that is deleted, waiting for its delete or known as secret can't be dragged")
  func hidden() throws {
    let store = try freshStore()
    let waiting = try add([[(T.plainText, .text("waiting"))]], to: store)
    let deleted = try add([[(T.plainText, .text("deleted"))]], to: store)
    let secret = try add([[(T.plainText, .text("secret"))]], to: store)
    #expect(!store.isHidden(waiting))
    _ = store.beginStagingDelete([waiting])
    store.removeSecret(secret)
    #expect(store.isHidden(waiting))
    // Last: a delete takes along every clip that waits for its own.
    try store.delete(deleted)
    for id in [waiting, deleted, secret] {
      #expect(throws: ClipCoreError.self) { try store.dragKind(of: id) }
    }
  }
}
