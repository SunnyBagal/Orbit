import AppKit
import ClipCore
import ClipCoreTestSupport

/// The side preview (issue 216): hover dwell, live retargeting, placement beside the flush
/// panels, the hover union, the metadata footer, focus policy and release on close.
/// Synthetic content only; nothing is printed but pass/fail lines.
@main
@MainActor
enum PreviewAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verifyDwell()
      print("Preview dwell: quick passes don't open it, a rest does, then it follows the pointer passed.")
      try await verifyPanel()
      print("Preview panel: placement, never key, hover union, live retarget, footer and release passed.")
    } catch {
      print("Preview probe failed: \(error)")
      exit(1)
    }
  }

  static func verifyDwell() async throws {
    var open = false
    var shown: [ItemID] = []
    let dwell = PreviewHoverDwell(dwell: 0.12, isOpen: { open }) { id in
      shown.append(id)
      open = true
    }
    let a = ItemID("a"), b = ItemID("b"), c = ItemID("c")
    // A quick pass over rows never flashes the preview.
    dwell.hover(a)
    try await Task.sleep(for: .milliseconds(50))
    dwell.hover(b)
    try await Task.sleep(for: .milliseconds(50))
    dwell.hover(nil)
    try await Task.sleep(for: .milliseconds(180))
    try require(shown.isEmpty, "A quick pass over rows opened the preview")
    // Resting on one row opens it once.
    dwell.hover(c)
    try require(shown.isEmpty, "The preview opened before the dwell")
    try await eventually("Resting on a row did not open the preview") { shown == [c] }
    // Once open, every new row shows at once; headings and leaving keep the current one.
    dwell.hover(a)
    try require(shown == [c, a], "An open preview did not follow the pointer immediately")
    dwell.hover(nil)
    dwell.hover(nil)
    try require(shown == [c, a], "Leaving the rows replaced or reopened the preview")
    dwell.hover(b)
    try require(shown == [c, a, b], "Returning to a row did not retarget the open preview")
    // Cancelling (Orbit closed) drops a pending dwell.
    open = false
    dwell.cancel()
    dwell.hover(c)
    dwell.cancel()
    try await Task.sleep(for: .milliseconds(180))
    try require(shown == [c, a, b], "A cancelled dwell still opened the preview")
  }

  static func verifyPanel() async throws {
    let folder = try makeTemporaryStoreDirectory("preview-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    var textIDs: [ItemID] = []
    for index in 1...2 {
      let snapshot = RecordingSnapshot(changeCount: index,
                                       [(PasteboardTypes.plainText, .text("Synthetic preview \(index)"))])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(
        frontmostAppBundleID: "com.apple.finder", now: Date(timeIntervalSince1970: Double(index) * 1000))) else {
        throw Failure(description: "A synthetic text item was not captured")
      }
      textIDs.append(id)
    }
    let image = Synthetic.image(width: 300, height: 600, format: .png, seed: 3)
    guard case .stored(let imageID) = try store.ingest(
      RecordingSnapshot(changeCount: 9, [(PasteboardTypes.png, .bytes(image))]),
      context: CaptureContext(frontmostAppBundleID: "org.example.not-installed")) else {
      throw Failure(description: "A synthetic image was not captured")
    }
    try await store.drainBackgroundWork()

    // Flush panels on the main screen, and a wide fake left neighbour for the flip.
    guard let screen = NSScreen.main else { throw Failure(description: "No screen") }
    let geometry = NotchGeometry(screen: screen)
    let textPanel = OrbitPanel.make(frame: geometry.rightPanelRect, color: .systemBlue, grain: 0, edge: .right)
    textPanel.orderFrontRegardless()
    defer { textPanel.orderOut(nil) }

    weak var weakController: NSViewController?
    var region: NSRect?
    var regionChanges = 0
    let preview = PreviewPopover(store: store)
    preview.onRegionChange = {
      region = $0
      regionChanges += 1
    }
    var pointer = NSPoint(x: geometry.rightPanelRect.midX, y: geometry.rightPanelRect.midY)
    var hoverClosed = 0
    let hover = HoverInteraction(dwell: 0.05, leaveDelay: 0.05, pointerLocation: { pointer }) { hoverClosed += 1 }
    hover.beginHover(in: geometry)

    preview.show(textIDs[0], beside: textPanel, imagePanel: geometry.leftPanelRect)
    guard let placement = preview.placement, let window = textPanel.childWindows?.first else {
      throw Failure(description: "The preview did not open as a child of the text panel")
    }
    let expected = PanelPresentationHelpers.previewPlacement(
      textPanel: geometry.rightPanelRect, imagePanel: geometry.leftPanelRect,
      visibleFrame: screen.visibleFrame, size: PreviewPopover.cardSize)
    try require(placement == expected && window.frame == placement.window && region == placement.window,
                "The preview is not beside the panels where the placement rule puts it")
    try require(placement.card.maxY == geometry.rightPanelRect.maxY, "The preview is not top-aligned")
    try require(!window.canBecomeKey && !window.canBecomeMain && window.styleMask.contains(.nonactivatingPanel) &&
                window.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]),
                "The preview can take focus or misses Spaces and full screen")
    hover.extraRegion = region
    let gapPoint = NSPoint(x: placement.side == .left ? placement.card.maxX + 2 : placement.card.minX - 2,
                           y: placement.card.midY)
    try require(placement.side == .overlapping || !geometry.containsHoverPoint(gapPoint),
                "The probe's gap point is inside the panels")
    try require(region?.contains(gapPoint) == true || placement.side == .overlapping,
                "The gap between the text panel and the preview is outside the hover union")
    try require(region?.contains(NSPoint(x: placement.card.midX, y: placement.card.midY)) == true,
                "The preview is outside the hover union")
    // Hover mode: crossing the gap onto the preview to scroll it keeps Orbit open.
    for point in [gapPoint, NSPoint(x: placement.card.midX, y: placement.card.midY)] {
      pointer = point
      hover.pointerCrossedBoundary(at: point)
      try await Task.sleep(for: .milliseconds(100))
      try require(hoverClosed == 0, "Moving onto the preview closed the hover panels")
    }
    // Without the preview, the same spot is outside and closes them.
    hover.extraRegion = nil
    hover.pointerCrossedBoundary(at: pointer)
    try await eventually("Leaving the union did not close the hover panels") { hoverClosed == 1 }

    // Read the controller through the preview each time, so the probe never keeps it alive.
    func content() -> PreviewContentController? { preview.hostedController as? PreviewContentController }
    weakController = preview.hostedController
    try require(content() != nil, "The preview has no content controller")
    try await eventually("The text preview did not load") { content()?.isEmpty == false }
    try require(content()?.footerLabels == ["Application:", "Size:", "First copy time:", "Last copy time:",
                                            "Number of copies:"], "The text footer has the wrong fields")

    // Retarget in place: same window, same controller, no close in between.
    let changesBefore = regionChanges
    preview.show(textIDs[1], beside: textPanel, imagePanel: geometry.leftPanelRect)
    try require(preview.target == textIDs[1] && preview.hostedController === weakController &&
                textPanel.childWindows?.first === window && regionChanges == changesBefore,
                "Moving to another row closed or rebuilt the preview")
    preview.show(imageID, beside: textPanel, imagePanel: geometry.leftPanelRect)
    try await eventually("The image preview did not load") {
      content()?.footerLabels.contains("Dimensions:") == true
    }
    try require(content()?.footerLabels == ["Application:", "Dimensions:", "Size:", "First copy time:",
                                            "Last copy time:", "Number of copies:"],
                "The image footer has the wrong fields")

    // The same item toggles closed; close releases everything and shrinks the union.
    preview.toggle(imageID, beside: textPanel, imagePanel: geometry.leftPanelRect)
    try require(!preview.isOpen && region == nil && preview.hostedController == nil &&
                (textPanel.childWindows ?? []).isEmpty, "Toggling the same item did not close the preview")
    try await eventually("The preview content leaked after close") { weakController == nil }

    // No room on the right: the card flips to the left of the image panel.
    let visible = screen.visibleFrame
    let crowded = NSRect(x: visible.maxX - 300, y: geometry.rightPanelRect.minY, width: 300,
                         height: geometry.rightPanelRect.height)
    let crowdedImage = NSRect(x: crowded.minX - 440, y: crowded.minY, width: 440, height: crowded.height)
    textPanel.setFrame(crowded, display: false)
    preview.show(textIDs[0], beside: textPanel, imagePanel: crowdedImage)
    try require(preview.placement?.side == .left && preview.placement?.card.maxX == crowdedImage.minX - 8,
                "With no room on the right the preview did not flip to the left of the image panel")
    preview.close()
    try require(!preview.isOpen && (textPanel.childWindows ?? []).isEmpty, "Close left the preview window")
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
