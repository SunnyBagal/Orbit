import Foundation

/// Slice 2: hover mode, Spaces and placement (A009–A012, A021, A022).
extension Slice2 {
  // MARK: - Hover helpers

  /// The first screen where "Open on hover" is on, notch screens first.
  @MainActor
  static func hoverScreen(_ h: any Slice2Harness) -> ScreenInfo? {
    let screens = h.screens()
    return (screens.filter(\.hasNotch) + screens.filter { !$0.hasNotch }).first { hoverOn(h, $0) }
  }

  @MainActor
  static func hoverOn(_ h: any Slice2Harness, _ screen: ScreenInfo) -> Bool {
    HoverPlan.enabled(saved: h.savedOpenOnHover(notchScreens: screen.hasNotch), hasNotch: screen.hasNotch)
  }

  @MainActor
  static func dwellMs(_ h: any Slice2Harness) -> Int { HoverPlan.dwellMs(saved: h.savedHoverDwellMs()) }

  /// Rests the pointer on `screen`'s hover area, coming from outside it; seconds until the
  /// panels opened, or nil if they didn't within the dwell plus 1 s.
  @MainActor
  static func dwell(_ h: any Slice2Harness, on screen: ScreenInfo) throws -> Double? {
    guard !isOpen(h) else { throw HarnessError("panels were open before hovering") }
    h.movePointer(to: HoverPlan.away(on: screen))
    h.pause(0.15)
    h.movePointer(to: mid(screen.hoverArea))
    return waitUntil(h, Double(dwellMs(h)) / 1000 + 1.0) { isOpen(h) }
  }

  /// Moves the pointer off the notch, panels and gap; seconds until the panels closed, or nil.
  @MainActor
  static func leave(_ h: any Slice2Harness, from screen: ScreenInfo) -> Double? {
    h.movePointer(to: HoverPlan.away(on: screen))
    return waitUntil(h, 1.5) { !isOpen(h) }
  }

  /// After a trial: pointer off the hover area, panels closed.
  @MainActor
  static func settle(_ h: any Slice2Harness, _ screen: ScreenInfo) {
    h.movePointer(to: HoverPlan.away(on: screen))
    if isOpen(h), waitUntil(h, 1.0, { !isOpen(h) }) == nil { try? h.closePanels() }
  }

  /// One hover open and close: the panels open in hover mode on a dwell and close when the
  /// pointer leaves.
  @MainActor
  static func hoverOpenAndClose(_ h: any Slice2Harness, on screen: ScreenInfo, keep target: TargetApp? = nil) throws -> [String] {
    defer { settle(h, screen) }
    guard try dwell(h, on: screen) != nil else { return ["dwelling on the hover area did not open the panels"] }
    var failures: [String] = []
    if h.panels().state != .hover { failures.append("a dwell did not open the panels in hover mode") }
    if let target, !h.isFrontmost(target) { failures.append("\(target.rawValue) lost frontmost when the panels opened") }
    if leave(h, from: screen) == nil { failures.append("hover panels did not close after the pointer left") }
    return failures
  }

  // MARK: - A009 (Hover mode): a dwell on the notch opens the panels; a fast pass doesn't.

