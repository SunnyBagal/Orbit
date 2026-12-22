import AcceptanceChecks
import AppKit
import Carbon.HIToolbox
import DriverCore

/// The driver as slice 1's harness (A001, A003–A008), against the test copy.
extension Session: Slice1Harness {
  var counts: TrialCounts { options.counts }
  var interrupted: Bool { stopRequested || outsideCopy }
  func pause(_ seconds: Double) { runLoopPause(seconds) }

  func prepare(_ target: TargetApp) throws {
    _ = try targets.window(target)
    if target == .textEdit { try primeClipboard() }
  }
  func close(_ target: TargetApp) throws { try targets.close(target) }

  func pin(_ item: SyntheticItem) throws { try pinNewest(item) }
  func pinCount(_ panel: Panel) throws -> Int { try store.pinCount(panel: panel.rawValue) }
  func quickSlotIDs() throws -> [String] { try store.quickSlotIDs() }

  func openPanels() throws { _ = try showPanels() }
  func selectedTextRows() -> Int? {
    panelFrames().flatMap { OrbitAX.selectedTextRows(orbit.processIdentifier, panel: $0.text) }
  }

  /// Where each quick slot's item is drawn, from the store's order and the frames Accessibility
  /// gives those rows and tiles (the panels' layout where it gives none), and the badges
  /// Accessibility reports. The frames never come from the badges, so a badge on the wrong row shows.
  func badgeLayout() throws -> BadgeLayout {
    let frames = try showPanels()
    defer { try? closePanels() }
    let pid = orbit.processIdentifier
    let textPins = try store.pinCount(panel: Panel.text.rawValue)
    let imagePins = try store.pinCount(panel: Panel.images.rawValue)
    let tiles = OrbitAX.tileFrames(pid, panel: frames.images)
    var expected: [Int: CGRect] = [:]
    for (index, slot) in try store.quickSlots().enumerated() {
      guard let item = try store.item(slot.id) else { continue }
      let rank = try store.unpinnedRank(item)
      if slot.panel == Panel.images.rawValue {
        expected[index + 1] = tiles.indices.contains(imagePins + rank) ? tiles[imagePins + rank]
          : ClassicTiles.frame(index: ImageTiles.firstHistoryTile(pinCount: imagePins) + rank, panel: frames.images,
                               pinCount: imagePins)
      } else {
        expected[index + 1] = textRowFrame(TextRows.firstHistoryRow(pinCount: textPins) + rank, in: frames)
      }
    }
    // Accessibility rounds to whole points.
    let visible = [ClassicPanel.textList(in: frames.text), ClassicPanel.imageList(in: frames.images)]
      .map { $0.insetBy(dx: -1, dy: -1) }
    let badges = OrbitAX.badges(pid, panels: frames).map { BadgeLayout.Badge(slot: $0.slot, center: $0.center) }
    return BadgeLayout(expected: expected, visible: visible, badges: badges)
  }

  /// Where to click for `spot`, after checking that its item is the newest unpinned one in its panel.
  func point(for spot: Trigger.Spot, in frames: PanelFrames) throws -> Aim {
    try requireModelledRows()  // over Orbit's pin limit, the first history row isn't where the store puts it
    switch spot {
    case .newestRow(let item):
      guard let stored = try store.item(item.id), stored.panel == Panel.text.rawValue,
            try store.unpinnedRank(stored) == 0 else {
        throw DriverError("the clicked item is not the newest unpinned text item")
      }
      let row = TextRows.firstHistoryRow(pinCount: try store.pinCount(panel: Panel.text.rawValue))
      return Aim(point: textRowFrame(row, in: frames).center,
                 place: .init(id: item.id, index: row, slot: try slot(of: item), isTile: false))
    case .newestTile(let item):
      guard let stored = try store.item(item.id), stored.panel == Panel.images.rawValue,
            try store.unpinnedRank(stored) == 0 else {
        throw DriverError("the clicked image is not the newest unpinned image")
      }
      let pins = try store.pinCount(panel: Panel.images.rawValue)
      let tiles = OrbitAX.tileFrames(orbit.processIdentifier, panel: frames.images)
      let frame = tiles.indices.contains(pins) ? tiles[pins]
        : ClassicTiles.frame(index: ImageTiles.firstHistoryTile(pinCount: pins), panel: frames.images, pinCount: pins)
      return Aim(point: frame.center, place: .init(id: item.id, index: pins, slot: try slot(of: item), isTile: true))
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
    var copied = 0
    switch source {
    case .pasteboard:
      copiedAt = try writeToken(token)
      copied = ownChange
    case .textEdit:
      try outbox.proveClosed()
      let window = try targets.windows[.textEdit] ?? targets.window(.textEdit)
      try targets.setTextEditText(token, in: window)
      runLoopPause(0.3)
      let before = board.changeCount
      // ⌘A and ⌘C take whatever window TextEdit has in front, so it must be the scratch one.
      try act(.noClip) {
        guard targets.isFront(window) else { throw DriverError("the scratch window was not frontmost, so nothing was copied") }
        try Input.key(kVK_ANSI_A, flags: .maskCommand, to: window.pid)
        try Input.key(kVK_ANSI_C, flags: .maskCommand, to: window.pid)
      }
      guard wait(1.5, every: 0.002, until: { copied = board.changeCount; return copied != before }) else { return nil }
      copiedAt = Date().timeIntervalSince1970
    }
    // Orbit may have polled within the last ms before the driver saw the change.
    guard let (_, seenAt) = try? waitForCapture(size: token.utf8.count, after: copiedAt - 0.05) else {
      return nil
    }
    ownChange = copied  // TextEdit made this copy; the store has just shown it is the run's. A later one is not.
    return (seenAt - copiedAt) * 1000
  }
}
