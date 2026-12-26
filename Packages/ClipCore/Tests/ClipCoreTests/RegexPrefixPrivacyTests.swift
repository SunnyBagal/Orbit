import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

struct RegexPrefixPrivacyTests {
  private static let mark = Data([0xEF, 0xBB, 0xBF])
  private static let overCap = 50_000_001

  private func text(_ start: String, size: Int = 0, after lead: Data = Data()) -> Data {
    let data = lead + Data(start.utf8)
    return data + Data(repeating: 65, count: max(0, size - data.count))
  }

  /// Nothing of a copy that a rule matches is kept, its rich text and its picture files included.
  private func expectSkipped(_ plains: [Data], _ comment: Comment, line: SourceLocation = #_sourceLocation) throws {
    var settings = Settings()
    settings.regexRules = ["^synthetic-private"]
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let (count, now) = Clock().tick()
    let snapshot = RecordingSnapshot(changeCount: count, items: plains.map {
      RecordingItem([(T.plainText, .bytes($0)), (T.html, .bytes(Synthetic.html("synthetic-private")))])
    })
    let outcome = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.example.app", now: now))
    #expect(outcome == .skipped(.regexMatch), comment, sourceLocation: line)
    #expect(try store.allItems(.text).isEmpty, comment, sourceLocation: line)
    #expect(try store.diskUsage().blobFileCount == 0, comment, sourceLocation: line)
  }

  @Test("A matching plain prefix still protects the whole copy when the tail is invalid or past the cap",
        arguments: [65_536, 50_000_001])
  func matchingPrefix(size: Int) throws {
    var data = text("synthetic-private", size: size)
    if size == 65_536 { data.append(0xff) }
    try expectSkipped([data], "size \(size)")
  }

  // The rules read two things: the decoded text of what is stored, and the start of a text that is too
  // big to store. The next three tests go red if either one is left out.

  @Test("The rules see the text that is stored, without its byte order mark")
  func storedText() throws {
    try expectSkipped([text("synthetic-private")], "plain")
    try expectSkipped([text("synthetic-private", after: Self.mark)], "with a mark")
  }

  @Test("The rules see the start of a text that is too big to store, without its byte order mark")
  func textOverTheCap() throws {
    try expectSkipped([text("synthetic-private", size: Self.overCap)], "plain")
    try expectSkipped([text("synthetic-private", size: Self.overCap, after: Self.mark)], "with a mark")
  }

  @Test("One text too big to store doesn't hide another from the rules, whichever of them matches")
  func bothInOneCopy() throws {
    let big = text("harmless", size: Self.overCap), bigPrivate = text("synthetic-private", size: Self.overCap)
    try expectSkipped([big, text("synthetic-private")], "the stored one matches")
    try expectSkipped([bigPrivate, text("harmless")], "the big one matches")
  }
}