  @MainActor
  static func a009(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    guard let screen = h.screens().first(where: \.hasNotch) else { return .skipped("A009", "this Mac lacks: notch") }
    guard hoverOn(h, screen) else {
      return .skipped("A009", "Open on hover is off for notch screens in Orbit's settings")
    }
    let dwell = dwellMs(h)
    try h.prepare(.textEdit)
    var dwells = Tally()
    var passes = Tally()
    var openMs: [Double] = []
    trials(5, &dwells, h) { _ in
      defer { settle(h, screen) }
      guard let opened = try Slice2.dwell(h, on: screen) else { return ["dwelling on the notch did not open the panels"] }
      openMs.append(opened * 1000)
      var failures: [String] = []
      if opened * 1000 < Double(dwell) / 2 {
        failures.append("panels opened \(Int(opened * 1000)) ms into a \(dwell) ms dwell")
      }
      if h.panels().state != .hover { failures.append("a dwell did not open the panels in hover mode") }
      if leave(h, from: screen) == nil { failures.append("hover panels did not close after the pointer left") }
      return failures
    }
    trials(5, &passes, h) { index in
      defer { settle(h, screen) }
      guard !isOpen(h) else { throw HarnessError("panels were open before the pass") }
      let (start, end) = HoverPlan.pass(index, on: screen)
      h.movePointer(to: start)
      h.pause(0.3)
      guard !isOpen(h) else { throw HarnessError("panels opened before the pass") }
      h.sweepPointer(from: start, to: end, seconds: HoverPlan.passSeconds(index, on: screen, dwellMs: dwell))
      let stayedClosed = holds(h, Double(dwell) / 1000 + 0.5) { !isOpen(h) }
      return stayedClosed ? [] : ["a fast pass over the menu bar opened the panels"]
    }
    var tally = dwells
    tally.merge(passes)
    var details: [String: Measure] = ["dwellMs": .int(dwell), "dwellsPassed": .int(dwells.passed),
                                      "passesPassed": .int(passes.passed)]
    if let fastest = openMs.min() { details["minOpenMs"] = .number(fastest) }
    if let slowest = openMs.max() { details["maxOpenMs"] = .number(slowest) }
    return tally.result(id: "A009", planned: 10, required: 10, label: "dwells opened and fast passes didn't",
                        details: details, durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A010 (Q11 i): keystrokes typed while the panels are hover-opened reach TextEdit.

  @MainActor
  static func a010(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    guard let screen = hoverScreen(h) else { return .skipped("A010", "Open on hover is off on every screen") }
    try h.prepare(.textEdit)
    var tally = Tally()
    trials(5, &tally, h) { _ in
      defer { settle(h, screen) }
      guard try dwell(h, on: screen) != nil else { return ["dwelling on the hover area did not open the panels"] }
      guard h.panels().state == .hover else { return ["a dwell did not open the panels in hover mode"] }
      guard h.isFrontmost(.textEdit) else { return ["TextEdit lost frontmost when the panels opened"] }
      let before = try h.inputSize(.textEdit)
      let activations = h.activationCount
      try h.typeThroughSystem("hover", expecting: .textEdit)
      var failures: [String] = []
      if waitUntil(h, 1.0, { (try? h.inputSize(.textEdit)) == before + 5 }) == nil {
        let delta = (try? h.inputSize(.textEdit)).map { $0 - before } ?? -1
        failures.append("TextEdit gained \(delta) of 5 typed characters")
      }
      if (h.queryLength() ?? 0) > 0 { failures.append("Orbit's query took typed characters") }
      if !h.isFrontmost(.textEdit) { failures.append("TextEdit lost frontmost") }
      let activated = h.activationCount - activations
      if activated != 0 { failures.append("\(activated) app activations") }
      return failures
    }
    return tally.result(id: "A010", planned: 5, required: 5, label: "typing reached TextEdit with hover panels open",
                        durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A011 (review fixes 1, 5): the gap keeps hover panels open; leaving closes them
  // after ~300 ms; the hotkey switches them to keyboard mode.

  /// Pointer-left close must take between these (SPEC: ~300 ms).
  public static let leaveCloseWindow: ClosedRange<Double> = 0.15...0.9

  @MainActor
  static func a011(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    guard let screen = hoverScreen(h) else { return .skipped("A011", "Open on hover is off on every screen") }
    try h.prepare(.textEdit)
    var gaps = Tally()
    var hotkeys = Tally()
    var closeMs: [Double] = []
    trials(3, &gaps, h) { _ in
      defer { settle(h, screen) }
      guard try dwell(h, on: screen) != nil else { return ["dwelling on the hover area did not open the panels"] }
      let observed = h.panels()
      guard let images = observed.images, let text = observed.text else { throw HarnessError("panel frames unreadable") }
      var failures: [String] = []
      h.movePointer(to: mid(images))
      h.pause(0.1)
      h.sweepPointer(from: mid(images), to: mid(text), seconds: 0.6)
      if !isOpen(h) { return ["hover panels closed while the pointer crossed the gap"] }
      let gap = CGPoint(x: (images.maxX + text.minX) / 2, y: (images.midY + text.midY) / 2)
      h.movePointer(to: gap)
      if !holds(h, 0.7, { isOpen(h) }) { return ["hover panels closed while the pointer rested in the gap"] }
      guard let closed = leave(h, from: screen) else { return ["hover panels did not close after the pointer left"] }
      closeMs.append(closed * 1000)
      if !leaveCloseWindow.contains(closed) {
        failures.append("hover panels closed \(Int(closed * 1000)) ms after the pointer left, expected about 300 ms")
      }
      return failures
    }
    trials(3, &hotkeys, h) { _ in
      defer {
        settle(h, screen)
        try? h.closePanels()
      }
      guard try dwell(h, on: screen) != nil else { return ["dwelling on the hover area did not open the panels"] }
      try h.pressHotkey()
      guard waitUntil(h, 1.0, { h.panels().state == .keyboard }) != nil else {
        return [isOpen(h) ? "hotkey did not switch hover panels to keyboard mode" : "hotkey closed the hover panels"]
      }
      h.movePointer(to: HoverPlan.away(on: screen))
      return holds(h, 0.7, { isOpen(h) }) ? [] : ["keyboard-mode panels closed when the pointer left"]
    }
    var tally = gaps
    tally.merge(hotkeys)
    var details: [String: Measure] = ["gapTrialsPassed": .int(gaps.passed), "hotkeyTrialsPassed": .int(hotkeys.passed)]
    if let slowest = closeMs.max() { details["maxCloseMs"] = .number(slowest) }
    if let fastest = closeMs.min() { details["minCloseMs"] = .number(fastest) }
    return tally.result(id: "A011", planned: 6, required: 6, label: "gap, leave and hotkey trials",
                        details: details, durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A012 (review fix 4): "Open on hover" is on by default for notch screens, off for
  // others; where it is off, dwelling does nothing.

  /// Dwells on a notch screen and on a screen without one. Each must behave as Orbit's
  /// setting says. Where the owner changed the setting, its default can't be seen, so the
  /// check reports `skipped` unless something misbehaved.
  @MainActor
  static func a012(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    let screens = h.screens()
    var tally = Tally()
    var changed: [String] = []
    var planned = 0
    var details: [String: Measure] = [:]
    for hasNotch in [true, false] where !h.interrupted {
      guard let screen = screens.first(where: { $0.hasNotch == hasNotch }) else { continue }
      let kind = hasNotch ? "notch screens" : "screens without a notch"
      let saved = h.savedOpenOnHover(notchScreens: hasNotch)
      if saved != nil { changed.append(kind) }
      let on = HoverPlan.enabled(saved: saved, hasNotch: hasNotch)
      details[hasNotch ? "notchHoverOn" : "otherHoverOn"] = .flag(on)
      planned += 2
      trials(2, &tally, h) { _ in
        if on {
          return try hoverOpenAndClose(h, on: screen).map { "\($0) (\(kind), Open on hover on)" }
        }
        defer { settle(h, screen) }
        guard !isOpen(h) else { throw HarnessError("panels were open before hovering") }
        h.movePointer(to: HoverPlan.away(on: screen))
        h.pause(0.15)
        h.movePointer(to: mid(screen.hoverArea))
        return holds(h, Double(dwellMs(h)) / 1000 + 0.8, { !isOpen(h) })
          ? [] : ["dwelling opened the panels on \(kind), where Open on hover is off"]
      }
    }
    let notRun = changed.isEmpty ? [] : ["the default (Open on hover was changed for " + changed.joined(separator: " and ") + ")"]
    return finish("A012", tally, planned: planned, notRun: notRun, label: "dwells behaved as Open on hover says",
                  details: details, durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A021 (review fix 3): over a full-screen app and on a second Space.

  /// Full screen: hotkey → Return pastes into the full-screen TextEdit (3 writes), and a dwell
  /// opens the panels over it (2). Second desktop Space: the hotkey opens the panels (2) and,
  /// where hover is on, a dwell does (1). A part this Mac can't run makes the ID `skipped`.
  @MainActor
  static func a021(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    guard try h.setFullScreen(true, .textEdit) else {
      _ = try? h.setFullScreen(false, .textEdit)
      return .skipped("A021", "the scratch TextEdit window could not enter full screen")
    }
    var fullScreen = Tally()
    var spaces = Tally()
    var notRun: [String] = []
    var planned = 3
    do {
      let item = try h.copyText("s2fullscreen")
      fullScreen.run(3, stop: { h.interrupted }) { _ in
        try h.write(item, path: .normal, into: .textEdit) { .key(.returnKey, []) }
      }
      let screens = h.screens()
      if let index = h.screenIndex(of: .textEdit), screens.indices.contains(index), hoverOn(h, screens[index]) {
        planned += 2
        trials(2, &fullScreen, h) { _ in try hoverOpenAndClose(h, on: screens[index], keep: .textEdit) }
      } else {
        notRun.append("hover over the full-screen app (Open on hover is off on its screen)")
      }
    } catch {
      fullScreen.record(["full-screen setup: " + HarnessError.reason(error)])
    }
    if (try? h.setFullScreen(false, .textEdit)) != true {
      fullScreen.record(["the scratch window did not leave full screen"])
    } else if !h.interrupted {
      if try h.switchDesktopSpace(forward: true) {
        planned += 2
        trials(2, &spaces, h) { _ in
          defer { try? h.closePanels() }
          guard !isOpen(h) else { throw HarnessError("panels were open before the hotkey") }
          try h.pressHotkey()
          return waitUntil(h, 1.5, { isOpen(h) }) != nil ? [] : ["hotkey did not open the panels on the second Space"]
        }
        if let screen = hoverScreen(h) {
          planned += 1
          trials(1, &spaces, h) { _ in try hoverOpenAndClose(h, on: screen).map { $0 + " (second Space)" } }
        } else {
          notRun.append("hover on the second Space (Open on hover is off on every screen)")
        }
        if (try? h.switchDesktopSpace(forward: false)) != true {
          spaces.record(["could not switch back to the first Space"])
        }
      } else {
        notRun.append("the second Space (add a desktop Space in Mission Control)")
      }
    }
    var tally = fullScreen
    tally.merge(spaces)
    return finish("A021", tally, planned: planned, notRun: notRun, label: "full-screen and second-Space trials",
                  details: ["fullScreenPassed": .int(fullScreen.passed), "secondSpacePassed": .int(spaces.passed)],
                  durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A022 (Q10): on a screen without a notch the panels hang from the top centre.

  /// "Active screen" is the screen the pointer is on when the hotkey is pressed.
  @MainActor
  static func a022(_ h: any Slice2Harness) throws -> CheckResult {
    let started = h.clock
    let screens = h.screens()
    guard let screen = screens.first(where: { !$0.hasNotch }) else {
      return .skipped("A022", "this Mac lacks: screenWithoutNotch")
    }
    try h.prepare(.textEdit)
    var tally = Tally()
    trials(3, &tally, h) { _ in
      defer { try? h.closePanels() }
      h.movePointer(to: mid(screen.frame))
      h.pause(0.2)
      try h.openPanels()
      let observed = h.panels()
      guard let images = observed.images, let text = observed.text else { throw HarnessError("panel frames unreadable") }
      return PanelPlacement.failures(images: images, text: text, on: screen)
    }
    if let first = screens.first { h.movePointer(to: mid(first.frame)) }
    return tally.result(id: "A022", planned: 3, required: 3, label: "panels hung from the top centre",
                        durationMs: elapsedMs(h, since: started))
  }
}
