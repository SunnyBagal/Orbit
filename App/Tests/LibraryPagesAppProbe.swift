import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Opening the history builds none of the Library's other pages. Each is there, in place and alone,
/// once its section is chosen. Synthetic clips, offscreen.
@main @MainActor
struct LibraryPagesAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Library pages probe passed")
      } catch {
        print("Library pages probe failed: \(error)")
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let folder = try makeTemporaryStoreDirectory("library-pages-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic clip"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.app", now: Date(timeIntervalSince1970: 1_765_500_000)))
    let suite = "orbit-library-pages-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), section: .library, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    guard let window = library.activeWindow, let model = library.activeModel, let content = window.contentView else { throw Failure(description: "No Library window") }
    window.setContentSize(NSSize(width: 1160, height: 700))

    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func pages() -> [NSView] {
      views(content).filter { $0 is CollectionsPage || $0 is PinsQueuePage || $0 is SessionsPage || $0 is CalendarPage }
    }
    func settle() async throws { try await Task.sleep(for: .milliseconds(200)); content.layoutSubtreeIfNeeded() }
    try await settle()
    guard pages().isEmpty else { throw Failure(description: "\(pages().count) hidden pages were built to show the history") }

    let wanted: [(WorkspaceTool, NSView.Type)] = [(.shelves, CollectionsPage.self), (.queue, PinsQueuePage.self),
                                                  (.activity, SessionsPage.self), (.agents, SessionsPage.self), (.calendar, CalendarPage.self)]
    for round in 1...2 {
      for (tool, type) in wanted {
        model.selectSection(.tool(tool))
        try await settle()
        let shown = pages().filter { !$0.isHidden }
        guard shown.count == 1, let page = shown.first, Swift.type(of: page) == type else { throw Failure(description: "\(tool), round \(round): \(shown.count) pages shown") }
        guard let room = page.superview, page.frame.width > 600, page.frame.height > 500, room.bounds.contains(page.frame)
        else { throw Failure(description: "\(tool), round \(round): at \(page.frame)") }
      }
      model.selectSection(.library)
      try await settle()
      guard pages().allSatisfy(\.isHidden) else { throw Failure(description: "a page stayed over the history") }
    }
    guard pages().count == 4 else { throw Failure(description: "\(pages().count) pages in the end, wanted 4") }
    library.close()
  }
}
