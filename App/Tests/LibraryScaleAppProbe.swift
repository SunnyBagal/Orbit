import AppKit
import ClipCore
import ClipCoreTestSupport
import os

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
      try verifyExportSkipsDeletedClips()
      print("Library scale probe: export leaves out clips deleted while it runs.")
      try await verifyCountsSurviveCancelledReload()
      print("Library scale probe: sidebar counts survive a cancelled reload.")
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

    // In-place sidebar scope switch keeps selected row state accurate.
    model.selectScope(.category(.links))
    try await waitUntil("links scope") { !model.isLoadingPage && !model.items.isEmpty }
    let selectedRows = controller.probeSidebarRows.filter(\.selected)
    try require(selectedRows.count == 1 && selectedRows[0].title == "Links", "sidebar selection did not update to Links")

    // Code -> Images -> Links: every visible row's own cell carries its own clip's actions (and,
    // for unique link titles, its own title), and rows shared by both scopes keep the same cell
    // object (in-place reuse). App-metadata reloads replace every cell, so they are counted
    // through a forwarding wrapper: the fixture's lookups settle first, and a reload that still
    // lands inside a transition is reported as inconclusive, never as a pass.
    guard let window = controller.activeWindow, let content = window.contentView else {
      throw Failure(description: "no Library window content")
    }
    guard let forward = model.onChange else { throw Failure(description: "controller installed no model callback") }
    var metadataEvents = 0
    model.onChange = { kind in
      if case .feedAppMetadata = kind { metadataEvents += 1 }
      forward(kind)
    }
    try await waitUntil("fixture app metadata") {
      model.appInfos["com.example.alpha"] != nil && model.appInfos["com.example.beta"] != nil
    }
    var seenEvents = metadataEvents
    var quietSince = ContinuousClock.now
    try await waitUntil("app metadata quiet") {
      if metadataEvents != seenEvents { seenEvents = metadataEvents; quietSince = ContinuousClock.now }
      return ContinuousClock.now - quietSince >= .milliseconds(400)
    }

    model.selectScope(.category(.code))
    try await waitUntil("code scope") { !model.isLoadingPage && !model.items.isEmpty }
    try require(model.scope == .category(.code) && model.items.count == 50 && model.nextCursor != nil
                  && model.items.allSatisfy { LibraryCategory.classify($0) == .code },
                "code scope shows the wrong clips")
    let codeRows = try visibleRows(in: content, itemCount: model.items.count)
    try requireOwnRows(codeRows, items: model.items, checkTitles: false, "code")

    var eventsBefore = metadataEvents
    model.selectScope(.images)
    try await waitUntil("images scope") { !model.isLoadingPage && !model.items.isEmpty }
    try require(model.scope == .images && model.items.count == 8 && model.items.allSatisfy { $0.panel == .images },
                "images scope shows the wrong clips")
    let imageRows = try visibleRows(in: content, itemCount: model.items.count)
    try requireOwnRows(imageRows, items: model.items, checkTitles: false, "code->images")
    try require(metadataEvents == eventsBefore, "INCONCLUSIVE code->images: app-metadata reload during the switch")
    try requireSameCells(codeRows, imageRows, sharedBelow: 8, "code->images")

    // Back to Links for batched export check. Rows 0-7 are reused image cells, rows 8-15 are new.
    eventsBefore = metadataEvents
    model.selectScope(.category(.links))
    try await waitUntil("links scope for export") { !model.isLoadingPage && !model.items.isEmpty }
    try require(model.scope == .category(.links) && model.items.count == 16
                  && model.items.allSatisfy { LibraryCategory.classify($0) == .links },
                "links scope shows the wrong clips")
    let linkRows = try visibleRows(in: content, itemCount: model.items.count)
    try requireOwnRows(linkRows, items: model.items, checkTitles: true, "images->links")
    try require(metadataEvents == eventsBefore, "INCONCLUSIVE images->links: app-metadata reload during the switch")
    try requireSameCells(imageRows, linkRows, sharedBelow: 8, "images->links")

    // Batched export of current view.
    let exportedURL = await model.exportCurrentViewToSecureText()
    try require(exportedURL != nil, "batched export returned nil")
    if let url = exportedURL {
      let body = try String(contentsOf: url, encoding: .utf8)
      try require(body.contains("https://example.com/clip-"), "exported file missing expected link content")
    }

    // The selected row is the only selected one, and every row offers exactly its own two actions
    // and one checkbox, unchecked and named by its kind.
    let firstLink = model.items[0]
    model.selectItem(firstLink)
    try await waitUntil("first link selected") { model.selectedID == firstLink.id }
    try await waitUntil("selected row reported") { actionState(in: content, row: 0).selected }
    let selectedState = actionState(in: content, row: 0)
    try require(selectedState.shown == ["Copy text clip", "More actions for text clip"] && selectedState.checks == 1,
                "selected row actions: shown=\(selectedState.shown) checkboxes=\(selectedState.checks)")
    let nextState = actionState(in: content, row: 1)
    try require(!nextState.selected && nextState.shown == selectedState.shown && nextState.checks == 1, "row 1 is selected too, or lacks its own actions")
    model.onChange = forward

    // Batched multi-item delete through LibraryViewModel.delete(_ targets:).
    model.selectScope(.all)
    try await waitUntil("back to all") { !model.isLoadingPage && model.items.count == 50 }
    let batchTargets = Array(model.items.prefix(10))
    model.delete(batchTargets)
    try await waitUntil("batched delete settled") {
      (model.stats?.totalItems ?? 0) == 110 && !model.isLoadingPage
    }

    // 3b. Idle release, observed through the controller's own private handle and token (read by
    // reflection; no product change). `pending` means a release is scheduled or running and its
    // completion callback hasn't cleared the handle; only a completion with the current token does.
    // (a) Close: a release is scheduled under a new token, then completes under that token.
    let beforeClose = try idleRelease(controller)
    try require(!beforeClose.pending, "idle release pending while the Library is open")
    controller.close()
    let closedA = try idleRelease(controller)
    try require(closedA.pending && closedA.token != nil && closedA.token != beforeClose.token,
                "close scheduled no idle release")
    try await waitUntil("idle release completion (a)", timeout: 5) { (try? idleRelease(controller))?.pending == false }
    try require(try idleRelease(controller).token == closedA.token, "idle release (a) completed under another token")

    // (b) Close, then reopen in the same main-actor turn (no suspension, so well before the 250 ms
    // deadline): show drops the handle, and nothing re-arms it after every release deadline passes.
    // (a) left the Library closed and close() only closes an open window, so reopen and load first.
    controller.show(
      store: store,
      settings: settings,
      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
      onStoreMutated: {}
    )
    guard let openB = controller.activeModel else { throw Failure(description: "no model before (b)") }
    try await waitUntil("open before (b) load") { !openB.isLoadingPage && !openB.items.isEmpty }
    try require(try !idleRelease(controller).pending, "idle release pending after reopen before (b)")
    controller.close()
    let closedB = try idleRelease(controller)
    try require(closedB.pending && closedB.token != closedA.token, "second close scheduled no idle release")
    controller.show(
      store: store,
      settings: settings,
      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
      onStoreMutated: {}
    )
    try require(try !idleRelease(controller).pending, "reopen kept the idle release handle")
    guard let reopened = controller.activeModel else { throw Failure(description: "no model after reopen (b)") }
    try await waitUntil("reopen (b) load") { !reopened.isLoadingPage && !reopened.items.isEmpty }
    try await fenceIdleRelease()
    let afterB = try idleRelease(controller)
    try require(!afterB.pending && afterB.token == closedB.token, "idle release state changed after reopen (b)")

    // (c) Close, reopen, close: the last close owns the handle until its own release completes.
    controller.close()
    let closedC1 = try idleRelease(controller)
    controller.show(
      store: store,
      settings: settings,
      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
      onStoreMutated: {}
    )
    controller.close()
    let closedC2 = try idleRelease(controller)
    try require(closedC2.pending && closedC2.token != nil && closedC2.token != closedC1.token,
                "replacement close did not take over the idle release")
    try await waitUntil("idle release completion (c)", timeout: 5) { (try? idleRelease(controller))?.pending == false }
    try require(try idleRelease(controller).token == closedC2.token, "idle release (c) completed under another token")
    try await fenceIdleRelease()
    try require(try !idleRelease(controller).pending, "idle release re-armed after (c)")
    await drainMain()

    // 4. 20 open/close cycles must release every NSWindow and LibraryViewModel; cycle 20 also
    // waits for reopen app metadata. Reopen timing against the 250 ms idle release is not controlled.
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

  /// A clip deleted after the export listed it must reach neither the file nor the count, and an
  /// export with nothing left writes no file.
  private static func verifyExportSkipsDeletedClips() throws {
    let folder = try makeTemporaryStoreDirectory("library-scale-export-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let exportDir = folder.appendingPathComponent("exports", isDirectory: true)
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    for i in 0..<3 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("export sample \(i)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.alpha", now: Date(timeIntervalSince1970: 1_765_500_000 + Double(i)))
      )
    }
    func exportedFiles() -> Int {
      let files = FileManager.default.enumerator(at: exportDir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
      return files.filter { $0.pathExtension == "txt" }.count
    }
    let listed = try store.libraryPage(filter: LibraryFilter(scope: .all, query: ""), after: nil, limit: 50).items
    try require(listed.count == 3, "export fixture lists \(listed.count) clips")

    let token = try store.stageDelete([listed[0].id])
    guard let partial = try LibraryViewModel.writeSecureTextExport(of: listed, from: store, into: exportDir, label: "All") else {
      throw Failure(description: "export with two clips left wrote nothing")
    }
    let body = try String(contentsOf: partial.url, encoding: .utf8)
    try require(!body.contains(listed[0].title), "export contains a clip deleted while it ran")
    try require(body.contains(listed[1].title) && body.contains(listed[2].title), "export lost a clip that still exists")
    try require(partial.count == 2, "export of two clips reports \(partial.count)")
    _ = try store.undoStagedDelete(token: token)

    let before = exportedFiles()
    _ = try store.stageDelete(listed.map(\.id))
    let empty = try LibraryViewModel.writeSecureTextExport(of: listed, from: store, into: exportDir, label: "All")
    try require(empty == nil && before == 1 && exportedFiles() == before, "export with every clip deleted wrote a file")
  }

  /// A reload owes the sidebar a count refresh. Whatever cancels that reload's page load must not
  /// lose it, and the counts must still load after the page. Each cancel lands in the reload's own
  /// main-actor turn, so the page load can't finish first.
  private static func verifyCountsSurviveCancelledReload() async throws {
    let folder = try makeTemporaryStoreDirectory("library-scale-counts-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-scale-counts-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "defaults failed") }
    defer { defaults.removePersistentDomain(forName: suite) }
    var total = 0
    func addClip() throws {
      total += 1
      _ = try store.ingest(
        RecordingSnapshot(changeCount: total, [(PasteboardTypes.plainText, .text("count sample \(total)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.alpha", now: Date(timeIntervalSince1970: 1_765_500_000 + Double(total)))
      )
    }
    for _ in 0..<60 { try addClip() }

    let model = LibraryViewModel(
      store: store,
      settings: AppSettings(defaults: defaults),
      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
      onStoreMutated: {},
      onOpenSettings: {}
    )
    defer { model.teardown() }
    let cancels: [(name: String, run: @MainActor (LibraryViewModel) -> Void)] = [
      ("scope click", { $0.selectScope(.texts) }),
      ("search", { $0.query = "sample"; $0.loadFirstPage() }),
      ("deleted row", { $0.removeDeletedItem(ItemID("not-loaded")) }),
      ("clear", { $0.invalidateAfterDestructiveAttempt() }),
    ]
    var stale: [String] = []
    for cancel in cancels {
      model.onChange = nil
      model.reloadAll()
      try await waitUntil("counts before \(cancel.name)") { !model.isLoadingPage && model.stats?.totalItems == total }

      try addClip()
      var countsBeforePage = false
      var sawFeed = false
      model.onChange = { kind in
        guard case .feed = kind, !sawFeed else { return }
        sawFeed = true
        countsBeforePage = model.stats?.totalItems == total
      }
      model.reloadAll()
      cancel.run(model)
      do {
        try await waitUntil("counts after \(cancel.name)", timeout: 3) { !model.isLoadingPage && model.stats?.totalItems == total }
      } catch {
        stale.append(cancel.name)
      }
      try require(sawFeed && !countsBeforePage, "\(cancel.name): counts loaded before the page")
    }
    try require(stale.isEmpty, "sidebar counts stay stale after a reload cancelled by: \(stale.joined(separator: ", "))")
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

  private static func allViews(in view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(allViews)
  }

  /// One laid-out visible feed row: its own cell (held strongly so identity can't be recycled),
  /// that cell's row-action labels, and its text-field strings outside the action buttons.
  private struct VisibleRow {
    let row: Int
    let cell: NSView
    let labels: [String]
    let texts: [String]
  }

  private static func feedTable(in content: NSView) throws -> NSTableView {
    let tables = allViews(in: content).compactMap { $0 as? NSTableView }
      .filter { String(describing: type(of: $0)).contains("LibraryFeedTableView") }
    guard tables.count == 1 else { throw Failure(description: "expected one feed table, found \(tables.count)") }
    return tables[0]
  }

  private static func visibleRows(in content: NSView, itemCount: Int) throws -> [VisibleRow] {
    content.layoutSubtreeIfNeeded()
    content.displayIfNeeded()
    let table = try feedTable(in: content)
    let range = table.rows(in: table.visibleRect)
    let rows: [VisibleRow] = (range.location..<(range.location + range.length)).compactMap { row in
      guard row < itemCount, let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
      let pills = pillButtons(in: cell)
      let texts = allViews(in: cell)
        .filter { view in !pills.contains { view.isDescendant(of: $0) } }
        .compactMap { ($0 as? NSTextField)?.stringValue }
      return VisibleRow(row: row, cell: cell, labels: rowActions(cell), texts: texts)
    }
    try require(rows.contains { $0.row == 0 }, "row 0 is not laid out and visible")
    return rows
  }

  /// Each visible row's own cell offers exactly its own clip kind's Copy and More actions and no
  /// action of the other kind; with `checkTitles`, it also shows its own clip's (unique) title.
  private static func requireOwnRows(_ rows: [VisibleRow], items: [ItemSummary], checkTitles: Bool, _ step: String) throws {
    for r in rows {
      let item = items[r.row]
      let kind = item.panel == .images ? "image clip" : "text clip"
      let other = item.panel == .images ? "text clip" : "image clip"
      try require(r.labels.filter { $0 == "Copy \(kind)" }.count == 1 && r.labels.filter { $0 == "More actions for \(kind)" }.count == 1,
                  "\(step): row \(r.row) lacks its own \(kind) actions")
      try require(!r.labels.contains { $0.hasSuffix(other) }, "\(step): row \(r.row) keeps a \(other) action")
      if checkTitles {
        try require(!item.title.isEmpty && r.texts.contains(item.title), "\(step): row \(r.row) does not show its own clip")
      }
    }
    if checkTitles {
      try require(Set(rows.map { items[$0.row].title }).count == rows.count, "\(step): visible titles are not unique")
    }
  }

  /// Rows visible before and after a switch, below both scopes' item counts, keep their cell.
  private static func requireSameCells(_ before: [VisibleRow], _ after: [VisibleRow], sharedBelow limit: Int, _ step: String) throws {
    let old = Dictionary(uniqueKeysWithValues: before.map { ($0.row, $0.cell) })
    let shared = after.filter { $0.row < limit && old[$0.row] != nil }
    try require(!shared.isEmpty, "\(step): no row visible in both scopes")
    let replaced = shared.filter { old[$0.row] !== $0.cell }.count
    try require(replaced == 0, "\(step): \(replaced)/\(shared.count) shared rows got a new cell")
  }

  /// A row's action buttons that are actually shown (no hidden ancestor), and how many of them
  /// show a loaded symbol image.
  private static func actionState(in content: NSView, row: Int) -> (shown: [String], checks: Int, selected: Bool) {
    guard let table = try? feedTable(in: content),
          let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return ([], 0, false) }
    let stops = (cell.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
    let checks = stops.filter { $0.accessibilityRole() == .checkBox && $0.accessibilityValue() as? Int == 0 && $0.accessibilityLabel()?.hasPrefix("Select text clip") == true }
    return (rowActions(cell), checks.count, stops.first { $0.accessibilityRole() == .cell }?.isAccessibilitySelected() ?? false)
  }

  /// The actions VoiceOver offers on a row, from the element bound to its clip.
  private static func rowActions(_ cell: NSView) -> [String] {
    (cell.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
      .filter { $0.accessibilityRole() == .cell }.flatMap { ($0.accessibilityCustomActions() ?? []).map(\.name) }
  }

  /// The controller's idle-release cancel handle (set or not) and token, read by reflection.
  /// A missing or renamed property fails rather than reading as "not pending".
  private static func idleRelease(_ controller: LibraryWindow) throws -> (pending: Bool, token: UUID?) {
    var cancel: Any?
    var token: Any?
    for child in Mirror(reflecting: controller).children {
      if child.label == "idleReleaseCancel" { cancel = child.value }
      if child.label == "idleReleaseToken" { token = child.value }
    }
    guard let cancel, let token,
          Mirror(reflecting: cancel).displayStyle == .optional,
          Mirror(reflecting: token).displayStyle == .optional else {
      throw Failure(description: "idle release state is not reflectable")
    }
    let tokenValue = Mirror(reflecting: token).children.first?.value
    guard tokenValue == nil || tokenValue is UUID else { throw Failure(description: "idle release token has another type") }
    return (!Mirror(reflecting: cancel).children.isEmpty, tokenValue as? UUID)
  }

  /// Past every release deadline scheduled so far (250 ms plus timer leeway), the release queue
  /// runs a fence item, which is serial behind any release item already enqueued; then main-queue
  /// callbacks those items posted are drained. Bounded: a stuck queue fails.
  private static func fenceIdleRelease() async throws {
    try? await Task.sleep(for: .milliseconds(500))
    let reached = OSAllocatedUnfairLock(initialState: false)
    InitialPagePrefetch.queue.async { reached.withLock { $0 = true } }
    try await waitUntil("idle release queue fence", timeout: 5) { reached.withLock { $0 } }
    await drainMain()
  }

  private static func require(_ cond: Bool, _ message: String) throws {
    if !cond { throw Failure(description: message) }
  }
}
