import Foundation

/// Slice 2: opening, keys, hover and placement (A002, A009–A022). Each check uses only
/// synthetic copies the harness makes and records shape only. The checks are split across
/// this folder's files by area; this file holds the list, the shared helpers and the
/// keyboard-mode checks.
public final class Slice2: CheckSlice {
  override public class var checks: [Check] {
    let harness = (any Slice2Harness).self
    return [
      Check("A002", harness: harness) { try Slice2.a002($0) },
      Check("A009", requirements: [.notch], harness: harness) { try Slice2.a009($0) },
      Check("A010", harness: harness) { try Slice2.a010($0) },
      Check("A011", harness: harness) { try Slice2.a011($0) },
      Check("A012", requirements: [.notch, .screenWithoutNotch], harness: harness) { try Slice2.a012($0) },
      Check("A013", harness: harness) { try Slice2.a013($0) },
      Check("A014", harness: harness) { try Slice2.a014($0) },
      Check("A015", harness: harness) { try Slice2.a015($0) },
      Check("A016", harness: harness) { try Slice2.a016($0) },
      Check("A017", harness: harness) { try Slice2.a017($0) },
      Check("A018", harness: harness) { try Slice2.a018($0) },
      Check("A019", harness: harness) { try Slice2.a019($0) },
      Check("A020", harness: harness) { try Slice2.a020($0) },
      Check("A021", requirements: [.fullScreenApp], harness: harness) { try Slice2.a021($0) },
      Check("A022", requirements: [.screenWithoutNotch], harness: harness) { try Slice2.a022($0) },
    ]
  }

  /// A013: queries pasted into each target app.
  public static let queryTrialsPerApp = 5

  // MARK: - Shared helpers

  @MainActor
  static func elapsedMs(_ h: any Slice2Harness, since started: Double) -> Int { Int((h.clock - started) * 1000) }

