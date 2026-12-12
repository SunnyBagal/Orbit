import AppKit
import ClipCore
import ClipCoreTestSupport

/// Only the sidebar row under the pointer is highlighted (round 8: rows the pointer had left stayed
/// lit). Drives synthetic pointer moves through the window's own tracking areas, the way AppKit
/// does: an area hears about an exit only if it is still installed. AppKit doesn't update tracking
/// areas in an off-screen window, so the probe calls `updateTrackingAreas()` where AppKit would,
/// after geometry changes. Synthetic store; the real pointer is never moved or read.
@main
@MainActor
enum LibrarySidebarHoverAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verify()
      print("Library sidebar hover: fast moves, scroll, reload, rebuild, window resign and leaving keep one highlight at most passed.")
    } catch {
      print("Library sidebar hover probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  /// Sends enter, exit and move events to tracking-area owners for a pointer that jumps from
  /// point to point. Positions in between are never reported, like a fast real move.
  @MainActor
  final class Pointer {
    private let library: LibraryWindow
    private let window: NSWindow
    private var inside: [(view: NSView, area: NSTrackingArea)] = []

    init(library: LibraryWindow, window: NSWindow) {
      self.library = library
      self.window = window
    }

    private func areas(in view: NSView) -> [(view: NSView, area: NSTrackingArea)] {
      guard !view.isHidden else { return [] }
      return view.trackingAreas.map { (view, $0) } + view.subviews.flatMap { areas(in: $0) }
    }

    /// AppKit's own call after scrolling, resizing or adding views.
    func geometryChanged() {
      func update(_ view: NSView) {
        view.updateTrackingAreas()
        view.subviews.forEach(update)
      }
      window.contentView.map(update)
    }

    func move(to point: NSPoint) throws {
      guard let root = window.contentView else { throw Failure(description: "No content view") }
      library.probePointer(atWindowPoint: point)
      let installed = areas(in: root)
      let now = installed.filter { entry in
        // `visibleRect` reaches past the bounds of a view that doesn't clip.
        let rect = entry.area.options.contains(.inVisibleRect)
          ? entry.view.visibleRect.intersection(entry.view.bounds) : entry.area.rect
        return rect.contains(entry.view.convert(point, from: nil))
      }
      let left = inside.filter { old in
        installed.contains { $0.area === old.area } && !now.contains { $0.area === old.area }
      }
      let entered = now.filter { new in !inside.contains { $0.area === new.area } }
      inside = now
      for (kind, entries) in [(NSEvent.EventType.mouseExited, left), (.mouseEntered, entered)] {
        for entry in entries where entry.area.options.contains(.mouseEnteredAndExited) {
          guard let event = NSEvent.enterExitEvent(
            with: kind, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil), let owner = entry.area.owner as? NSResponder
          else { continue }
          if kind == .mouseExited { owner.mouseExited(with: event) } else { owner.mouseEntered(with: event) }
        }
      }
      guard let moved = NSEvent.mouseEvent(
        with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { throw Failure(description: "No event") }
      for entry in now where entry.area.options.contains(.mouseMoved) {
        (entry.area.owner as? NSResponder)?.mouseMoved(with: moved)
      }
    }
  }

  static func verify() async throws {
    let directory = try makeTemporaryStoreDirectory("library-sidebar-hover")
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "sidebar-hover-probe-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: directory)
    for n in 1...12 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("Sample note number \(n)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(n)")
      )
    }

    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel else { throw Failure(description: "No Library") }
    for _ in 0..<150 where model.items.count != 12 || (model.stats?.topApps.isEmpty ?? true) {
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .milliseconds(300)) // app names and icons arrive, and rebuild the sidebar
    // The smallest window: the Apps list doesn't fit, so the sidebar scrolls.
    window.setContentSize(LibraryWindow.minimumContentSize)
    window.contentView?.layoutSubtreeIfNeeded()
    guard let scroll = library.probeSidebarScroll, let doc = scroll.documentView else { throw Failure(description: "No sidebar") }
    try require(doc.frame.height > scroll.contentView.bounds.height + 80, "The fixture's sidebar does not scroll")

    let pointer = Pointer(library: library, window: window)
    pointer.geometryChanged()
    var at = NSPoint.zero
    func move(to point: NSPoint) throws { at = point; try pointer.move(to: point) }
    func center(_ row: (title: String, frame: NSRect, hovered: Bool, selected: Bool)) -> NSPoint {
      NSPoint(x: row.frame.midX, y: row.frame.midY)
    }
    /// Exactly the row under the pointer is lit: none if that row is selected, or there is no row.
    func check(_ step: String) throws {
      let rows = library.probeSidebarRows
      let expected = rows.filter { !$0.frame.isEmpty && $0.frame.contains(at) && !$0.selected }.map(\.title)
      let lit = rows.filter(\.hovered).map(\.title)
      try require(lit == expected, "\(step): highlighted \(lit), expected \(expected)")
    }
    func visibleRows() -> [(title: String, frame: NSRect, hovered: Bool, selected: Bool)] {
      library.probeSidebarRows.filter { $0.frame.height > 20 }
    }
    func scrollSidebar(to y: CGFloat) async throws {
      scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
      scroll.reflectScrolledClipView(scroll.contentView)
      try await Task.sleep(for: .milliseconds(20))
      pointer.geometryChanged()
    }

    // Down the list, skipping rows, then back up.
    try require(visibleRows().count > 6, "Too few visible sidebar rows")
    let down = visibleRows()
    for row in down + down.reversed().enumerated().filter({ $0.offset % 3 == 0 }).map(\.element) {
      try move(to: center(row))
      try check("Fast move to \(row.title)")
    }

    // Scrolling moves rows under a resting pointer, again and again.
    let resting = center(visibleRows()[4])
    try move(to: resting)
    try check("Before scrolling")
    let travel = doc.frame.height - scroll.contentView.bounds.height
    for step in 1...4 {
      try await scrollSidebar(to: travel * CGFloat(step) / 4)
      try check("Scrolled \(step)/4 under a resting pointer")
      let rows = visibleRows()
      try move(to: center(rows[(step * 3) % rows.count]))
      try check("Fast move after scroll \(step)/4")
    }

    // A reload replaces the rows under the pointer.
    let target = visibleRows().last { !$0.selected }
    guard let target else { throw Failure(description: "No unselected row") }
    try move(to: center(target))
    try check("Before the reload")
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 13, [(PasteboardTypes.plainText, .text("Sample note number 13"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.app3"))
    model.reloadAll()
    for _ in 0..<150 where model.items.count != 13 { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(60))
    pointer.geometryChanged()
    try check("After a reload under a resting pointer")
    for row in visibleRows() {
      try move(to: center(row))
      try check("Fast move after the reload")
    }

    // Choosing a row rebuilds the sidebar too.
    model.selectScope(.texts)
    try await Task.sleep(for: .milliseconds(60))
    pointer.geometryChanged()
    try check("After choosing a filter")

    // The window loses focus, then gets it back.
    guard let row = visibleRows().first(where: { !$0.selected }) else { throw Failure(description: "No unselected row") }
    try move(to: center(row))
    try check("Before resigning key")
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    try require(!library.probeSidebarRows.contains(where: \.hovered), "A highlight outlived the window's focus")
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    try check("After becoming key")

    // Out of the sidebar, onto the feed.
    try move(to: NSPoint(x: 500, y: 200))
    try require(!library.probeSidebarRows.contains(where: \.hovered), "A highlight stayed after the pointer left the sidebar")
  }
}
