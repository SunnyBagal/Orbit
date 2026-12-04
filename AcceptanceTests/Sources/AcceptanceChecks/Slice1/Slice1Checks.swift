import Foundation

/// Slice 1: capture and paste (A001, A003–A008). Each check uses only synthetic copies the
/// harness makes and records shape only.
public final class Slice1: CheckSlice {
  /// Trials a full run needs. Fewer report `skipped`, never `pass`.
  public static let requiredPasteTrials = 50
  public static let requiredClickTrials = 50

  override public class var checks: [Check] {
    let harness = (any Slice1Harness).self
    return [
      Check("A001", harness: harness) { try Slice1.a001($0) },
      Check("A003", harness: harness) { try Slice1.a003($0) },
      Check("A004", harness: harness) { try Slice1.a004($0) },
      Check("A005", harness: harness) { try Slice1.a005($0) },
      Check("A006", harness: harness) { try Slice1.a006($0) },
      Check("A007", harness: harness) { try Slice1.a007($0) },
      Check("A008", harness: harness) { try Slice1.a008($0) },
    ]
  }

  @MainActor
  private static func elapsedMs(since started: Date) -> Int { Int(Date().timeIntervalSince(started) * 1000) }

  /// Exactly one row selected in the text list (multi-selection is disabled; review fix 6).
  @MainActor
  private static func requireSingleSelection(_ h: any Slice1Harness) throws {
    let selected = h.selectedTextRows()
    guard selected == 1 else {
      throw HarnessError(selected.map { "\($0) text rows selected, expected 1" } ?? "text list selection unreadable")
    }
  }

  // MARK: A001 (B9): a copy in any app is in Orbit within 1 s, while the user is active.

  /// Alternates the harness's own pasteboard writes with ⌘C in TextEdit. Latency runs from
  /// the pasteboard change to the item being in Orbit's store, which is what the panels show
  /// when they open. (Opening them would itself force a capture, so the panels can't be the
  /// clock.) The pointer is nudged before each copy so the user counts as active.
  @MainActor
  static func a001(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    try h.prepare(.textEdit)
    let planned = h.counts.latencyTrials
    var samples: [Double] = []
    var misses = 0
    var fromTextEdit = 0
    var maxIdle = 0.0
    for trial in 0..<planned where !h.interrupted {
      maxIdle = max(maxIdle, h.nudgePointer())
      let source: CopySource = trial % 2 == 1 ? .textEdit : .pasteboard
      if let milliseconds = try h.timeCapture("copy\(trial)", from: source) {
        samples.append(max(0, milliseconds))
        if source == .textEdit { fromTextEdit += 1 }
      } else {
        misses += 1
      }
      h.pause(Double.random(in: 0.1...0.7))  // sample different phases of Orbit's poll
    }
    return Latency.result(id: "A001", samples: samples, misses: misses, planned: planned, limitMs: 1000,
                          durationMs: elapsedMs(since: started),
                          extra: ["fromTextEdit": .int(fromTextEdit), "maxIdleSecondsBeforeCopy": .number(maxIdle)])
  }

  // MARK: A003 (Q8): with 3 pins, hotkey → Return pastes the newest copy.

  @MainActor
  static func a003(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    try h.prepare(.textEdit)
    var pins: [SyntheticItem] = []
    var tally = Tally()
    var details: [String: Measure] = [:]
    do {
      for label in ["pina", "pinb", "pinc"] {
        let pin = try h.copyText(label)
        try h.pin(pin)
        pins.append(pin)
      }
      details["textPins"] = .int(try h.pinCount(.text))
      let newest = try h.copyText("newest")
      tally.run(1, stop: { h.interrupted }) { _ in
        try h.write(newest, path: .normal, into: .textEdit) { .key(.returnKey, []) }
      }
    } catch {
      tally.record(["setup: " + HarnessError.reason(error)])
    }
    var unpinned = 0
    for pin in pins {
      if (try? h.unpin(pin)) != nil { unpinned += 1 }
    }
    details["driverPinsRemoved"] = .flag(unpinned == pins.count)
    if unpinned != pins.count { tally.record(["could not remove the driver's pins"]) }
    return tally.result(id: "A003", planned: 1, required: 1, label: "Return pasted the newest copy with 3 pins",
                        details: details, durationMs: elapsedMs(since: started))
  }

  // MARK: A004 (B8): Return pastes into TextEdit, Safari and Terminal, 50/50 each.

  @MainActor
  static func a004(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    let perAppTrials = h.counts.trialsPerApp
    var tally = Tally()
    var details: [String: Measure] = [:]
    for target in TargetApp.allCases where !h.interrupted {
      var perApp = Tally()
      do {
        try h.prepare(target)
        let item = try h.copyText("paste\(target.rawValue)")
        perApp.run(perAppTrials, stop: { h.interrupted }) { _ in
          try h.write(item, path: .normal, into: target) { .key(.returnKey, []) }
        }
      } catch {
        perApp.record(["\(target.rawValue) setup: " + HarnessError.reason(error)])
      }
      if target != .textEdit { try? h.close(target) }
      details["\(target.rawValue)Passed"] = .int(perApp.passed)
      tally.merge(perApp)
    }
    let apps = TargetApp.allCases.count
    return tally.result(id: "A004", planned: perAppTrials * apps, required: requiredPasteTrials * apps,
                        label: "Return pastes across TextEdit, Safari and Terminal", details: details,
                        durationMs: elapsedMs(since: started))
  }

  // MARK: A005 (DD-10): a click with 0–3 px of movement pastes, 50/50, on rows and tiles.

