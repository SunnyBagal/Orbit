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
      print("Preview dwell: quick passes don't open it, a rest does, then it follows where the pointer settles passed.")
      try await verifyPanel()
      print("Preview panel: placement, never key, hover union, live retarget, footer and release passed.")
      try await verifyLongTextSettles()
      print("Preview text: long and wrapping text at every card width settles without a layout loop passed.")
    } catch {
      print("Preview probe failed: \(error)")
      exit(1)
    }
  }

  static func verifyDwell() async throws {
    var open = false
    var shown: [ItemID] = []
    // A pointer of its own: the real one may move meanwhile, and then nothing opens.
    let dwell = PreviewHoverDwell(dwell: 0.12, retargetDelay: 0.04, pointer: { .zero }, isOpen: { open }) { id in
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
    // Once open, a sweep across rows loads only where the pointer settles, well before the dwell.
    dwell.hover(a)
    dwell.hover(b)
    try require(shown == [c], "An open preview loaded a row the pointer only passed over")
    try await Task.sleep(for: .milliseconds(80))
    try require(shown == [c, b], "An open preview did not follow the pointer to where it settled")
    // Headings and leaving the rows keep the current item.
    dwell.hover(nil)
    dwell.hover(nil)
    try await Task.sleep(for: .milliseconds(80))
    try require(shown == [c, b], "Leaving the rows replaced or reopened the preview")
    dwell.hover(a)
    try await eventually("Returning to a row did not retarget the open preview") { shown == [c, b, a] }
    // On the way to the preview, an item the pointer crosses slowly doesn't replace what it shows;
    // one it stays on does. Leaving the items for the preview keeps it open on the same item.
    let travel = PreviewHoverDwell(dwell: 0.02, retargetDelay: 0.02, travelDelay: 0.16, pointer: { .zero }, isOpen: { open }) { id in
      shown.append(id)
    }
    shown = []
    travel.hover(b, towardPreview: true)
    try await Task.sleep(for: .milliseconds(80))
    travel.hover(nil, towardPreview: true)
    try await Task.sleep(for: .milliseconds(220))
    try require(shown.isEmpty, "An item crossed on the way to the preview replaced it")
    travel.hover(c, towardPreview: true)
    try await eventually("Stopping on an item did not retarget the preview") { shown == [c] }
    shown = [c, b, a]
    try verifyTravel()
    // Cancelling (Orbit closed) drops a pending dwell.
    open = false
    dwell.cancel()
    dwell.hover(c)
    dwell.cancel()
    try await Task.sleep(for: .milliseconds(180))
    try require(shown == [c, b, a], "A cancelled dwell still opened the preview")
  }

  static func verifyTravel() throws {
    let card = NSRect(x: 0, y: 0, width: 380, height: 700)
    func placement(_ side: PanelPresentationHelpers.PreviewPlacement.Side) -> PanelPresentationHelpers.PreviewPlacement {
      PanelPresentationHelpers.previewPlacement(
        textPanel: NSRect(x: 900, y: 0, width: 440, height: 700), imagePanel: NSRect(x: 460, y: 0, width: 440, height: 700),
        visibleFrame: NSRect(x: 0, y: 0, width: 1800, height: 1100), size: card.size, preferLeft: side == .left)
    }
    func moves(_ dx: CGFloat, _ dy: CGFloat, toward side: PanelPresentationHelpers.PreviewPlacement.Side) -> Bool {
      var travel = PreviewPointerTravel()
      var result = false
      for step in 0..<6 {
        result = travel.update(NSPoint(x: 700 + dx * CGFloat(step), y: 300 + dy * CGFloat(step)), toward: placement(side))
      }
      return result
    }
    try require(moves(-6, 2, toward: .left) && moves(6, -2, toward: .right), "Heading for the preview was not recognised")
    try require(!moves(6, 0, toward: .left) && !moves(0, 6, toward: .left) && !moves(0, 0, toward: .left),
                "Moving along the items counted as heading for the preview")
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
    let textPanel = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, edge: .right)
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
      visibleFrame: screen.visibleFrame,
      size: PreviewPopover.cardSize(for: geometry.rightPanelRect, visibleFrame: screen.visibleFrame))
    try require(placement == expected && window.frame == placement.window && region == placement.window,
                "The preview is not beside the panels where the placement rule puts it")
    try require(placement.card.maxY == geometry.rightPanelRect.maxY, "The preview is not top-aligned")
    try require(!window.canBecomeKey && !window.canBecomeMain && window.styleMask.contains(.nonactivatingPanel) &&
                window.collectionBehavior.contains([.moveToActiveSpace, .fullScreenAuxiliary]),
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
    try verifyFooterLayout(in: content(), expectedRows: 5, expectsAppIcon: true)

    // Retarget in place: same window, same controller, no close in between.
    let changesBefore = regionChanges
    preview.show(textIDs[1], beside: textPanel, imagePanel: geometry.leftPanelRect)
    try require(preview.target == textIDs[1] && preview.hostedController === weakController &&
                textPanel.childWindows?.first === window && regionChanges == changesBefore,
                "Moving to another row closed or rebuilt the preview")
    try await eventually("The retargeted text preview did not finish") { !preview.isLoading }
    try verifyFooterLayout(in: content(), expectedRows: 5, expectsAppIcon: true)
    preview.show(imageID, beside: textPanel, imagePanel: geometry.leftPanelRect)
    try await eventually("The image preview did not load") { !preview.isLoading }
    try require(content()?.footerLabels == ["Application:", "Dimensions:", "Format:", "Size:", "First copy time:",
                                            "Last copy time:", "Number of copies:"], "The image footer has the wrong fields")
    // Each fact beside its own label, on its own line: swapped or missing values fail.
    let imagePairs = footerPairs(content()?.footerView)
    try require(imagePairs["Format:"] == "PNG" && imagePairs["Dimensions:"] == "300×600" && (imagePairs["Size:"] ?? "").hasSuffix("B")
                  && imagePairs.count == 7, "The image footer pairs are wrong: \(imagePairs)")
    try verifyFooterLayout(in: content(), expectedRows: 7, expectsAppIcon: false)
    try await verifyZoom(content(), preview: preview)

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

  /// Pinching in asks for a sharper copy and gets it without moving the zoom; the pointer's
  /// gestures reach the image through the hover tracker that covers the card.
  static func verifyZoom(_ controller: PreviewContentController?, preview: PreviewPopover) async throws {
    guard let controller, let window = controller.view.window, let root = window.contentView else {
      throw Failure(description: "The image preview has no window")
    }
    let zoom = controller.zoomView
    try require(!zoom.isHidden, "The zoomable image is hidden")
    let centre = zoom.convert(NSPoint(x: zoom.bounds.midX, y: zoom.bounds.midY), to: root.superview)
    try require(root.hitTest(centre)?.isDescendant(of: zoom) == true, "Pinch and scroll don't reach the image")
    let scroll = zoom.subviews.compactMap { $0 as? NSScrollView }.first
    let fit = scroll?.magnification ?? 0
    for _ in 0..<6 { _ = zoom.accessibilityPerformIncrement() }
    let zoomed = scroll?.magnification ?? 0
    try require(zoomed > fit * 1.5, "The preview image did not zoom")
    try await Task.sleep(for: .milliseconds(400))
    try require(scroll?.magnification == zoomed, "The sharper copy moved the zoom")
    // A pinch that arrives from the event stream, not through the window, zooms under the pointer;
    // one away from the image is left alone.
    zoom.resetToFit()
    let inside = window.convertPoint(toScreen: zoom.convert(NSPoint(x: zoom.bounds.midX, y: zoom.bounds.midY), to: nil))
    let pinch = try gesture(8, magnification: 0.5)
    try require(preview.handleGesture(pinch, pointer: inside), "The preview ignored a pinch over its image")
    try require((scroll?.magnification ?? 0) > fit * 1.4, "A pinch did not zoom the image")
    // The same pinch as the event tap receives it; other gesture kinds are passed on.
    var seen: [NSEvent.EventType] = []
    let tap = TrackpadGestureTap { seen.append($0.type); return true }
    guard let raw = pinch.cgEvent, let scrollGesture = CGEvent(source: nil) else { throw Failure(description: "No raw event") }
    scrollGesture.type = raw.type
    try require(raw.type.rawValue == TrackpadGestureTap.eventType && tap.received(raw.type, raw) && seen == [.magnify],
                "The tap did not recognise a pinch")
    try require(!tap.received(scrollGesture.type, scrollGesture) && !tap.received(.keyDown, raw) && seen.count == 1,
                "The tap took an event that isn't a pinch")
    try require(!tap.isRunning, "A tap ran without being started")
    #if ORBIT_GUARDED_PROBE
    try require(!tap.start() && !tap.isRunning, "A guarded preview started listening for live gestures")
    #endif
    let before = scroll?.magnification
    try require(!preview.handleGesture(pinch, pointer: NSPoint(x: inside.x, y: inside.y + 5_000)) && scroll?.magnification == before,
                "A pinch away from the image zoomed it")
  }

  /// A synthetic trackpad gesture (HID subtype 8: zoom).
  static func gesture(_ subtype: Int64, magnification: Double) throws -> NSEvent {
    guard let event = CGEvent(source: nil), let type = CGEventType(rawValue: 29) else { throw Failure(description: "No event") }
    event.type = type
    event.setIntegerValueField(CGEventField(rawValue: 110)!, value: subtype)
    event.setDoubleValueField(CGEventField(rawValue: 113)!, value: magnification)
    event.setIntegerValueField(CGEventField(rawValue: 132)!, value: 1)
    guard let result = NSEvent(cgEvent: event), result.type == .magnify else { throw Failure(description: "No pinch event") }
    return result
  }

  /// A real preview of long, wrapping text once spun the main thread in an endless
  /// text-view / scroll-view resize loop, freezing Orbit with its panels on screen.
  /// A watchdog thread fails the probe instead of letting it hang.
  static func verifyLongTextSettles() async throws {
    let folder = try makeTemporaryStoreDirectory("preview-long-text-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let sentence = "Synthetic wrapping words fill this preview line across the card width. "
    var ids: [ItemID] = []
    // Lengths step across the point where the text first overflows the visible body.
    let lineCounts = Array(1...30) + [45, 60, 120, 400]
    for (index, lines) in lineCounts.enumerated() {
      let text = (0..<lines).map { "\($0) " + String(repeating: sentence, count: 1 + $0 % 4) }
        .joined(separator: "\n")
      guard case .stored(let id) = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index + 1) * 100))) else {
        throw Failure(description: "A synthetic long text was not captured")
      }
      ids.append(id)
    }
    // One unbroken line wider than any card.
    guard case .stored(let wide) = try store.ingest(
      RecordingSnapshot(changeCount: 99, [(PasteboardTypes.plainText,
                                          .text(String(repeating: "x", count: 5_000)))]),
      context: CaptureContext(now: Date(timeIntervalSince1970: 99_999))) else {
      throw Failure(description: "A synthetic wide text was not captured")
    }
    ids.append(wide)
    // One 60 KB paragraph with spaces but no line breaks (minified JSON, long log lines).
    let paragraph = (0..<6_000).map { "w\($0 % 97)," }.joined(separator: " ")
    guard case .stored(let huge) = try store.ingest(
      RecordingSnapshot(changeCount: 100, [(PasteboardTypes.plainText, .text(paragraph))]),
      context: CaptureContext(now: Date(timeIntervalSince1970: 100_000))) else {
      throw Failure(description: "A synthetic paragraph was not captured")
    }
    ids.insert(huge, at: 0)
    try await store.drainBackgroundWork()

    let finished = Watchdog()
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
      guard !finished.isSet else { return }
      print("Preview probe failed: the preview never settled (layout loop on the main thread)")
      exit(1)
    }
    defer { finished.set() }

    guard let screen = NSScreen.main else { throw Failure(description: "No screen") }
    let geometry = NotchGeometry(screen: screen)
    let textPanel = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, edge: .right)
    textPanel.orderFrontRegardless()
    defer { textPanel.orderOut(nil) }
    let preview = PreviewPopover(store: store)
    func content() -> PreviewContentController? { preview.hostedController as? PreviewContentController }

    var slow: [Duration] = []
    // Full width (fresh open per item) and in-place retargets on a narrowed card.
    for (round, textFrame) in [geometry.rightPanelRect,
                               NSRect(x: screen.visibleFrame.maxX - 440 - 8 - 248 - 8,
                                      y: geometry.rightPanelRect.minY, width: 440,
                                      height: geometry.rightPanelRect.height)].enumerated() {
      preview.close()
      textPanel.setFrame(textFrame, display: false)
      for id in ids {
        if round == 0 { preview.close() }
        let started = ContinuousClock.now
        preview.show(id, beside: textPanel, imagePanel: geometry.leftPanelRect)
        defer {
          let elapsed = ContinuousClock.now - started
          if elapsed > .milliseconds(500) { slow.append(elapsed) }
        }
        try await eventually("A long text preview did not load") {
          preview.target == id && content()?.isEmpty == false && !preview.isLoading
        }
        // Let queued run-loop blocks (layout, display) run; a loop never yields back here.
        for _ in 0..<5 {
          content()?.view.layoutSubtreeIfNeeded()
          content()?.view.displayIfNeeded()
          try await Task.sleep(for: .milliseconds(5))
        }
        if let card = content()?.view, let scroll = content()?.textScrollView,
           let text = scroll.documentView as? NSTextView {
          // Guards for the layout loop that froze Orbit: frame layout only, an exact TextKit 1
          // height, a scroller that never toggles, and the body above the footer.
          // AppKit's own frame-translated constraints (NSAutoresizingMaskLayoutConstraint) are fine.
          let tiedToCard = card.constraints.contains { constraint in
            !String(describing: type(of: constraint)).contains("Autoresizing") &&
              [constraint.firstItem, constraint.secondItem].contains { $0 === scroll || $0 === text }
          }
          try require(scroll.translatesAutoresizingMaskIntoConstraints && text.translatesAutoresizingMaskIntoConstraints &&
                      !tiedToCard, "The preview body is laid out with Auto Layout again " +
                      "(scroll \(scroll.translatesAutoresizingMaskIntoConstraints), " +
                      "text \(text.translatesAutoresizingMaskIntoConstraints), tied \(tiedToCard))")
          try require(text.textLayoutManager == nil && text.layoutManager?.allowsNonContiguousLayout == false,
                      "The preview text view uses estimated (non-contiguous or TextKit 2) layout")
          try require(!scroll.autohidesScrollers, "The preview scroller auto-hides and can change the text width")
          try require(card.bounds.contains(scroll.frame) && scroll.frame.minY > 0 && scroll.frame.height > 100,
                      "The preview body is outside the card or squeezed by the footer")
        }
        try verifyFooterLayout(in: content(), expectedRows: 5, expectsAppIcon: false)
        // Scroll through the text the way a pointer resting on the card does.
        if let scroll = content()?.textScrollView, let clip = Optional(scroll.contentView) {
          for step in 0..<12 {
            let height = scroll.documentView?.frame.height ?? 0
            var origin = clip.bounds.origin
            origin.y = height * CGFloat(step) / 11
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
            content()?.view.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
          }
        }
      }
    }
    preview.close()
    try require(slow.isEmpty, "A long text preview took over 500 ms to settle: \(slow)")
  }

  /// Guards against orphaned NSGridView subviews and column overlap across retargets.
  static func verifyFooterLayout(in controller: PreviewContentController?, expectedRows: Int,
                                 expectsAppIcon: Bool) throws {
    guard let controller else { throw Failure(description: "Preview controller missing during footer check") }
    controller.view.layoutSubtreeIfNeeded()
    let footer = controller.footerView
    let subviews = footer.subviews
    let expectedSubviews = expectedRows * 2 + (expectsAppIcon ? 1 : 0)
    try require(subviews.count == expectedSubviews,
                "Footer subview leak/mismatch: got \(subviews.count), expected \(expectedSubviews)")
    let bounds = footer.bounds.insetBy(dx: -0.5, dy: -0.5)
    for view in subviews {
      try require(bounds.contains(view.frame), "Footer subview frame \(view.frame) extends outside \(footer.bounds)")
      if let field = view as? NSTextField {
        try require(field.usesSingleLineMode, "Footer field must stay single-line to prevent vertical overlap")
      }
    }
    for i in 0..<subviews.count {
      for j in (i + 1)..<subviews.count {
        try require(!subviews[i].frame.intersects(subviews[j].frame),
                    "Footer subviews overlap: \(subviews[i].frame) intersects \(subviews[j].frame)")
      }
    }
  }

  final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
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

/// A footer's label and value pairs: each label with the field on its line to its right.
@MainActor
func footerPairs(_ footer: NSView?) -> [String: String] {
  guard let footer else { return [:] }
  func fields(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(fields) }
  let all = fields(footer).filter { !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty }
  let frames = all.map { ($0, $0.convert($0.bounds, to: footer)) }
  var pairs: [String: String] = [:]
  for (label, frame) in frames where label.stringValue.hasSuffix(":") {
    let values = frames.filter { $0.0 !== label && !$0.0.stringValue.hasSuffix(":") && abs($0.1.midY - frame.midY) <= 3 && $0.1.minX >= frame.maxX - 1 }
    if let value = values.min(by: { $0.1.minX < $1.1.minX }) { pairs[label.stringValue] = value.0.stringValue }
  }
  return pairs
}
