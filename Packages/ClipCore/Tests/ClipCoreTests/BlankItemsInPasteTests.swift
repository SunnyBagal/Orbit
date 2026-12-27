import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("A plain paste of several items loses no blank one")
struct BlankItemsInPasteTests {
  private func pasted(_ items: [[(String, Provider)]]) throws -> (texts: [String], shown: String, saved: String) {
    let store = try freshStore()
    let snapshot = RecordingSnapshot(changeCount: 1, items: items.map { RecordingItem($0) })
    let id = try #require(try store.ingest(snapshot, context: CaptureContext()).itemID)
    let texts = try store.writePlan(for: id, mode: .plainText).items.compactMap { item -> String? in
      guard case .data(let data)? = item[T.plainText] else { return nil }
      return String(decoding: data, as: UTF8.self)
    }
    let shown = TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "title")
    return (texts, shown, try store.exportableText(for: id))
  }

  @Test("A blank item between two others, and one at the start", arguments: [
    ["harbour", "  ", "keeper"], [" \n", "harbour"],
  ])
  func blankPlain(texts: [String]) throws {
    let result = try pasted(texts.map { [(T.plainText, .text($0))] })
    #expect(result.texts == texts)
    #expect(result.shown == texts.joined(separator: "\n") && result.saved == result.shown)
  }

  @Test("Rich text takes the place of a blank plain text only if it can be read")
  func blankBesideRich() throws {
    let result = try pasted([
      [(T.plainText, .text("harbour"))],
      [(T.plainText, .text(" ")), (T.html, .text("<b> </b>"))],
      [(T.plainText, .text("  ")), (T.html, .text("<b>keeper</b>"))],
    ])
    #expect(result.texts == ["harbour", " ", "keeper"])
    #expect(result.shown == "harbour\n \nkeeper" && result.saved == result.shown)
  }
}
