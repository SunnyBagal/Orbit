import AppKit
import ClipCore
import ClipCoreTestSupport

/// The Library header's number when a count fails, the first one or a later one, when Categories is folded and when the last rows
/// of a search arrive later. Each part is tried, and all that fail are named. Synthetic and offscreen.
@main
@MainActor
enum LibraryHeaderCountsAppProbe {
  struct Failure: Error { let message: String }
  struct NoCount: Error {}
  static var checks = 0

  static func texts(_ view: NSView) -> [String] {
    ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
  }

  /// One window over a store of its own, with 64 texts of one app and two links of another.
  @MainActor
  final class Page {
    let store: ClipStore, model: LibraryViewModel, settings: AppSettings
    var links: [ItemID] = []
    private let controller = LibraryWindow(), content: NSView, directory: URL, defaults: UserDefaults, suite: String

    init() throws {
      directory = try makeTemporaryStoreDirectory("library-header-counts")
      store = try ClipStore(directory: directory.appendingPathComponent("store"))
      suite = "orbit-library-header-counts-\(UUID())"
      guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(message: "defaults") }
      self.defaults = defaults
      settings = AppSettings(defaults: defaults)
      for i in 0..<66 {
        let text = i < 64 ? "synthetic count clip \(i)" : "https://example.com/count/\(i)"
        let outcome = try store.ingest(
          RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(text))]),
          context: CaptureContext(frontmostAppBundleID: i < 64 ? "com.example.texts" : "com.example.links", now: Date()))
        guard case .stored(let id) = outcome else { throw Failure(message: "a clip was not stored") }
        if i >= 64 { links.append(id) }
      }
      controller.show(store: store, settings: settings,
                      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) }, onStoreMutated: {})
      guard let model = controller.activeModel, let content = controller.activeWindow?.contentView else { throw Failure(message: "window") }
      self.model = model
      self.content = content
    }

    func close() {
      LibraryViewModel.beforeCount = nil
      controller.close()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }

    func copyLink() throws {
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: 67, [(PasteboardTypes.plainText, .text("https://example.com/count/66"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.links", now: Date()))
      guard case .stored(let id) = outcome else { throw Failure(message: "a clip was not stored") }
      links.append(id)
    }

    /// What the sidebar's rows of apps and categories say as their number of clips.
    var sidebar: [String] {
      func labels(_ view: NSView) -> [String] {
        (String(describing: type(of: view)) == "SidebarNavButton" ? [view.accessibilityLabel() ?? ""] : []) + view.subviews.flatMap(labels)
      }
      return labels(content).compactMap { label in label.range(of: #"\d+ clips?$"#, options: .regularExpression).map { String(label[$0]) } }.sorted()
    }

    var numbers: [String] { texts(content).filter { $0.range(of: #"^\d+\+? clips?\b"#, options: .regularExpression) != nil } }

    func wait(_ what: String, _ ready: () -> Bool) async throws {
      for _ in 0..<300 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
      checks += 1
      if !ready() { throw Failure(message: "\(what), header \(numbers)") }
    }
    func rows(_ count: Int) async throws {
      try await wait("\(count) rows") { model.showsCurrentView && !model.isLoadingPage && model.items.count == count }
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    var failed: [String] = []
    // What fails is set before the window opens: it starts counting at once.
    let categories: @Sendable (Bool) async throws -> Void = { if $0 { throw NoCount() } }
    let every: @Sendable (Bool) async throws -> Void = { _ in throw NoCount() }
    let parts: [(String, (@Sendable (Bool) async throws -> Void)?, @MainActor (Page) async throws -> Void)] = [
      ("the categories' count fails", categories, categoriesFail), ("the apps' count fails", every, appsFail),
      ("Categories is folded", nil, folded), ("the last rows of a search", nil, lastRows), ("a later count fails", nil, recountFails),
    ]
    for (name, fails, part) in parts {
      LibraryViewModel.beforeCount = fails
      do {
        let page = try Page()
        defer { page.close() }
        try await part(page)
      } catch let error as Failure {
        failed.append("\(name): \(error.message)")
      } catch {
        failed.append("\(name): setup")
      }
    }
    for line in failed { print("FAIL library header counts: \(line)") }
    print("\(failed.isEmpty ? "PASS" : "FAIL") library header counts checks=\(checks) parts failed=\(failed.count) of \(parts.count)")
    if !failed.isEmpty { exit(1) }
  }

  static func categoriesFail(_ page: Page) async throws {
    try await page.wait("the apps are counted") { page.model.stats != nil }
    page.model.selectScope(.category(.snippets))
    try await page.rows(50)
    try await page.wait("the rows give the number") { page.numbers == ["50+ clips"] && page.model.categoryCounts.isEmpty }
    page.model.selectScope(.category(.links))
    try await page.rows(2)
    try await page.wait("all rows of a short category give the number") { page.numbers == ["2 clips · 2 today"] }
    // The next count works again.
    LibraryViewModel.beforeCount = nil
    page.model.selectScope(.category(.snippets))
    page.model.loadStats()
    try await page.wait("the count's own number") { page.numbers == ["64 clips"] }
  }

  static func appsFail(_ page: Page) async throws {
    try await page.wait("the header without the full count") { page.numbers == ["66 clips · 66 today"] }
    page.model.selectScope(.app("com.example.links"))
    try await page.rows(2)
    try await page.wait("the rows give the app's number") { page.numbers == ["2 clips · 2 today"] }
    checks += 1
    if page.model.stats != nil { throw Failure(message: "the full count didn't fail") }
  }

  static func recountFails(_ page: Page) async throws {
    page.model.selectScope(.app("com.example.links"))
    try await page.wait("the app's number") { page.numbers == ["2 clips · 2 today"] && page.model.categoryCounts[.links] == 2 }
    try await page.wait("the sidebar's numbers") { page.sidebar == ["2 clips", "2 clips", "64 clips", "64 clips"] }
    LibraryViewModel.beforeCount = { _ in throw NoCount() }
    try page.copyLink()
    page.model.scheduleRefresh()
    try await page.rows(3)
    try await page.wait("the rows give the app's number after the failed count") { page.numbers == ["3 clips · 3 today"] }
    try await page.wait("the sidebar has no old number") { page.sidebar.isEmpty }
    page.model.selectScope(.category(.links))
    try await page.rows(3)
    try await page.wait("the rows give the category's number") { page.numbers == ["3 clips · 3 today"] }
    // The next count works again.
    LibraryViewModel.beforeCount = nil
    page.model.loadStats()
    try await page.wait("the count's own numbers") { page.sidebar == ["3 clips", "3 clips", "64 clips", "64 clips"] && page.numbers == ["3 clips · 3 today"] }
  }

  static func folded(_ page: Page) async throws {
    page.model.selectScope(.category(.links))
    try await page.wait("the category's number") { page.numbers == ["2 clips · 2 today"] && page.model.categoryCounts[.links] == 2 }
    page.settings.setLibrarySectionCollapsed(true, section: "Categories")
    try page.store.delete(page.links[0])
    page.model.scheduleRefresh()
    try await page.rows(1)
    try await page.wait("one clip is left while Categories is folded") { page.numbers == ["1 clip · 1 today"] }
    // Unfolded again: from here on the old number may not come back.
    var seen: [String] = []
    let draw = page.model.onChange
    page.model.onChange = { kind in draw?(kind); seen += page.numbers }
    page.settings.setLibrarySectionCollapsed(false, section: "Categories")
    page.model.loadStats()
    try await page.wait("the category is counted again") { page.model.categoryCounts[.links] == 1 && page.numbers == ["1 clip · 1 today"] }
    checks += 1
    if seen.contains(where: { $0.hasPrefix("2 ") }) { throw Failure(message: "the old number came back: \(seen)") }
  }

  static func lastRows(_ page: Page) async throws {
    page.model.updateQuery("synthetic count")
    try await page.rows(50)
    try await page.wait("a page of a search") { page.numbers == ["50+ clips"] }
    page.model.loadMore()
    try await page.wait("the last 14 rows") { page.model.items.count == 64 && !page.model.hasMorePages }
    try await page.wait("all hits are counted") { page.numbers == ["64 clips · 64 today"] }
  }
}
