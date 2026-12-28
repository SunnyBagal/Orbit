@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// What one text for search and a plain paste may not lose: a title, the last words before search's limit, a lone tab.
@Suite("One text per clip: titles, limits and blanks")
struct OneTextLimitsTests {
  private func save(_ items: [[(String, Provider)]], in store: ClipStore) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: 1, items: items.map { RecordingItem($0) })
    return try #require(try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000))).itemID)
  }
  private func found(_ word: String, _ store: ClipStore) throws -> [ItemID] { try store.search(word, in: .text).unpinned.items.map(\.id) }

  /// One or two letters are only looked for in the first 1,024 characters.
  @Test("The title in the row is found by two letters, also behind a long text")
  func shortTitle() throws {
    let store = try freshStore(), long = "<p>" + String(repeating: "a", count: 1_024) + "</p>"
    let id = try save([[(T.html, .text(long))], [(T.plainText, .text("QZ"))]], in: store)
    #expect(try store.summary(id).title == "QZ", "control")
    #expect(try found("QZ", store) == [id])
    #expect(try found("aaaa", store) == [id])
  }

  @Test("So is the name of a file")
  func fileName() throws {
    let store = try freshStore(), long = String(repeating: "a", count: 1_024)
    let id = try save([[(T.plainText, .text(long))], [(T.fileURL, .bytes(Synthetic.fileURL("/synthetic/QZ")))]], in: store)
    #expect(try store.summary(id).title == "QZ", "control")
    #expect(try found("QZ", store) == [id])
  }

  @Test("The stand-in title of a clip without plain text is no text of it")
  func standIn() throws {
    let store = try freshStore(), id = try save([[(T.html, .text("<p>harbour</p>"))]], in: store)
    #expect(try store.summary(id).title == "Rich text", "control")
    #expect(try found("rich", store).isEmpty)
  }

  @Test("A title that is really called like a stand-in is found")
  func realTitle() throws {
    let store = try freshStore(), long = "<p>" + String(repeating: "a", count: 1_024) + "</p>"
    let id = try save([[(T.html, .text(long))], [(T.plainText, .text("Rich text"))]], in: store)
    #expect(try store.summary(id).title == "Rich text", "control")
    #expect(try found("ri", store) == [id])
  }

  /// 40 files of 5,000 letters. The second one is gone, so reading it fails.
  @Test("A plain paste that is stopped reads no further file, and holds up nobody meanwhile")
  func stopsBetweenFiles() throws {
    let store = try freshStore()
    let id = try save((0..<40).map { [(T.rtf, .text("{\\rtf1\\ansi \($0) " + String(repeating: "synthetic ", count: 500) + "}"))] }, in: store)
    let hashes = try store.db.read { try String.fetchAll($0, sql: "SELECT blobHash FROM representation WHERE itemId = ? ORDER BY pasteboardItem", arguments: [id.rawValue]) }
    #expect(hashes.count == 40, "control: all are files")
    try FileManager.default.removeItem(at: store.blobs.payloadURL(hashes[1]))
    var asked = 0
    #expect(throws: CancellationError.self) {
      _ = try store.writePlan(for: id, mode: .plainText) {
        asked += 1
        _ = try? store.summary(id) // GRDB stops the run if this comes from inside its queue
        return asked < 2
      }
    }
    #expect(asked == 2)
  }

  @Test("Whether a plain paste has much to read goes by the size of the formatted text", arguments: [(1, false), (12, false), (14, true)])
  func readsMuch(_ files: Int, _ isMuch: Bool) throws {
    let store = try freshStore(), blanks = String(repeating: " ", count: 4_097)
    let id = try save((0..<files).map { n in
      [(T.plainText, .text(blanks + String(repeating: " ", count: n))), (T.rtf, .text("{\\rtf1\\ansi \(n) " + String(repeating: "synthetic ", count: 500) + "}"))]
    }, in: store)
    #expect(try store.readsMuchForPlainText(id) == isMuch)
  }

  /// A line end before the line end between two texts makes one character with it.
  @Test("Search's limit counts characters as they are once the texts are joined")
  func joinedLineEnds() {
    let texts = ["x\r", "y\r", String(repeating: "a", count: 65_528) + "\r", "cat"]
    let formats = texts.enumerated().map { (item: $0.offset, type: T.plainText, data: Data($0.element.utf8)) }
    #expect(texts.joined(separator: "\n").count == SearchIndex.textLimit, "control: all of it fits")
    #expect(SearchIndex.text(panel: .text, title: "x", representations: formats).hasSuffix("cat"))
  }

  @Test("A title that is put first takes nothing from the end")
  func titleKeepsEnd() {
    let long = String(repeating: "a", count: SearchIndex.textLimit - 7)
    let formats = [(item: 0, type: T.html, data: Data(long.utf8)), (item: 1, type: T.plainText, data: Data("QZ\ncat".utf8))]
    let text = SearchIndex.text(panel: .text, title: "QZ", representations: formats)
    #expect(text.hasPrefix("QZ") && text.hasSuffix("cat"))
  }

  @Test("A clip that is only a tab in RTF or HTML is pasted as that tab", arguments: [T.rtf, T.html])
  func onlyATab(_ type: String) throws {
    let store = try freshStore(), text = type == T.rtf ? #"{\rtf1\ansi \tab}"# : "<pre>\t</pre>"
    let id = try save([[(type, .text(text))]], in: store), items = try store.writePlan(for: id, mode: .plainText).items
    #expect(items.count == 1)
    guard case .data(let data)? = items.first?[T.plainText] else { Issue.record("no plain text"); return }
    #expect(!data.isEmpty && TextExtraction.isBlank(data))
    #expect(items.first?[type] == nil)
  }
}
