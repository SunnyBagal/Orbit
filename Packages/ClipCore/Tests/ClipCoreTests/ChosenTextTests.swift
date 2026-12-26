import ClipCore
import Foundation
import Testing

/// A preview reads only the start of a clip, the others all of it.
@Suite("Preview, search, saved text and a plain paste choose the same text")
struct ChosenTextTests {
  private let marks = String(repeating: "\\rtlmark ", count: 21_846)  // 3 bytes each: past the preview's limit

  private func check(_ rtf: String, _ html: String, chosen: String, other: String) throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([(T.rtf, .text(rtf)), (T.html, .text(html))], clock: clock).0.itemID)
    let saved = try #require(try store.exportableTexts(for: [id])[id])
    #expect(saved.contains(chosen) && !saved.contains(other))
    #expect(try store.search(chosen, in: .text).unpinned.items.map(\.id) == [id])
    #expect(try store.search(other, in: .text).unpinned.items.isEmpty)
    #expect(try store.writePlan(for: id, mode: .plainText).items[0][T.plainText] == .data(Data(saved.utf8)))
    let preview = TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "title")
    let shown = preview.hasSuffix("\n…") ? String(preview.unicodeScalars.dropLast(2)) : preview
    #expect(Array(saved.utf8).starts(with: Array(shown.utf8)) && !shown.isEmpty)
  }

  @Test("A word after more marks than a preview reads")
  func wordAfterMarks() throws { try check("{\\rtf1\\ansi \(marks)Invoice}", "<b>Receipt</b>", chosen: "Invoice", other: "Receipt") }

  @Test("Nothing but marks, more than a preview reads")
  func onlyMarks() throws { try check("{\\rtf1\\ansi \(marks)}", "<b>Receipt</b>", chosen: "Receipt", other: "Invoice") }

  @Test("HTML of only spaces, more than a preview reads, gives the title; with a word it doesn't")
  func html() {
    let spaces = String(repeating: " ", count: 70_000)
    func preview(_ text: String) -> String {
      TextExtraction.previewText(from: [Representation(type: PasteboardTypes.html, data: Data(text.utf8))], fallbackTitle: "title")
    }
    #expect(preview(spaces) == "title")
    #expect(preview(spaces + "word") == String(repeating: " ", count: 65_536) + "\n…")
  }
}
