import DriverCore
import Foundation
import SQLite3
import Testing

/// Every line of the driver that sends an event or presses something, and what stands before it.
/// A new one fails here until it is listed. `Session` can't run in a unit test, so this reads its source.
@Suite("Every event the driver sends")
struct EventInventoryTests {
  /// Events on a clip, or that open the panels: sent only by the closure `act` runs.
  static let gated: [String: [String]] = [
    "Session.swift": [
      "try act(.noClip) { try Input.hotkey(while: hotkeyMayGo) }",
      "pressPinKey: { try Input.key(kVK_ANSI_P, flags: .maskCommand, to: pid) })",
      "try Input.key(try key.keyCode, flags: modifiers.cgFlags, to: orbit.processIdentifier)",
      "try Input.click(at: clickAim.point, movement: movement, flags: modifiers.cgFlags)",
    ],
    "Slice2Driver.swift": [
      "let send = { try Input.key(key.keyCode, flags: modifiers.cgFlags.union(key.extraFlags), to: self.orbit.processIdentifier) }",
      "try act(.noClip) { try Input.typeQuery(piece, to: orbit.processIdentifier) }",
      "try act(.noClip) { try Input.typeThroughSession(text, while: { targets.takesKeys(window, or: orbit.processIdentifier) }) }",
      "try act(.returnKey(nil)) { try Input.key(kVK_Return, flags: .maskCommand, to: orbit.processIdentifier) }",
      "try act(.click(target.place)) { try Input.rightClick(at: target.point) }",
      "try act(.menuEntry(target.place), looks: 1) { pressed = OrbitMenus.press(item.element) }",
      "try act(.returnKey(item.id)) { try Input.key(kVK_Return, to: orbit.processIdentifier) }",
    ],
  ]

  /// Events that can't act on a clip: Esc, the pointer, Orbit's status menu and its Settings window,
  /// a scratch window's full screen, and the switch to another Space.
  static let free: [String: [String]] = [
    "ClickGuard.swift": ["try Input.aim(at: aim.point, flags: flags)"],
    "Session.swift": [
      "try Input.key(kVK_Escape, to: orbit.processIdentifier)",
      "defer { if clickAim != nil { Input.movePointer(to: pointer) } }",
      "if case .click = action { Input.movePointer(to: pointer) }",
    ],
    "Slice1Driver.swift": ["Input.movePointer(to: Input.pointer)"],
    "Slice2Driver.swift": [
      "Input.movePointer(to: point)", "Input.sweepPointer(from: start, to: end, seconds: seconds)",
      "defer { Input.movePointer(to: pointer) }", "OrbitMenus.cancel(menu)", "OrbitMenus.cancel(menu)",
      "outbox.setFullScreen(element, showing: window.identity, to: on) else { return false }",
      "try outbox.switchSpace(forward: forward, inFront: { targets.takesKeys(window, or: orbit.processIdentifier) }, onScreen: shown)",
    ],
    "Slice3Driver.swift": [
      "try outbox.openMenu(of: item)",
      "OrbitMenus.cancel(menu)", "try? Input.key(kVK_Escape, to: orbit.processIdentifier)", "Input.movePointer(to: frame.center)",
      "defer { Input.movePointer(to: pointer) }", "defer { Input.movePointer(to: pointer) }",
      "defer { Input.movePointer(to: pointer) }", "let pressed = OrbitMenus.press(target.element)",
      "defer { Input.movePointer(to: pointer) }", "try Input.key(kVK_Escape, to: orbit.processIdentifier)",
      "if !OrbitMenus.close(window) { try Input.key(kVK_ANSI_W, flags: .maskCommand, to: orbit.processIdentifier) }",
    ],
    "Slice3Settings.swift": [
      "guard OrbitMenus.selectTab(SettingsLabels.tab(for: setting), in: window) else {",
      "if OrbitMenus.boolValue(control) != on, !OrbitMenus.press(control) {",
      "try Input.key(kVK_ANSI_A, flags: .maskCommand, to: pid)", "try Input.type(String(number), to: pid)",
      "try Input.type(entry, to: pid)", "try Input.key(kVK_Return, to: pid)",
    ],
  ]

  /// The four clips the driver copies (text, image, marked copy, large image) and the one launch, and A025's settings.
  static let writes: [String: [String]] = [
    "Slice3Settings.swift": ["try outbox.putBack(SavedSettingsState.restoredKeys.map { key in"],
    "Session.swift": ["return try outbox.write(item)", "let started = try outbox.write(item)"],
    "Slice3Driver.swift": ["try outbox.write(item)", "let started = try outbox.write(item)", "guard wait(5.0, until: { do { try outbox.reopen(); return true } catch { refusal = error; return false } }) else {"],
  ]

  private static let sends = [
    "Input.key(", "Input.hotkey(", "Input.type(", "Input.typeQuery(", "Input.typeThroughSession(", "Input.click(",
    "Input.rightClick(", "Input.aim(", "Input.movePointer(", "Input.sweepPointer(", "OrbitMenus.press(", "OrbitMenus.cancel(",
    "OrbitMenus.close(", "OrbitMenus.selectTab(", "outbox.switchSpace(", "outbox?.set(", "outbox.setFullScreen(", "outbox.write(", "outbox.reopen(", "outbox.openMenu(", "outbox.putBack(",
  ]

  private static func lines(_ text: String) -> [String] {
    text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
  }

