import AppKit
import ClipCore
import ClipCoreTestSupport

/// The Library's header says how many clips there are before the sidebar's full count is done, and
/// says the right number again after a copy, a pin and a delete. Synthetic and offscreen.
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
    var ids: [ItemID] = []
    for i in 0..<7 { ids.append(try copy("com.example.app\(i % 2)")) }

    let controller = LibraryWindow()
    controller.show(store: store, settings: AppSettings(defaults: defaults),
                    onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) }, onStoreMutated: {})
    defer { controller.close() }
    guard let model = controller.activeModel, let content = controller.activeWindow?.contentView else { throw Failure(message: "window") }
    func says(_ count: String) -> Bool { texts(content).contains { $0.hasPrefix("\(count) clips · ") } }

    // Nothing can arrive before this: the main thread was never free.
    let draw = model.onChange
    var headerBeforeCount: Bool?
    model.onChange = { kind in
      draw?(kind)
      if case .totals = kind, headerBeforeCount == nil {
        headerBeforeCount = model.stats == nil && model.totals?.totalItems == 7 && says("7")
      }
    }
    try await wait("the full count") { model.stats?.topApps.count == 2 }
    try check(headerBeforeCount == true, "the header waited for the full count")
    try check(says("7") && model.totals == model.stats?.totals, "both say the same")

    _ = try copy("com.example.app0")
    try store.pin(ids[0])
    try store.delete(ids[1])
    try store.delete(ids[2])
    model.scheduleRefresh()
    try await wait("the header after the changes") { says("6") && model.stats?.totalItems == 6 }
    try check(model.totals?.pinnedItems == 1 && model.totals == model.stats?.totals, "pins after the changes")
    model.selectScope(.pinned)
    try await wait("one pinned clip") { texts(content).contains { $0.hasPrefix("1 clip ·") } }

    // A filter chosen while the full count still runs: no number until the right one is known.
    let second = LibraryWindow()
    second.show(store: store, settings: AppSettings(defaults: defaults),
                onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) }, onStoreMutated: {})
    defer { second.close() }
    guard let other = second.activeModel, let page = second.activeWindow?.contentView else { throw Failure(message: "second window") }
    func numbers() -> [String] { texts(page).filter { $0.range(of: #"^\d+\+? clips?\b"#, options: .regularExpression) != nil } }
    let drawOther = other.onChange
    var seen: [String] = [], chosen = false
    other.onChange = { kind in
      drawOther?(kind)
      if chosen { seen += numbers() }
      guard case .totals = kind, !chosen, other.stats == nil else { return }
      chosen = true
      other.selectScope(.app("com.example.app0"))
      seen += numbers()
    }
    try await wait("the app's clips") { chosen && other.stats != nil && !other.isLoadingPage && other.showsCurrentView }
    try await wait("the app's number") { numbers() == ["4 clips · 4 today"] }
    // The number alone is right too: the day follows with the rows.
    try check(seen.allSatisfy { $0 == "4 clips" || $0 == "4 clips · 4 today" }, "a wrong or half number was shown: \(Set(seen).sorted())")

    // More clips than one page holds: the rows alone would only say "50+".
    for _ in 0..<60 { _ = try copy("com.example.app0") }
    other.scheduleRefresh()
    try await wait("the app's new number") { numbers() == ["64 clips"] && !other.isLoadingPage && other.items.count == 50 }
    let counted = other.stats
    other.stats = nil
    other.onChange?(.totals)
    try check(numbers().isEmpty, "a number was shown before the full count: \(numbers())")
    other.stats = counted
    other.onChange?(.totals)
    try check(numbers() == ["64 clips"], "the app's number came back")
  }
}
