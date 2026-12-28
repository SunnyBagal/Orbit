import AppKit
import ClipCore
import ClipCoreTestSupport

/// The Library's header says how many clips there are while the sidebar's full count is held back,
/// and says the right number again after a copy, a pin and a delete. An app's or a category's page
/// shows no number until its own is counted. Synthetic and offscreen.
@main
@MainActor
enum LibraryHeaderFirstAppProbe {
  struct Failure: Error { let message: String }
  static var checks = 0
  static func check(_ condition: Bool, _ message: String) throws {
    checks += 1
    if !condition { throw Failure(message: message) }
  }
  static func wait(_ what: String, _ ready: () -> Bool) async throws {
    for _ in 0..<500 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
    try check(ready(), "timeout: \(what)")
  }
  static func texts(_ view: NSView) -> [String] {
    ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
  }
  /// Every "… clips" on screen: the header's is the only one.
  static func numbers(_ view: NSView) -> [String] {
    texts(view).filter { $0.range(of: #"^\d+\+? clips?\b"#, options: .regularExpression) != nil }
  }

  /// Holds back the apps' count (false) or the categories' (true) until it is let go.
  final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<Bool> = [], came: Set<Bool> = []
    func hold(_ categories: Bool) { lock.withLock { _ = held.insert(categories); _ = came.remove(categories) } }
    func letGo(_ categories: Bool) { lock.withLock { _ = held.remove(categories) } }
    /// A count has asked and stands still.
    func stands(_ categories: Bool) -> Bool { lock.withLock { held.contains(categories) && came.contains(categories) } }
    func pass(_ categories: Bool) async {
      lock.withLock { _ = came.insert(categories) }
      while lock.withLock({ held.contains(categories) }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await run()
      print("PASS library header first checks=\(checks)")
    } catch let error as Failure {
      print("FAIL library header first: \(error.message)")
      exit(1)
    } catch {
      print("FAIL library header first: setup")
      exit(1)
    }
  }

  static func run() async throws {
    let directory = try makeTemporaryStoreDirectory("library-header-first")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory.appendingPathComponent("store"))
    let suite = "orbit-library-header-first-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(message: "defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    var copies = 0
    func copy(_ app: String) throws -> ItemID {
      copies += 1
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: copies, [(PasteboardTypes.plainText, .text("synthetic header clip \(copies)"))]),
        context: CaptureContext(frontmostAppBundleID: app, now: Date()))
      guard case .stored(let id) = outcome else { throw Failure(message: "a clip was not stored") }
      return id
    }
    func open(_ window: LibraryWindow) throws -> (LibraryViewModel, NSView) {
      window.show(store: store, settings: AppSettings(defaults: defaults),
                  onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) }, onStoreMutated: {})
      guard let model = window.activeModel, let view = window.activeWindow?.contentView else { throw Failure(message: "window") }
      return (model, view)
    }
    var ids: [ItemID] = []
    for i in 0..<7 { ids.append(try copy("com.example.app\(i % 2)")) }

    let hold = Hold()
    LibraryViewModel.beforeCount = { await hold.pass($0) }
    defer { LibraryViewModel.beforeCount = nil; hold.letGo(false); hold.letGo(true) }
    hold.hold(false)
    let first = LibraryWindow(), (model, view) = try open(first)
    defer { first.close() }

    // The full count stands still, and the numbers are on screen.
    try await wait("the full count to begin") { hold.stands(false) }
    try await wait("the header while the count is held") { numbers(view) == ["7 clips · 7 today"] }
    try check(hold.stands(false) && model.stats == nil && model.categoryCounts.isEmpty, "the full count was not held back")

    // A few clips of one app: all its rows are there, but its number isn't counted yet.
    model.selectScope(.app("com.example.app0"))
    try await wait("the app's rows") { model.showsCurrentView && !model.isLoadingPage && model.items.count == 4 }
    try check(hold.stands(false) && model.stats == nil && numbers(view).isEmpty, "an app's number before its count: \(numbers(view))")
    // The categories are counted after the apps, and are held next.
    hold.hold(true)
    hold.letGo(false)
    try await wait("the app's number") { numbers(view) == ["4 clips · 4 today"] }
    try await wait("the categories' count to begin") { hold.stands(true) }
    model.selectScope(.category(.snippets))
    try await wait("the category's rows") { model.showsCurrentView && !model.isLoadingPage && model.items.count == 7 }
    try check(hold.stands(true) && model.categoryCounts.isEmpty && numbers(view).isEmpty, "a category's number before its count: \(numbers(view))")
    hold.letGo(true)
    try await wait("the category's number") { numbers(view) == ["7 clips · 7 today"] && model.categoryCounts[.snippets] == 7 }
    try check(model.totals == model.stats?.totals, "both say the same")

    model.selectScope(.all)
    _ = try copy("com.example.app0")
    try store.pin(ids[0])
    try store.delete(ids[1])
    try store.delete(ids[2])
    model.scheduleRefresh()
    try await wait("the header after the changes") { numbers(view) == ["6 clips · 6 today"] && model.stats?.totalItems == 6 }
    try check(model.totals?.pinnedItems == 1 && model.totals == model.stats?.totals, "pins after the changes")
    model.selectScope(.pinned)
    try await wait("one pinned clip") { numbers(view) == ["1 clip · 1 today"] }

    // More clips than one page holds: the rows alone would only say "50+".
    for _ in 0..<60 { _ = try copy("com.example.app0") }
    hold.hold(false)
    let second = LibraryWindow(), (other, page) = try open(second)
    defer { second.close() }
    try await wait("the second header while the count is held") { hold.stands(false) && numbers(page) == ["66 clips · 66 today"] }
    other.selectScope(.app("com.example.app0"))
    try await wait("the app's first page") { other.showsCurrentView && !other.isLoadingPage && other.items.count == 50 }
    try check(hold.stands(false) && other.stats == nil && numbers(page).isEmpty, "a long page's number before its count: \(numbers(page))")
    hold.letGo(false)
    try await wait("the long page's number") { numbers(page) == ["64 clips"] }
  }
}