  @Test("The list of events is complete, and nothing outside it sends one")
  func complete() throws {
    for (name, text) in try PrivacyTests.sources("orbit-acceptance") where name != "Events.swift" && name != "OrbitMenus.swift" {
      let found = Self.lines(text).filter { line in !line.hasPrefix("//") && Self.sends.contains(where: line.contains) }
      #expect(found.sorted() == ((Self.gated[name] ?? []) + (Self.free[name] ?? []) + (Self.writes[name] ?? [])).sorted(), "events in \(name)")
    }
  }

  @Test("Events on a clip are sent by the gate itself, with nothing between its last look and the event")
  func gatedEvents() throws {
    let all = try PrivacyTests.sources("orbit-acceptance")
    func text(_ name: String) throws -> String { try #require(all.first { $0.name == name }?.text) }
    let session = Self.lines(try text("Session.swift"))
    func before(_ line: String, in lines: [String]) throws -> [String] {
      let index = try #require(lines.firstIndex(of: line), "\(line)")
      return Array(lines[..<index].suffix(2))
    }
    #expect(try before("try Input.key(try key.keyCode, flags: modifiers.cgFlags, to: orbit.processIdentifier)", in: session).last
              == "try act(event) {")
    #expect(try before("try Input.click(at: clickAim.point, movement: movement, flags: modifiers.cgFlags)", in: session)
              == ["try confirm(clickAim, flags: modifiers.cgFlags)", "try act(.click(clickAim.place)) {"])
    #expect(session.contains("case .returnKey: .returnKey(item.id)") && session.contains("case .digit(let digit): .quickSlot(digit, item.id)"))
    #expect(try before("pressPinKey: { try Input.key(kVK_ANSI_P, flags: .maskCommand, to: pid) })", in: session).last
              == "guarded: { send in try act(.selected(item.id), send: send) },")
    let second = Self.lines(try text("Slice2Driver.swift"))
    let key = try #require(second.firstIndex { $0.hasPrefix("let send = {") })
    #expect(Array(second[(key + 1)...(key + 6)]) == [
      "if let event = ClipGuard.event(for: key, modifiers) {", "try act(event, send: send)", "} else {", "typed = \"\"", "try send()", "}",
    ])
    #expect(try before("try act(.click(target.place)) { try Input.rightClick(at: target.point) }", in: second).last == "try confirm(target)")
  }

  @Test("The gate's answer is final: `act` reports a refusal, and Ctrl-C or another copy ends the run")
  func refusalsAreKept() throws {
    let all = try PrivacyTests.sources("orbit-acceptance")
    let gate = try #require(all.first { $0.name == "ClickGuard.swift" }?.text)
    #expect(gate.contains("do { try ClipGuard.act(event, on: self, looks: looks, send: send) }"))
    #expect(gate.contains("catch let refusal as ClipGuard.Refusal { throw refused(refusal) }"))
    #expect(gate.contains("if refusal == .outsideCopy { outbox.noteOutsideCopy() }"))
    #expect(gate.components(separatedBy: "return ClickTarget.refusal(at: aim.point, index: aim.place.index, slot: aim.place.slot,").count == 2)
    #expect(gate.contains("try ClickTarget.confirm(settle: settle) { refusal(aim) }"))
    let first = try #require(all.first { $0.name == "Slice1Driver.swift" }?.text)
    #expect(first.contains("var interrupted: Bool { stopRequested || over != nil }"))
    let main = try #require(all.first { $0.name == "main.swift" }?.text)
    #expect(main.contains("} else if let reason = start.refusal {\n      record(CheckResult(id: id, status: .fail, reason: reason))"))
    #expect(main.contains("catch let error as DriverError { refusal = error.reason }"), "a refused start is reported for every check")
    #expect(main.contains("let refusal: String?") && main.contains("let start: RunStart"), "once refused it stays refused")
    let third = try #require(all.first { $0.name == "Slice3Driver.swift" }?.text)
    #expect(third.contains("    try outbox.prove()\n    runLoopPause(1.0)"), "a relaunched copy proves itself before the check goes on")
    #expect(main.contains("session.lookForOutsideCopy()\n      record(ClipGuard.apply(ended: session.over, to: judged))"))
    let session = try #require(all.first { $0.name == "Session.swift" }?.text)
    #expect(session.contains("ClipGuard.allowsPaste(of: armed.item, expectedChange: armed.changeCount,"))
    #expect(session.contains("Armed(window: window, changeCount: changeBefore + 1, app: app, field: field, item: item.id)"))
  }

  @Test("Only verified copies become the run's own")
  func createdItems() throws {
    for (name, text) in try PrivacyTests.sources("orbit-acceptance") {
      #expect(!text.contains("created.insert("), "\(name) must go through adoptOwnCaptures")
      #expect(text.components(separatedBy: "created.formUnion(").count == 1, "\(name)")
    }
  }

  @Test("The run's captures are found by time, pinned or not, on a made-up store")
  func capturedSince() throws {
    var db: OpaquePointer?
    #expect(sqlite3_open(":memory:", &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let setup = """
      CREATE TABLE item (id TEXT, panel TEXT, lastCopiedAt REAL, pinOrder INTEGER);
      INSERT INTO item VALUES ('old', 'text', 1, NULL), ('start', 'text', 2, NULL), ('oldpin', 'text', 1, 0),
        ('new', 'text', 3, NULL), ('newimage', 'images', 4, NULL), ('recopiedpin', 'images', 5, 1);
      """
    #expect(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK)
    var statement: OpaquePointer?
    #expect(sqlite3_prepare_v2(db, StoreQueries.capturedSince, -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_double(statement, 1, 2)
    var ids: Set<String> = []
    while sqlite3_step(statement) == SQLITE_ROW { ids.insert(String(cString: sqlite3_column_text(statement, 0))) }
    #expect(ids == ["new", "newimage", "recopiedpin"])
  }
}
