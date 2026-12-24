import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Back from a shelf returns to the grid where it was, whatever happened to the hidden page, and a
/// place that was returned to once never pulls the page back later. Synthetic clips, offscreen.
@main @MainActor
struct ShelfGridPlaceAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Shelf grid place probe passed")
      } catch {
        print("Shelf grid place probe failed: \(error)")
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
    let folder = try makeTemporaryStoreDirectory("shelf-grid-place-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let ids = try (0..<13).map { n -> String in
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.plainText, .text("synthetic clip \(n)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app", now: Date(timeIntervalSince1970: 1_765_500_000 + Double(n))))
      guard case .stored(let id) = outcome else { throw Failure(description: "A clip was not stored") }
      return id.rawValue
    }
    let hub = OrbitWorkspace.shared
    hub.update { record in
      record.shelves = [Shelf(id: UUID(), tint: .blue, group: "Personal", name: "One"), Shelf(id: UUID(), tint: .orange, group: "Personal", name: "Two")]
      record.shelves[0].ids = Array(ids[0..<6])
      record.shelves[1].ids = Array(ids[6..<12])
    }
    let suite = "orbit-shelf-grid-place-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.shelves), onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    guard let window = library.activeWindow, let model = library.activeModel, let content = window.contentView,
          let controller = window.contentViewController as? OrbitLibraryViewController else { throw Failure(description: "No Library window") }
    let page = controller.probeCollections
    var y: CGFloat { page.scroll.contentView.bounds.minY }

    func settle(_ ms: Int = 260) async throws { try await Task.sleep(for: .milliseconds(ms)); content.layoutSubtreeIfNeeded() }
    func size(_ height: CGFloat) async throws { window.setContentSize(NSSize(width: 1160, height: height)); try await settle(120) }
    func wait(_ what: String, _ ok: () -> Bool) async throws {
      for _ in 0..<100 { if ok() { return }; try await Task.sleep(for: .milliseconds(20)) }
      throw Failure(description: "Timed out: \(what)")
    }
    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func open() async throws {
      page.onOpen?(page.rows[0].owner.id, page.rows[0].entry.id)
      try await wait("the shelf") { page.isHidden && model.items.count == 6 }
    }
    func back() async throws {
      guard let button = views(content).compactMap({ $0 as? NSControl }).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == "Back to shelves" })
      else { throw Failure(description: "No Back button") }
      _ = button.accessibilityPerformPress()
      try await wait("the grid") { !page.isHidden }
      try await settle()
    }
    try await size(600)
    try await wait("the items") { page.rows.count == 12 }
    try await settle()

    var wrong: [String] = []
    func check(_ what: String, _ wanted: CGFloat) { print("\(what): \(y), wanted \(wanted)"); if y != wanted { wrong.append(what) } }

    page.scroll.contentView.scroll(to: NSPoint(x: 0, y: 90))
    try await open()
    try await back()
    check("Back", 90)

    // A tall window fits the whole page, which leaves the hidden page nowhere to be but at its top.
    try await open()
    try await size(1400)
    try await size(600)
    try await back()
    check("Back after the window was tall for a while", 90)

    // The Open button of a floating shelf can open a second one while the grid is hidden.
    try await open()
    try await size(1400)
    library.openShelf(hub.data.shelves[1].id)
    try await wait("the second shelf") { model.items.count == 6 && model.items.contains { $0.id.rawValue == ids[6] } }
    try await size(600)
    try await back()
    check("Back after a second shelf was opened from the first", 90)

    // On a busy Mac a shelf can be opened before the page is laid out for the rows it has: here it
    // is still as short as the search that was just cleared.
    page.query = "synthetic clip 3"
    try await settle()
    page.query = ""
    page.scroll.contentView.scroll(to: NSPoint(x: 0, y: 40))
    print("page \(page.scroll.documentView?.frame.height ?? 0) high in a window of \(page.scroll.contentView.bounds.height)")
    try await open()
    try await back()
    check("Back to a page that was still being laid out", 40)

    // Once back, the page is the person's again: a new clip on a shelf must not move it.
    page.scroll.contentView.scroll(to: NSPoint(x: 0, y: 130))
    hub.update { $0.shelves[1].ids.append(ids[12]) }
    try await wait("the new item") { page.rows.count == 13 }
    try await settle()
    check("Scrolled on after Back, then a clip was added", 130)
    library.close()
    if !wrong.isEmpty { throw Failure(description: "lost the place: " + wrong.joined(separator: "; ")) }
  }
}
