import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Regex ignore rules (F006, F007)")
struct RegexFilterTests {
  let clock = Clock()

  @Test("F006 regex match skips entire copy including rich text and stores nothing on disk")
  func regexMatchSkipsRichTextToo() throws {
    var settings = Settings()
    settings.regexRules = ["^secret_[0-9]{6}$"]
    let store = try freshStore(settings)
    let token = "secret_123456"
    let (outcome, _) = try store.copy([
      (T.plainText, .text(token)),
      (T.rtf, .bytes(Synthetic.rtf(token))),
      (T.html, .bytes(Synthetic.html(token))),
    ], clock: clock)
    #expect(outcome == .skipped(.regexMatch))
    #expect(try store.allItems(.text).isEmpty)
    #expect(!anyFile(under: store.directory, contains: Data(token.utf8)))
  }

  @Test("F006 regex checks plain text across multi-item pasteboard copies")
  func regexChecksMultiItemPlainText() throws {
    var settings = Settings()
    settings.regexRules = ["^tok_[A-Za-z0-9]{8}$"]
    let store = try freshStore(settings)
    let snapshot = RecordingSnapshot(changeCount: 1, items: [
      RecordingItem([(T.plainText, .text("harmless prefix"))]),
      RecordingItem([(T.plainText, .text("tok_12345678"))]),
    ])
    let (_, now) = clock.tick()
    let outcome = try store.ingest(snapshot, context: CaptureContext(now: now))
    #expect(outcome == .skipped(.regexMatch))
    #expect(try store.allItems(.text).isEmpty)
    #expect(!anyFile(under: store.directory, contains: Data("tok_12345678".utf8)))
  }

  @Test("F006 regex rules apply to plain text only, never pure images or file URLs")
  func regexAppliesToPlainTextOnly() throws {
    var settings = Settings()
    settings.regexRules = [".*"]
    let store = try freshStore(settings)
    let png = Synthetic.image(width: 16, height: 16, format: .png, seed: 4)
    let (imgOutcome, _) = try store.copy([(T.png, .bytes(png))], clock: clock)
    #expect(imgOutcome.itemID != nil)

    let fileURL = Data("file:///tmp/orbit-synthetic-regex-test.txt".utf8)
    let (fileOutcome, _) = try store.copy([(T.fileURL, .bytes(fileURL))], clock: clock)
    #expect(fileOutcome.itemID != nil)
  }

  @Test("F006 64 KB scope matches inside 64 KiB and safely handles multi-byte UTF-8 at boundary")
  func regexScopeBoundaryAndUTF8() throws {
    var settings = Settings()
    settings.regexRules = ["NEEDLE"]
    let store = try freshStore(settings)

    // Strictly inside 64 KiB (65,536 bytes) -> skipped.
    let inside = String(repeating: "a", count: 65_000) + "NEEDLE"
    #expect(try store.copyText(inside, clock: clock) == .skipped(.regexMatch))

    // 4-byte UTF-8 emojis crossing 65,536 bytes with NEEDLE beyond 64 KiB -> safe & stored.
    let emojiPrefix = String(repeating: "🔥", count: 16_400) // 65,600 UTF-8 bytes
    let beyondEmoji = emojiPrefix + "NEEDLE"
    #expect(try store.copyText(beyondEmoji, clock: clock).itemID != nil)
  }

  @Test("F006 invalid regex is reported invalid without blocking valid sibling rules or normal copies")
  func invalidRegexReportedAndSkipped() throws {
    var settings = Settings()
    let invalid = "[unclosed"
    let valid = "^tok_[0-9]{4}$"
    settings.regexRules = [invalid, valid]
    let store = try freshStore(settings)

    let status = try store.regexRuleStatus()
    #expect(status[invalid] == .invalid)
    #expect(status[valid] == .ok)

    #expect(try store.copyText("tok_9999", clock: clock) == .skipped(.regexMatch))
    #expect(try store.copyText("ordinary text", clock: clock).itemID != nil)
  }

  @Test("F007 empty regexRules returns empty status dictionary")
  func emptyRegexRulesStatus() throws {
    let store = try freshStore()
    #expect(try store.regexRuleStatus().isEmpty)
  }

  @Test("F007 timeout flags only the slow rule, writes nothing, and preserves status across unrelated settings updates")
  func timeoutFlagsOnlySlowRuleAndPreservesStatus() throws {
    var settings = Settings()
    let fast = "^tok_[0-9]{4}$"
    let catastrophic = "^(a+)+$"
    settings.regexRules = [fast, catastrophic]
    let store = try freshStore(settings)

    #expect(try store.regexRuleStatus() == [fast: .ok, catastrophic: .ok])

    let slowText = String(repeating: "a", count: 40) + "b"
    let start = Date()
    let outcome = try store.copyText(slowText, clock: clock)
    #expect(outcome == .skipped(.regexTimeout))
    #expect(Date().timeIntervalSince(start) < 0.5, "total budget is ~50 ms per copy")
    #expect(!anyFile(under: store.directory, contains: Data(slowText.utf8)))

    let afterTimeout = try store.regexRuleStatus()
    #expect(afterTimeout[fast] == .ok)
    #expect(afterTimeout[catastrophic] == .tooSlow)

    // Unrelated settings update keeps the .tooSlow flag on the unchanged rule.
    settings.paused = true
    store.update(settings: settings)
    settings.paused = false
    store.update(settings: settings)
    #expect(try store.regexRuleStatus()[catastrophic] == .tooSlow)

    // Subsequent fast non-matching copy still succeeds; warning remains until rule is removed.
    #expect(try store.copyText("hello", clock: clock).itemID != nil)
    #expect(try store.regexRuleStatus()[catastrophic] == .tooSlow)

    // Removing the slow rule removes it from regexRuleStatus().
    settings.regexRules = [fast]
    store.update(settings: settings)
    #expect(try store.regexRuleStatus() == [fast: .ok])
  }

  @Test("F007 concurrent ingests with regex rules remain thread-safe and bounded")
  func concurrentRegexIngests() async throws {
    var settings = Settings()
    let catastrophic = "^(a+)+$"
    settings.regexRules = ["^tok_[0-9]{4}$", catastrophic]
    let store = try freshStore(settings)
    let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

    let outcomes = try await withThrowingTaskGroup(of: IngestOutcome.self, returning: [IngestOutcome].self) { group in
      for i in 0..<4 {
        group.addTask {
          let text: String
          switch i {
          case 0: text = "tok_1234"
          case 1: text = String(repeating: "a", count: 40) + "b"
          default: text = "safe-concurrent-\(i)"
          }
          let snap = RecordingSnapshot(changeCount: i + 1, [(T.plainText, .text(text))])
          return try store.ingest(snap, context: CaptureContext(now: baseTime.addingTimeInterval(Double(i))))
        }
      }
      var results: [IngestOutcome] = []
      for try await r in group { results.append(r) }
      return results
    }

    #expect(outcomes.contains(.skipped(.regexMatch)))
    #expect(outcomes.contains(.skipped(.regexTimeout)))
    #expect(outcomes.filter { $0.itemID != nil }.count == 2)
    #expect(try store.regexRuleStatus()[catastrophic] == .tooSlow)
  }
}
