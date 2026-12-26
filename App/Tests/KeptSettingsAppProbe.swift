import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// A Settings page stays built between visits. What it says is right again after a visit to another
/// section, and a page that is still right is not built twice.
/// Own store and defaults, offscreen. No shortcut is registered.
@main @MainActor
enum KeptSettingsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static let library = LibraryWindow()

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  static var words: [String] {
    all(library.activeWindow!.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor }.compactMap { ($0 as? NSTextField)?.stringValue }
  }
  /// The page's first card, also while another section hides the page. Building the page makes new ones.
  /// The section bar is of the same kind, but it doesn't scroll and is never built again.
  static var card: NSView? {
    all(library.activeWindow!.contentView!).first { String(describing: type(of: $0)) == "LayerCardView" && $0.enclosingScrollView != nil }
  }

  /// Opens Settings and looks for half a second: how often the page was built.
  static func visit(_ model: LibraryViewModel) async throws -> Int {
    var last = card, builds = 0
    model.openSettingsSection()
    library.activeWindow!.contentView!.layoutSubtreeIfNeeded()
    for _ in 0..<250 {
      if let now = card, now !== last { builds += 1; last = now }
      try await Task.sleep(for: .milliseconds(2))
    }
    return builds
  }
  /// Another section is open while something changes.
  static func away(_ model: LibraryViewModel, _ change: () throws -> Void = {}) async throws {
    model.selectSection(.library)
    try change()
    try await Task.sleep(for: .milliseconds(100))
    check(card?.isHiddenOrHasHiddenAncestor == true, "control: another section is open, and the page is kept")
  }

  static func open(_ tab: OrbitSettingsViewController.Tab, _ body: (LibraryViewModel, AppSettings) async throws -> Void) async throws {
    let suite = "orbit-kept-settings-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let shortcut = KeyboardShortcuts.Name(suite)
    defer { defaults.removePersistentDomain(forName: suite); KeyboardShortcuts.reset(shortcut) }
    let store = try ClipStore(directory: try makeTemporaryStoreDirectory("kept-settings")), settings = AppSettings(defaults: defaults, shortcutName: shortcut)
    settings.connect(store: store, hover: HoverInteraction(onLeave: {}))
    OrbitSettingsViewController.lastSelectedTab = tab
    library.show(store: store, settings: settings, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let model = library.activeModel else { throw Failure(what: "No Library") }
    model.openSettingsSection()
    try await Task.sleep(for: .milliseconds(500))
    try await body(model, settings)
  }

  /// General: the notice under Collect's shortcut, which the Settings window can change meanwhile.
  static func collectNotice() async throws {
    let before = KeyboardShortcuts.getShortcut(for: Hotkey.collect)
    defer { KeyboardShortcuts.setShortcut(before, for: Hotkey.collect) }
    try await open(.general) { model, settings in
      let notice = SettingsValidation.hotkeyModifierNotice
      check(card != nil && !words.contains(notice), "control: General is open, without a notice")

      try await away(model)
      var builds = try await visit(model)
      check(builds == 0, "General, nothing changed: the page is the one that was built", "\(builds) more builds")

      try await away(model) { settings.handleCollectShortcut(.init(.k, modifiers: [.option])) }
      check(settings.collectShortcutNotice == notice && settings.shortcutNotice == nil, "control: only Collect's shortcut was refused")
      builds = try await visit(model)
      check(words.contains(notice), "refused meanwhile: the notice is there")
      check(builds == 1, "…and the page was built once", "\(builds)")

      try await away(model)
      builds = try await visit(model)
      check(words.contains(notice) && builds == 0, "nothing changed: the notice stays, and the page is the same", "\(builds) more builds")

      try await away(model) { settings.handleCollectShortcut(nil) }
      builds = try await visit(model)
      check(!words.contains(notice), "put right meanwhile: the notice is gone")
      check(builds == 1, "…and the page was built once", "\(builds)")
    }
  }

  /// Exports: without a folder of one's own, the page names the one macOS puts screenshots in.
  /// The setting is given to this process alone, over the Mac's own, which is neither read out nor changed.
  static func imageFolder() async throws {
    let old = try makeTemporaryStoreDirectory("pictures-old"), new = try makeTemporaryStoreDirectory("pictures-new")
    let own = try makeTemporaryStoreDirectory("pictures-own")
    let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
    func macOSSaysNow(_ folder: URL) {
      UserDefaults.standard.setVolatileDomain(arguments.merging(["location": folder.path]) { $1 }, forName: UserDefaults.argumentDomain)
    }
    func isShown(_ folder: URL) -> Bool { words.contains((folder.path as NSString).abbreviatingWithTildeInPath) }
    macOSSaysNow(old)
    try await open(.exports) { model, settings in
      check(settings.resolvedImageExportDirectory.path == old.path && isShown(old), "control: Exports names the folder macOS has")

      try await away(model)
      var builds = try await visit(model)
      check(isShown(old) && builds == 0, "Exports, nothing changed: the page is the one that was built", "\(builds) more builds")

      try await away(model) { macOSSaysNow(new) }
      check(settings.resolvedImageExportDirectory.path == new.path, "control: pictures go to the new folder")
      builds = try await visit(model)
      check(isShown(new) && !isShown(old), "changed meanwhile: the page names the new folder")
      check(builds == 1, "…and was built once", "\(builds)")

      try await away(model)
      builds = try await visit(model)
      check(isShown(new) && builds == 0, "nothing changed: the same page again", "\(builds) more builds")

      // A folder of one's own: what macOS says doesn't matter.
      try await away(model) { settings.values.imageExportDirectory = own.path }
      builds = try await visit(model)
      check(isShown(own) && builds == 1, "a folder of one's own: the page names it", "\(builds) builds")
      try await away(model) { macOSSaysNow(old) }
      builds = try await visit(model)
      check(isShown(own) && builds == 0, "…and macOS's folder changes nothing on it", "\(builds) more builds")
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await collectNotice(); try await imageFolder() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
