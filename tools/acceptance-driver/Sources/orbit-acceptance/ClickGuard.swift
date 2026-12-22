import AcceptanceChecks
import DriverCore
import CoreGraphics

/// Every event that opens the panels or acts on a clip goes through `act(_:send:)`, which asks
/// `ClipGuard` right before sending. A click also needs an aim: `point(for:in:)` finds the item's
/// place from the store, and `confirm` puts the pointer there and reads what is really under it.
extension Session: ClipDesk {
  struct Aim {
    let point: CGPoint
    let place: ClipGuard.Place
  }

  // MARK: The gate

  /// Sends one event, or throws having sent nothing. Another copy ends the whole run.
  func act(_ event: ClipGuard.Event, looks: Int = 20, send: () throws -> Void) throws {
    if event != .noClip { try requireModelledRows() }
    do { try ClipGuard.act(event, on: self, looks: looks, send: send) }
    catch let refusal as ClipGuard.Refusal { throw refused(refusal) }
  }

  func refused(_ refusal: ClipGuard.Refusal) -> DriverError {
    if refusal == .outsideCopy { outsideCopy = true }
    return DriverError(refusal.reason)
  }

  /// After a check: notes a copy that happened since its last event. A store that can't be read counts as one.
  func lookForOutsideCopy() {
    do { try ClipGuard.act(.noClip, on: self) {} }
    catch ClipGuard.Refusal.interrupted {}
    catch { outsideCopy = true }
  }

  var stopRequested: Bool { orbit_acceptance.stopRequested }
  func settle() { runLoopPause(0.02) }

  func shown() -> ClipGuard.Shown {
    guard let frames = panelFrames() else { return .init(selection: .unknown, textRows: nil) }
    let pid = orbit.processIdentifier
    let tiles = OrbitAX.tiles(pid, panel: frames.images)
    let tile: ClipGuard.TileSelection = if let index = tiles.firstIndex(where: { $0.selected == true }) { .tile(index) }
      else if tiles.contains(where: { $0.selected == nil }) { .unreadable } else { .none }
    let rows = OrbitAX.textRowCount(pid, panel: frames.text)
    let keys = labels.map { (TokenFactory.searchKey(runTag: tokens.runTag, label: $0.value), $0.key) }
    return .init(selection: ClipGuard.selection(
      typed: typed, queryLength: OrbitAX.searchField(pid, panel: frames.text)?.characters, rows: rows, tiles: tiles.count,
      ours: Dictionary(keys, uniquingKeysWith: { _, last in last }), row: OrbitAX.selectedTextRow(pid, panel: frames.text),
      tile: tile), textRows: rows)
  }

  /// `captured` is read last, so nothing captured before that read is missed.
  func storeView() throws -> ClipGuard.StoreView {
    let (text, images) = (Panel.text.rawValue, Panel.images.rawValue)
    return ClipGuard.StoreView(
      text: .init(pins: try store.pinnedIDs(panel: text), unpinned: try store.unpinnedIDs(panel: text)),
      images: .init(pins: try store.pinnedIDs(panel: images), unpinned: try store.unpinnedIDs(panel: images)),
      slots: try quickSlotIDs(), textItems: try store.itemCount(panel: text),
      captured: try store.capturedIDs(after: newestAtStart))
  }

  func adoptOwnCaptures() throws -> Bool {
    let captured = Set(try store.capturedIDs(after: newestAtStart))
    let marked = try store.markedItems("\(TokenFactory.prefix) \(tokens.runTag)-")
    guard ClipGuard.allOurs(captured: captured, images: createdImages.intersection(captured), marked: marked),
          Set(try store.capturedIDs(after: newestAtStart)) == captured else { return false }
    created.formUnion(captured)
    return true
  }

  func pasteboardIsOurs() -> Bool {
    let change = board.changeCount
    if change == ownChange { return true }
    guard let id = currentMarkerID(), created.contains(id), board.changeCount == change else { return false }
    ownChange = change
    return true
  }

  // MARK: Aiming a click

  /// Frame of display row `row`: the row's own, or the panels' layout when Accessibility gives none.
  func textRowFrame(_ row: Int, in frames: PanelFrames) -> CGRect {
    OrbitAX.textRowFrame(orbit.processIdentifier, panel: frames.text, row: row)
      ?? ClassicRows.frame(row: row, panel: frames.text)
  }

  func slot(of item: SyntheticItem) throws -> Int? {
    try store.quickSlots().firstIndex { $0.id == item.id }.map { $0 + 1 }
  }

  /// Puts the pointer on the aim, then throws unless the row or tile under it looks like the item.
  /// Looks again for a second or so, since rows can still be filling just after the panels open.
  /// The look alone can't tell a newer clip that took the item's place: `act(.click)` comes next.
  func confirm(_ aim: Aim, flags: CGEventFlags = []) throws {
    if stopRequested { throw refused(.interrupted) }
    try Input.aim(at: aim.point, flags: flags)
    try ClickTarget.confirm(settle: settle) { refusal(aim) }
  }

  private func refusal(_ aim: Aim) -> String? {
    if stopRequested { return ClipGuard.Refusal.interrupted.reason }
    guard let frames = panelFrames() else { return "did not click: the panels were not open" }
    let pid = orbit.processIdentifier
    let seen = aim.place.isTile ? OrbitAX.seenTile(at: aim.point, pid, panels: frames)
      : OrbitAX.seenRow(at: aim.point, pid, panels: frames)
    let list = aim.place.isTile ? ClassicPanel.imageList(in: frames.images) : ClassicPanel.textList(in: frames.text)
    return ClickTarget.refusal(at: aim.point, index: aim.place.index, slot: aim.place.slot, list: list, seen: seen)
  }
}