  @MainActor
  static func a005(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    try h.prepare(.textEdit)
    let clicks = h.counts.clickTrials
    var rows = Tally()
    var tiles = Tally()
    do {
      let text = try h.copyText("click")
      rows.run(clicks, stop: { h.interrupted }) { trial in
        try h.write(text, path: .normal, into: .textEdit) {
          .click(.newestRow(text), ClickPlan.offset(forTrial: trial), [])
        }
      }
      let image = try h.copyImage()
      tiles.run(clicks, stop: { h.interrupted }) { trial in
        try h.write(image, path: .normal, into: .textEdit) {
          .click(.newestTile(image), ClickPlan.offset(forTrial: trial), [])
        }
      }
    } catch {
      rows.record(["setup: " + HarnessError.reason(error)])
    }
    var tally = rows
    tally.merge(tiles)
    return tally.result(id: "A005", planned: clicks * 2, required: requiredClickTrials * 2,
                        label: "clicks pasted (rows and tiles)",
                        details: ["rowsPassed": .int(rows.passed), "tilesPassed": .int(tiles.passed)],
                        durationMs: elapsedMs(since: started))
  }

  // MARK: A006 (Q1, review fix 6): ⇧ pastes plain text, ⌘ copies only, one selection only.

  @MainActor
  static func a006(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    try h.prepare(.textEdit)
    var tally = Tally()
    let stop = { h.interrupted }
    do {
      let text = try h.copyText("modifiers")
      let cases: [(WritePath, KeyModifiers)] = [(.plainText, .shift), (.copyOnly, .command)]
      for (path, modifiers) in cases {
        tally.run(3, stop: stop) { _ in
          try h.write(text, path: path, into: .textEdit) {
            try requireSingleSelection(h)
            return .key(.returnKey, modifiers)
          }
        }
        tally.run(3, stop: stop) { trial in
          let observed = try h.write(text, path: path, into: .textEdit) {
            try requireSingleSelection(h)
            return .click(.newestRow(text), ClickPlan.offset(forTrial: trial), modifiers)
          }
          // The modified click must not have left more than one row selected.
          try h.openPanels()
          defer { try? h.closePanels() }
          try requireSingleSelection(h)
          return observed
        }
      }
      let image = try h.copyImage()
      for (path, modifiers) in cases {
        tally.run(2, stop: stop) { trial in
          try h.write(image, path: path, into: .textEdit) {
            .click(.newestTile(image), ClickPlan.offset(forTrial: trial), modifiers)
          }
        }
      }
    } catch {
      tally.record(["setup: " + HarnessError.reason(error)])
    }
    // 2 modifiers × (3 Return + 3 row clicks) + 2 modifiers × 2 tile clicks.
    return tally.result(id: "A006", planned: 16, required: 16, label: "⇧/⌘ Return and clicks on rows and tiles",
                        durationMs: elapsedMs(since: started))
  }

  // MARK: A007 (Q8): ⌘1–9 paste the nine newest unpinned items across both panels; badges match.

  @MainActor
  static func a007(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    try h.prepare(.textEdit)
    var tally = Tally()
    var details: [String: Measure] = [:]
    do {
      var ours: [String: SyntheticItem] = [:]
      for slot in 1...9 {
        // One image among them, so the slots span both panels.
        let item = slot == 5 ? try h.copyImage() : try h.copyText("slot\(slot)")
        ours[item.id] = item
      }
      let badges = BadgeCheck.evaluate(try h.badgeLayout())
      details["badgesVerified"] = .int(badges.verified)
      details["badgesOffscreen"] = .int(badges.offscreen)
      details["badgesMismatched"] = .int(badges.mismatched)
      var badgeFailures: [String] = []
      if badges.mismatched > 0 { badgeFailures.append("\(badges.mismatched) quick-slot badges missing or misplaced") }
      if badges.verified == 0 { badgeFailures.append("no quick-slot badge could be checked") }
      tally.record(badgeFailures)

      tally.run(9, stop: { h.interrupted }) { index in
        let slots = try h.quickSlotIDs()
        guard slots.count > index, let item = ours[slots[index]] else {
          throw HarnessError("slot \(index + 1) is not one of the driver's copies (another copy happened?)")
        }
        return try h.write(item, path: .quickSlot, into: .textEdit) { .key(.digit(index + 1), .command) }
      }
    } catch {
      tally.record(["setup: " + HarnessError.reason(error)])
    }
    return tally.result(id: "A007", planned: 10, required: 10, label: "badge check and ⌘1–⌘9 pastes",
                        details: details, durationMs: elapsedMs(since: started))
  }

  // MARK: A008 (Q5): every write path carries the marker and creates no duplicate.

  @MainActor
  static func a008(_ h: any Slice1Harness) throws -> CheckResult {
    let started = Date()
    try h.prepare(.textEdit)
    var tally = Tally()
    var details: [String: Measure] = [:]
    do {
      let item = try h.copyText("marker")
      let cases: [(WritePath, Trigger)] = [
        (.normal, .key(.returnKey, [])), (.plainText, .key(.returnKey, .shift)),
        (.quickSlot, .key(.digit(1), .command)), (.copyOnly, .key(.returnKey, .command)),
      ]
      for (path, trigger) in cases {
        var perPath = Tally()
        perPath.run(2, stop: { h.interrupted }) { _ in
          try h.write(item, path: path, into: .textEdit) {
            if path == .quickSlot, try h.quickSlotIDs().first != item.id {
              throw HarnessError("the marker item is not in slot 1")
            }
            return trigger
          }
        }
        details["\(path.rawValue)Passed"] = .int(perPath.passed)
        tally.merge(perPath)
      }
    } catch {
      tally.record(["setup: " + HarnessError.reason(error)])
    }
    return tally.result(id: "A008", planned: 8, required: 8, label: "writes across normal, plain text, ⌘1 and copy-only",
                        details: details, durationMs: elapsedMs(since: started))
  }
}
