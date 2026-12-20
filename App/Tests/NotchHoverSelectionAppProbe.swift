import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport

/// Drives the real panel delegate with window-local events and an isolated synthetic pasteboard.
@main
@MainActor
enum NotchHoverSelectionAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    do {
      try require(ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains(
        "orbit-probe-offscreen.dylib") == true, "The offscreen window guard is required")
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      try await verify()
      print("Notch pointer selection, mirrored image hover preview, and Return passed.")
    } catch {
      print("NotchHoverSelectionAppProbe: \(error)")
      exit(1)
    }
  }

  private static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("notch-hover-selection")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let text = [
      "Sketch the new layout",
      "Collect references for Friday",
      "Review the graphite panels",
      "Write a short project update",
      "Design notes for the next pass",
    ]
    var textIDs: [ItemID] = []
    for (index, title) in text.enumerated() {
      textIDs.append(try ingest(.text(title), type: PasteboardTypes.plainText, index: 20 + index, into: store))
    }
    let images = [
      (width: 320, height: 410, seed: 195),
      (width: 1600, height: 1000, seed: 313),
      (width: 960, height: 570, seed: 98),
      (width: 420, height: 480, seed: 59),
      (width: 460, height: 360, seed: 25),
      (width: 590, height: 470, seed: 173),
      (width: 320, height: 430, seed: 45),
    ]
    for (index, image) in images.enumerated().reversed() {
      let data = Synthetic.image(width: image.width, height: image.height, format: .png, seed: UInt64(image.seed))
      _ = try ingest(.bytes(data), type: PasteboardTypes.png, index: images.count - index, into: store)
    }
    try await store.drainBackgroundWork()

    guard let screen = NSScreen.main else { throw Failure(description: "No backing screen") }
    let geometry = NotchGeometry(screen: screen)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var pasted: [ItemID] = []
    var posts = 0
    let app = OrbitApp { id, mode, store, completion in
      pasted.append(id)
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { true },
                   pasteboard: pasteboard, frontmostApp: { 1 }, postCommandV: { posts += 1 }, completion: completion)
    }

    app.configureHistoryPanels(store: store, geometry: geometry)
    app.open(.keyboard, in: geometry)
    guard let left = panel(at: geometry.leftPanelRect), let right = panel(at: geometry.rightPanelRect),
          let grid = find(ImageHistoryCollectionView.self, in: left.contentView),
          let table = find(HistoryTableView.self, in: right.contentView) else {
      throw Failure(description: "The real notch panel views were not installed")
    }
    try require(left.alphaValue == 0 && right.alphaValue == 0, "The panels were visible on the desktop")
    for window in [left, right] { window.appearance = NSAppearance(named: .darkAqua) }
    try await eventually("Synthetic history did not appear") {
      table.numberOfRows == text.count && grid.numberOfItems(inSection: 0) == images.count
    }
    right.contentView?.layoutSubtreeIfNeeded()
    left.contentView?.layoutSubtreeIfNeeded()
    try require(table.selectedRow == 0 && isHighlighted(0, in: table), "The first row starts highlighted")

    let first = IndexPath(item: 0, section: 0)
    let second = IndexPath(item: 1, section: 0)
    try grid.mouseMoved(with: move(tile: first, in: grid, window: left))
    try grid.mouseMoved(with: move(tile: second, in: grid, window: left))
    try require(grid.selectionIndexPaths == [second] && grid.item(at: second)?.isSelected == true,
                "The selected tile did not follow the pointer")
    grid.mouseExited(with: try exitEvent(in: left))
    try await Task.sleep(for: .milliseconds(680))
    try require(left.childWindows?.isEmpty != false, "A quick pass opened an image preview")

    try grid.mouseMoved(with: move(tile: second, in: grid, window: left))
    try require(left.childWindows?.isEmpty != false, "The image preview opened before the dwell")
    try await eventually("Image dwell did not open the mirrored preview") {
      left.childWindows?.first.map { image(in: $0) != nil } ?? false
    }
    guard let preview = left.childWindows?.first, let card = preview.contentView?.subviews.first,
          let bitmap = image(in: preview) else { throw Failure(description: "Loaded image preview missing") }
    preview.appearance = NSAppearance(named: .darkAqua)
    let cardOnScreen = preview.convertToScreen(card.frame)
    try require(cardOnScreen.maxX == left.frame.minX - 8 && cardOnScreen.maxY == left.frame.maxY,
                "The card should be top-aligned outside the Images panel")
    let request = orbitWindowRequest(preview)
    try require(!request.key && !request.main, "Orbit tried to focus the preview")
    try require(!preview.canBecomeKey && !preview.canBecomeMain && !preview.isKeyWindow && preview.alphaValue == 0,
                "The image preview must stay non-key and offscreen")
    try require(bitmap.width < images[1].width && bitmap.height < images[1].height &&
                CGFloat(bitmap.width) <= (card.bounds.width - 8) * preview.backingScaleFactor,
                "The decoded bitmap was not sized to the preview body")
    let pairs = footerPairs(card)
    try require(pairs["Format:"] == "PNG" && pairs["Dimensions:"] == "1600×1000" && (pairs["Size:"] ?? "").hasSuffix("B")
                  && !(pairs["First copy time:"] ?? "").isEmpty, "The image preview's details are wrong: \(pairs)")
    try render([left, right, preview], name: "image-preview")

    try grid.mouseMoved(with: move(tile: first, in: grid, window: left))
    try grid.mouseMoved(with: move(tile: second, in: grid, window: left))
    try grid.mouseMoved(with: move(tile: first, in: grid, window: left))
    try await eventually("The open preview did not follow the tile where the pointer settled") {
      let pairs = footerPairs(card)
      return pairs["Format:"] == "PNG" && pairs["Dimensions:"] == "320×410" && (pairs["Size:"] ?? "").hasSuffix("B")
    }
    try require(left.childWindows?.first === preview, "Retargeting in the same panel rebuilt the preview")
    grid.mouseExited(with: try exitEvent(in: left))
    // Leaving the tiles, for the preview for one, keeps it open on the same image.
    try await Task.sleep(for: .milliseconds(700))
    try require(left.childWindows?.first === preview && footerPairs(card)["Dimensions:"] == "320×410",
                "Leaving the image tiles closed the hover preview")
    // Moving on along the panels does close it, and lets its picture go.
    weak var shownZoom = find(ZoomableImageView.self, in: preview.contentView)
    try require(shownZoom != nil && image(in: preview) != nil, "The open preview shows no picture")

    try table.mouseMoved(with: move(row: 2, in: table, window: right))
    try require(table.selectedRow == 2 && isHighlighted(2, in: table) && !isHighlighted(0, in: table),
                "The text highlight did not follow the hovered row")
    try render([left, right], name: "hovered-row")
    table.mouseExited(with: try exitEvent(in: right))
    try require(table.selectedRow == 2 && isHighlighted(2, in: table), "Leaving the list reset the selection")

    right.sendEvent(try key(kVK_Return, "\r", in: right))
    try require(pasted == [textIDs[2]] && posts == 1 &&
                pasteboard.string(forType: .string) == text[2], "Return did not paste the hovered item")
    try require(!left.isVisible && !right.isVisible, "Return did not close the panels")
    try await eventually("The preview stayed attached after the panels closed") { left.childWindows?.isEmpty != false }
    try require(shownZoom.map { zoom in (zoom.subviews.compactMap { $0 as? NSScrollView }.first?.documentView?.layer?.contents) == nil } ?? true,
                "The preview detached but kept its picture")

    app.open(.keyboard, in: geometry)
    try await eventually("The text list did not reopen") { table.numberOfRows == text.count }
    right.contentView?.layoutSubtreeIfNeeded()
    try table.mouseMoved(with: move(row: 2, in: table, window: right))
    right.sendEvent(try key(kVK_DownArrow, "\u{f701}", in: right))
    try require(table.selectedRow == 3 && isHighlighted(3, in: table), "Down did not move the highlight")
    right.sendEvent(try key(kVK_UpArrow, "\u{f700}", in: right))
    try require(table.selectedRow == 2 && isHighlighted(2, in: table), "Up did not move the highlight")
    right.sendEvent(try key(kVK_DownArrow, "\u{f701}", in: right))
    right.sendEvent(try key(kVK_Return, "\r", in: right))
    try require(pasted == [textIDs[2], textIDs[1]] && posts == 2 &&
                pasteboard.string(forType: .string) == text[1], "Return did not paste the keyboard-selected item")

    app.open(.keyboard, in: geometry)
    try await eventually("The image list did not reopen") { grid.numberOfItems(inSection: 0) == images.count }
    left.contentView?.layoutSubtreeIfNeeded()
    try grid.mouseMoved(with: move(tile: second, in: grid, window: left))
    try await eventually("Image preview did not reopen") { left.childWindows?.first != nil }
    right.sendEvent(try key(kVK_Return, "\r", in: right))
    try require(!left.isVisible && !right.isVisible && left.childWindows?.isEmpty != false && posts == 3,
                "Pasting with an image preview open did not close the panels and remove the preview")
    try await eventually("The closed preview kept its picture") {
      shownZoom.map { zoom in (zoom.subviews.compactMap { $0 as? NSScrollView }.first?.documentView?.layer?.contents) == nil } ?? true
    }
  }

  private static func ingest(_ value: Provider, type: String, index: Int, into store: ClipStore) throws -> ItemID {
    let result = try store.ingest(RecordingSnapshot(changeCount: index, [(type, value)]),
                                  context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    guard case .stored(let id) = result else { throw Failure(description: "Synthetic item was not stored") }
    return id
  }

  private static func panel(at frame: NSRect) -> OrbitPanel? {
    NSApp.windows.compactMap { $0 as? OrbitPanel }.first { $0.frame == frame && $0.isVisible }
  }

  private static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
    if let match = view as? T { return match }
    return view?.subviews.lazy.compactMap { find(type, in: $0) }.first
  }

  private static func fields(in view: NSView) -> [String] {
    if let field = view as? NSTextField { return field.isHidden ? [] : [field.stringValue] }
    return view.isHidden ? [] : view.subviews.flatMap(fields)
  }

  private static func image(in window: NSWindow) -> CGImage? {
    guard let zoom = find(ZoomableImageView.self, in: window.contentView), zoom.accessibilityLabel() == "Image preview",
          zoom.accessibilityRole() == .image else { return nil }
    let scroll = zoom.subviews.compactMap { $0 as? NSScrollView }.first
    return scroll?.documentView?.layer?.contents as! CGImage?
  }

  private static func isHighlighted(_ row: Int, in table: NSTableView) -> Bool {
    table.rowView(atRow: row, makeIfNecessary: true)?.layer?.sublayers?
      .contains { $0.name == "row-selection" && !$0.isHidden } == true
  }

  private static func move(row: Int, in table: NSTableView, window: NSWindow) throws -> NSEvent {
    let rect = table.rect(ofRow: row)
    return try move(to: table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: window)
  }

  private static func move(tile: IndexPath, in grid: NSCollectionView, window: NSWindow) throws -> NSEvent {
    guard let attributes = grid.layoutAttributesForItem(at: tile) else {
      throw Failure(description: "Synthetic tile has no layout")
    }
    let frame = attributes.frame
    return try move(to: grid.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil), in: window)
  }

  private static func move(to point: NSPoint, in window: NSWindow) throws -> NSEvent {
    guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
    else { throw Failure(description: "Could not create a local mouse event") }
    return event
  }

  private static func exitEvent(in window: NSWindow) throws -> NSEvent {
    guard let event = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [],
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0,
      userData: nil) else { throw Failure(description: "Could not create a local exit event") }
    return event
  }

  private static func key(_ code: Int, _ characters: String, in window: NSWindow) throws -> NSEvent {
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, characters: characters,
      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code))
    else { throw Failure(description: "Could not create a local key event") }
    return event
  }

  private static func render(_ windows: [NSWindow], name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["ORBIT_R6_RENDER_DIR"] else { return }
    let url = URL(fileURLWithPath: directory).appendingPathComponent("r6-panels-\(name).png")
    try PanelBackgroundPreview.save(windows: windows, to: url)
  }

  private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(description: message) }
  }

  private static func eventually(_ message: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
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
