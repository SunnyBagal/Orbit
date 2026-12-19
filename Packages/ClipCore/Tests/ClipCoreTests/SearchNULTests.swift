@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Search for 3 or more characters in clips that hold a NUL character (issue 336). The index skips
/// NULs, so a NUL inside the searched text must not hide a clip. Synthetic text only.
///
/// Both histories make search scan clips newest first instead of starting from the index: the small
/// one is under the 2,000-clip limit, and the large one is over it with both words in over 2,000 clips.
@Suite("Search in clips with a NUL")
struct SearchNULTests {
  private static let app = "com.example.nul"
  private static let word = "needleword"
  private static let phrase = "red apple"
  private static let long = String(repeating: "filler text ", count: 200)

  private struct Clip {
    let name: String
    let text: String
    var queries: Set<String> = []
    var isLong = false
    var isPinned = false
  }

  private static let clips: [Clip] = [
    Clip(name: "NUL inside the word", text: "my need\0leword here", queries: [word]),
    Clip(name: "NUL after every letter", text: "needleword red apple".map { "\($0)\0" }.joined(), queries: [word, phrase]),
    Clip(name: "NUL between two words", text: "one red\0 apple here", queries: [phrase]),
    Clip(name: "early NUL, words past the preview", text: "ab\0 \(long)needleword red apple", queries: [word, phrase], isLong: true),
    Clip(name: "pinned, NUL inside both", text: "pin need\0leword red \0apple", queries: [word, phrase], isPinned: true),
    Clip(name: "without: no NUL", text: "need leword redapple"),
    Clip(name: "without: NUL and a space inside the word", text: "need\0 leword"),
    Clip(name: "without: NUL in place of the space", text: "one red\0apple here"),
    Clip(name: "without: NUL after every letter", text: "needlework red maple".map { "\($0)\0" }.joined()),
    Clip(name: "without: early NUL, long", text: "ab\0 \(long)needlework red maple", isLong: true),
  ]

  private struct Stored {
    let clip: Clip
    let id: ItemID
    let time: Date
  }

  /// The clips above among `fillers` short clips that all hold both words, newest first. Clips
  /// share timestamps in pairs, so page boundaries also fall between clips of the same time.
  private func seed(_ store: ClipStore, fillers: Int) throws -> [Stored] {
    var all = (0..<fillers).map { Clip(name: "filler", text: "clip \($0) needleword red apple", queries: [Self.word, Self.phrase]) }
    let spacing = fillers / Self.clips.count
    for (i, clip) in Self.clips.enumerated().reversed() { all.insert(clip, at: i * spacing) }

    var stored: [Stored] = []
    for (i, clip) in all.enumerated() {
      let time = Date(timeIntervalSince1970: 1_797_000_000 + Double(i / 2))
      let id = try #require(try store.ingest(
        RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(clip.text))]),
        context: CaptureContext(frontmostAppBundleID: Self.app, now: time)
      ).itemID)
      if clip.isPinned { try store.pin(id) }
      stored.append(Stored(clip: clip, id: id, time: time))
    }
    #expect(Set(stored.map(\.id)).count == all.count, "two clips were merged")
    return stored.sorted { $0.time != $1.time ? $0.time > $1.time : $0.id.rawValue > $1.id.rawValue }
  }

  /// Compares every page of a search with the clips that hold the text, and names what differs.
  private func check(_ found: [ItemID], _ expected: [Stored], of stored: [Stored], _ search: String) {
    let names = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0.clip.name) })
    let wanted = Set(expected.map(\.id)), got = Set(found)
    let missed = expected.filter { !got.contains($0.id) }.map(\.clip.name)
    let wrong = got.subtracting(wanted).map { names[$0] ?? "unknown" }
    #expect(missed.isEmpty, "missed in \(search)")
    #expect(wrong.isEmpty, "returned without the text in \(search)")
    #expect(found.count == got.count, "a clip came twice in \(search)")
    #expect(found == expected.map(\.id) || !missed.isEmpty || !wrong.isEmpty, "wrong order in \(search)")
  }

  @Test("Panel search finds text with a NUL inside it", arguments: [20, 2_100])
  func panel(fillers: Int) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let stored = try seed(store, fillers: fillers)

    for query in [Self.word, Self.phrase] {
      let plan = try store.db.read { try ClipStore.chooseFTSPlan($0, panel: .text, phrase: "\"\(query)\"") }
      #expect(plan == .itemPage)
      let matches = stored.filter { $0.clip.queries.contains(query) }
      for limit in fillers > 2_000 ? [50, 200] : [1, 7, 200] {
        var found: [ItemID] = []
        var cursor: PageCursor?
        repeat {
          let page = try store.search(query, in: .text, after: cursor, limit: limit)
          let pins = cursor == nil ? matches.filter(\.clip.isPinned).map(\.id) : []
          #expect(page.pins.map(\.id) == pins, "pins for \(query)")
          found += page.unpinned.items.map(\.id)
          cursor = page.unpinned.next
        } while cursor != nil && found.count <= stored.count
        check(found, matches.filter { !$0.clip.isPinned }, of: stored, "\(query), pages of \(limit)")
      }
    }
  }

  @Test("Library search finds text with a NUL inside it", arguments: [20, 2_100])
  func library(fillers: Int) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let stored = try seed(store, fillers: fillers)

    for query in [Self.word, Self.phrase] {
      let plan = try store.db.read {
        try ClipStore.chooseLibraryFTSPlan($0, panels: [.text, .images], sourceApp: nil, phrase: "\"\(query)\"")
      }
      #expect(plan == .itemPage)
      let matches = stored.filter { $0.clip.queries.contains(query) }
      let scopes: [(LibraryScope, [Stored])] = [
        (.all, matches), (.texts, matches), (.app(Self.app), matches),
        (.category(.notes), matches.filter(\.clip.isLong)),
        (.category(.snippets), matches.filter { !$0.clip.isLong }),
        (.pinned, matches.filter(\.clip.isPinned)),
      ]
      for (scope, expected) in scopes {
        for limit in fillers > 2_000 ? [50, 200] : [1, 7, 200] {
          var found: [ItemID] = []
          var cursor: PageCursor?
          repeat {
            let page = try store.libraryPage(filter: LibraryFilter(scope: scope, query: query), after: cursor, limit: limit)
            found += page.items.map(\.id)
            cursor = page.next
          } while cursor != nil && found.count <= stored.count
          check(found, expected, of: stored, "\(query), \(scope), pages of \(limit)")
        }
      }
    }
  }

  @Test("A search that holds a NUL itself finds its clip in a small history with other NUL clips")
  func queryWithNUL() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    _ = try store.copyText("other\0 text", clock: clock)
    _ = try store.copyText("ab\0 \(Self.long)", clock: clock)
    let id = try #require(try store.copyText("my need\0leword here", clock: clock).itemID)

    #expect(try store.search("need\0leword", in: .text).unpinned.items.map(\.id) == [id])
    #expect(try store.libraryPage(filter: LibraryFilter(query: "need\0leword")).items.map(\.id) == [id])
    #expect(try store.search("\0\0\0", in: .text).unpinned.items.isEmpty)
  }
}
