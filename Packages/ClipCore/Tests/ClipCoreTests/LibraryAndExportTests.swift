import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Library browsing, smart categories, stats, and secure file export")
struct LibraryAndExportTests {
  @Test("LibraryCategory classifies links, code/commands, notes, snippets, files, and images deterministically")
  func categoryClassification() throws {
    let store = try freshStore()
    let png = Synthetic.image(width: 24, height: 24, format: .png, seed: 4)
    let fileURL = Synthetic.fileURL("/tmp/orbit-synthetic/report.pdf")
    let longNote = String(repeating: "This is a detailed meeting reflection and prompt paragraph. ", count: 4)

    let cases: [([(String, Provider)], LibraryCategory)] = [
      ([(T.plainText, .text("https://github.com/SunnyBagal/orbit"))], .links),
      ([(T.plainText, .text("SELECT COUNT(*) FROM layoffs;"))], .code),
      ([(T.plainText, .text("git status --short"))], .code),
      ([(T.plainText, .text(longNote))], .notes),
      ([(T.plainText, .text("short reminder phrase"))], .snippets),
      ([(T.fileURL, .bytes(fileURL))], .files),
      ([(T.png, .bytes(png))], .images),
    ]

    for (index, (reps, expected)) in cases.enumerated() {
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, reps),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(index)", now: Date(timeIntervalSince1970: Double(index + 1) * 100))
      )
      let id = try #require(outcome.itemID)
      let summary = try store.summary(id)
      #expect(LibraryCategory.classify(summary) == expected)
    }
  }

  @Test("libraryPage supports keyset paging, app/category/pinned filters, and search queries")
  func libraryPagingAndFilters() throws {
    let store = try freshStore()
    let png = Synthetic.image(width: 16, height: 16, format: .png, seed: 1)

    let items: [(String, [(String, Provider)], Double)] = [
      ("com.example.browser", [(T.plainText, .text("https://example.com/one"))], 100),
      ("com.example.browser", [(T.plainText, .text("https://example.com/two"))], 200),
      ("com.example.terminal", [(T.plainText, .text("git commit -m test"))], 300),
      ("com.example.notes", [(T.plainText, .text("quick note alpha"))], 400),
      ("com.example.preview", [(T.png, .bytes(png))], 500),
    ]
    var ids: [ItemID] = []
    for (idx, (app, reps, ts)) in items.enumerated() {
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: idx + 1, reps),
        context: CaptureContext(frontmostAppBundleID: app, now: Date(timeIntervalSince1970: ts))
      )
      ids.append(try #require(outcome.itemID))
    }
    try store.pin(ids[2])

    // Keyset pagination across all items (limit 2).
    let page1 = try store.libraryPage(filter: LibraryFilter(scope: .all), limit: 2)
    #expect(page1.items.map(\.id) == [ids[4], ids[3]])
    let cursor1 = try #require(page1.next)
    let page2 = try store.libraryPage(filter: LibraryFilter(scope: .all), after: cursor1, limit: 2)
    #expect(page2.items.map(\.id) == [ids[2], ids[1]])
    let cursor2 = try #require(page2.next)
    let page3 = try store.libraryPage(filter: LibraryFilter(scope: .all), after: cursor2, limit: 2)
    #expect(page3.items.map(\.id) == [ids[0]])
    #expect(page3.next == nil)

    // Filter by app.
    let browserPage = try store.libraryPage(filter: LibraryFilter(scope: .app("com.example.browser")), limit: 10)
    #expect(browserPage.items.map(\.id) == [ids[1], ids[0]])

    // Filter by category (links) + search query.
    let linksPage = try store.libraryPage(filter: LibraryFilter(scope: .category(.links)), limit: 10)
    #expect(linksPage.items.map(\.id) == [ids[1], ids[0]])
    let searchedLinks = try store.libraryPage(filter: LibraryFilter(scope: .category(.links), query: "two"), limit: 10)
    #expect(searchedLinks.items.map(\.id) == [ids[1]])

    // Filter by pinned & images.
    #expect(try store.libraryPage(filter: LibraryFilter(scope: .pinned), limit: 10).items.map(\.id) == [ids[2]])
    #expect(try store.libraryPage(filter: LibraryFilter(scope: .images), limit: 10).items.map(\.id) == [ids[4]])
  }

  @Test("libraryStats reports accurate totals, day buckets, and topApps without reading content")
  func libraryStatsCounts() throws {
    let store = try freshStore()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let now = Date(timeIntervalSince1970: 1_765_300_000) // fixed UTC timestamp
    let todayStart = calendar.startOfDay(for: now)
    let yesterday = todayStart.addingTimeInterval(-3_600)
    let older = todayStart.addingTimeInterval(-200_000)
    let png = Synthetic.image(width: 16, height: 16, format: .png, seed: 2)

    let o1 = try store.ingest(RecordingSnapshot(changeCount: 1, [(T.plainText, .text("today-1"))]),
                              context: CaptureContext(frontmostAppBundleID: "com.example.a", now: todayStart.addingTimeInterval(60)))
    _ = try store.ingest(RecordingSnapshot(changeCount: 2, [(T.plainText, .text("today-1"))]),
                         context: CaptureContext(frontmostAppBundleID: "com.example.a", now: todayStart.addingTimeInterval(120)))
    _ = try store.ingest(RecordingSnapshot(changeCount: 3, [(T.plainText, .text("yesterday-1"))]),
                         context: CaptureContext(frontmostAppBundleID: "com.example.a", now: yesterday))
    _ = try store.ingest(RecordingSnapshot(changeCount: 4, [(T.png, .bytes(png))]),
                         context: CaptureContext(frontmostAppBundleID: "com.example.b", now: older))
    try store.pin(try #require(o1.itemID))

    let stats = try store.libraryStats(now: now, calendar: calendar)
    #expect(stats.totalItems == 3)
    #expect(stats.textItems == 2)
    #expect(stats.imageItems == 1)
    #expect(stats.pinnedItems == 1)
    #expect(stats.todayItems == 1)
    #expect(stats.yesterdayItems == 1)
    #expect(stats.totalCopies == 4)
    #expect(stats.storageBytes > 0)
    #expect(stats.topApps == [
      LibraryAppBucket(bundleID: "com.example.a", count: 2),
      LibraryAppBucket(bundleID: "com.example.b", count: 1),
    ])
  }

  @Test("Secure text export creates 0700 non-indexed backup-excluded folder and 0600 collision-free .txt files")
  func secureTextExportPermissionsAndContent() throws {
    let store = try freshStore()
    let exportRoot = try makeTemporaryStoreDirectory("secure-text-export")
    defer { try? FileManager.default.removeItem(at: exportRoot) }
    let secureDir = exportRoot.appendingPathComponent("Orbit Secure Texts", isDirectory: true)

    let payload = "Line one of saved note\nLine two with UTF-8: café ⌘"
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .text(payload))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.editor", now: Date(timeIntervalSince1970: 1_765_300_000))
    )
    let id = try #require(outcome.itemID)
    let text = try store.exportableText(for: id)
    #expect(text == payload)

    let saved1 = try ClipboardExporter.exportSecureText(text, into: secureDir, itemDate: Date(timeIntervalSince1970: 1_765_300_000))
    let saved2 = try ClipboardExporter.exportSecureText(text, into: secureDir, itemDate: Date(timeIntervalSince1970: 1_765_300_000))
    #expect(saved1 != saved2)
    #expect(saved1.pathExtension == "txt")
    #expect(saved2.lastPathComponent.hasSuffix("-2.txt"))
    #expect(try String(contentsOf: saved1, encoding: .utf8) == payload)

    let fm = FileManager.default
    let dirMode = (try fm.attributesOfItem(atPath: secureDir.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(dirMode == 0o700)
    #expect(fm.fileExists(atPath: secureDir.appendingPathComponent(".metadata_never_index").path))
    let backupExcluded = try secureDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    #expect(backupExcluded == true)

    let fileMode = (try fm.attributesOfItem(atPath: saved1.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(fileMode == 0o600)

    let summary = try store.summary(id)
    let bundleURL = try ClipboardExporter.exportSecureTextBundle(
      [(summary: summary, text: text)],
      into: secureDir,
      label: "Notes & Prompts",
      now: Date(timeIntervalSince1970: 1_765_300_000)
    )
    let bundleMode = (try fm.attributesOfItem(atPath: bundleURL.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(bundleMode == 0o600)
    let bundleContents = try String(contentsOf: bundleURL, encoding: .utf8)
    #expect(bundleContents.contains("com.example.editor") && bundleContents.contains(payload))
  }

  @Test("Image export preserves original bytes/extension and resolves screencapture default folder")
  func imageExportAndDefaultFolder() throws {
    let store = try freshStore()
    let exportDir = try makeTemporaryStoreDirectory("image-export")
    defer { try? FileManager.default.removeItem(at: exportDir) }

    let jpegBytes = Synthetic.image(width: 40, height: 30, format: .jpeg, seed: 5)
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.jpeg, .bytes(jpegBytes))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.camera", now: Date(timeIntervalSince1970: 1_765_300_123))
    )
    let id = try #require(outcome.itemID)
    let exportable = try #require(try store.exportableImage(for: id))
    #expect(exportable.fileExtension == "jpg")
    #expect(exportable.data == jpegBytes)

    let file1 = try ClipboardExporter.exportImage(exportable, into: exportDir, itemDate: Date(timeIntervalSince1970: 1_765_300_123))
    let file2 = try ClipboardExporter.exportImage(exportable, into: exportDir, itemDate: Date(timeIntervalSince1970: 1_765_300_123))
    #expect(file1 != file2)
    #expect(file1.pathExtension == "jpg")
    #expect(try Data(contentsOf: file1) == jpegBytes)

    // Screencapture location resolution falls back to ~/Desktop when missing, uses configured dir when valid.
    let fakeHome = exportDir.appendingPathComponent("home", isDirectory: true)
    let resolvedConfigured = ClipboardExporter.defaultImageDirectory(homeDirectory: fakeHome, screencaptureLocation: exportDir.path)
    #expect(resolvedConfigured.standardizedFileURL == exportDir.standardizedFileURL)
    let resolvedFallback = ClipboardExporter.defaultImageDirectory(homeDirectory: fakeHome, screencaptureLocation: "/nonexistent/orbit-test-dir")
    #expect(resolvedFallback.standardizedFileURL == fakeHome.appendingPathComponent("Desktop", isDirectory: true).standardizedFileURL)
  }
}
