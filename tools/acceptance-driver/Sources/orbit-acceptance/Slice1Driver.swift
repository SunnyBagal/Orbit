import AcceptanceChecks
import AppKit
import Carbon.HIToolbox
import DriverCore

/// The driver as slice 1's harness (A001, A003–A008), against the installed app.
extension Session: Slice1Harness {
  var counts: TrialCounts { options.counts }
  var interrupted: Bool { stopRequested }
  func pause(_ seconds: Double) { runLoopPause(seconds) }

  func prepare(_ target: TargetApp) throws { _ = try targets.window(target) }
  func close(_ target: TargetApp) throws { try targets.close(target) }

  func pin(_ item: SyntheticItem) throws { try pinNewest(item) }
  func pinCount(_ panel: Panel) throws -> Int { try store.pinCount(panel: panel.rawValue) }
  func quickSlotIDs() throws -> [String] { try store.quickSlots().map(\.id) }

  func openPanels() throws { _ = try showPanels() }
  func selectedTextRows() -> Int? { OrbitAX.selectedTextRows(orbit.processIdentifier) }

  /// Where each quick slot's item is drawn, from the store's order and the panels' layout,
  /// and the badges Accessibility reports.
  func badgeLayout() throws -> BadgeLayout {
    let frames = try showPanels()
    defer { try? closePanels() }
    let textPins = try store.pinCount(panel: Panel.text.rawValue)
    let imagePins = try store.pinCount(panel: Panel.images.rawValue)
    var expected: [Int: CGRect] = [:]
    for (index, slot) in try store.quickSlots().enumerated() {
      guard let item = try store.item(slot.id) else { continue }
      let rank = try store.unpinnedRank(item)
      expected[index + 1] = slot.panel == Panel.images.rawValue
        ? ImageTiles.frame(index: ImageTiles.firstHistoryTile(pinCount: imagePins) + rank, panel: frames.images,
                           pinCount: imagePins)
        : TextRows.frame(row: TextRows.firstHistoryRow(pinCount: textPins) + rank, panel: frames.text)
    }
    let visible = [frames.text.insetBy(dx: 0, dy: TextRows.insetY), frames.images]
    let badges = OrbitAX.badges(orbit.processIdentifier).map { BadgeLayout.Badge(slot: $0.slot, center: $0.center) }
    return BadgeLayout(expected: expected, visible: visible, badges: badges)
  }

  /// The screen point of a click spot: the first history row or tile, after checking that
  /// the item really is the newest unpinned one in its panel.
  func point(for spot: Trigger.Spot, in frames: PanelFrames) throws -> CGPoint {
    try requireModelledRows()  // over Orbit's pin limit, the first history row isn't where the model puts it
    switch spot {
    case .newestRow(let item):
      guard let stored = try store.item(item.id), stored.panel == Panel.text.rawValue,
            try store.unpinnedRank(stored) == 0 else {
        throw DriverError("the clicked item is not the newest unpinned text item")
      }
      let row = TextRows.firstHistoryRow(pinCount: try store.pinCount(panel: Panel.text.rawValue))
      return TextRows.frame(row: row, panel: frames.text).center
    case .newestTile(let item):
      guard let stored = try store.item(item.id), stored.panel == Panel.images.rawValue,
            try store.unpinnedRank(stored) == 0 else {
        throw DriverError("the clicked image is not the newest unpinned image")
      }
      let pins = try store.pinCount(panel: Panel.images.rawValue)
      return ImageTiles.frame(index: ImageTiles.firstHistoryTile(pinCount: pins), panel: frames.images,
                              pinCount: pins).center
    }
  }

  func nudgePointer() -> Double {
    Input.movePointer(to: Input.pointer)
    runLoopPause(0.05)
    return Input.idleSeconds
  }

  /// One synthetic copy, timed from the pasteboard change to the item being in Orbit's store.
  /// The store is the clock: opening the panels would itself force a capture.
  func timeCapture(_ label: String, from source: CopySource) throws -> Double? {
    let token = tokens.make(label)
    let copiedAt: Double
    switch source {
    case .pasteboard:
      copiedAt = try writeToken(token)
    case .textEdit:
      let window = try targets.windows[.textEdit] ?? targets.window(.textEdit)
      try targets.setTextEditText(token, in: window)
      runLoopPause(0.3)
      let before = board.changeCount
      try Input.key(kVK_ANSI_A, flags: .maskCommand, to: window.pid)
      try Input.key(kVK_ANSI_C, flags: .maskCommand, to: window.pid)
      guard wait(1.5, every: 0.002, until: { board.changeCount != before }) else { return nil }
      copiedAt = Date().timeIntervalSince1970
    }
    // Orbit may have polled within the last ms before the driver saw the change.
    guard let (item, seenAt) = try? waitForCapture(size: token.utf8.count, image: false, after: copiedAt - 0.05) else {
      return nil
    }
    created.insert(item.id)
    return (seenAt - copiedAt) * 1000
  }
}
