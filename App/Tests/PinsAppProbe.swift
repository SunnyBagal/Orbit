import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport

@main
@MainActor
enum PinsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try verifyProjectionAndSlots()
      try verifySparseViewport()
      try verifyKeys()
      try verifyContextMenu()
      print("Pins app: section order, bounded paging, quick slots, search-pill chords, and context menus passed.")
    } catch {
      print("Pins probe failed: \(error)")
      exit(1)
    }
  }

  static func verifySparseViewport() throws {
    let directory = try makeTemporaryStoreDirectory("pins-sparse-probe")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let count = PanelDisplayWindow.capacity + 8
    var newest: ItemID?
    var oldest: ItemID?
    for index in 1...count {
      let snapshot = RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("Fixture \(index)"))])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(
        now: Date(timeIntervalSince1970: Double(index))
      )) else { throw Failure(description: "A paging fixture was not stored") }
      if index == 1 { oldest = id }
      else if index == count { newest = id }
      else { try store.pin(id) }
    }
    let projection = try PinHistoryProjection(store: store, panel: .text)
    let history = HistoryPanelRows(store: store, panel: .text)
    _ = try history.reload(using: projection)
    let visible = projection.firstHistoryRow..<history.count
    try require(history.refreshVisible(visible), "The viewport did not load across the hidden raw span")
    try require(history.row(at: visible.lowerBound)?.id == newest &&
                history.row(at: visible.lowerBound + 1)?.id == oldest,
                "A distant unpinned row did not appear in the bounded visible window")
    try require(!history.refreshVisible(visible), "An unchanged viewport reloaded reads it already covered")
  }

  static func verifyProjectionAndSlots() throws {
    let directory = try makeTemporaryStoreDirectory("pins-app-probe")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    func keep(_ index: Int, entries: [(String, Provider)]) throws -> ItemID {
      let snapshot = RecordingSnapshot(changeCount: index, entries)
      if case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(
        now: Date(timeIntervalSince1970: Double(index))
      )) { return id }
      throw Failure(description: "Synthetic input did not reach the store")
    }
    let oldest = try keep(1, entries: [(PasteboardTypes.plainText, .text("old"))])
    let oldestPin = try keep(2, entries: [(PasteboardTypes.plainText, .text("old pin"))])
    let middle = try keep(3, entries: [(PasteboardTypes.plainText, .text("middle"))])
    let newestPin = try keep(4, entries: [(PasteboardTypes.plainText, .text("new pin"))])
    let image = try keep(5, entries: [(PasteboardTypes.png,
      .bytes(Synthetic.image(width: 32, height: 22, format: .png, seed: 8)))])
    try store.pin(oldestPin)
    try store.pin(newestPin)

    let layout = try PinHistoryProjection(store: store, panel: .text)
    try require(layout.pins.map(\.id) == [oldestPin, newestPin], "Pins lost their explicit order")
    try require(layout.visibleCount(rawCount: 4) == 6, "The pin sections duplicated rows")
    try require(layout.pinnedItem(at: 1)?.id == oldestPin && layout.pinnedItem(at: 2)?.id == newestPin,
                "The pinned section did not resolve its items")
    let raw = (0..<6).compactMap { layout.rawIndex(for: $0) }
    let recent = try raw.compactMap { try store.panelDisplayID(.text, at: $0) }
    try require(recent == [middle, oldest], "The recency section included a pin or skipped a copy")
    try require(layout.displayIndex(forRaw: 1) == 4 && layout.displayIndex(forRaw: 3) == 5 &&
                layout.displayIndex(forRaw: 0) == nil && layout.displayIndex(forRaw: 2) == nil,
                "Raw and displayed indexes do not round-trip for unpinned items")
    let slots = try QuickSlots(store: store)
    try require(slots.item(at: 1) == image && slots.item(at: 2) == middle && slots.item(at: 3) == oldest,
                "The shortcut order did not follow recency across panels")
    try require(slots.badge(for: oldestPin) == nil && slots.badge(for: image) == "⌘1" && slots.item(at: 4) == nil,
                "The badge and shortcut mappings disagreed")
    try require(try store.initialSelection()?.id == image, "The initial selection was not the newest unpinned copy")
    let history = HistoryPanelRows(store: store, panel: .text)
    let first = try history.reload(using: layout)
    try require(first.selectedID == middle && first.selectedRow == 4 && first.firstVisibleRow == 0,
                "The first selection did not skip the pins or the beginning of the panel jumped")
    let list = TextListController(store: store)
    list.scrollView.frame = NSRect(x: 0, y: 0, width: 440, height: 360)
    list.reload(pins: layout, slots: slots)
    let recordedPin = list.table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? HistoryCell
    let recordedSlot = list.table.view(atColumn: 0, row: 4, makeIfNecessary: true) as? HistoryCell
    try require(list.table.numberOfRows == 6 && list.selectedItemID == middle &&
                recordedPin?.itemID == oldestPin && recordedPin?.badge.isHidden == true &&
                recordedSlot?.itemID == middle && recordedSlot?.badge.isHidden == false,
                "The rendered text panel disagreed with its row and shortcut mappings")
    try store.movePin(newestPin, by: -1)
    let reordered = try PinHistoryProjection(store: store, panel: .text)
    try require(reordered.pins.map(\.id) == [newestPin, oldestPin],
                "The visible pin order did not follow a reorder")
    let kept = try history.reload(using: reordered, firstVisible: 2, atTop: false,
                                 preserving: newestPin, selectedRowHint: 2)
    try require(kept.selectedID == newestPin && kept.selectedRow == 1 && kept.firstVisibleRow == 1,
                "Reordering a pin lost its selection or viewport anchor")
    try store.pin(middle)
    try store.pin(oldest)
    let allPinnedProjection = try PinHistoryProjection(store: store, panel: .text)
    let allPinned = try history.reload(using: allPinnedProjection)
    try require(allPinned.selectedID == nil && history.headings == [0],
                "An all-pinned panel selected a pin automatically or drew an empty history section")
    list.reload(pins: allPinnedProjection, slots: try QuickSlots(store: store))
    try require(list.table.selectedRow == -1 && list.selectedItemID == nil,
                "The table retained a visual selection from history")

    let hits = try store.search("", in: .text)
    let page = SearchResultPage(pins: hits.pins.map(SearchMatch.init))
    list.showSearch(page, keeping: oldestPin)
    try require(list.selectedItemID == oldestPin, "Updating pin matches lost the user's chosen pin")
  }

  static func verifyKeys() throws {
    let key = PinShortcuts.action
    try require(key(kVK_ANSI_1, "1", .command) == .slot(1) && key(kVK_ANSI_Keypad9, "9", .command) == .slot(9),
                "A numbered shortcut did not resolve its slot")
    try require(key(kVK_ANSI_P, "p", .command) == .toggle && key(kVK_Delete, nil, .command) == .delete,
                "Pin or delete did not resolve")
    try require(key(kVK_UpArrow, nil, [.command, .option]) == .move(-1) &&
                key(kVK_DownArrow, nil, [.command, .option]) == .move(1), "Reordering did not preserve direction")
    try require(key(kVK_ANSI_P, "p", []) == nil && key(kVK_ANSI_1, "1", [.command, .shift]) == nil,
                "Text input or a different chord was consumed")

    let routed: [(Int, String, NSEvent.ModifierFlags, PinShortcuts.Action)] = [
      (kVK_ANSI_1, "1", .command, .slot(1)), (kVK_ANSI_P, "p", .command, .toggle),
      (kVK_Delete, "", .command, .delete), (kVK_UpArrow, "", [.command, .option], .move(-1)),
    ]
    for (key, chars, flags, expected) in routed {
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: 0, windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars,
        isARepeat: false, keyCode: UInt16(key)),
        case .pins(let action) = SearchPillPanel.action(for: event, query: "typed"), action == expected else {
        throw Failure(description: "A pin action did not route through the search pill")
      }
    }
  }

  static func verifyContextMenu() throws {
    let controller = HistoryContextMenu()
    let id = ItemID("synthetic-menu-pin")
    let menu = controller.menu(for: id, pinned: true)
    try require(menu.items.map(\.title) == ["Paste", "Paste as Plain Text", "Unpin", "Preview", "Delete"],
                "The pinned context menu offered the wrong actions")
    var states: [Bool] = []
    var choice: (ItemID, HistoryContextMenu.Action)?
    controller.onTracking = { states.append($0) }
    controller.onAction = { choice = ($0, $1) }
    defer { controller.onAction = nil; controller.onTracking = nil }
    controller.menuWillOpen(menu)
    let item = menu.items[2]
    guard let action = item.action, NSApp.sendAction(action, to: item.target, from: item) else {
      throw Failure(description: "The context menu could not dispatch its action")
    }
    controller.menuDidClose(menu)
    try require(choice?.0 == id && choice?.1 == .togglePin && states == [true, false],
                "The menu action lost its clicked item or tracking state")
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }
}
