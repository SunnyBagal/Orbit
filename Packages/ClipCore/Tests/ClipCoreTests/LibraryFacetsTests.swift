import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Library category counts")
struct LibraryFacetsTests {
  @Test("Counts agree with classify for every category and leave out staged deletes")
  func counts() throws {
    let store = try freshStore()
    let payloads: [[(String, Provider)]] = [
      [(T.plainText, .text("https://example.com/a"))],
      [(T.plainText, .text("https://example.com/b"))],
      [(T.plainText, .text("git status --short"))],
      [(T.plainText, .text(String(repeating: "A longer synthetic paragraph. ", count: 8)))],
      [(T.plainText, .text("short phrase"))],
      [(T.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/report.pdf")))],
      [(T.png, .bytes(Synthetic.image(width: 12, height: 12, format: .png, seed: 3)))],
    ]
    var ids: [ItemID] = []
    for (index, reps) in payloads.enumerated() {
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, reps),
        context: CaptureContext(frontmostAppBundleID: "com.example.app", now: Date(timeIntervalSince1970: Double(index + 1) * 60)))
      ids.append(try #require(outcome.itemID))
    }
    #expect(try store.libraryCategoryCounts() == [.links: 2, .code: 1, .notes: 1, .snippets: 1, .files: 1, .images: 1])
    _ = try store.stageDelete([ids[0], ids[6]])
    #expect(try store.libraryCategoryCounts() == [.links: 1, .code: 1, .notes: 1, .snippets: 1, .files: 1])
  }
}
