import AppKit
import ClipCore
import ClipCoreTestSupport

/// Standalone AppKit probe covering A027 (empty states & image placeholder) and A028 (rows,
/// tiles, previews, and thumbnail images deallocate cleanly after panels close).
@main
@MainActor
enum EmptyStatesAndLeaksAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verifyEmptyStates()
      print("Empty states (A027): empty history, empty search, loading, populated, and placeholder transitions passed.")
      try await verifyLeaks()
      print("Leaks (A028): rows, tiles, previews, and thumbnail images released cleanly after close.")
    } catch {
      print("EmptyStatesAndLeaksAppProbe failed: \(error)")
      exit(1)
    }
  }

  static func verifyEmptyStates() async throws {
    let folder = try makeTemporaryStoreDirectory("empty-states-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let bounds = NSRect(x: 0, y: 0, width: 440, height: 360)
    let leftWindow = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    let rightWindow = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)

    let grid = ImageGridController(store: store, thumbnailEvictionDelay: 0.05)
    grid.scrollView.frame = bounds
    leftWindow.contentView?.addSubview(grid.scrollView)

    let list = TextListController(store: store)
    list.scrollView.frame = bounds
    rightWindow.contentView?.addSubview(list.scrollView)

    // 1. Empty history in both panels (SPEC A027: "No images" in images panel; no label in empty text history).
    list.reload()
    grid.reload()
    try require(list.emptyStateText == nil,
                "Expected no label on empty text history without a query, got \(String(describing: list.emptyStateText))")
    try require(grid.emptyStateText == "No images",
                "Expected 'No images' on empty images panel, got \(String(describing: grid.emptyStateText))")

    // 2. Search loading hides empty labels; empty search results show SPEC strings.
    list.showSearch(SearchResultPage(), loading: true)
    grid.showSearch(SearchResultPage(), loading: true)
    try require(list.emptyStateText == nil, "Text empty label should be hidden while search is loading")
    try require(grid.emptyStateText == nil, "Image empty label should be hidden while search is loading")

    list.showSearch(SearchResultPage(), loading: false)
    grid.showSearch(SearchResultPage(), loading: false)
    try require(list.emptyStateText == "No text matches",
                "Expected 'No text matches' on empty text search, got \(String(describing: list.emptyStateText))")
    try require(grid.emptyStateText == "No images",
                "Expected 'No images' on empty image search, got \(String(describing: grid.emptyStateText))")

    // 3. Populate one text item and one image item -> history mode hides both empty labels.
    let textSnap = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic hello"))])
    guard case .stored(let textID) = try store.ingest(textSnap, context: CaptureContext()) else {
      throw Failure(description: "Could not ingest synthetic text item")
    }
    let imageData = Synthetic.image(width: 96, height: 96, format: .png, seed: 41)
    let imageSnap = RecordingSnapshot(changeCount: 2, [(PasteboardTypes.png, .bytes(imageData))])
    guard case .stored(let imageID) = try store.ingest(imageSnap, context: CaptureContext()) else {
      throw Failure(description: "Could not ingest synthetic image item")
    }
    try await store.drainBackgroundWork()

    list.reload()
    grid.reload()
    leftWindow.contentView?.layoutSubtreeIfNeeded()
    rightWindow.contentView?.layoutSubtreeIfNeeded()
    try require(list.emptyStateText == nil, "Populated text history should hide empty label")
    try require(grid.emptyStateText == nil, "Populated image history should hide empty label")

    // 4. Placeholder shows on image tile BEFORE panelDidAppear decodes the thumbnail, then hides.
    let tile = grid.collectionView.item(at: IndexPath(item: 0, section: 0)) as? ImageGridItem
    try require(tile != nil, "Expected image tile at index 0")
    try require(tile?.isShowingPlaceholder == true && tile?.hasThumbnail == false,
                "Expected image placeholder visible before thumbnail loads")

    grid.panelDidAppear()
    try await eventually("Image thumbnail did not load") {
      tile?.hasThumbnail == true
    }
    try require(tile?.isShowingPlaceholder == false,
                "Expected image placeholder hidden after thumbnail loaded")

    // 5. Search with matches hides both empty labels; search with no matches shows distinct labels again.
    let textPage = SearchResultPage(unpinned: [SearchMatch(id: textID, title: "synthetic hello", copiedAt: Date())])
    let imagePage = SearchResultPage(unpinned: [SearchMatch(id: imageID, title: "PNG image", copiedAt: Date())])
    list.showSearch(textPage, loading: false)
    grid.showSearch(imagePage, loading: false)
    try require(list.emptyStateText == nil, "Matched text search should hide empty label")
    try require(grid.emptyStateText == nil, "Matched image search should hide empty label")

    list.showSearch(SearchResultPage(), loading: false)
    grid.showSearch(SearchResultPage(), loading: false)
    try require(list.emptyStateText == "No text matches", "Empty text search should show 'No text matches'")
    try require(grid.emptyStateText == "No images", "Empty image search should show 'No images'")

    list.releaseWindow()
    grid.panelDidClose()
    leftWindow.orderOut(nil)
    rightWindow.orderOut(nil)
  }

  static func verifyLeaks() async throws {
    let folder = try makeTemporaryStoreDirectory("leaks-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    // Seed enough text and image rows to scroll across display windows.
    var lastTextID: ItemID?
    var lastImageID: ItemID?
    for i in 1...40 {
      let snap = RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("synthetic leak row \(i)"))])
      if case .stored(let id) = try store.ingest(snap, context: CaptureContext(now: Date(timeIntervalSince1970: Double(i)))) {
        lastTextID = id
      }
    }
    for i in 1...24 {
      let img = Synthetic.image(width: 96, height: 96, format: .png, seed: UInt64(100 + i))
      let snap = RecordingSnapshot(changeCount: 100 + i, [(PasteboardTypes.png, .bytes(img))])
      if case .stored(let id) = try store.ingest(snap, context: CaptureContext(now: Date(timeIntervalSince1970: Double(100 + i)))) {
        lastImageID = id
      }
    }
    try await store.drainBackgroundWork()
    guard let previewTextID = lastTextID, let previewImageID = lastImageID else {
      throw Failure(description: "Missing synthetic preview IDs")
    }

    let bounds = NSRect(x: 0, y: 0, width: 440, height: 360)
    var trackedRows: [WeakBox<HistoryCell>] = []
    var trackedTiles: [WeakBox<ImageGridItem>] = []
    var trackedThumbnails: [WeakBox<NSImage>] = []
    var trackedPreviews: [WeakBox<NSViewController>] = []
    var weakList: WeakBox<TextListController>?
    var weakGrid: WeakBox<ImageGridController>?
    var weakPreview: WeakBox<PreviewPopover>?

    do {
      let leftWindow = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
      let rightWindow = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
      let anchorWindow = NSWindow(contentRect: NSRect(x: 200, y: 500, width: 200, height: 36),
                                  styleMask: .borderless, backing: .buffered, defer: false)
      let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 36))
      anchorWindow.contentView = anchorView
      anchorWindow.orderFrontRegardless()
      leftWindow.orderFrontRegardless()
      rightWindow.orderFrontRegardless()

      let list = TextListController(store: store)
      list.scrollView.frame = bounds
      rightWindow.contentView?.addSubview(list.scrollView)

      let grid = ImageGridController(store: store, thumbnailEvictionDelay: 0.08)
      grid.scrollView.frame = bounds
      leftWindow.contentView?.addSubview(grid.scrollView)

      let preview = PreviewPopover(store: store)
      weakList = WeakBox(list)
      weakGrid = WeakBox(grid)
      weakPreview = WeakBox(preview)

      // Open both panels, decode thumbnails, scroll both, and open both text & image previews.
      autoreleasepool {
        list.reload()
        grid.reload()
        rightWindow.contentView?.layoutSubtreeIfNeeded()
        leftWindow.contentView?.layoutSubtreeIfNeeded()
        grid.panelDidAppear()
      }

      try await eventually("Initial image thumbnails did not decode") {
        let visible = grid.collectionView.visibleItems().compactMap { $0 as? ImageGridItem }
        return !visible.isEmpty && visible.allSatisfy(\.hasThumbnail)
      }

      autoreleasepool {
        let visibleRows = list.table.rows(in: list.scrollView.contentView.documentVisibleRect)
        for row in visibleRows.location..<NSMaxRange(visibleRows) {
          if let cell = list.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell {
            trackedRows.append(WeakBox(cell))
          }
        }
        for item in grid.collectionView.visibleItems() {
          if let tile = item as? ImageGridItem {
            trackedTiles.append(WeakBox(tile))
            if let image = tile.thumbnailImage {
              trackedThumbnails.append(WeakBox(image))
            }
          }
        }
      }

      // Scroll both panels to the bottom and track scrolled rows, tiles, and thumbnails.
      autoreleasepool {
        let textClip = list.scrollView.contentView
        let textBottom = max(0, list.table.frame.height - textClip.bounds.height)
        textClip.scroll(to: NSPoint(x: 0, y: textBottom))
        list.scrollView.reflectScrolledClipView(textClip)
        list.table.layoutSubtreeIfNeeded()

        let imgClip = grid.scrollView.contentView
        let imgBottom = max(0, grid.collectionView.frame.height - imgClip.bounds.height)
        imgClip.scroll(to: NSPoint(x: 0, y: imgBottom))
        grid.scrollView.reflectScrolledClipView(imgClip)
        grid.collectionView.layoutSubtreeIfNeeded()
      }

      try await eventually("Scrolled image thumbnails did not decode") {
        let visible = grid.collectionView.visibleItems().compactMap { $0 as? ImageGridItem }
        return !visible.isEmpty && visible.allSatisfy(\.hasThumbnail)
      }

      autoreleasepool {
        let visibleRows = list.table.rows(in: list.scrollView.contentView.documentVisibleRect)
        for row in visibleRows.location..<NSMaxRange(visibleRows) {
          if let cell = list.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell {
            trackedRows.append(WeakBox(cell))
          }
        }
        for item in grid.collectionView.visibleItems() {
          if let tile = item as? ImageGridItem {
            trackedTiles.append(WeakBox(tile))
            if let image = tile.thumbnailImage {
              trackedThumbnails.append(WeakBox(image))
            }
          }
        }

        preview.toggle(previewTextID, beside: anchorWindow, imagePanel: leftWindow.frame)
        if let controller = preview.hostedController {
          trackedPreviews.append(WeakBox(controller))
        }
        preview.close()

        preview.toggle(previewImageID, beside: anchorWindow, imagePanel: leftWindow.frame)
        if let controller = preview.hostedController {
          trackedPreviews.append(WeakBox(controller))
        }
        preview.close()
      }

      try require(!trackedRows.isEmpty, "No HistoryCell rows were tracked")
      try require(!trackedTiles.isEmpty, "No ImageGridItem tiles were tracked")
      try require(!trackedThumbnails.isEmpty, "No decoded NSImage thumbnails were tracked")
      try require(trackedPreviews.count == 2, "Expected 2 preview controllers tracked")

      // Phase 1: Close both panels while controllers remain alive (mirrors OrbitApp.close()).
      autoreleasepool {
        preview.close()
        list.releaseWindow()
        grid.panelDidClose()
        list.table.layoutSubtreeIfNeeded()
        grid.collectionView.layoutSubtreeIfNeeded()
        leftWindow.orderOut(nil)
        rightWindow.orderOut(nil)
        anchorWindow.orderOut(nil)
      }

      try await eventually("Previews did not deallocate after close", timeout: 2.0) {
        trackedPreviews.allSatisfy { $0.value == nil }
      }
      try await eventually("Decoded thumbnail images did not deallocate after eviction timer", timeout: 2.0) {
        trackedThumbnails.allSatisfy { $0.value == nil }
      }
      try await eventually("Text rows did not deallocate after panel close", timeout: 2.0) {
        trackedRows.allSatisfy { $0.value == nil }
      }
      try require(grid.collectionView.visibleItems().isEmpty,
                  "Closed image panel still had visible tiles")
      // Any tiles retained strictly in NSCollectionView's internal reuse queue must hold no item or image.
      for box in trackedTiles {
        if let pooled = box.value {
          try require(pooled.itemID == nil && !pooled.hasThumbnail && pooled.thumbnailImage == nil,
                      "Recycled image tile retained itemID or thumbnail after close")
        }
      }
    }

    // Phase 2: Once the closed panels and controllers leave scope, every recycled tile and controller deallocates.
    try await eventually("Image tiles or controllers leaked after panels left scope", timeout: 2.0) {
      weakList?.value == nil &&
      weakGrid?.value == nil &&
      weakPreview?.value == nil &&
      trackedTiles.allSatisfy { $0.value == nil } &&
      trackedRows.allSatisfy { $0.value == nil } &&
      trackedThumbnails.allSatisfy { $0.value == nil }
    }
  }

  static func eventually(_ message: String, timeout: TimeInterval = 3.0, condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline { throw Failure(description: message) }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
  }
}
