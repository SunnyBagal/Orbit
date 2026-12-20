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

  /// Every page of a panel search, pins apart.
  private func panelSearch(_ store: ClipStore, _ query: String) throws -> (pins: [ItemID], unpinned: [ItemID]) {
    var page = try store.search(query, in: .text, limit: 200)
    let pins = page.pins.map(\.id)
    var found = page.unpinned.items.map(\.id)
    while let cursor = page.unpinned.next {
      page = try store.search(query, in: .text, after: cursor, limit: 200)
      found += page.unpinned.items.map(\.id)
    }
    return (pins, found)
  }

  /// Every page of a Library search.
  private func librarySearch(_ store: ClipStore, _ query: String, _ scope: LibraryScope = .all) throws -> [ItemID] {
    let filter = LibraryFilter(scope: scope, query: query)
    var page = try store.libraryPage(filter: filter, limit: 200)
    var found = page.items.map(\.id)
    while let cursor = page.next {
      page = try store.libraryPage(filter: filter, after: cursor, limit: 200)
      found += page.items.map(\.id)
    }
    return found
  }

  @Test("A search that holds a NUL itself finds its clip in a small history with other NUL clips")
  func queryWithNUL() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    _ = try store.copyText("other\0 text", clock: clock)
    _ = try store.copyText("ab\0 \(Self.long)", clock: clock)
    let id = try #require(try store.copyText("my need\0leword here", clock: clock).itemID)

    #expect(try panelSearch(store, "need\0leword").unpinned == [id])
    #expect(try librarySearch(store, "need\0leword") == [id])
  }

  @Test("A search that holds a NUL and then a mark finds its clip", arguments: [
    "\u{301}", "\u{FE0F}", "\u{20DD}", "\u{1F3FD}",
  ])
  func queryWithNULAndMark(mark: String) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    _ = try store.copyText("other\0 text", clock: clock)

    // The second one has a quote before the NUL: the quote must still be escaped for the index.
    for query in ["abc\0\(mark)def", "ghi\"\0\(mark)jkl"] {
      let id = try #require(try store.copyText("my \(query) here", clock: clock).itemID)
      #expect(try panelSearch(store, query).unpinned == [id])
      for scope in [LibraryScope.all, .texts, .category(.snippets)] {
        #expect(try librarySearch(store, query, scope) == [id], "\(scope)")
      }
    }
  }

  @Test("A search that holds a NUL itself works with pinned clips that don't hold the text")
  func queryWithNULAndPins() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let other = try #require(try store.copyText("pinned without the text", clock: clock).itemID)
    try store.pin(other)
    let id = try #require(try store.copyText("my need\0leword here", clock: clock).itemID)

    let onlyOther = try panelSearch(store, "need\0leword")
    #expect(onlyOther.pins.isEmpty)
    #expect(onlyOther.unpinned == [id])
    #expect(try librarySearch(store, "need\0leword", .pinned).isEmpty)

    let pinned = try #require(try store.copyText("pinned need\0leword", clock: clock).itemID)
    try store.pin(pinned)
    let both = try panelSearch(store, "need\0leword")
    #expect(both.pins == [pinned])
    #expect(both.unpinned == [id])
    #expect(try librarySearch(store, "need\0leword", .pinned) == [pinned])
  }

  /// Over 2,000 clips the index is asked first: how many clips hold the text decides the plan.
  @Test("A search that holds a NUL itself works in a history over 2,000 clips")
  func queryWithNULInLargeHistory() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let pinned = try #require(try store.copyText("pinned without the text", clock: clock).itemID)
    try store.pin(pinned)

    var common: [ItemID] = [], rare: [ItemID] = []
    for i in 0..<2_100 {
      let isRare = i == 5 || i == 1_500
      let text = isRare ? "clip \(i) need\0leword red\0 apple" : "clip \(i) need\0leword"
      let id = try #require(try store.copyText(text, clock: clock, app: Self.app).itemID)
      common.insert(id, at: 0)
      if isRare { rare.insert(id, at: 0) }
    }

    let cases: [(query: String, expected: [ItemID], plan: ClipStore.FTSSearchPlan)] = [
      ("need\0leword", common, .itemPage),
      ("red\0 apple", rare, .fts),
      ("red\0 maple", [], .empty),
    ]
    for (query, expected, plan) in cases {
      guard case .fts(let phrase, _) = SearchIndex.Filter(query) else {
        Issue.record("\(query.count) characters should ask the index")
        continue
      }
      let panelPlan = try store.db.read { try ClipStore.chooseFTSPlan($0, panel: .text, phrase: phrase) }
      let libraryPlan = try store.db.read {
        try ClipStore.chooseLibraryFTSPlan($0, panels: [.text, .images], sourceApp: nil, phrase: phrase)
      }
      #expect(panelPlan == plan)
      #expect(libraryPlan == plan)

      let panel = try panelSearch(store, query)
      #expect(panel.pins.isEmpty)
      #expect(panel.unpinned == expected, "panel, \(plan)")
      for scope in [LibraryScope.all, .texts, .app(Self.app), .category(.snippets)] {
        #expect(try librarySearch(store, query, scope) == expected, "\(scope), \(plan)")
      }
      #expect(try librarySearch(store, query, .pinned).isEmpty)
    }
  }

  /// Too short for the index once the NULs are gone. The preview still finds the exact text in a
  /// small history, and in the panel's pins and Library Pinned at any size. Over 2,000 clips the
  /// other lists come back empty.
  @Test("A search with fewer than 3 characters besides NULs gives no error", arguments: [0, 2_100])
  func queryOfFewCharactersAndNULs(fillers: Int) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let other = try #require(try store.copyText("pinned without the text", clock: clock).itemID)
    try store.pin(other)
    let pinned = try #require(try store.copyText("pinned x\0y", clock: clock).itemID)
    try store.pin(pinned)
    _ = try store.copyText("ab\0 \(Self.long)", clock: clock)
    let id = try #require(try store.copyText("my x\0y here", clock: clock).itemID)
    for i in 0..<fillers { _ = try store.copyText("clip \(i) other\0 text", clock: clock) }

    for query in ["\0\0\0", "q\0\0", "\0x\0y\0", "x\0y"] {
      let pins: [ItemID] = query == "x\0y" ? [pinned] : []
      let unpinned: [ItemID] = query == "x\0y" && fillers == 0 ? [id] : []
      let library: [ItemID] = query == "x\0y" && fillers == 0 ? [id, pinned] : []
      let panel = try panelSearch(store, query)
      #expect(panel.pins == pins)
      #expect(panel.unpinned == unpinned)
      #expect(try librarySearch(store, query, .pinned) == pins)
      for scope in [LibraryScope.all, .texts, .category(.snippets)] {
        #expect(try librarySearch(store, query, scope) == library, "\(scope)")
      }
    }
  }
}
