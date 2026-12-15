import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("T75/T78 bug sweep regressions")
struct BugSweepRegressionTests {
  @Test("T75-01: Surrounding whitespace preserves short and trigram search matches")
  func searchWhitespace() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let id = try #require(try store.copyText("synthetic alphabet", clock: Clock()).itemID)
    for query in ["al", "alpha"] {
      for padded in [" \(query)", "\(query) ", "\n\(query)\t"] {
        let matches = try store.search(padded, in: .text)
        let matched = matches.unpinned.items.map(\.id) == [id]
        #expect(matched)
      }
    }
  }

  @Test("T75-02: Common prose prefixes remain snippets while SQL and shell commands remain code")
  func proseCategories() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let cases: [(String, LibraryCategory)] = [
      ("For the record", .snippets), ("If you need help", .snippets),
      ("Go to the meeting", .snippets), ("With the team", .snippets),
      ("Let me know", .snippets), ("Make a reminder", .snippets),
      ("Select the file", .snippets), ("Return the book", .snippets),
      ("SELECT COUNT(*) FROM samples;", .code), ("git status --short", .code),
      ("for value in values { print(value) }", .code),
    ]
    for (text, expected) in cases {
      let id = try #require(try store.copyText(text, clock: clock).itemID)
      let classified = LibraryCategory.classify(try store.summary(id)) == expected
      #expect(classified)
    }
  }

  @Test("T75-05: A raw less-than with no tag name keeps following text in linear time")
  func htmlLessThan() {
    let cases = [
      ("<p>a < b > c</p>", "a < b > c\n"),
      ("<p>a < b</p>", "a < b\n"),
      ("a < b", "a < b"),
      ("<p>a &lt; b</p>", "a < b\n"),
      ("<!--StartFragment--><p>a < b</p><!--EndFragment-->", "a < b\n"),
    ]
    for (html, expected) in cases {
      let preserved = TextExtraction.html(Data(html.utf8)) == expected
      #expect(preserved)
    }
    let many = String(repeating: "<", count: 50_000) + ">"
    let start = DispatchTime.now().uptimeNanoseconds
    let extracted = TextExtraction.html(Data(many.utf8))
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    let matchedMany = extracted == many
    #expect(matchedMany)
    #expect(elapsedMs < 1_000)
  }

  @Test("T75-06: Clearing one pause reason preserves display sleep and screen lock")
  func independentPauseReasons() {
    let scheduler = PollScheduler(idleSeconds: { 0 })
    _ = scheduler.start()
    _ = scheduler.pause(reason: [.displayAsleep, .systemAsleep])
    let wake = scheduler.resume(reason: .systemAsleep)
    #expect(wake.schedule == .paused)
    #expect(!wake.pollNow)
    _ = scheduler.pause(reason: [.screenLocked, .sessionInactive])
    let activate = scheduler.resume(reason: .sessionInactive)
    #expect(activate.schedule == .paused)
    #expect(!activate.pollNow)
    #expect(scheduler.pauseReasons == [.displayAsleep, .screenLocked])
  }
}
