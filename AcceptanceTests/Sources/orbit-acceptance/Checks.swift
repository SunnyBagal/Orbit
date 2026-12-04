import AcceptanceCore
import AppKit
import Carbon.HIToolbox

/// Slice 1: capture and paste (A001, A003–A008). Each check uses only synthetic copies it
/// makes itself and records shape only.
extension Session {
  func run(_ id: String) throws -> CheckResult {
    switch id {
    case "A001": return try a001()
    case "A003": return try a003()
    case "A004": return try a004()
    case "A005": return try a005()
    case "A006": return try a006()
    case "A007": return try a007()
    case "A008": return try a008()
    default: return .skipped(id, "not built in this driver yet")
    }
  }

  private var numberKeys: [Int] { (1...9).map { Chord.ansiKeyCodes[String($0)]! } }

  /// The text list's first history row: the newest unpinned text item.
  private func newestTextRow(_ item: Copied, in frames: PanelFrames) throws -> CGPoint {
    guard let stored = try store.item(item.id), try store.unpinnedRank(stored) == 0 else {
      throw DriverError("the clicked item is not the newest unpinned text item")
    }
    let row = TextRows.firstHistoryRow(pinCount: try store.pinCount(panel: "text"))
    return TextRows.frame(row: row, panel: frames.text).center
  }

  /// The image grid's first history tile: the newest unpinned image.
  private func newestTile(_ item: Copied, in frames: PanelFrames) throws -> CGPoint {
    guard let stored = try store.item(item.id), try store.unpinnedRank(stored) == 0 else {
      throw DriverError("the clicked image is not the newest unpinned image")
    }
    let pins = try store.pinCount(panel: "images")
    return ImageTiles.frame(index: ImageTiles.firstHistoryTile(pinCount: pins), panel: frames.images, pinCount: pins).center
  }

  /// Exactly one row selected in the text list (multi-selection is disabled; review fix 6).
  private func requireSingleSelection() throws {
    let selected = OrbitAX.selectedTextRows(orbit.processIdentifier)
    guard selected == 1 else {
      throw DriverError(selected.map { "\($0) text rows selected, expected 1" } ?? "text list selection unreadable")
    }
  }

  // MARK: A001 (B9): a copy in any app is in Orbit within 1 s, while the user is active.

  /// Alternates the driver's own pasteboard writes with ⌘C in TextEdit. Latency runs from
  /// the pasteboard change to the item being in Orbit's store, which is what the panels show
  /// when they open. (Opening them would itself force a capture, so the panels can't be the
  /// clock.) The pointer is nudged before each copy so the user counts as active.
  private func a001() throws -> CheckResult {
    let started = Date()
    let window = try targets.window(.textEdit)
    let planned = options.latencyTrials
    var samples: [Double] = []
    var misses = 0
    var fromTextEdit = 0
    var maxIdle = 0.0
    for trial in 0..<planned where !interrupted {
      Input.movePointer(to: Input.pointer)
      pause(0.05)
      maxIdle = max(maxIdle, Input.idleSeconds)
      let token = tokens.make("copy\(trial)")
      var copiedAt: Double
      if trial % 2 == 1 {
        try targets.setTextEditText(token, in: window)
        pause(0.3)
        let before = board.changeCount
        try Input.key(kVK_ANSI_A, flags: .maskCommand, to: window.pid)
        try Input.key(kVK_ANSI_C, flags: .maskCommand, to: window.pid)
        guard wait(1.5, every: 0.002, until: { board.changeCount != before }) else {
          misses += 1
          continue
        }
        copiedAt = Date().timeIntervalSince1970
        fromTextEdit += 1
      } else {
        copiedAt = try writeToken(token)
      }
      do {
        // Orbit may have polled within the last ms before the driver saw the change.
        let (item, seenAt) = try waitForCapture(size: token.utf8.count, image: false, after: copiedAt - 0.05)
        created.insert(item.id)
        samples.append(max(0, (seenAt - copiedAt) * 1000))
      } catch {
        misses += 1
      }
      pause(Double.random(in: 0.1...0.7))  // sample different phases of Orbit's poll
    }
    return Latency.result(id: "A001", samples: samples, misses: misses, planned: planned, limitMs: 1000,
                          durationMs: Int(Date().timeIntervalSince(started) * 1000),
                          extra: ["fromTextEdit": .int(fromTextEdit), "maxIdleSecondsBeforeCopy": .number(maxIdle)])
  }

  // MARK: A003 (Q8): with 3 pins, hotkey → Return pastes the newest copy.

