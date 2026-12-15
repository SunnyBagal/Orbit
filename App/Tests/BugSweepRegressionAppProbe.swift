import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import ServiceManagement

/// Synthetic regression probe for T75/T78 bug sweep.
/// Never presents a window, never reads or writes the general pasteboard, never touches SMAppService.
@main
@MainActor
enum BugSweepRegressionAppProbe {
  struct Failure: Error {}

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var passed = 0
    let checks: [(String, () async throws -> Void)] = [
      ("T75-01-search-trim", searchWhitespace),
      ("T75-03-export-pages", exportUnloadedPages),
      ("T75-04-empty-text", emptyTextHistory),
      ("T75-06-wake-pause", independentWakeReasons),
    ]
    for (name, check) in checks {
      do {
        try await check()
        passed += 1
        print("BugSweep app check=\(name) status=pass")
      } catch {
        // Outcome categories only: no synthetic payloads, item identifiers, or filesystem paths.
        print("BugSweep app check=\(name) status=fail")
      }
    }
    let visibleWindows = NSApp.windows.filter(\.isVisible).count
    print("BugSweep app regressions: passed=\(passed) total=\(checks.count) visibleWindows=\(visibleWindows)")
    exit(passed == checks.count && visibleWindows == 0 ? 0 : 1)
  }

  static func require(_ condition: Bool) throws {
    guard condition else { throw Failure() }
  }

  static func searchWhitespace() async throws {
    let search = SearchInteraction { _, _, _ in throw Failure() }
    search.setQuery(" \n\t ")
    try require(search.query.isEmpty && !search.isLoading)
    try require(search.returnAction(selected: nil) == .history)

    let trimmedSearch = SearchInteraction { _, _, _ in SearchResultPage() }
    trimmedSearch.setQuery("  alpha  ")
    try require(trimmedSearch.query == "alpha")
    trimmedSearch.setQuery("alpha ")
    try require(trimmedSearch.query == "alpha")
  }

  static func exportUnloadedPages() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-export")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    let suite = "orbit-t89-export-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = folder.appendingPathComponent("export").path
    for index in 1...60 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("synthetic-export-row-\(index)"))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    }
    let model = LibraryViewModel(store: store, settings: settings,
      onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }
    model.loadFirstPage()
    for _ in 0..<500 {
      if !model.isLoadingPage { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try require(model.items.count == 50)
    guard let url = await model.exportCurrentViewToSecureText() else { throw Failure() }
    let text = try String(contentsOf: url, encoding: .utf8)
    try require(text.components(separatedBy: "synthetic-export-row-").count - 1 == 60)
    try require(model.items.count == 50)
  }

  static func emptyTextHistory() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-empty")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let list = TextListController(store: store)
    list.reload()
    try require(list.emptyStateText == "No text matches")
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic row"))]),
      context: CaptureContext())
    list.reload()
    try require(list.emptyStateText == nil)
    list.releaseWindow()
  }

  static func independentWakeReasons() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-wake")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let suite = "orbit-t89-wake-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let board = NSPasteboard(name: .init("orbit-t89-wake-\(UUID())"))
    defer { board.releaseGlobally() }
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    guard let scheduler = Mirror(reflecting: capture).children.first(where: { $0.label == "scheduler" })?.value as? PollScheduler
    else { throw Failure() }
    capture.start()
    defer { capture.stop() }
    _ = scheduler.pause(reason: [.displayAsleep, .systemAsleep])
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    try require(scheduler.pauseReasons == .displayAsleep)
    _ = scheduler.pause(reason: [.screenLocked, .sessionInactive, .systemAsleep])
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    try require(scheduler.pauseReasons == [.displayAsleep, .screenLocked, .systemAsleep])
    await capture.drain()
  }
}
