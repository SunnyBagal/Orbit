import AppKit
import ClipCore
import ClipCoreTestSupport

/// The menu for checked clips never opens empty and never drops a command without a word.
/// - While a sort loads, a right-click on a checked row shows every command, disabled, under
///   "Loading clips…": something to see and for VoiceOver to read, and nothing that can act.
/// - A Delete held open while Select All finishes stages nothing and says "Selection changed…".
/// - Control: a Delete for two checked clips still stages exactly those two.
/// Planted bugs it catches: a bare `NSMenu()` for a view that is still loading (fails pending-menu);
/// a refused command made silent again (fails held-feedback); a target that shows the banner but still
/// returns the model, so the held Delete stages all six (fails held-stages); a target that always
/// refuses (fails control).
/// Synthetic clips, a private store and off-screen windows only.
@main
@MainActor
enum CheckedMenuFeedbackAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<100 { if ok() { return }; try await Task.sleep(for: .milliseconds(30)) }
    throw Failure(description: "Timed out: \(what)")
  }
  /// `ok` must hold the whole time: a wrong-set delete stages only after it reads the clips back.
  static func stays(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<15 { try require(ok(), what); try await Task.sleep(for: .milliseconds(30)) }
    try require(ok(), what)
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await run()
      print("Checked menu feedback: disabled commands while a sort loads, a refused held Delete says so and stages nothing, two checked clips still delete.")
    } catch {
      print("Checked menu feedback probe failed: \(error)")
      exit(1)
    }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("checked-menu-feedback")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    for i in 1...6 {
      _ = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("Synthetic clip \(i)"))]),
                           context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: Date(timeIntervalSince1970: 1_765_000_000 + Double(i))))
    }
    let suite = "orbit-checked-menu-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = folder.path
    settings.values.imageExportDirectory = folder.path
    LibraryWindow.probeMoreMenu = nil
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: settings, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel,
          let feed = library.probeController?.probeFeedTable else { throw Failure(description: "No Library") }
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await wait("the clips") { model.items.count == 6 && model.showsCurrentView && !model.isLoadingPage }
    content.layoutSubtreeIfNeeded()

    /// The menu a right-click on that clip's row builds, as `LibraryFeedTableView.menu(for:)` asks for it.
    func rightClick(_ id: ItemID) throws -> NSMenu {
      guard let row = library.probeController?.probeRow(of: id) else { throw Failure(description: "No row for a checked clip") }
      let rect = feed.rect(ofRow: row), at = feed.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
      let event = NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      guard let menu = feed.menu(for: event) else { throw Failure(description: "A right-click on a checked row opens no menu") }
      return menu
    }
    func entries(_ menu: NSMenu) -> [NSMenuItem] { menu.items.filter { !$0.isSeparatorItem } }
    func choose(_ title: String, in menu: NSMenu) throws {
      guard let item = menu.items.first(where: { $0.title == title }), item.isEnabled, let action = item.action else {
        throw Failure(description: "No live \(title) in the menu")
      }
      _ = NSApp.sendAction(action, to: item.target, from: item)
    }

    // 1. A sort keeps the checks while its first page loads: the menu shows its commands, disabled.
    let a = model.items[0], b = model.items[1]
    model.toggleMark(a)
    model.toggleMark(b)
    try require(model.marks.ids == [a.id, b.id], "two-checks: the two clips are not checked")
    model.clipOrder = .frequency
    try require(!model.showsCurrentView, "pending-precondition: the sort published at once")
    let pending = try rightClick(a.id)
    let shown = entries(pending)
    try require(!shown.isEmpty, "pending-menu: the menu for two checked clips is empty while the sort loads")
    try require(shown.first?.title == "Loading clips…", "pending-menu: no Loading line, only \(shown.map(\.title))")
    try require(shown.contains { $0.title == "Delete 2 Clips" } && shown.contains { $0.title == "Add 2 Clips to Shelf" },
                "pending-menu: the commands are missing: \(shown.map(\.title))")
    try require(!pending.autoenablesItems && shown.allSatisfy { !$0.isEnabled && $0.action == nil && $0.submenu == nil && !$0.isHidden },
                "pending-menu: a command can act while the sort loads")
    try require(model.marks.ids == [a.id, b.id] && model.statusBanner == nil && !model.canUndoDelete,
                "pending-menu: opening the menu acted on the clips")

    // 2. Delete held open while Select All finishes: refused, said, and nothing staged.
    try await wait("the sorted page") { model.showsCurrentView && !model.isLoadingPage && model.items.count == 6 }
    content.layoutSubtreeIfNeeded()
    try require(model.marks.count == 2 && model.marks.contains(a.id), "sort-kept-checks: the sort dropped the checks")
    let live = try rightClick(a.id)
    try require(entries(live).first?.title != "Loading clips…", "live-menu: the menu still says Loading on a loaded view")
    try require(model.statusBanner == nil, "held-precondition: a banner is already showing")
    model.toggleMarkAll() // every clip is loaded, so this checks all six at once
    try require(model.marks.count == 6, "select-all: Select All did not check all six clips")
    try choose("Delete 2 Clips", in: live)
    try require(model.statusBanner?.message == OrbitLibraryViewController.selectionChanged && model.statusBanner?.isError == true,
                "held-feedback: the refused Delete said nothing (banner: \(model.statusBanner?.message ?? "none"))")
    try await stays("held-stages: the refused Delete staged clips") {
      !model.canUndoDelete && model.items.count == 6 && model.marks.count == 6 && library.probeToastText == OrbitLibraryViewController.selectionChanged
    }

    // 3. Control: a current menu for two checked clips deletes exactly those two.
    model.toggleMarkAll()
    try require(model.marks.isEmpty, "control-precondition: Select All did not clear the checks")
    let c = model.items[2], d = model.items[3]
    model.toggleMark(c)
    model.toggleMark(d)
    try choose("Delete 2 Clips", in: try rightClick(c.id))
    try await wait("control: the two-clip Delete staged") {
      model.canUndoDelete && model.items.count == 4 && library.probeToastText == "Deleted 2 clips"
    }
    try require(!model.items.contains { $0.id == c.id || $0.id == d.id } && model.items.contains { $0.id == a.id },
                "control: the Delete reached other clips")
  }
}
