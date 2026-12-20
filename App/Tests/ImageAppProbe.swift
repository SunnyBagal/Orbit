import AppKit
import ClipCore
import ClipCoreTestSupport

/// A standalone AppKit regression probe. Use only its private pasteboard.
@main
@MainActor
enum ImageAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await run()
    } catch {
      print("Image app probe failed: \(error)")
      exit(1)
    }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("image-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    try verifyLazyPaste(in: store)
    try await verifyGrid(in: store)
  }

  static func verifyLazyPaste(in store: ClipStore) throws {
    let original = Synthetic.image(width: 62, height: 38, format: .gif, seed: 7, frames: 3)
    let snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.gif, .bytes(original))])
    guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext()) else {
      throw Failure(description: "Synthetic image was not captured")
    }
    let plan = try store.writePlan(for: id, mode: .normal)
    guard let item = try Paster.pasteboardItems(for: plan).first,
          item.types.contains(.png), item.types.contains(.tiff) else {
      throw Failure(description: "The write plan's deferred PNG and TIFF are not registered")
    }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    guard board.writeObjects([item]), let pasted = board.pasteboardItems?.first else {
      throw Failure(description: "Could not use the private test pasteboard")
    }
    guard pasted.data(forType: NSPasteboard.PasteboardType(PasteboardTypes.gif)) == original else {
      throw Failure(description: "The original multiframe GIF changed")
    }
    for type in [NSPasteboard.PasteboardType.png, .tiff] {
      guard let data = pasted.data(forType: type), let info = Synthetic.imageInfo(data),
            info.type == type.rawValue, info.width == 62, info.height == 38 else {
        throw Failure(description: "The deferred format did not resolve to a valid image")
      }
    }
    print("Private pasteboard: original GIF and deferred PNG and TIFF passed.")
  }

  static func verifyGrid(in store: ClipStore) async throws {
    let count = PanelDisplayWindow.capacity + 12
    for index in 2..<count { try captureGridImage(index, in: store) }
    try await store.drainBackgroundWork()

    let bounds = NSRect(x: 0, y: 0, width: 440, height: 360)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    let grid = ImageGridController(store: store)
    grid.scrollView.frame = bounds
    window.contentView?.addSubview(grid.scrollView)
    grid.reload()
    grid.setSelectionActive(true)
    window.contentView?.layoutSubtreeIfNeeded()
    let collection = grid.collectionView
    let frontTiles = (0..<3).compactMap { index in
      collection.item(at: IndexPath(item: index, section: 0)) as? ImageGridItem
    }
    let frames = frontTiles.map { $0.view.frame }
    guard frames.count == 3, Set(frames.map(\.midX)).count == 3, Set(frames.map(\.midY)).count == 1,
          frames.allSatisfy({ $0.width > 0 && abs($0.width - frames[0].width) <= 0.5 && abs($0.width / 1.17 - $0.height) <= 1 }),
          abs((frames[1].minX - frames[0].maxX) - (frames[2].minX - frames[1].maxX)) <= 0.51, frames[1].minX > frames[0].maxX,
          frontTiles.allSatisfy({ !$0.hasThumbnail }), !collection.allowsMultipleSelection else {
      throw Failure(description: "Expected three equal 1.17:1 columns with equal gaps, with placeholders and single selection: \(frames)")
    }
    grid.panelDidAppear()
    try await eventually("Visible thumbnails did not fill") {
      frontTiles.allSatisfy(\.hasThumbnail)
    }

    let initialSelection = grid.selectedItemID
    grid.moveSelection(by: 1)
    guard let selected = grid.selectedItemID, selected != initialSelection,
          collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)] else {
      throw Failure(description: "Moving selection did not select the next image")
    }
    try verifyClick(in: collection, window: window, tile: frontTiles[1], expected: selected) {
      try captureGridImage(count, in: store)
      grid.reloadAfterCapture(keepSelection: true)
    }
    guard grid.selectedItemID == selected, collection.selectionIndexPaths == [IndexPath(item: 2, section: 0)] else {
      throw Failure(description: "A new capture replaced the explicitly moved selection")
    }

    let clip = grid.scrollView.contentView
    let last = IndexPath(item: count - 1, section: 0)
    let lastID = try store.panelDisplayID(.images, at: last.item)
    let lastFrame = collection.collectionViewLayout?.layoutAttributesForItem(at: last)?.frame
    guard let lastFrame, lastID != nil else { throw Failure(description: "Grid layout omitted the last item") }
    var destination = clip.bounds
    destination.origin.y = lastFrame.minY
    clip.scroll(to: clip.constrainBoundsRect(destination).origin)
    grid.scrollView.reflectScrolledClipView(clip)
    try await eventually("Scrolling across a page boundary did not show the correct thumbnail") {
      let tile = collection.item(at: last) as? ImageGridItem
      return tile?.itemID == lastID && tile?.hasThumbnail == true
    }

    grid.handleMemoryPressure()
    guard collection.visibleItems().compactMap({ $0 as? ImageGridItem }).allSatisfy({ !$0.hasThumbnail }) else {
      throw Failure(description: "Memory pressure left decoded thumbnails on screen")
    }
    grid.panelDidClose()
    grid.reload()
    grid.panelDidAppear()
    try await eventually("Thumbnails did not recover after pressure on reopen") {
      (collection.item(at: IndexPath(item: 0, section: 0)) as? ImageGridItem)?.hasThumbnail == true
    }
    grid.panelDidClose()
    grid.reload()
    guard (collection.item(at: IndexPath(item: 0, section: 0)) as? ImageGridItem)?.hasThumbnail == true else {
      throw Failure(description: "A quick reopen did not reuse the warm cache")
    }
    grid.panelDidAppear()
    grid.panelDidClose()
    if CommandLine.arguments.contains("--check-eviction") {
      try await Task.sleep(for: .seconds(61))
      grid.reload()
      guard let tile = collection.item(at: IndexPath(item: 0, section: 0)) as? ImageGridItem,
            !tile.hasThumbnail else {
        throw Failure(description: "The 60-second close timer left decoded thumbnails cached")
      }
      print("Close timer: decoded thumbnails were evicted while the panel was closed.")
    }
    print("Image grid: square placeholders, visible decode, selection, click, paging, and pressure passed.")
  }

  static func captureGridImage(_ index: Int, in store: ClipStore) throws {
    let png = Synthetic.image(width: 24, height: 20, format: .png, seed: UInt64(index))
    let snapshot = RecordingSnapshot(changeCount: index, [(PasteboardTypes.png, .bytes(png))])
    guard case .stored = try store.ingest(snapshot, context: CaptureContext()) else {
      throw Failure(description: "A synthetic grid image was not captured")
    }
  }

  static func verifyClick(in collection: ImageHistoryCollectionView, window: NSWindow, tile: ImageGridItem,
                          expected: ItemID, beforeRelease: () throws -> Void) throws {
    let point = collection.convert(NSPoint(x: tile.view.frame.midX, y: tile.view.frame.midY), to: nil)
    var activated: (ItemID, NSEvent.ModifierFlags)?
    collection.onActivate = { activated = ($0, $1) }
    defer { collection.onActivate = nil }
    guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: .shift,
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
      let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
        timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)
    else { throw Failure(description: "Could not make synthetic click events") }
    collection.mouseDown(with: down)
    try beforeRelease()
    collection.mouseUp(with: up)
    guard activated?.0 == expected, activated?.1 == .shift else {
      throw Failure(description: "Tile click did not keep the pressed ID and modifier")
    }
  }

  static func eventually(_ failure: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      guard ContinuousClock.now < deadline else { throw Failure(description: failure) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
