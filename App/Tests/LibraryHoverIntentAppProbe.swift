import AppKit
import ClipCore
import ClipCoreTestSupport

/// Hover preview must never get stuck (owner, round 3). With a simulated pointer (the window is
/// off-screen and the real pointer is never read):
/// - a click lock ends as soon as the pointer rests on another row (not only after leaving the feed);
/// - Instant previews at once, except right after a click, where the first rest ends the lock;
/// - after leaving and re-entering the feed, a slow drift is not mistaken for aiming at the preview;
/// - moving toward the preview pane skips the rows crossed, and stopping previews the row under it;
/// - a feed reload under a resting pointer re-arms the preview;
/// - Off never previews.
@main
@MainActor
enum LibraryHoverIntentAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      print("Library hover intent: click-lock release on rest, Instant after click, no stale aim, aim skip, reload re-arm and Off passed.")
    } catch {
      print("Library hover intent probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, within ms: Int = 1_200, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .milliseconds(ms)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-hover-intent-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-hover-intent-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let previousMode = UserDefaults.standard.string(forKey: HoverPreviewMode.defaultsKey)
    defer { UserDefaults.standard.set(previousMode, forKey: HoverPreviewMode.defaultsKey) }
    HoverPreviewMode.current = .gentle

    for index in 0..<8 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text("Synthetic clip number \(index)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(index % 3)",
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(index) * 60)))
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    controller.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { controller.close() }
    guard let window = controller.activeWindow, let model = controller.activeModel else {
      throw Failure(description: "Library did not open")
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000)) // never on the owner's screen
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await eventually("Library did not load", within: 4_000) { model.items.count == 8 }
    window.contentView?.layoutSubtreeIfNeeded()

    let items = model.items
    func row(_ index: Int) throws -> Int {
      guard let row = controller.probeRow(of: items[index].id) else { throw Failure(description: "No row for item \(index)") }
      return row
    }
    /// The pointer arrives on a row: what the feed's tracking reports.
    func hover(_ index: Int, dx: CGFloat = 0) throws {
      controller.probePointer(atRow: try row(index), dx: dx)
      controller.probeHoverRow(try row(index))
    }
    func leaveFeed() {
      controller.probePointer(atRow: nil)
      controller.probeHoverRow(nil)
    }
    func waitForLoad(_ index: Int) async throws {
      try await eventually("Item \(index) did not load", within: 3_000) {
        model.selectedID == items[index].id && model.selectedTextPreview != nil
      }
    }

    // 1. Click lock ends on the first rest on another row (the owner's "stuck").
    controller.probePointer(atRow: try row(0))
    controller.benchDrive("item:0") // a click
    try await waitForLoad(0)
    try hover(2)
    try await Task.sleep(for: .milliseconds(90))
    try require(model.selectedID == items[0].id, "Gentle hover switched before the pointer rested")
    try await eventually("Hover stayed stuck on the clicked clip after resting on another row") {
      model.selectedID == items[2].id
    }

    // 1b. A feed reload while the pointer rests on another row after a click must not drop the
    //     pending preview (any background refresh can land inside the rest delay).
    controller.probePointer(atRow: try row(0))
    controller.benchDrive("item:0") // a click
    try await waitForLoad(0)
    try hover(2)
    controller.probeReloadFeed()
    try await eventually("A feed reload under the resting pointer dropped the pending preview (stuck)") {
      model.selectedID == items[2].id
    }

    // 2. Instant: at once, except right after a click.
    HoverPreviewMode.current = .instant
    controller.probePointer(atRow: try row(1))
    controller.benchDrive("item:1")
    try await waitForLoad(1)
    try hover(3)
    try await Task.sleep(for: .milliseconds(60))
    try require(model.selectedID == items[1].id, "Instant hover overrode a click before the pointer rested")
    try await eventually("Instant hover stayed stuck after a click") { model.selectedID == items[3].id }
    try hover(4)
    try await eventually("Instant hover was not instant once the lock ended", within: 300) { model.selectedID == items[4].id }
    HoverPreviewMode.current = .gentle

    // 3. Leave the feed, come back far to the right of where the pointer last settled, and drift
    //    slowly left: that is not aiming at the preview, so the row is previewed after a rest.
    try hover(0, dx: -200)
    try await eventually("Gentle hover did not preview item 0") { model.selectedID == items[0].id }
    leaveFeed()
    try await Task.sleep(for: .milliseconds(600))
    try hover(5, dx: 150)
    for _ in 0..<6 {
      try await Task.sleep(for: .milliseconds(100))
      controller.probeMovePointer(dx: -3, dy: 0)
    }
    try await eventually("A slow drift after re-entering the feed was taken for aiming (stuck)", within: 500) {
      model.selectedID == items[5].id
    }

    // 4. Heading for the preview pane: rows crossed are skipped; stopping previews the row.
    _ = try requireValue(controller.probePreviewEdge, "No preview edge")
    try hover(6, dx: -250)
    try await eventually("Gentle hover did not preview item 6") { model.selectedID == items[6].id }
    try await Task.sleep(for: .milliseconds(100))
    // One row down, well to the right: toward the pane.
    controller.probePointer(atRow: try row(7), dx: -150)
    controller.probeHoverRow(try row(7))
    for _ in 0..<5 {
      try await Task.sleep(for: .milliseconds(90))
      controller.probeMovePointer(dx: 25, dy: 0)
    }
    try require(model.selectedID == items[6].id, "A row crossed on the way to the preview took it over")
    try await eventually("Stopping on a row after aiming never previewed it") { model.selectedID == items[7].id }

    // 5. A feed reload under a resting pointer re-arms the preview.
    try hover(1)
    controller.probeReloadFeed()
    try await eventually("Hover stuck after a feed reload under the pointer") { model.selectedID == items[1].id }

    // 6. Off never previews.
    HoverPreviewMode.current = .off
    try hover(3)
    try await Task.sleep(for: .milliseconds(600))
    try require(model.selectedID == items[1].id, "Hover previewed with Hover Preview off")
  }

  static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
  }
}
