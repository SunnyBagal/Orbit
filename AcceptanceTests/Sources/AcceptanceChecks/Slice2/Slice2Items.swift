import Foundation

/// Slice 2: item actions and the Accessibility-denied path (A018–A020). Only the harness's own
/// items are pinned, reordered or deleted; each destructive key is pressed only after the
/// selection is confirmed to be on one of them.
extension Slice2 {
  /// Display row of the first history item in the text list (a "Pins" heading, the pins and
  /// a "History" heading come first when there are pins).
  static func firstHistoryRow(pinCount: Int) -> Int { pinCount == 0 ? 0 : pinCount + 2 }

  // MARK: - A018 (Q11 addition 2): the context menu on rows and tiles.

  @MainActor
  static func a018(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    var pinned: SyntheticItem?
    do {
      let row = try h.copyText("s2menurow")
      let tile = try h.copyImage()
      try h.openPanels()
      let expected = MenuEntry.expected(pinned: false)
      let rowEntries = try h.contextMenu(on: .newestRow(row), choose: nil)
      tally.record(rowEntries == expected ? [] : ["the row menu has \(rowEntries.count) entries, not the seven expected"])
      let tileEntries = try h.contextMenu(on: .newestTile(tile), choose: nil)
      tally.record(tileEntries == expected ? [] : ["the tile menu has \(tileEntries.count) entries, not the seven expected"])

      _ = try h.contextMenu(on: .newestTile(tile), choose: .preview)
      tally.record(waitUntil(h, 1.0, { h.previewOpen() }) != nil ? [] : ["Preview in the menu did not open the preview"])
      if h.previewOpen() {
        try h.sendKey(.escape, [])  // Esc closes the preview first
        waitUntil(h, 1.0) { !h.previewOpen() }
      }
      if !isOpen(h) { try h.openPanels() }

      _ = try h.contextMenu(on: .newestRow(row), choose: .pin)
      pinned = row
      tally.record(waitUntil(h, 1.5, { (try? h.pinnedIDs(.text).contains(row.id)) == true }) != nil
        ? [] : ["Pin in the menu did not pin the item"])
      try h.closePanels()

      let doomed = try h.copyText("s2menudelete")
      try h.openPanels()
      _ = try h.contextMenu(on: .newestRow(doomed), choose: .delete)
      tally.record(waitUntil(h, 1.5, { (try? h.itemExists(doomed.id)) == false }) != nil
        ? [] : ["Delete in the menu did not delete the item"])
    } catch {
      tally.record(["setup: " + HarnessError.reason(error)])
    }
    try? h.closePanels()
    if let pinned, (try? h.pinnedIDs(.text).contains(pinned.id)) == true, (try? h.unpin(pinned)) == nil {
      tally.record(["could not remove the driver's pin"])
    }
    return tally.result(id: "A018", planned: 5, required: 5, label: "menu entries and menu actions",
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A019 (Q8): ⌘⌫ deletes, ⌘P pins and unpins, ⌥⌘↑/↓ reorder pins.

  @MainActor
  static func a019(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    var driverPins: [SyntheticItem] = []

    // ⌘P pins the selected (new) item; ⌘P again unpins it.
    trials(2, &tally, h) { trial in
      let item = try h.copyText("s2keypin\(letter(trial))")
      guard try h.quickSlotIDs().first == item.id else { throw HarnessError("another copy happened during setup") }
      let before = try h.pinnedIDs(.text)
      try h.openPanels()
      defer { try? h.closePanels() }
      guard h.selectedTextRow() == firstHistoryRow(pinCount: before.count) else {
        throw HarnessError("the new item was not selected")
      }
      try h.sendKey(.p, .command)
      guard waitUntil(h, 1.5, { (try? h.pinnedIDs(.text)) == before + [item.id] }) != nil else {
        return ["⌘P did not pin the selected item"]
      }
      driverPins.append(item)
      // The new pin is the last one (display row = its index + 1) and stays selected.
      guard h.selectedTextRow() == before.count + 1 else { return ["the selection left the item ⌘P pinned"] }
      try h.sendKey(.p, .command)
      return waitUntil(h, 1.5, { (try? h.pinnedIDs(.text)) == before }) != nil ? [] : ["⌘P again did not unpin the item"]
    }

    // ⌥⌘↑ moves the driver's last pin above its other pin; ⌥⌘↓ moves it back.
    trials(1, &tally, h) { _ in
      let first = try h.copyText("s2reorderfirst")
      try h.pin(first)
      driverPins.append(first)
      let second = try h.copyText("s2reordersecond")
      try h.pin(second)
      driverPins.append(second)
      _ = try h.copyText("s2reorderanchor")  // the newest copy is text, so the text list starts active
      let order = try h.pinnedIDs(.text)
      guard order.suffix(2) == [first.id, second.id] else { throw HarnessError("the driver's pins are not the last two") }
      try h.openPanels()
      defer { try? h.closePanels() }
      guard h.selectedTextRow() == firstHistoryRow(pinCount: order.count) else {
        throw HarnessError("the newest copy was not selected")
      }
      try h.sendKey(.up, [])  // skips the "History" heading to the last pin
      guard h.selectedTextRow() == order.count else { return ["↑ from the first history row did not select the last pin"] }
      try h.sendKey(.up, [.option, .command])
      let moved = Array(order.dropLast(2)) + [second.id, first.id]
      guard waitUntil(h, 1.5, { (try? h.pinnedIDs(.text)) == moved }) != nil else { return ["⌥⌘↑ did not move the pin up"] }
      guard h.selectedTextRow() == order.count - 1 else { return ["the selection did not follow the moved pin"] }
      try h.sendKey(.down, [.option, .command])
      return waitUntil(h, 1.5, { (try? h.pinnedIDs(.text)) == order }) != nil ? [] : ["⌥⌘↓ did not move the pin down"]
    }

    // ⌘⌫ deletes the selected (new) item and nothing else.
    trials(2, &tally, h) { trial in
      let doomed = try h.copyText("s2keydelete\(letter(trial))")
      guard try h.quickSlotIDs().first == doomed.id else { throw HarnessError("another copy happened during setup") }
      let pins = try h.pinnedIDs(.text)
      let before = try h.unpinnedIDs(.text)
      try h.openPanels()
      defer { try? h.closePanels() }
      guard h.selectedTextRow() == firstHistoryRow(pinCount: pins.count) else {
        throw HarnessError("the new item was not selected")
      }
      try h.sendKey(.delete, .command)
      guard waitUntil(h, 1.5, { (try? h.itemExists(doomed.id)) == false }) != nil else {
        return ["⌘⌫ did not delete the selected item"]
      }
      let after = try h.unpinnedIDs(.text)
      return Array(after.prefix(5)) == Array(before.dropFirst().prefix(5)) ? [] : ["⌘⌫ removed another item too"]
    }

    try? h.closePanels()
    var leftPinned = 0
    for pin in driverPins where (try? h.pinnedIDs(.text).contains(pin.id)) == true {
      if (try? h.unpin(pin)) == nil { leftPinned += 1 }
    }
    if leftPinned > 0 { tally.record(["could not remove \(leftPinned) of the driver's pins"]) }
    return tally.result(id: "A019", planned: 5, required: 5, label: "⌘P, ⌥⌘↑/↓ and ⌘⌫ trials",
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A020 (review fix 2): without Accessibility, Return copies only, with a hint.

  /// Needs the owner: Orbit's Accessibility permission off for the run, and back on when the
  /// driver asks. Without `accessibilityDeniedRun` the ID is `skipped`. If Orbit still posts
  /// ⌘V, the permission was on, so the state wasn't reached and the ID is `skipped`.
  @MainActor
  static func a020(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    guard h.accessibilityDeniedRun else {
      return .skipped("A020", "needs a separate owner run: turn Orbit off in Privacy & Security → Accessibility, "
                        + "then run with --only A020 --accessibility-denied")
    }
    try h.prepare(.textEdit)
    var tally = Tally()
    var posted = false
    trials(3, &tally, h) { trial in
      let item = try h.copyText("s2denied\(letter(trial))")
      let observed = try h.returnWithoutAccessibility(item, into: .textEdit)
      if observed.orbitPasteKeyDowns > 0 { posted = true }
      return observed.failures
    }
    if posted {
      return .skipped("A020", "Orbit posted ⌘V, so its Accessibility permission was still on; turn it off and run again")
    }
    var notRun: [String] = []
    if tally.passed == 3, !h.interrupted {
      if h.waitForOwnerToGrantAccessibility() {
        do {
          let item = try h.copyText("s2granted")
          tally.run(1, stop: { h.interrupted }) { _ in
            try h.write(item, path: .normal, into: .textEdit) { .key(.returnKey, []) }
          }
        } catch {
          tally.record(["setup: " + HarnessError.reason(error)])
        }
        tally.record(h.orbitProcessUnchanged ? [] : ["Orbit was relaunched"])
      } else {
        notRun.append("paste after granting Accessibility (it was not turned back on)")
      }
    }
    let planned = notRun.isEmpty ? 5 : 3
    return finish("A020", tally, planned: planned, notRun: notRun, label: "copy-only Returns and paste after granting",
                  durationMs: elapsedMs(h, since: started))
  }
}
