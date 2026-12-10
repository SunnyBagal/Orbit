import AppKit
import ClipCore
import ClipCoreTestSupport

/// Round 2 of the Library preview (synthetic store, disposable defaults, window kept off-screen):
/// - Finder-style layout: the content on top sized to itself, the details right under it and
///   never more than about a third of the pane when the content wants the room.
/// - Dynamic preview: a tall image gets a tall frame, a wide one a wide short frame, short text a
///   compact sheet, long text the full height; the text keeps the issue-220 width rule.
/// - Gentle hover: a click locks the preview until the pointer leaves the rows; a hovered row is
///   previewed only after the pointer rests on it.
/// - Aim geometry: moving toward the preview pane is recognised, other moves are not.
@main
@MainActor
enum LibraryPreviewPaneAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try verifyAim()
      try await verify()
      print("Library preview pane: dynamic layout, 1/3 details cap, gentle hover with click-lock and aim geometry passed.")
    } catch {
      print("Library preview pane probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  static func verifyAim() throws {
    let pane = CGRect(x: 600, y: 40, width: 400, height: 700)
    let anchor = CGPoint(x: 300, y: 400)
    try require(HoverAim.isAiming(from: anchor, to: CGPoint(x: 380, y: 390), target: pane), "Straight move to the pane not seen as aiming")
    try require(HoverAim.isAiming(from: anchor, to: CGPoint(x: 420, y: 470), target: pane), "Diagonal move toward the pane not seen as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 310, y: 470), target: pane), "Steep move down counted as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 250, y: 400), target: pane), "Move away from the pane counted as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 301, y: 400), target: pane), "A jitter counted as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 620, y: 400), target: pane), "A point inside the pane counted as aiming")
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-preview-pane-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-preview-pane-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let previousMode = UserDefaults.standard.string(forKey: HoverPreviewMode.defaultsKey)
    defer { UserDefaults.standard.set(previousMode, forKey: HoverPreviewMode.defaultsKey) }
    HoverPreviewMode.current = .gentle

    let longText = (0..<160).map { "Line \($0) of a long synthetic note that wraps across the preview width." }.joined(separator: "\n")
    let clips: [(String, Provider)] = [
      (PasteboardTypes.plainText, .text(longText)),
      (PasteboardTypes.png, .bytes(Synthetic.image(width: 900, height: 1800, format: .png, seed: 3))),
      (PasteboardTypes.png, .bytes(Synthetic.image(width: 2400, height: 600, format: .png, seed: 4))),
      (PasteboardTypes.plainText, .text("A short synthetic sentence.")),
    ]
    for (index, clip) in clips.enumerated() {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [clip]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(index)",
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(index) * 100)))
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    controller.show(store: store, settings: settings, onCopy: { _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { controller.close() }
    guard let window = controller.activeWindow, let model = controller.activeModel else {
      throw Failure(description: "Library did not open")
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000)) // never on the owner's screen
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await eventually("Library did not load") { model.items.count == 4 }
    // Newest first: short text, wide image, tall image, long text.
    let short = model.items[0], wide = model.items[1], tall = model.items[2], long = model.items[3]
    try require(wide.panel == .images && tall.panel == .images && short.panel == .text && long.panel == .text,
                "Unexpected item order: \(model.items.map(\.panel))")

    func show(_ item: ItemSummary) async throws -> (content: NSRect, details: NSRect, card: NSRect) {
      controller.benchDrive("item:\(model.items.firstIndex { $0.id == item.id } ?? 0)")
      try await eventually("Preview did not load \(item.panel)") {
        model.selectedID == item.id && !model.isLoadingDetail
          && (item.panel == .text ? model.selectedTextPreview != nil : model.selectedImagePreview != nil)
      }
      window.contentView?.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let g = try requireValue(controller.previewGeometry, "No preview geometry")
      let card = try requireValue(controller.previewCardFrame, "No preview card")
      try require(abs(g.details.minY - g.content.maxY - 12) <= 1,
                  "Details do not follow the content: content \(g.content), details \(g.details)")
      try require(g.details.maxY <= card.height + 1, "Details run past the card: \(g.details) in \(card)")
      try require(abs(g.textWidth - g.textScrollWidth) <= 1, "Text width drifted from its scroll view (issue 220)")
      return (g.content, g.details, card)
    }

    let tallG = try await show(tall)
    try require(tallG.content.height > tallG.content.width * 1.3, "Tall image frame is not tall: \(tallG.content)")
    try require(tallG.details.height <= ceil(tallG.card.height / 3) + 1,
                "Details took more than a third next to a tall image: \(tallG.details.height) of \(tallG.card.height)")

    let wideG = try await show(wide)
    try require(wideG.content.width > wideG.content.height * 2.5, "Wide image frame is not wide: \(wideG.content)")
    try require(wideG.content.height < tallG.content.height / 2, "Wide image did not get a shorter preview")
    try require(wideG.details.minY < tallG.details.minY - 100, "Details did not move up under a wide image")

    let shortG = try await show(short)
    try require(shortG.content.height < 120, "Short text sheet is not compact: \(shortG.content)")

    let longG = try await show(long)
    try require(longG.content.height > shortG.content.height * 3, "Long text did not grow to use the space: \(longG.content)")
    try require(longG.details.height <= ceil(longG.card.height / 3) + 1,
                "Details took more than a third next to long text: \(longG.details.height) of \(longG.card.height)")

    // Gentle hover with click-lock. `long` was just chosen by "click" (bench select locks it).
    let shortRow = try requireValue(controller.probeRow(of: short.id), "No feed row for the short clip")
    controller.probeHoverRow(shortRow)
    try await Task.sleep(for: .milliseconds(600))
    try require(model.selectedID == long.id, "Hover replaced a clicked selection while the lock was on")

    controller.probeHoverRow(nil) // pointer leaves the rows: the lock lifts
    controller.probeHoverRow(shortRow)
    try await Task.sleep(for: .milliseconds(80))
    try require(model.selectedID == long.id, "Gentle hover previewed before the pointer rested")
    try await eventually("Gentle hover never previewed the rested row") { model.selectedID == short.id }

    // Passing over a row without resting does nothing.
    let wideRow = try requireValue(controller.probeRow(of: wide.id), "No feed row for the wide clip")
    controller.probeHoverRow(wideRow)
    try await Task.sleep(for: .milliseconds(60))
    controller.probeHoverRow(shortRow)
    try await Task.sleep(for: .milliseconds(500))
    try require(model.selectedID == short.id, "A row crossed without resting took over the preview")

    // Off: hover never previews.
    HoverPreviewMode.current = .off
    controller.probeHoverRow(nil)
    controller.probeHoverRow(wideRow)
    try await Task.sleep(for: .milliseconds(500))
    try require(model.selectedID == short.id, "Hover previewed with Hover Preview off")
  }

  static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
  }
}
