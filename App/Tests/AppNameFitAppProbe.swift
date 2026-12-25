import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// The app's name is one letter longer than it was. Every label that says it is drawn whole: in the Library at its narrowest
/// and usual size in each design, in Settings at the smallest window, and on the drop card.
/// Synthetic store and off-screen windows only. It leaves pictures of the narrowest ones in its temporary folder.
@main
@MainActor
enum AppNameFitAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static let name = "Soltro"
  static var seen: Set<String> = []

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await library()
      try settings()
      try dropCard()
      print("App name: \(seen.count) texts with \(name) are drawn whole.")
    } catch {
      print("App name probe failed: \(error)")
      exit(1)
    }
  }

  static func labels(_ view: NSView) -> [NSTextField] {
    (view is NSTextField ? [view as! NSTextField] : []) + view.subviews.flatMap(labels)
  }

  /// How many texts with the name were found. Each has to fit in its own frame.
  @discardableResult
  static func fits(_ view: NSView, _ place: String) throws -> Int {
    var count = 0
    for label in labels(view) where label.stringValue.contains(name) && !label.isHiddenOrHasHiddenAncestor && label.frame.width > 0 {
      let one = label.maximumNumberOfLines == 1 || label.cell?.wraps != true
      let need = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: one ? 10_000 : label.frame.width, height: 10_000))
      guard need.width <= label.frame.width + 1, one || need.height <= label.frame.height + 1 else {
        throw Failure(description: "\(place): “\(label.stringValue)” needs \(need), has \(label.frame.size)")
      }
      seen.insert(label.stringValue)
      count += 1
    }
    return count
  }

  static func save(_ view: NSView, _ file: String) throws {
    guard let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: picture)
    try picture.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("name-\(file).png"))
  }

  static func library() async throws {
    let directory = try makeTemporaryStoreDirectory("app-name-fit")
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "app-name-fit-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no test settings") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: directory)
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Sample note"))]),
                         context: CaptureContext(frontmostAppBundleID: "com.example.notes"))
    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel, let content = window.contentView else {
      throw Failure(description: "no Library")
    }
    for _ in 0..<150 where model.items.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    guard window.title == name else { throw Failure(description: "the Library's window is called \(window.title)") }
    for design in LibraryDesign.allCases {
      LibraryTheme.select(design, defaults: defaults)
      for (size, kind) in [(LibraryWindow.minimumContentSize, "narrow"), (LibraryWindow.targetContentSize, "wide")] {
        window.setContentSize(size)
        content.layoutSubtreeIfNeeded()
        guard try fits(content, "Library, \(design.displayName), \(kind)") > 0 else {
          throw Failure(description: "the Library, \(design.displayName), \(kind), doesn't say its name")
        }
        if design == .graphite { try save(content, "library-\(kind)") }
      }
    }
  }

  static func settings() throws {
    let suite = "app-name-fit-settings-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no test settings") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let shortcut = KeyboardShortcuts.Name(suite)
    defer { KeyboardShortcuts.reset(shortcut) }
    let settings = AppSettings(defaults: defaults, shortcutName: shortcut)
    for trusted in [false, true] {
      for tab in OrbitSettingsViewController.Tab.allCases {
        OrbitSettingsViewController.lastSelectedTab = tab
        let page = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in },
                                               directPaste: DirectPasteAccess(isTrusted: { trusted }, openSettings: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = page
        window.setContentSize(NSSize(width: 540, height: 420))
        page.view.layoutSubtreeIfNeeded()
        try fits(page.view, "Settings, \(tab.title)")
        if !trusted { try save(page.view, "settings-\(tab.title.lowercased())") }
        window.close()
      }
    }
  }

  static func dropCard() throws {
    let card = DropCardView(frame: NSRect(origin: .zero, size: DropToNotchGeometry.cardSize))
    let states: [(String, DropCardState)] = [("idle", .idle), ("unsupported", .hovering(.unsupported)),
                                             ("saved", .dropped(.image, ItemID("made-up")))]
    for (name, state) in states {
      card.apply(state: state, animated: false)
      card.layoutSubtreeIfNeeded()
      guard try fits(card, "Drop card, \(name)") > 0 else { throw Failure(description: "drop card, \(name): no name") }
      try save(card, "drop-\(name)")
    }
  }
}