  private func a003() throws -> CheckResult {
    let started = Date()
    let window = try targets.window(.textEdit)
    var pins: [Copied] = []
    var tally = Tally()
    var details: [String: Measure] = [:]
    do {
      for label in ["pina", "pinb", "pinc"] {
        let pin = try copyText(label)
        try pinNewest(pin)
        pins.append(pin)
      }
      details["textPins"] = .int(try store.pinCount(panel: "text"))
      let newest = try copyText("newest")
      runTrials(1, tally: &tally) { _ in
        try write(newest, path: .normal, into: window) { _ in .key(kVK_Return, []) }
      }
    } catch {
      tally.record(["setup: " + ((error as? DriverError)?.reason ?? "driver error")])
    }
    var unpinned = 0
    for pin in pins {
      if (try? unpin(pin)) != nil { unpinned += 1 }
    }
    details["driverPinsRemoved"] = .flag(unpinned == pins.count)
    if unpinned != pins.count { tally.record(["could not remove the driver's pins"]) }
    return tally.result(id: "A003", planned: 1, required: 1, label: "Return pasted the newest copy with 3 pins",
                        details: details, durationMs: Int(Date().timeIntervalSince(started) * 1000))
  }

  // MARK: A004 (B8): Return pastes into TextEdit, Safari and Terminal, 50/50 each.

  private func a004() throws -> CheckResult {
    let started = Date()
    var tally = Tally()
    var details: [String: Measure] = [:]
    for target in Target.allCases where !interrupted {
      var perApp = Tally()
      do {
        let window = try targets.window(target)
        let item = try copyText("paste\(target.rawValue)")
        runTrials(options.trialsPerApp, tally: &perApp) { _ in
          try write(item, path: .normal, into: window) { _ in .key(kVK_Return, []) }
        }
      } catch {
        perApp.record(["\(target.rawValue) setup: " + ((error as? DriverError)?.reason ?? "driver error")])
      }
      if target != .textEdit { try? targets.close(target) }
      details["\(target.rawValue)Passed"] = .int(perApp.passed)
      tally.merge(perApp)
    }
    return tally.result(id: "A004", planned: options.trialsPerApp * Target.allCases.count,
                        required: Options.requiredPasteTrials * Target.allCases.count,
                        label: "Return pastes across TextEdit, Safari and Terminal", details: details,
                        durationMs: Int(Date().timeIntervalSince(started) * 1000))
  }

  // MARK: A005 (DD-10): a click with 0–3 px of movement pastes, 50/50, on rows and tiles.

  private func a005() throws -> CheckResult {
    let started = Date()
    let window = try targets.window(.textEdit)
    var rows = Tally()
    var tiles = Tally()
    do {
      let text = try copyText("click")
      runTrials(options.clickTrials, tally: &rows) { trial in
        try write(text, path: .normal, into: window) { frames in
          .click(try newestTextRow(text, in: frames), ClickPlan.offset(forTrial: trial), [])
        }
      }
      let image = try copyImage()
      runTrials(options.clickTrials, tally: &tiles) { trial in
        try write(image, path: .normal, into: window) { frames in
          .click(try newestTile(image, in: frames), ClickPlan.offset(forTrial: trial), [])
        }
      }
    } catch {
      rows.record(["setup: " + ((error as? DriverError)?.reason ?? "driver error")])
    }
    var tally = rows
    tally.merge(tiles)
    return tally.result(id: "A005", planned: options.clickTrials * 2, required: Options.requiredClickTrials * 2,
                        label: "clicks pasted (rows and tiles)",
                        details: ["rowsPassed": .int(rows.passed), "tilesPassed": .int(tiles.passed)],
                        durationMs: Int(Date().timeIntervalSince(started) * 1000))
  }

  // MARK: A006 (Q1, review fix 6): ⇧ pastes plain text, ⌘ copies only, one selection only.

  private func a006() throws -> CheckResult {
    let started = Date()
    let window = try targets.window(.textEdit)
    var tally = Tally()
    do {
      let text = try copyText("modifiers")
      let keyCases: [(WritePath, CGEventFlags)] = [(.plainText, .maskShift), (.copyOnly, .maskCommand)]
      for (path, flags) in keyCases {
        runTrials(3, tally: &tally) { _ in
          try write(text, path: path, into: window) { _ in
            try requireSingleSelection()
            return .key(kVK_Return, flags)
          }
        }
        runTrials(3, tally: &tally) { trial in
          let observed = try write(text, path: path, into: window) { frames in
            try requireSingleSelection()
            return .click(try newestTextRow(text, in: frames), ClickPlan.offset(forTrial: trial), flags)
          }
          // The modified click must not have left more than one row selected.
          _ = try openPanels()
          defer { try? closePanels() }
          try requireSingleSelection()
          return observed
        }
      }
      let image = try copyImage()
      for (path, flags) in keyCases {
        runTrials(2, tally: &tally) { trial in
          try write(image, path: path, into: window) { frames in
            .click(try newestTile(image, in: frames), ClickPlan.offset(forTrial: trial), flags)
          }
        }
      }
    } catch {
      tally.record(["setup: " + ((error as? DriverError)?.reason ?? "driver error")])
    }
    // 2 modifiers × (3 Return + 3 row clicks) + 2 modifiers × 2 tile clicks.
    return tally.result(id: "A006", planned: 16, required: 16,
                        label: "⇧/⌘ Return and clicks on rows and tiles",
                        durationMs: Int(Date().timeIntervalSince(started) * 1000))
  }

