import AppKit
import ClipCore
import ClipCoreTestSupport

/// Settings, History stays built between visits. Its line about pins that fill the disk budget is
/// right again after a visit to another section, and a page that is still right is not built twice.
/// Synthetic clips, own store and defaults, offscreen.
@main @MainActor
enum SettingsPinsLineAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static let library = LibraryWindow()

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  static var shown: [NSView] { all(library.activeWindow!.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor } }
  static var hasLine: Bool {
    shown.contains { ($0 as? NSTextField)?.stringValue.hasPrefix("Pinned clips fill the allowed space on disk.") == true }
  }
  /// The page's first card, also while another section hides the page. Building the page makes new ones.
  static var card: NSView? { all(library.activeWindow!.contentView!).first { String(describing: type(of: $0)) == "LayerCardView" } }

  /// Opens Settings and looks for half a second: how often the page was built, and the line at the end.
  static func visit(_ model: LibraryViewModel, _ first: () throws -> Void = {}) async throws -> (builds: Int, line: Bool) {
    var last = card
    model.openSettingsSection()
    library.activeWindow!.contentView!.layoutSubtreeIfNeeded()
    try first()
    var builds = 0
    for _ in 0..<250 {
      if let now = card, now !== last { builds += 1; last = now }
      try await Task.sleep(for: .milliseconds(2))
    }
    return (builds, hasLine)
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("settings-pins-line")
    let suite = "orbit-settings-pins-line-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: folder), settings = AppSettings(defaults: defaults)
    settings.connect(store: store, hover: HoverInteraction(onLeave: {}))
    // The budget goes down in the store alone, so no setting on the page changes.
    try store.update { $0.diskBudgetBytes = 1_000_000 }
    let parts = (0..<2).map { ("com.example.big.\($0)", Provider.bytes(Synthetic.bytes(count: 475_000, seed: UInt64($0)))) }
    let outcome = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic pin"))] + parts), context: CaptureContext(now: Date()))
    guard case .stored(let clip) = outcome else { throw Failure(what: "The clip was not stored") }

    OrbitSettingsViewController.lastSelectedTab = .history
    library.show(store: store, settings: settings, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let model = library.activeModel else { throw Failure(what: "No Library") }
    model.openSettingsSection()
    try await Task.sleep(for: .milliseconds(500))
    check(card != nil && !hasLine, "control: no pins, no line")

    func away(_ change: () throws -> Void) async throws {
      model.selectSection(.library)
      try change()
      try await Task.sleep(for: .milliseconds(100))
      check(card?.isHiddenOrHasHiddenAncestor == true, "control: another section is open, and the page is kept")
    }

    try await away {}
    var seen = try await visit(model)
    check(!seen.line && seen.builds == 0, "nothing changed: the page is the one that was built", "\(seen.builds) more builds")

    try await away { try store.pin(clip) }
    seen = try await visit(model)
    check(try store.pinsFillBudget(), "control: the pin fills the budget")
    check(seen.line, "pinned meanwhile: the line is there")
    check(seen.builds <= 1, "…and the page was built once", "\(seen.builds)")

    try await away {}
    seen = try await visit(model)
    check(seen.line && seen.builds == 0, "nothing changed: the line stays, and the page is the same", "\(seen.builds) more builds")

    try await away { try store.unpin(clip) }
    seen = try await visit(model)
    check(!seen.line, "unpinned meanwhile: the line is gone")
    check(seen.builds <= 1, "…and the page was built once", "\(seen.builds)")

    // A number is being typed when the answer comes: the page waits, but not longer than to the next visit.
    try await away { try store.pin(clip) }
    seen = try await visit(model) {
      guard let field = shown.compactMap({ $0 as? NSTextField }).first(where: \.isEditable) else { throw Failure(what: "No number field") }
      library.activeWindow!.makeFirstResponder(field)
    }
    check(!seen.line && seen.builds == 0, "control: the page isn't built under a number that is being typed")
    try await away {}
    seen = try await visit(model)
    check(seen.line, "on the next visit the line is there")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
