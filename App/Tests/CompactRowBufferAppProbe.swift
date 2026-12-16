import AppKit
import ClipCore
import ClipCoreTestSupport
import Foundation

/// Standalone AppKit probe verifying T101 (option e): compact row buffer behavior in
/// `TextListController` and `ImageGridController` (rows, order, pins, selection, keyboard nav,
/// VoiceOver labels, delete/scroll keep, lazy `PinSlotBadge`, and tinted `CALayer` placeholder).
@main
@MainActor
enum CompactRowBufferAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ cond: Bool, _ msg: String) throws {
    if !cond { throw Failure(description: msg) }
  }

  static func main() {
    do {
      let app = NSApplication.shared
      app.setActivationPolicy(.prohibited)

      let dir = try makeTemporaryStoreDirectory()
      defer { try? FileManager.default.removeItem(at: dir) }
      let store = try ClipStore(directory: dir)

      // Seed 60 text items (with 2 pins) and 12 image items (with 1 pin), with newest items split
      // across both panels so both text rows and image tiles have quick-slot badges (⌘1..⌘9)
      // as well as older unbadged rows/tiles.
      var textIDs: [ItemID] = []
      let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
      for i in 1...55 {
        let snap = RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("row-\(String(format: "%02d", i))"))])
        guard case .stored(let id) = try store.ingest(
          snap, context: CaptureContext(frontmostAppBundleID: nil, now: baseTime.addingTimeInterval(Double(i)))
        ) else { throw Failure(description: "text seed failed") }
        textIDs.append(id)
      }
      var imageIDs: [ItemID] = []
      for i in 1...12 {
        let png = Synthetic.image(width: 32, height: 32, format: .png, seed: UInt64(i))
        let snap = RecordingSnapshot(changeCount: 100 + i, [(PasteboardTypes.png, .bytes(png))])
        guard case .stored(let id) = try store.ingest(
          snap, context: CaptureContext(frontmostAppBundleID: nil, now: baseTime.addingTimeInterval(Double(100 + i)))
        ) else { throw Failure(description: "image seed failed") }
        imageIDs.append(id)
      }
      // 5 newest text items (timestamps 201..205) so text panel gets quick-slot badges ⌘1..⌘5,
      // while the 4 newest images (timestamps 109..112) get quick-slot badges ⌘6..⌘9.
      for i in 56...60 {
        let snap = RecordingSnapshot(changeCount: 200 + i, [(PasteboardTypes.plainText, .text("row-\(String(format: "%02d", i))"))])
        guard case .stored(let id) = try store.ingest(
          snap, context: CaptureContext(frontmostAppBundleID: nil, now: baseTime.addingTimeInterval(Double(200 + i)))
        ) else { throw Failure(description: "newest text seed failed") }
        textIDs.append(id)
      }
      try store.pin(textIDs[5])
      try store.pin(textIDs[10])
      try store.pin(imageIDs[0])

      let pinsSnapshot = try PinsPanelSnapshot(store: store, previous: nil)
      let slots = pinsSnapshot.slots

      // 1. Text panel: rows, order, pins, lazy PinSlotBadge, shared shadow, keyboard nav, delete+scroll keep.
      let textList = TextListController(store: store)
      textList.scrollView.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
      textList.reload(pins: pinsSnapshot.text, slots: slots)
      textList.table.layoutSubtreeIfNeeded()

      // Expect 2 headings ("Pins", "History") + 2 pins + 58 unpinned = 62 display rows.
      try require(textList.table.numberOfRows == 62, "unexpected text row count \(textList.table.numberOfRows)")

      // Row 4 is the newest history item (⌘1 quick slot) -> allocates badge; row 20 has no badge -> does NOT allocate.
      let badgedCell = textList.tableView(textList.table, viewFor: nil, row: 4) as? HistoryCell
      try require(badgedCell != nil && badgedCell?.itemID.flatMap(slots.badge(for:)) != nil, "expected quick-slot badge on newest text row")
      try require(badgedCell?.hasAllocatedBadge == true, "quick-slot row should allocate PinSlotBadge")
      try require(badgedCell?.textField?.shadow?.shadowBlurRadius == 2, "shared shadow blur radius must be 2")

      let unbadgedCell = textList.tableView(textList.table, viewFor: nil, row: 20) as? HistoryCell
      try require(unbadgedCell != nil && unbadgedCell?.itemID.flatMap(slots.badge(for:)) == nil, "expected no quick-slot badge on older row")
      try require(unbadgedCell?.hasAllocatedBadge == false, "unbadged row must NOT allocate PinSlotBadge")
      try require(unbadgedCell?.textField?.stringValue.hasPrefix("row-") == true, "row title mismatch")

      // Keyboard navigation skips headings and updates selectedItemID.
      let initialSelected = textList.selectedItemID
      textList.moveSelection(by: 1)
      let movedSelected = textList.selectedItemID
      try require(movedSelected != nil && movedSelected != initialSelected, "keyboard nav did not move selection")

      // Scroll down, delete an item, and verify keepingScroll preserves non-zero scroll Y (PR 281).
      let clip = textList.scrollView.contentView
      clip.scroll(to: NSPoint(x: 0, y: 320))
      textList.scrollView.reflectScrolledClipView(clip)
      let scrollBeforeDelete = clip.bounds.origin.y
      try require(scrollBeforeDelete > 0, "expected scrolled viewport before delete")
      let victim = textIDs[30]
      try store.delete(victim)
      textList.releaseWindow(keepingScroll: true)
      let afterPins = try PinsPanelSnapshot(store: store, previous: pinsSnapshot)
      textList.reload(pins: afterPins.text, slots: afterPins.slots)
      try require(textList.table.numberOfRows == 61, "deleted text row still counted")
      try require(clip.bounds.origin.y > 0, "delete with keepingScroll lost scroll offset")

      // 2. Image grid: order, pins, VoiceOver label, lazy PinSlotBadge, tinted CALayer placeholder.
      let imageGrid = ImageGridController(store: store)
      imageGrid.scrollView.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
      imageGrid.reload(pins: afterPins.images, slots: afterPins.slots)
      imageGrid.collectionView.layoutSubtreeIfNeeded()

      // Item 3 is the newest unpinned image (after "Pins" heading, 1 pin, "History" heading) -> has ⌘6 badge.
      let badgedTile = imageGrid.collectionView.item(at: IndexPath(item: 3, section: 0)) as? ImageGridItem
      try require(badgedTile != nil && badgedTile?.itemID.flatMap(afterPins.slots.badge(for:)) != nil, "expected quick-slot badge on newest image tile")
      try require(badgedTile?.hasAllocatedBadge == true, "quick-slot image tile should allocate PinSlotBadge")
      try require(badgedTile?.isShowingPlaceholder == true && badgedTile?.hasThumbnail == false, "expected placeholder before decode")
      try require((badgedTile?.view.accessibilityLabel()?.isEmpty == false), "VoiceOver accessibility label missing on tile")

      // Item 1 (pinned oldest image) has no quick-slot badge -> must NOT allocate PinSlotBadge.
      let unbadgedTile = imageGrid.collectionView.item(at: IndexPath(item: 1, section: 0)) as? ImageGridItem
      try require(unbadgedTile != nil && unbadgedTile?.itemID.flatMap(afterPins.slots.badge(for:)) == nil, "expected no quick-slot badge on oldest image tile")
      try require(unbadgedTile?.hasAllocatedBadge == false, "unbadged image tile must NOT allocate PinSlotBadge")
      unbadgedTile?.showThumbnail(NSImage(size: NSSize(width: 16, height: 16)))
      try require(unbadgedTile?.isShowingPlaceholder == false && unbadgedTile?.hasThumbnail == true, "placeholder did not hide on thumbnail")
      unbadgedTile?.prepareForReuse()
      try require(unbadgedTile?.isShowingPlaceholder == true && unbadgedTile?.hasThumbnail == false, "placeholder did not restore on reuse")

      print("PASS CompactRowBufferAppProbe rows=\(textList.table.numberOfRows) scrollKept=\(Int(clip.bounds.origin.y))")
    } catch {
      fputs("FAIL CompactRowBufferAppProbe: \(error)\n", stderr)
      exit(1)
    }
  }
}
