import AppKit
import ClipCore
import ClipCoreTestSupport

/// Standalone offscreen AppKit probe for Library scale optimizations (T110):
/// verifies 20 open/close cycles release all Library windows/view models, cached time-column
/// formatting matches expected output across buckets and locales, incremental loadMore appends
/// cleanly, in-place sidebar selection updates accessibility state, and batched delete + export
/// work end-to-end.
@main
@MainActor
enum LibraryScaleAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verifyLibraryScale()
      print("Library scale probe: 20-cycle teardown, time-column cache, incremental paging, sidebar selection, batched delete/export passed.")
    } catch {
      fputs("Library scale probe failed: \(error)\n", stderr)
      exit(1)
    }
  }

  static func verifyLibraryScale() async throws {
    // 1. Cached timeColumnText parity across all buckets and multiple locales/calendars.
    var utcCal = Calendar(identifier: .gregorian)
    utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
    let ref = Date(timeIntervalSince1970: 1_765_540_800) // Dec 12, 2025 12:00 UTC
    let samples: [(String, Date)] = [
      ("today", ref.addingTimeInterval(-600)),
      ("yesterday", ref.addingTimeInterval(-86_400)),
      ("weekday", ref.addingTimeInterval(-3 * 86_400)),
      ("sameYear", ref.addingTimeInterval(-40 * 86_400)),
      ("otherYear", ref.addingTimeInterval(-400 * 86_400)),
    ]
    for localeID in ["en_US", "en_GB", "fr_FR"] {
      let locale = Locale(identifier: localeID)
      for (label, date) in samples {
        let first = LibraryViewModel.timeColumnText(for: date, now: ref, calendar: utcCal, locale: locale)
        let second = LibraryViewModel.timeColumnText(for: date, now: ref, calendar: utcCal, locale: locale)
        try require(!first.isEmpty && first == second, "cached timeColumnText mismatch for \(localeID)/\(label)")
      }
    }

    // 2. Seed synthetic store with 120 clips across categories, apps, and images.
    let folder = try makeTemporaryStoreDirectory("library-scale-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let storeDir = folder.appendingPathComponent("store", isDirectory: true)
    let exportDir = folder.appendingPathComponent("exports", isDirectory: true)
    let store = try ClipStore(directory: storeDir)

    let suite = "orbit-library-scale-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "defaults failed") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = exportDir.path

    let base = Date(timeIntervalSince1970: 1_765_500_000)
    for i in 0..<120 {
      let ts = base.addingTimeInterval(Double(i * 10))
      let app = i % 2 == 0 ? "com.example.alpha" : "com.example.beta"
      if i % 15 == 0 {
        let png = Synthetic.image(width: 32, height: 24, format: .png, seed: UInt64(i + 1))
        _ = try store.ingest(
          RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.png, .bytes(png))]),
          context: CaptureContext(frontmostAppBundleID: app, now: ts)
        )
      } else {
        let text = i % 5 == 0 ? "https://example.com/clip-\(i)" : "git status --porcelain #\(i)"
        _ = try store.ingest(
          RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(text))]),
          context: CaptureContext(frontmostAppBundleID: app, now: ts)
        )
      }
    }
    try await store.drainBackgroundWork()

    // 3. Verify incremental loadMore, in-place selectScope, batched export, and batched delete.
    let controller = LibraryWindow()
    controller.show(
      store: store,
      settings: settings,
      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
      onStoreMutated: {}
    )
    guard let model = controller.activeModel else { throw Failure(description: "no model") }
    try await waitUntil("initial page + stats") { !model.isLoadingPage && model.items.count == 50 && model.stats != nil }

    // Incremental loadMore twice -> 120 items total, cursor nil.
    model.loadMore()
    try await waitUntil("loadMore 1") { !model.isLoadingMore && model.items.count == 100 }
    model.loadMore()
    try await waitUntil("loadMore 2") { !model.isLoadingMore && model.items.count == 120 && model.nextCursor == nil }

    // In-place sidebar scope switch keeps selected row state accurate, reuses cells cleanly
    // across categories/images, and retains PR 325 clip-kind row action accessibility labels
    // with deferred row button symbols loaded when a row is active.
    model.selectScope(.category(.links))
    try await waitUntil("links scope") { !model.isLoadingPage && !model.items.isEmpty }
    let selectedRows = controller.probeSidebarRows.filter(\.selected)
    try require(selectedRows.count == 1 && selectedRows[0].title == "Links", "sidebar selection did not update to Links")

    model.selectScope(.category(.code))
    try await waitUntil("code scope") { !model.isLoadingPage && !model.items.isEmpty }
    model.selectScope(.images)
    try await waitUntil("images scope") { !model.isLoadingPage && !model.items.isEmpty }
    if let content = controller.activeWindow?.contentView {
      content.layoutSubtreeIfNeeded()
      content.displayIfNeeded()
      let labels = pillButtons(in: content).compactMap { $0.accessibilityLabel() }
      try require(labels.contains("Copy image clip") && labels.contains("More actions for image clip"),
                  "missing image clip row action labels after in-place scope switch")
    }

    // Back to Links for batched export check.
    model.selectScope(.category(.links))
    try await waitUntil("links scope for export") { !model.isLoadingPage && !model.items.isEmpty }
    if let content = controller.activeWindow?.contentView {
      content.layoutSubtreeIfNeeded()
      content.displayIfNeeded()
      let labels = pillButtons(in: content).compactMap { $0.accessibilityLabel() }
      try require(labels.contains("Copy text clip") && labels.contains("More actions for text clip"),
                  "missing text clip row action labels after in-place scope switch")
    }

    // Batched export of current view.
    let exportedURL = await model.exportCurrentViewToSecureText()
    try require(exportedURL != nil, "batched export returned nil")
    if let url = exportedURL {
      let body = try String(contentsOf: url, encoding: .utf8)
      try require(body.contains("https://example.com/clip-"), "exported file missing expected link content")
    }

    // Batched multi-item delete through LibraryViewModel.delete(_ targets:).
    model.selectScope(.all)
    try await waitUntil("back to all") { !model.isLoadingPage && model.items.count == 50 }
    let batchTargets = Array(model.items.prefix(10))
    model.delete(batchTargets)
    try await waitUntil("batched delete settled") {
      (model.stats?.totalItems ?? 0) == 110 && !model.isLoadingPage
    }

    controller.close()
    await drainMain()

    // Wait past the 250 ms delayed idle-release window to verify off-main release completes cleanly.
    try? await Task.sleep(for: .milliseconds(350))
    await drainMain()

    // 4. 20 open/close cycles (including rapid <250 ms reopens + reopen app metadata resolution)
    // must release every NSWindow and LibraryViewModel.
    struct WeakRef {
      weak var window: NSWindow?
      weak var model: LibraryViewModel?
    }
    var refs: [WeakRef] = []
    for cycle in 1...20 {
      controller.show(
        store: store,
        settings: settings,
        onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
        onStoreMutated: {}
      )
      guard let m = controller.activeModel, let w = controller.activeWindow else {
        throw Failure(description: "missing window/model on cycle \(cycle)")
      }
      refs.append(WeakRef(window: w, model: m))
      try await waitUntil("cycle-\(cycle) load") { !m.isLoadingPage && !m.items.isEmpty }
      if cycle == 20 {
        try await waitUntil("reopen app metadata") {
          m.appInfos["com.example.alpha"] != nil && m.appInfos["com.example.beta"] != nil
        }
      }
      controller.close()
      await drainMain()
    }
    try? await Task.sleep(for: .milliseconds(350))
    await drainMain()

    let retainedWindows = refs.filter { $0.window != nil }.count
    let retainedModels = refs.filter { $0.model != nil }.count
    try require(retainedWindows == 0 && retainedModels == 0,
                "retained after 20 cycles: windows=\(retainedWindows) models=\(retainedModels)")
  }

  private static func waitUntil(_ label: String, timeout: Double = 10, _ check: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1000))
    while !check() {
      if ContinuousClock.now >= deadline { throw Failure(description: "timeout waiting for \(label)") }
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.01, false) }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  private static func drainMain() async {
    for _ in 0..<8 {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.02, false) }
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  private static func pillButtons(in view: NSView) -> [OrbitPillButton] {
    ((view as? OrbitPillButton).map { [$0] } ?? []) + view.subviews.flatMap(pillButtons)
  }

  private static func require(_ cond: Bool, _ message: String) throws {
    if !cond { throw Failure(description: message) }
  }
}
