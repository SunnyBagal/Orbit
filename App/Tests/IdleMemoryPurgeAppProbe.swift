import AppKit
import ClipCore
import ClipCoreTestSupport

/// Verifies that idle eviction purges recycled panel views (ImageGridItem, HistoryCell)
/// while preserving callbacks and thumbnail rendering on subsequent opens.
/// Never presents a window or touches the real clipboard.
@main
@MainActor
enum IdleMemoryPurgeAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      let visible = NSApp.windows.filter(\.isVisible).count
      try require(visible == 0, "Visible windows leaked: \(visible)")
      print("IdleMemoryPurgeAppProbe: view pool purge, callback preservation, and reopen passed (visibleWindows=0).")
      exit(0)
    } catch {
      print("IdleMemoryPurgeAppProbe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, timeout: TimeInterval = 3.0, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline { throw Failure(description: message) }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("idle-memory-purge-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    for i in 1...40 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("synthetic row \(i)"))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(i))))
    }
    for i in 1...12 {
      let png = Synthetic.image(width: 120, height: 120, format: .png, seed: UInt64(i))
      _ = try store.ingest(
        RecordingSnapshot(changeCount: 100 + i, [(PasteboardTypes.png, .bytes(png))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(100 + i))))
    }
    try await store.drainBackgroundWork()

    let bounds = NSRect(x: 0, y: 0, width: 440, height: 360)
    let leftWindow = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    let rightWindow = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)

    let grid = ImageGridController(store: store, thumbnailEvictionDelay: 0.08)
    grid.scrollView.frame = bounds
    leftWindow.contentView?.addSubview(grid.scrollView)
    var activated: [ItemID] = []
    grid.collectionView.onActivate = { id, _ in activated.append(id) }
    var menuRequested: [ItemID] = []
    grid.collectionView.onContextMenu = { id in menuRequested.append(id); return nil }
    var idleEvictions = 0

    let list = TextListController(store: store)
    list.scrollView.frame = bounds
    rightWindow.contentView?.addSubview(list.scrollView)
    var tableMenuRequested: [ItemID] = []
    list.table.onContextMenu = { id in tableMenuRequested.append(id); return nil }

    grid.onIdleEviction = {
      idleEvictions += 1
      list.purgeIdleViews()
      store.releaseIdleMemory()
    }

    var trackedTiles: [WeakBox<ImageGridItem>] = []
    var trackedRows: [WeakBox<HistoryCell>] = []

    autoreleasepool {
      list.reload()
      grid.reload()
      rightWindow.contentView?.layoutSubtreeIfNeeded()
      leftWindow.contentView?.layoutSubtreeIfNeeded()
      grid.panelDidAppear()
    }

    try await eventually("Thumbnails did not decode on first open") {
      let tiles = grid.collectionView.visibleItems().compactMap { $0 as? ImageGridItem }
      return !tiles.isEmpty && tiles.allSatisfy(\.hasThumbnail)
    }

    autoreleasepool {
      for item in grid.collectionView.visibleItems() {
        if let tile = item as? ImageGridItem { trackedTiles.append(WeakBox(tile)) }
      }
      let rows = list.table.rows(in: list.scrollView.contentView.documentVisibleRect)
      for r in rows.location..<NSMaxRange(rows) {
        if let cell = list.table.view(atColumn: 0, row: r, makeIfNecessary: false) as? HistoryCell {
          trackedRows.append(WeakBox(cell))
        }
      }
    }
    try require(!trackedTiles.isEmpty && !trackedRows.isEmpty, "Expected tracked tiles and rows")

    let oldCollection = ObjectIdentifier(grid.collectionView)
    let oldTable = ObjectIdentifier(list.table)

    autoreleasepool {
      list.releaseWindow()
      grid.panelDidClose()
    }

    try await eventually("Idle eviction did not fire and purge recycled views", timeout: 2.0) {
      idleEvictions == 1 &&
      trackedTiles.allSatisfy { $0.value == nil } &&
      trackedRows.allSatisfy { $0.value == nil }
    }
    try require(ObjectIdentifier(grid.collectionView) != oldCollection, "Collection view was not replaced on idle purge")
    try require(ObjectIdentifier(list.table) != oldTable, "Table view was not replaced on idle purge")

    // Reopen after purge and confirm rendering + preserved callbacks work cleanly.
    autoreleasepool {
      list.reload()
      grid.reload()
      rightWindow.contentView?.layoutSubtreeIfNeeded()
      leftWindow.contentView?.layoutSubtreeIfNeeded()
      grid.panelDidAppear()
    }
    // The rebuilt table's column must span the list, or titles are cut to a few letters.
    let column = list.table.tableColumns[0].width, width = list.scrollView.contentSize.width
    try require(column > width - 4 && column <= width, "After the idle purge rows are \(column) pt wide in a \(width) pt list")
    try await eventually("Thumbnails did not decode on reopen after idle purge") {
      let tiles = grid.collectionView.visibleItems().compactMap { $0 as? ImageGridItem }
      return !tiles.isEmpty && tiles.allSatisfy(\.hasThumbnail)
    }
    guard let firstImageID = (grid.collectionView.visibleItems().compactMap { $0 as? ImageGridItem }.first?.itemID),
          let firstTextID = list.selectedItemID else {
      throw Failure(description: "Missing items after reopen")
    }
    grid.collectionView.onActivate?(firstImageID, [])
    _ = grid.collectionView.onContextMenu?(firstImageID)
    _ = list.table.onContextMenu?(firstTextID)
    try require(activated == [firstImageID], "Collection onActivate callback lost across idle purge")
    try require(menuRequested == [firstImageID], "Collection onContextMenu callback lost across idle purge")
    try require(tableMenuRequested == [firstTextID], "Table onContextMenu callback lost across idle purge")

    list.releaseWindow()
    grid.panelDidClose()
  }
}