  // MARK: A007 (Q8): ⌘1–9 paste the nine newest unpinned items across both panels; badges match.

  private func a007() throws -> CheckResult {
    let started = Date()
    let window = try targets.window(.textEdit)
    var tally = Tally()
    var details: [String: Measure] = [:]
    do {
      var ours: [String: Copied] = [:]
      for slot in 1...9 {
        // One image among them, so the slots span both panels.
        let item = slot == 5 ? try copyImage() : try copyText("slot\(slot)")
        ours[item.id] = item
      }
      let badges = try checkBadges()
      details["badgesVerified"] = .int(badges.verified)
      details["badgesOffscreen"] = .int(badges.offscreen)
      details["badgesMismatched"] = .int(badges.mismatched)
      var badgeFailures: [String] = []
      if badges.mismatched > 0 { badgeFailures.append("\(badges.mismatched) quick-slot badges missing or misplaced") }
      if badges.verified == 0 { badgeFailures.append("no quick-slot badge could be checked") }
      tally.record(badgeFailures)

      runTrials(9, tally: &tally) { index in
        let slots = try store.quickSlots()
        guard slots.count > index, let item = ours[slots[index].id] else {
          throw DriverError("slot \(index + 1) is not one of the driver's copies (another copy happened?)")
        }
        return try write(item, path: .quickSlot, into: window) { _ in .key(numberKeys[index], .maskCommand) }
      }
    } catch {
      tally.record(["setup: " + ((error as? DriverError)?.reason ?? "driver error")])
    }
    return tally.result(id: "A007", planned: 10, required: 10, label: "badge check and ⌘1–⌘9 pastes",
                        details: details, durationMs: Int(Date().timeIntervalSince(started) * 1000))
  }

  /// Where each quick slot's item is drawn, from the store's order and the panels' layout,
  /// against the badges Accessibility reports.
  private func checkBadges() throws -> BadgeCheck.Outcome {
    let frames = try openPanels()
    defer { try? closePanels() }
    let textPins = try store.pinCount(panel: "text")
    let imagePins = try store.pinCount(panel: "images")
    var expected: [Int: CGRect] = [:]
    for (index, slot) in try store.quickSlots().enumerated() {
      guard let item = try store.item(slot.id) else { continue }
      let rank = try store.unpinnedRank(item)
      expected[index + 1] = slot.panel == "images"
        ? ImageTiles.frame(index: ImageTiles.firstHistoryTile(pinCount: imagePins) + rank, panel: frames.images,
                           pinCount: imagePins)
        : TextRows.frame(row: TextRows.firstHistoryRow(pinCount: textPins) + rank, panel: frames.text)
    }
    let visible = [frames.text.insetBy(dx: 0, dy: TextRows.insetY), frames.images]
    let badges = OrbitAX.badges(orbit.processIdentifier).map { (slot: $0.slot, center: $0.center) }
    return BadgeCheck.evaluate(expected: expected, visible: visible, badges: badges)
  }

  // MARK: A008 (Q5): every write path carries the marker and creates no duplicate.

  private func a008() throws -> CheckResult {
    let started = Date()
    let window = try targets.window(.textEdit)
    var tally = Tally()
    var details: [String: Measure] = [:]
    do {
      let item = try copyText("marker")
      let cases: [(WritePath, Int, CGEventFlags)] = [
        (.normal, kVK_Return, []), (.plainText, kVK_Return, .maskShift),
        (.quickSlot, numberKeys[0], .maskCommand), (.copyOnly, kVK_Return, .maskCommand),
      ]
      for (path, key, flags) in cases {
        var perPath = Tally()
        runTrials(2, tally: &perPath) { _ in
          try write(item, path: path, into: window) { _ in
            if path == .quickSlot, try store.quickSlots().first?.id != item.id {
              throw DriverError("the marker item is not in slot 1")
            }
            return .key(key, flags)
          }
        }
        details["\(path.rawValue)Passed"] = .int(perPath.passed)
        tally.merge(perPath)
      }
    } catch {
      tally.record(["setup: " + ((error as? DriverError)?.reason ?? "driver error")])
    }
    return tally.result(id: "A008", planned: 8, required: 8, label: "writes across normal, plain text, ⌘1 and copy-only",
                        details: details, durationMs: Int(Date().timeIntervalSince(started) * 1000))
  }
}
