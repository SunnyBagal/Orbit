@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Hardening of the Library and secure-export paths (post-merge audit of the Dec 9–10 Library work).
/// Synthetic content only.
@Suite("Library and export hardening")
struct LibraryExportHardeningTests {
  private func mode(_ url: URL) throws -> Int? {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
  }

  @Test("A symlinked 'Orbit Secure Texts' folder is refused and its target is left untouched")
  func symlinkedSecureFolderIsRefused() throws {
    let root = try makeTemporaryStoreDirectory("secure-symlink")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let target = root.appendingPathComponent("elsewhere", isDirectory: true)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    let chosen = root.appendingPathComponent("chosen", isDirectory: true)
    try fm.createDirectory(at: chosen, withIntermediateDirectories: true)
    let link = chosen.appendingPathComponent(ClipboardExporter.secureSubdirectoryName)
    try fm.createSymbolicLink(at: link, withDestinationURL: target)

    #expect(throws: ClipboardExporter.ExportError.invalidDestination) {
      try ClipboardExporter.exportSecureText("synthetic", into: chosen, itemDate: Date(timeIntervalSince1970: 1_765_300_000))
    }
    #expect(try mode(target) == 0o755)
    #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
  }

  @Test("Auto-named exports never replace an existing file and leave no temporary files")
  func autoNamedExportsNeverClobber() throws {
    let root = try makeTemporaryStoreDirectory("no-clobber")
    defer { try? FileManager.default.removeItem(at: root) }
    let date = Date(timeIntervalSince1970: 1_765_300_000)
    let first = try ClipboardExporter.exportSecureText("one", into: root, itemDate: date)
    // Occupy the next candidate name too, as a concurrent writer would.
    let secure = first.deletingLastPathComponent()
    let squatted = secure.appendingPathComponent(
      first.deletingPathExtension().lastPathComponent + "-2.txt")
    try Data("keep".utf8).write(to: squatted)

    let second = try ClipboardExporter.exportSecureText("two", into: root, itemDate: date)
    #expect(second.lastPathComponent.hasSuffix("-3.txt"))
    #expect(try String(contentsOf: first, encoding: .utf8) == "one")
    #expect(try String(contentsOf: squatted, encoding: .utf8) == "keep")
    #expect(try String(contentsOf: second, encoding: .utf8) == "two")
    #expect(try mode(second) == 0o600)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: secure.path).filter { $0.hasSuffix(".tmp") }
    #expect(leftovers.isEmpty)
  }

  @Test("A category page is never empty while matching rows remain past the scan budget")
  func sparseCategoryKeepsPaging() throws {
    let store = try freshStore()
    // One link, then more newer non-link snippets than one page's soft scan budget (10 x 100).
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .text("https://example.com/only-link"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: 1_000)))
    for index in 0..<1_100 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 2, [(T.plainText, .text("synthetic snippet \(index)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: Double(2_000 + index))))
    }
    let page = try store.libraryPage(filter: LibraryFilter(scope: .category(.links)), limit: 1)
    #expect(page.items.count == 1)
    #expect(page.items.first.map(LibraryCategory.classify) == .links)
  }

  @Test("Batched representation types match the per-item lookup, in order")
  func batchedTypesMatchSummaries() throws {
    let store = try freshStore()
    let png = Synthetic.image(width: 8, height: 8, format: .png, seed: 9)
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .text("alpha")), (T.html, .text("<b>alpha</b>"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: 100)))
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 2, [(T.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.b", now: Date(timeIntervalSince1970: 200)))
    let page = try store.libraryPage(filter: LibraryFilter(scope: .all), limit: 10)
    #expect(page.items.count == 2)
    for item in page.items {
      #expect(item.representationTypes == (try store.summary(item.id)).representationTypes)
    }
  }

  @Test("Plain-text previews cut on a scalar boundary, never a trailing U+FFFD")
  func previewCutsOnScalarBoundary() {
    let text = String(repeating: "é", count: 10)  // 2 bytes each
    let reps = [Representation(type: PasteboardTypes.plainText, data: Data(text.utf8))]
    let preview = TextExtraction.previewText(from: reps, fallbackTitle: "t", limit: 5)
    #expect(preview == "éé\n…")
    #expect(!preview.unicodeScalars.contains("\u{FFFD}"))
  }

  @Test("Export keeps plain text with an invalid UTF-8 byte instead of falling back to the title")
  func exportKeepsLossyPlainText() throws {
    let store = try freshStore()
    var bytes = Data("synthetic line".utf8)
    bytes.append(0xFF)
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .bytes(bytes))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: 100)))
    let id = try #require(outcome.itemID)
    let text = try store.exportableText(for: id)
    #expect(text.hasPrefix("synthetic line"))
  }

  @Test("Stats storage bytes match diskUsage when there are no orphans")
  func statsStorageMatchesDiskUsage() async throws {
    let store = try freshStore()
    let png = Synthetic.image(width: 32, height: 32, format: .png, seed: 3)
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: 100)))
    try await store.drainBackgroundWork()
    let stats = try store.libraryStats()
    #expect(stats.storageBytes == (try store.diskUsage()).totalBytes)
    #expect(stats.storageBytes > 0)
  }

  @Test("previewSource reads only the text formats of a text item and reports total stored bytes")
  func previewSourceText() throws {
    let store = try freshStore()
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .text("alpha")), (T.html, .text("<b>alpha</b>")),
                                         (T.png, .bytes(Synthetic.image(width: 8, height: 8, format: .png, seed: 2)))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: 100)))
    let id = try #require(outcome.itemID)
    let all = try store.representations(id)
    let source = try store.previewSource(id)
    if try store.summary(id).panel == .text {
      #expect(Set(source.textRepresentations.map(\.type)).isSubset(of: [T.plainText, T.rtf, T.html]))
      #expect(source.textRepresentations.contains { $0.type == T.plainText && $0.data == Data("alpha".utf8) })
      #expect(source.imageURL == nil && source.imageData == nil)
    }
    #expect(source.byteCount == all.reduce(0) { $0 + $1.data.count })
  }

  @Test("previewSource hands back an image's file (or inline bytes) without text, with total stored bytes")
  func previewSourceImage() throws {
    let store = try freshStore()
    let png = Synthetic.image(width: 900, height: 700, format: .png, seed: 6)
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.a", now: Date(timeIntervalSince1970: 100)))
    let id = try #require(outcome.itemID)
    let source = try store.previewSource(id)
    let exportable = try #require(try store.exportableImage(for: id))
    #expect(source.textRepresentations.isEmpty)
    if let url = source.imageURL {
      #expect(try Data(contentsOf: url) == exportable.data)
    } else {
      #expect(source.imageData == exportable.data)
    }
    #expect(source.byteCount == (try store.representations(id)).reduce(0) { $0 + $1.data.count })
  }
}
