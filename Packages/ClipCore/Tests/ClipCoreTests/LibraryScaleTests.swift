@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Scale and behavioral-parity tests for index-driven Library paging, search, stats caching,
/// batched deletion, and batched text export. Synthetic data only.
@Suite("Library scale optimizations")
struct LibraryScaleTests {
  private func freshStore() throws -> (ClipStore, URL) {
    let dir = try makeTemporaryStoreDirectory("library-scale-tests")
    let store = try ClipStore(directory: dir)
    return (store, dir)
  }

  private func allPages(
    _ store: ClipStore,
    filter: LibraryFilter,
    limit: Int = 7
  ) throws -> [ItemSummary] {
    var collected: [ItemSummary] = []
    var cursor: PageCursor?
    var guardLoops = 0
    repeat {
      guardLoops += 1
      #expect(guardLoops <= 200, "pagination loop did not terminate")
      let page = try store.libraryPage(filter: filter, after: cursor, limit: limit)
      collected.append(contentsOf: page.items)
      cursor = page.next
    } while cursor != nil
    return collected
  }

  @Test("Two-panel keyset pagination merges text and images cleanly in descending (lastCopiedAt, id) order")
  func twoPanelPaginationOrderAndCompleteness() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let base = Date(timeIntervalSince1970: 1_765_400_000)
    var inserted: [ItemID] = []
    // Mix text and images, including shared timestamps to exercise (lastCopiedAt, id) tie-breaking.
    for i in 0..<24 {
      let ts = base.addingTimeInterval(Double((i / 2) * 10))
      let app = i % 3 == 0 ? "com.example.alpha" : "com.example.beta"
      let outcome: IngestOutcome
      if i % 4 == 0 {
        let png = Synthetic.image(width: 24 + i, height: 16, format: .png, seed: UInt64(i + 1))
        outcome = try store.ingest(
          RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.png, .bytes(png))]),
          context: CaptureContext(frontmostAppBundleID: app, now: ts)
        )
      } else {
        outcome = try store.ingest(
          RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("synthetic item \(i) token-\(i % 5)"))]),
          context: CaptureContext(frontmostAppBundleID: app, now: ts)
        )
      }
      if case .stored(let id) = outcome { inserted.append(id) }
    }
    try store.pin(inserted[0])
    try store.pin(inserted[1])
    try store.pin(inserted[4])

    // .all: all 24 items, strictly descending by (lastCopiedAt, id), zero duplicates.
    let allItems = try allPages(store, filter: LibraryFilter(scope: .all), limit: 5)
    #expect(allItems.count == 24)
    #expect(Set(allItems.map(\.id)) == Set(inserted))
    for pair in zip(allItems, allItems.dropFirst()) {
      let lhs = pair.0
      let rhs = pair.1
      let ordered = lhs.lastCopiedAt > rhs.lastCopiedAt
        || (lhs.lastCopiedAt == rhs.lastCopiedAt && rhs.id.rawValue.utf8.lexicographicallyPrecedes(lhs.id.rawValue.utf8))
      #expect(ordered, "items out of descending (lastCopiedAt, id) order")
    }

    // .pinned: 3 pins across both text and images in descending order.
    let pinned = try allPages(store, filter: LibraryFilter(scope: .pinned), limit: 2)
    #expect(pinned.count == 3)
    #expect(Set(pinned.map(\.id)) == Set([inserted[0], inserted[1], inserted[4]]))

    // .app: exact count for com.example.alpha (indices 0, 3, 6, 9, 12, 15, 18, 21 = 8 items).
    let alphaItems = try allPages(store, filter: LibraryFilter(scope: .app("com.example.alpha")), limit: 3)
    #expect(alphaItems.count == 8)
    #expect(alphaItems.allSatisfy { $0.sourceApp == "com.example.alpha" })
  }

  @Test("Library 1-char, 2-char, and 3+-char search matches across scopes, categories, and tail text")
  func librarySearchParity() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let base = Date(timeIntervalSince1970: 1_765_410_000)
    let longTail = String(repeating: "a", count: 1_200) + " needleTailMarker"
    let fixtures: [(String, String, Bool)] = [
      ("https://example.com/orbit-link", "com.example.browser", false),
      ("git status --short", "com.example.terminal", false),
      ("Short snippet zeta", "com.example.notes", false),
      (longTail, "com.example.notes", true),
    ]
    var ids: [ItemID] = []
    for (idx, item) in fixtures.enumerated() {
      let out = try store.ingest(
        RecordingSnapshot(changeCount: idx + 1, [(PasteboardTypes.plainText, .text(item.0))]),
        context: CaptureContext(frontmostAppBundleID: item.1, now: base.addingTimeInterval(Double(idx * 5)))
      )
      if case .stored(let id) = out {
        ids.append(id)
        if item.2 { try store.pin(id) }
      }
    }

    // 1-char preview search
    let oneChar = try allPages(store, filter: LibraryFilter(scope: .all, query: "z"))
    #expect(oneChar.map(\.id) == [ids[2]])

    // 2-char preview search (case-folded)
    let twoChar = try allPages(store, filter: LibraryFilter(scope: .all, query: "GI"))
    #expect(twoChar.map(\.id) == [ids[1]])

    // 3+-char search hitting tail past 1,024 chars (FTS path) in .all, .texts, .pinned, and .category(.notes)
    for scope: LibraryScope in [.all, .texts, .pinned, .category(.notes), .app("com.example.notes")] {
      let hits = try allPages(store, filter: LibraryFilter(scope: scope, query: "needleTailMarker"))
      #expect(hits.map(\.id) == [ids[3]], "failed tail search in scope \(scope)")
    }

    // Zero-hit 3+-char search returns empty cleanly
    let none = try store.libraryPage(filter: LibraryFilter(scope: .all, query: "zzzznomatch"))
    #expect(none.items.isEmpty)
    #expect(none.next == nil)

    // Category + search filter
    let linkHits = try allPages(store, filter: LibraryFilter(scope: .category(.links), query: "orbit"))
    #expect(linkHits.map(\.id) == [ids[0]])
  }

  @Test("libraryStats cache reflects pins immediately and invalidates on ingest, merge, and delete")
  func libraryStatsCacheCoherence() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date(timeIntervalSince1970: 1_765_420_000)
    let s0 = try store.libraryStats(now: now)
    #expect(s0.totalItems == 0)
    #expect(s0.totalCopies == 0)
    #expect(s0.pinnedItems == 0)

    guard case .stored(let id1) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("first clip"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: now)
    ),
    case .stored(let id2) = try store.ingest(
      RecordingSnapshot(changeCount: 2, [(PasteboardTypes.plainText, .text("second clip"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.b", now: now.addingTimeInterval(-86_400))
    ) else {
      Issue.record("expected stored items")
      return
    }

    let s1 = try store.libraryStats(now: now)
    #expect(s1.totalItems == 2)
    #expect(s1.todayItems == 1)
    #expect(s1.yesterdayItems == 1)
    #expect(s1.totalCopies == 2)
    #expect(s1.pinnedItems == 0)
    #expect(s1.topApps.count == 2)

    // Pin does not bump panel_stats.version, yet pinnedItems must stay immediately accurate.
    try store.pin(id1)
    let sPinned = try store.libraryStats(now: now)
    #expect(sPinned.pinnedItems == 1)
    #expect(sPinned.totalCopies == 2)

    // Re-copy merges and bumps numberOfCopies -> cache must invalidate.
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 3, [(PasteboardTypes.plainText, .text("first clip"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: now.addingTimeInterval(5))
    )
    let sMerged = try store.libraryStats(now: now)
    #expect(sMerged.totalCopies == 3)

    // Delete invalidates cache.
    try store.delete(id2)
    let sDeleted = try store.libraryStats(now: now)
    #expect(sDeleted.totalItems == 1)
    #expect(sDeleted.topApps.map(\.bundleID) == ["com.example.a"])

    // POSIX storageBytes matches diskUsage when no orphans exist.
    let usage = try store.diskUsage()
    #expect(sDeleted.storageBytes == usage.totalBytes)
  }

  @Test("Batched delete(ids) commits atomically, triggers single handler, sweeps blobs, and clears FTS markers")
  func batchedDeleteBehavior() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    final class Counter: @unchecked Sendable {
      let lock = NSLock()
      var commits = 0
      var handlers = 0
    }
    let counter = Counter()
    store.setSingleDeleteHandler {
      counter.lock.withLock { counter.handlers += 1 }
    }

    let base = Date(timeIntervalSince1970: 1_765_430_000)
    var toDelete: [ItemID] = []
    for i in 0..<12 {
      let payload = "batch-delete-token-\(i) " + String(repeating: "x", count: 5_000) // externalized blob > 4KB
      let out = try store.ingest(
        RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(payload))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app", now: base.addingTimeInterval(Double(i)))
      )
      if case .stored(let id) = out { toDelete.append(id) }
    }
    guard case .stored(let survivorID) = try store.ingest(
      RecordingSnapshot(changeCount: 100, [(PasteboardTypes.plainText, .text("keep-survivor-token"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.app", now: base.addingTimeInterval(100))
    ) else {
      Issue.record("expected survivor")
      return
    }

    let blobsBefore = try store.diskUsage().blobFileCount
    #expect(blobsBefore == 12)

    // Pass duplicates and a non-existent ID alongside the 12 real IDs.
    let batch = toDelete + [toDelete[0], ItemID("non-existent-id")]
    try store.delete(batch) {
      counter.lock.withLock { counter.commits += 1 }
    }

    #expect(counter.commits == 1)
    #expect(counter.handlers == 1)
    #expect(try store.isSearchRebuildPending() == true)
    #expect(try store.diskUsage().blobFileCount == 0)

    let remaining = try allPages(store, filter: LibraryFilter(scope: .all))
    #expect(remaining.map(\.id) == [survivorID])

    _ = try store.rebuildSearchIndexIfPending()
    #expect(try store.isSearchRebuildPending() == false)
    let deletedSearch = try store.libraryPage(filter: LibraryFilter(scope: .all, query: "batch-delete-token"))
    #expect(deletedSearch.items.isEmpty)
    let survivorSearch = try store.libraryPage(filter: LibraryFilter(scope: .all, query: "keep-survivor-token"))
    #expect(survivorSearch.items.map(\.id) == [survivorID])

    // Empty / all-missing batch is a no-op and fires neither callback nor handler.
    try store.delete([]) { counter.lock.withLock { counter.commits += 1 } }
    try store.delete([ItemID("still-missing")]) { counter.lock.withLock { counter.commits += 1 } }
    #expect(counter.commits == 1)
    #expect(counter.handlers == 1)
  }

  @Test("Batched exportableTexts(for:) matches exportableText(for:) across inline, blob, HTML, and file URLs")
  func batchedExportableTextsParity() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let base = Date(timeIntervalSince1970: 1_765_440_000)
    let largePlain = "large-export-body-" + String(repeating: "z", count: 6_000)
    let fileURLData = Data(URL(fileURLWithPath: "/tmp/orbit-synthetic-export.txt").absoluteString.utf8)

    let snapshots: [RecordingSnapshot] = [
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("inline plain text"))]),
      RecordingSnapshot(changeCount: 2, [(PasteboardTypes.plainText, .text(largePlain))]),
      RecordingSnapshot(changeCount: 3, [(PasteboardTypes.html, .text("<p>Hello <b>Orbit</b></p>"))]),
      RecordingSnapshot(changeCount: 4, [(PasteboardTypes.fileURL, .bytes(fileURLData))]),
    ]
    var ids: [ItemID] = []
    for (idx, snap) in snapshots.enumerated() {
      if case .stored(let id) = try store.ingest(snap, context: CaptureContext(now: base.addingTimeInterval(Double(idx)))) {
        ids.append(id)
      }
    }

    let batched = try store.exportableTexts(for: ids + [ItemID("missing-id")])
    #expect(batched.count == ids.count)
    #expect(batched[ItemID("missing-id")] == nil)
    for id in ids {
      let single = try store.exportableText(for: id)
      #expect(batched[id] == single, "mismatch for \(id)")
    }
  }

  @Test("Staged pending_delete items stay excluded from every Library query, stats cache, exportableTexts, and flush on batched delete(ids)")
  func pendingDeleteExcludedFromAllScalePaths() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date(timeIntervalSince1970: 1_765_450_000)
    let fileURLData = Data(URL(fileURLWithPath: "/tmp/orbit-staged-file.txt").absoluteString.utf8)
    let blobBody = "staged-blob-token " + String(repeating: "b", count: 5_000)

    func storeText(_ text: String, cc: Int, app: String, at date: Date) throws -> ItemID {
      guard case .stored(let id) = try store.ingest(
        RecordingSnapshot(changeCount: cc, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: app, now: date)
      ) else { throw ClipCoreError.notImplemented("expected stored") }
      return id
    }

    let keptSnippet = try storeText("kept snippet alpha", cc: 1, app: "com.example.kept", at: now.addingTimeInterval(-86_400))
    let stagedLink = try storeText("https://staged.example.com/path", cc: 2, app: "com.example.staged", at: now.addingTimeInterval(-60))
    let stagedCode = try storeText("git status --staged-marker", cc: 3, app: "com.example.staged", at: now.addingTimeInterval(-50))
    let stagedNote = try storeText(blobBody, cc: 4, app: "com.example.staged", at: now.addingTimeInterval(-40))
    guard case .stored(let stagedFile) = try store.ingest(
      RecordingSnapshot(changeCount: 5, [(PasteboardTypes.fileURL, .bytes(fileURLData))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.staged", now: now.addingTimeInterval(-30))
    ) else {
      Issue.record("expected stored file item")
      return
    }
    let png = Synthetic.image(width: 24, height: 24, format: .png, seed: 77)
    guard case .stored(let stagedImage) = try store.ingest(
      RecordingSnapshot(changeCount: 6, [(PasteboardTypes.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.staged", now: now.addingTimeInterval(-20))
    ) else {
      Issue.record("expected stored image item")
      return
    }
    let anotherKept = try storeText("another kept clip", cc: 7, app: "com.example.kept", at: now.addingTimeInterval(-10))
    try store.pin(stagedLink)
    try store.pin(keptSnippet)

    // Warm the libraryStats cache before staging.
    let before = try store.libraryStats(now: now)
    #expect(before.totalItems == 7)
    #expect(before.textItems == 6)
    #expect(before.imageItems == 1)
    #expect(before.pinnedItems == 2)

    let stagedIDs = [stagedLink, stagedCode, stagedNote, stagedFile, stagedImage]
    let token = try store.stageDelete(stagedIDs)

    // Every scope & category excludes staged rows.
    #expect(try allPages(store, filter: LibraryFilter(scope: .all)).map(\.id) == [anotherKept, keptSnippet])
    #expect(try allPages(store, filter: LibraryFilter(scope: .texts)).map(\.id) == [anotherKept, keptSnippet])
    #expect(try allPages(store, filter: LibraryFilter(scope: .images)).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned)).map(\.id) == [keptSnippet])
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.links))).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.code))).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.notes))).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.files))).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .app("com.example.staged"))).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .all, query: "s")).map(\.id) == [keptSnippet])
    #expect(try allPages(store, filter: LibraryFilter(scope: .all, query: "st")).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .all, query: "staged-marker")).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.code), query: "staged-marker")).isEmpty)

    // Stats cache invalidates immediately on staging and excludes staged rows from every count & topApps.
    let duringStage = try store.libraryStats(now: now)
    #expect(duringStage.totalItems == 2)
    #expect(duringStage.textItems == 2)
    #expect(duringStage.imageItems == 0)
    #expect(duringStage.pinnedItems == 1)
    #expect(duringStage.todayItems == 1)
    #expect(duringStage.yesterdayItems == 1)
    #expect(duringStage.totalCopies == 2)
    #expect(duringStage.topApps == [LibraryAppBucket(bundleID: "com.example.kept", count: 2)])

    // Batched exportableTexts excludes staged rows.
    let exported = try store.exportableTexts(for: stagedIDs + [keptSnippet])
    #expect(Array(exported.keys) == [keptSnippet])

    // Undo restores all counts and rows.
    _ = try store.undoStagedDelete(token: token)
    let afterUndo = try store.libraryStats(now: now)
    #expect(afterUndo.totalItems == 7)
    #expect(afterUndo.pinnedItems == 2)
    #expect(afterUndo.topApps.count == 2)

    // Re-stage, then commit via batched commitStagedDelete; verify storageBytes reflects unlinked blobs
    // even if libraryStats() runs inside onCommit before removeUnreferenced completes.
    let token2 = try store.stageDelete([stagedNote, stagedImage])
    let committed = try store.commitStagedDelete(token: token2, onCommit: {
      _ = try? store.libraryStats(now: now)
    })
    #expect(committed)
    let afterCommitStats = try store.libraryStats(now: now)
    let usage = try store.diskUsage()
    #expect(afterCommitStats.storageBytes == usage.totalBytes)

    // Batched delete(ids) flushes any active staged delete too.
    let token3 = try store.stageDelete([stagedCode])
    try store.delete([stagedFile, stagedLink])
    #expect(!store.hasPendingDeletes)
    #expect(try store.undoStagedDelete(token: token3).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .all)).map(\.id) == [anotherKept, keptSnippet])
  }

  @Test("T118-F1/F6: pinned + 1/2/3+-char search parity and pending-delete exclusion on pinned and FTS queries")
  func pinnedSearchParityAndPendingExclusion() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Date(timeIntervalSince1970: 1_765_460_000)
    func storeText(_ text: String, cc: Int, at date: Date) throws -> ItemID {
      guard case .stored(let id) = try store.ingest(
        RecordingSnapshot(changeCount: cc, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.pin", now: date)
      ) else { throw ClipCoreError.notImplemented("expected stored") }
      return id
    }

    let pinMatch = try storeText("pinned quartz alpha", cc: 1, at: now.addingTimeInterval(-30))
    let pinOther = try storeText("pinned cobalt beta", cc: 2, at: now.addingTimeInterval(-20))
    let unpinnedMatch = try storeText("unpinned quartz gamma", cc: 3, at: now.addingTimeInterval(-10))
    try store.pin(pinMatch)
    try store.pin(pinOther)
    _ = unpinnedMatch

    // Pinned scope with 1-char, 2-char, and 3+-char search must match only matching pins.
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "q")).map(\.id) == [pinMatch])
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "qu")).map(\.id) == [pinMatch])
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "quartz")).map(\.id) == [pinMatch])
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "zzzznomatch")).isEmpty)

    // Stage the matching pin: excluded from pinned scope, panel search pins, and FTS search; undo restores it.
    let token = try store.stageDelete([pinMatch])
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "q")).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "qu")).isEmpty)
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "quartz")).isEmpty)
    #expect(try store.search("qu", in: .text).pins.isEmpty)
    #expect(try store.search("quartz", in: .text).pins.isEmpty)

    _ = try store.undoStagedDelete(token: token)
    #expect(try allPages(store, filter: LibraryFilter(scope: .pinned, query: "quartz")).map(\.id) == [pinMatch])
    #expect(try store.search("qu", in: .text).pins.map(\.id) == [pinMatch])
    #expect(try store.search("quartz", in: .text).pins.map(\.id) == [pinMatch])
  }

  @Test("Notes lists long one-line clips with a NUL near the start")
  func notesIncludesLongClipsWithNUL() throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let base = Date(timeIntervalSince1970: 1_765_450_000)
    let titles = [
      "ab\0" + String(repeating: "c", count: 200),  // long: Notes
      "ab\0" + String(repeating: "é", count: 117),  // exactly 120 characters: Notes
      "ab\0" + String(repeating: "é", count: 116),  // 119 characters, over 120 bytes: a snippet
      String(repeating: "d", count: 200),  // long, no NUL: Notes
    ]
    for (i, title) in titles.enumerated() {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(title))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.nul", now: base.addingTimeInterval(Double(i)))
      )
    }

    let all = try allPages(store, filter: LibraryFilter(scope: .all))
    #expect(all.count == 4 && all.filter { $0.title.contains("\0") }.count == 3)
    let expected = all.filter { LibraryCategory.classify($0) == .notes }.map(\.id)
    #expect(expected.count == 3)
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.notes))).map(\.id) == expected)
    #expect(try allPages(store, filter: LibraryFilter(scope: .category(.snippets))).count == 1)
  }

  // Both histories make search scan clips newest first instead of starting from the index:
  // 22 clips is under the 2,000-clip limit, and 2,003 clips is over it with a word in over 2,000.
  @Test("Search finds a word past the preview of a long clip with a NUL near the start", arguments: [20, 2_001])
  func searchFindsLateWordInLongClipWithNUL(shortClips: Int) throws {
    let (store, dir) = try freshStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let base = Date(timeIntervalSince1970: 1_765_470_000)
    var changeCount = 0
    func add(_ text: String) throws -> ItemID {
      changeCount += 1
      return try #require(try store.ingest(
        RecordingSnapshot(changeCount: changeCount, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(
          frontmostAppBundleID: "com.example.nul", now: base.addingTimeInterval(Double(changeCount))
        )
      ).itemID)
    }

    // The word is rare in the small history and in every short clip of the large one.
    let common = shortClips > 2_000
    var short: [ItemID] = []
    for i in 0..<shortClips { short.append(try add("clip \(i)" + (common ? " needleword" : ""))) }
    let filler = "ab\0 " + String(repeating: "filler text ", count: 200)
    let without = try add(filler + "otherword")
    let late = try add(filler + "needleword")

    let matches = [late] + (common ? short.reversed() : [])
    let scopes: [(LibraryScope, [ItemID])] = [
      (.all, matches), (.texts, matches), (.app("com.example.nul"), matches),
      (.category(.notes), [late]),  // the short clips are snippets
    ]
    for (scope, expected) in scopes {
      let found = try allPages(store, filter: LibraryFilter(scope: scope, query: "needleword"), limit: 200).map(\.id)
      #expect(found.contains(late), "late word missed in \(scope)")
      #expect(!found.contains(without), "clip without the word returned in \(scope)")
      #expect(found == expected, "wrong clips or order in \(scope): \(found.count) of \(expected.count)")
    }
  }

  @Test("Fast code classification preserves exact prefix, prose-stopword, path, and syntax-marker rules")
  func codeClassificationParity() {
    let cases: [(String, LibraryCategory)] = [
      ("git status --short", .code),
      ("SELECT COUNT(*) FROM item", .code),
      ("select the file from disk", .snippets),
      ("for the record", .snippets),
      ("for item in list", .code),
      ("  ~/Projects/Orbit", .code),
      ("/usr/local/bin/tool", .code),
      ("--verbose", .code),
      ("foo -> bar", .code),
      ("x => x + 1", .code),
      ("std::vector<int>", .code),
      ("run();", .code),
      ("plain { braced }", .code),
      ("only { open brace", .snippets),
      ("```swift\nlet x = 1\n```", .code),
      ("https://example.com/path", .links),
      ("WWW.EXAMPLE.COM/test", .links),
      ("Hello world snippet", .snippets),
      (String(repeating: "a", count: 120), .notes),
      ("line one\nline two", .notes),
    ]
    for (title, expected) in cases {
      #expect(LibraryCategory.classifyTextTitle(title) == expected, "title mismatch: \(title)")
    }
  }
}