  static func mid(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

  /// "a", "b", … for trial labels (labels must not be prefixes of one another).
  static func letter(_ index: Int) -> String { String(UnicodeScalar(UInt8(97 + index % 26))) }

  /// Runs `count` trials, each returning its failure phrases (empty means it passed). A
  /// trial that throws fails with its reason; three throws in a row, or an interrupted run,
  /// stop the loop, and the trials not run fail the ID.
  @MainActor
  static func trials(_ count: Int, _ tally: inout Tally, _ h: any Slice2Harness, _ body: (Int) throws -> [String]) {
    var errorsInARow = 0
    for trial in 0..<count where !h.interrupted && errorsInARow < 3 {
      do {
        tally.record(try body(trial))
        errorsInARow = 0
      } catch {
        tally.record(["trial could not run: " + HarnessError.reason(error)])
        errorsInARow += 1
      }
    }
  }

  /// Seconds until `condition` held, or nil if it didn't within `timeout`.
  @MainActor
  @discardableResult
  static func waitUntil(_ h: any Slice2Harness, _ timeout: Double, _ condition: () throws -> Bool) rethrows -> Double? {
    let start = h.clock
    while true {
      if try condition() { return h.clock - start }
      if h.clock - start >= timeout || h.interrupted { return nil }
      h.pause(0.01)
    }
  }

  /// `condition` held throughout `seconds`.
  @MainActor
  static func holds(_ h: any Slice2Harness, _ seconds: Double, _ condition: () throws -> Bool) rethrows -> Bool {
    let start = h.clock
    while h.clock - start < seconds {
      guard try condition(), !h.interrupted else { return false }
      h.pause(0.02)
    }
    return try condition()
  }

  @MainActor
  static func isOpen(_ h: any Slice2Harness) -> Bool { h.panels().state.isOpen }

  /// `pass` when every planned trial ran and passed and nothing was left out; `skipped`
  /// when all that ran passed but part of the check couldn't run on this Mac (`notRun`);
  /// otherwise `fail`. A skipped part never becomes `pass`.
  @MainActor
  static func finish(_ id: String, _ tally: Tally, planned: Int, notRun: [String], label: String,
                     details: [String: Measure] = [:], durationMs: Int) -> CheckResult {
    let result = tally.result(id: id, planned: planned, required: planned, label: label, details: details,
                              durationMs: durationMs)
    guard result.status == .pass, !notRun.isEmpty else { return result }
    return CheckResult(id: id, status: .skipped, reason: "\(result.reason), but not run: " + notRun.joined(separator: "; "),
                       details: result.details, durationMs: durationMs)
  }

  // MARK: - A002 (Keyboard mode): the hotkey opens keyboard mode without activating Orbit.

  /// The hotkey must open the panels in keyboard mode while TextEdit stays frontmost and no
  /// app activates; a key typed through the system then lands in Orbit's query, not TextEdit.
  @MainActor
  static func a002(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    trials(5, &tally, h) { _ in
      defer { try? h.closePanels() }
      guard !isOpen(h) else { throw HarnessError("panels were open before the hotkey") }
      guard h.isFrontmost(.textEdit) else { throw HarnessError("TextEdit was not frontmost before the hotkey") }
      let activations = h.activationCount
      let sizeBefore = try h.inputSize(.textEdit)
      try h.pressHotkey()
      guard waitUntil(h, 1.5, { isOpen(h) }) != nil else { return ["hotkey did not open the panels"] }
      h.pause(0.3)
      var failures: [String] = []
      switch h.panels().state {
      case .keyboard: break
      case .hover: failures.append("hotkey opened the panels in hover mode")
      default: failures.append("panel mode could not be told")
      }
      guard h.isFrontmost(.textEdit) else { return failures + ["previous app lost frontmost"] }
      try h.typeThroughSystem("k", expecting: .textEdit)
      h.pause(0.3)
      if h.queryLength() != 1 { failures.append("a typed key did not reach Orbit's query") }
      if try h.inputSize(.textEdit) != sizeBefore { failures.append("a typed key reached the previous app") }
      if !h.isFrontmost(.textEdit) { failures.append("previous app lost frontmost") }
      let activated = h.activationCount - activations
      if activated != 0 { failures.append("\(activated) app activations") }
      return failures
    }
    return tally.result(id: "A002", planned: 5, required: 5, label: "hotkey opens keyboard mode, previous app frontmost",
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A013 (Q9): hotkey → query → Return pastes into the previous app.

  /// The queried item is never the newest copy (a decoy is copied after it), so Return
  /// pastes it only if the query chose it.
  @MainActor
  static func a013(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    var tally = Tally()
    var details: [String: Measure] = [:]
    for target in TargetApp.allCases where !h.interrupted {
      var perApp = Tally()
      do {
        try h.prepare(target)
        perApp.run(queryTrialsPerApp, stop: { h.interrupted }) { trial in
          let wanted = try h.copyText("s2query\(target.rawValue)\(letter(trial))")
          _ = try h.copyText("s2decoy\(target.rawValue)\(letter(trial))")
          return try h.write(wanted, path: .normal, into: target) {
            try h.typeQuery(h.searchQuery(for: wanted))
            h.pause(0.8)  // results load asynchronously
            return .key(.returnKey, [])
          }
        }
      } catch {
        perApp.record(["\(target.rawValue) setup: " + HarnessError.reason(error)])
      }
      if target != .textEdit { try? h.close(target) }
      details["\(target.rawValue)Passed"] = .int(perApp.passed)
      tally.merge(perApp)
    }
    let planned = queryTrialsPerApp * TargetApp.allCases.count
    return tally.result(id: "A013", planned: planned, required: planned,
                        label: "query then Return pasted the queried item", details: details,
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A014 (Q11 ii): Space previews only with an empty query; ⌘Y toggles any time.

  @MainActor
  static func a014(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    let item = try h.copyText("s2preview")
    trials(3, &tally, h) { _ in
      try h.openPanels()
      defer { try? h.closePanels() }
      var failures: [String] = []
      try h.sendKey(.space, [])
      if waitUntil(h, 1.0, { h.previewOpen() }) == nil { failures.append("Space with an empty query did not open the preview") }
      if (h.queryLength() ?? 0) != 0 { failures.append("Space with an empty query typed into the query") }
      try h.sendKey(.y, .command)
      if waitUntil(h, 1.0, { !h.previewOpen() }) == nil { failures.append("⌘Y did not close the preview") }

      try h.typeQuery("a b")
      h.pause(0.5)
      let typed = h.queryLength()
      if typed != 3 { failures.append("typing \"a b\" left \(typed ?? -1) characters in the query, expected 3") }
      if h.previewOpen() { failures.append("a space typed into the query opened the preview") }
      try h.sendKey(.escape, [])
      if waitUntil(h, 1.0, { h.queryLength() == 0 }) == nil { throw HarnessError("Esc did not clear the query") }

      try h.typeQuery(h.searchQuery(for: item))
      h.pause(0.8)
      try h.sendKey(.y, .command)
      if waitUntil(h, 1.0, { h.previewOpen() }) == nil { failures.append("⌘Y with a query did not open the preview") }
      try h.sendKey(.y, .command)
      if waitUntil(h, 1.0, { !h.previewOpen() }) == nil { failures.append("⌘Y did not close the preview") }
      return failures
    }
    return tally.result(id: "A014", planned: 3, required: 3, label: "Space, typed spaces and ⌘Y behaved",
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A015 (Q9 f, Q11): Esc clears then closes; Return with no matches does nothing.

  /// A query of random letters that matches nothing (the history holds no such run).
  static func noMatchQuery() -> String {
    "zq" + String((0..<14).map { _ in "jqxzvw".randomElement() ?? "q" })
  }

  @MainActor
  static func a015(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var escapes = Tally()
    var returns = Tally()
    trials(3, &escapes, h) { _ in
      try h.openPanels()
      defer { try? h.closePanels() }
      let query = noMatchQuery()
      try h.typeQuery(query)
      h.pause(0.6)
      guard h.queryLength() == query.count else { throw HarnessError("the query was not typed") }
      try h.sendKey(.escape, [])
      guard waitUntil(h, 1.0, { h.queryLength() == 0 || !isOpen(h) }) != nil, isOpen(h) else {
        return [isOpen(h) ? "the first Esc did not clear the query" : "the first Esc closed the panels"]
      }
      try h.sendKey(.escape, [])
      return waitUntil(h, 1.0, { !isOpen(h) }) != nil ? [] : ["the second Esc did not close the panels"]
    }
    trials(3, &returns, h) { _ in
      try h.openPanels()
      defer { try? h.closePanels() }
      try h.typeQuery(noMatchQuery())
      h.pause(0.8)  // the search runs off the main thread
      let changeCount = h.pasteboardChangeCount
      let pastes = h.orbitPasteCount
      let size = try h.inputSize(.textEdit)
      try h.sendKey(.returnKey, [])
      h.pause(1.0)
      var failures: [String] = []
      if h.pasteboardChangeCount != changeCount { failures.append("Return with no matches changed the clipboard") }
      if h.orbitPasteCount != pastes { failures.append("Return with no matches posted ⌘V") }
      if try h.inputSize(.textEdit) != size { failures.append("Return with no matches changed the target") }
      if !isOpen(h) { failures.append("Return with no matches closed the panels") }
      return failures
    }
    var tally = escapes
    tally.merge(returns)
    return tally.result(id: "A015", planned: 6, required: 6, label: "Esc and no-match Return trials",
                        details: ["escapesPassed": .int(escapes.passed), "returnsPassed": .int(returns.passed)],
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A016 (review fix 1): the hotkey again moves the selection down.

  @MainActor
  static func a016(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    trials(3, &tally, h) { trial in
      let oldest = try h.copyText("s2stepone\(letter(trial))")
      let middle = try h.copyText("s2steptwo\(letter(trial))")
      let newest = try h.copyText("s2stepthree\(letter(trial))")
      guard try h.unpinnedIDs(.text).prefix(3) == [newest.id, middle.id, oldest.id],
            try h.quickSlotIDs().first == newest.id else {
        throw HarnessError("another copy happened during setup")
      }
      try h.openPanels()
      defer { try? h.closePanels() }
      for press in 1...2 {
        try h.pressHotkey()
        h.pause(0.3)
        guard h.panels().state == .keyboard else {
          return [isOpen(h) ? "panels left keyboard mode on hotkey press \(press)" : "hotkey press \(press) closed the panels"]
        }
      }
      let selected = try h.copySelectedItem()
      if selected == oldest.id { return [] }
      return [selected == nil ? "⌘Return copied nothing" : "two more hotkey presses did not select the item two rows down"]
    }
    return tally.result(id: "A016", planned: 3, required: 3, label: "hotkey presses moved the selection down",
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A017 (Q10): ←/→ switch panels, ↑/↓ move within one, the newest copy starts selected.

  /// Each step opens the panels, presses keys, then reads the selection with ⌘Return (copy
  /// only), which also moves that item to the top; the next step's expectation is read from
  /// the store after that.
  @MainActor
  static func a017(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    struct Step {
      let keys: [PanelKey]
      let failure: String
      let expected: () throws -> String?
    }
    var setupFailure: String?
    do {
      _ = try h.copyText("s2arrowtextone")
      _ = try h.copyImage()
      _ = try h.copyImage()
      _ = try h.copyText("s2arrowtexttwo")
      _ = try h.copyImage()
    } catch {
      setupFailure = "setup: " + HarnessError.reason(error)
    }
    let steps: [Step] = [
      Step(keys: [], failure: "the initial selection was not the newest copy (an image)",
           expected: { try h.quickSlotIDs().first }),
      Step(keys: [.right], failure: "→ did not select the text panel's newest item",
           expected: { try h.unpinnedIDs(.text).first }),
      Step(keys: [], failure: "the initial selection was not the newest copy (text)",
           expected: { try h.quickSlotIDs().first }),
      Step(keys: [.down], failure: "↓ did not move down the text list",
           expected: { try h.unpinnedIDs(.text).dropFirst().first }),
      Step(keys: [.left], failure: "← did not select the image panel's newest item",
           expected: { try h.unpinnedIDs(.images).first }),
      Step(keys: [.left, .down], failure: "↓ did not move down the image grid",
           expected: { try h.unpinnedIDs(.images).dropFirst().first }),
    ]
    if let setupFailure {
      tally.record([setupFailure])
    } else {
      trials(steps.count, &tally, h) { index in
        let step = steps[index]
        guard let expected = try step.expected() else { throw HarnessError("too few items for the step") }
        try h.openPanels()
        defer { try? h.closePanels() }
        for key in step.keys {
          try h.sendKey(key, [])
          h.pause(0.2)
        }
        return try h.copySelectedItem() == expected ? [] : [step.failure]
      }
    }
    return tally.result(id: "A017", planned: steps.count, required: steps.count, label: "selection steps",
                        durationMs: elapsedMs(h, since: started))
  }
}
