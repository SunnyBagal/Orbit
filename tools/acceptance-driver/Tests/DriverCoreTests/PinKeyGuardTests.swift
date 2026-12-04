import AcceptanceChecks
import DriverCore
import Foundation
import Testing

/// The ⌘P selection guard behind the driver's pin and unpin helpers (PR 149, finding 1 of
/// the verifier's review): ⌘P is sent only when the selected row is the driver's own item.
@Suite("Pin key selection guard")
struct PinKeyGuardTests {
  /// Two owner pins, one driver pin, then history: the driver's newest copy and an owner item.
  static let rows = PinKeyGuard.TextRows(pins: ["owner-pin-1", "owner-pin-2", "driver-pin"],
                                         unpinned: ["driver-new", "owner-item"])
  static let driver: Set<String> = ["driver-pin", "driver-new"]

  /// A fake text list: arrows move the selection (headings are skipped, as in Orbit), and
  /// every key is logged.
  final class FakeList {
    var rows: PinKeyGuard.TextRows
    var selected: Int?
    var arrowsMove = true
    var imagePins = 0
    var keys: [String] = []
    /// Applied after the first arrow: the list changing under the driver.
    var afterFirstMove: ((FakeList) -> Void)?

    init(rows: PinKeyGuard.TextRows, selected: Int?) {
      self.rows = rows
      self.selected = selected
    }

    func move(up: Bool) {
      keys.append(up ? "up" : "down")
      if arrowsMove, var row = selected {
        repeat { row += up ? -1 : 1 } while rows.itemID(atRow: row) == nil && row > 0 && row < 40
        selected = row
      }
      if let change = afterFirstMove {
        afterFirstMove = nil
        change(self)
      }
    }

    func press(_ item: String, driverItems: Set<String> = PinKeyGuardTests.driver) throws -> Bool {
      try outcome(item, driverItems: driverItems) == .pressed
    }

    func outcome(_ item: String, driverItems: Set<String> = PinKeyGuardTests.driver) throws -> PinKeyGuard.Outcome {
      try PinKeyGuard.press(
        item: item, driverItems: driverItems, maxMoves: rows.pins.count + 4,
        pinCounts: { (rows.pins.count, imagePins) },
        activateTextList: { keys.append("right") },
        rows: { rows },
        selectedRow: { selected },
        move: { move(up: $0) },
        pressPinKey: { keys.append("cmd-p@\(rows.itemID(atRow: selected) ?? "none")") })
    }
  }

  @Test("Display rows map to store IDs: headings and unknown rows map to nothing")
  func rowMapping() {
    let rows = Self.rows
    #expect(rows.itemID(atRow: 0) == nil)  // "Pins"
    #expect(rows.itemID(atRow: 1) == "owner-pin-1" && rows.itemID(atRow: 3) == "driver-pin")
    #expect(rows.itemID(atRow: 4) == nil)  // "History"
    #expect(rows.itemID(atRow: 5) == "driver-new" && rows.itemID(atRow: 6) == "owner-item")
    #expect(rows.itemID(atRow: 7) == nil && rows.itemID(atRow: nil) == nil && rows.itemID(atRow: -1) == nil)
    #expect(rows.row(of: "driver-pin") == 3 && rows.row(of: "driver-new") == 5 && rows.row(of: "missing") == nil)
    let noPins = PinKeyGuard.TextRows(pins: [], unpinned: ["a", "b"])
    #expect(noPins.itemID(atRow: 0) == "a" && noPins.row(of: "b") == 1 && noPins.itemID(atRow: 2) == nil)
  }

  @Test("Pinning the newest copy: ⌘P only after the selected row is that copy")
  func pinsConfirmedRow() throws {
    let list = FakeList(rows: Self.rows, selected: 5)
    #expect(try list.press("driver-new"))
    #expect(list.keys == ["right", "cmd-p@driver-new"])
  }

  @Test("Unpinning: the selection moves up to the driver's pin, then ⌘P")
  func unpinsAfterMoving() throws {
    let list = FakeList(rows: Self.rows, selected: 5)
    #expect(try list.press("driver-pin"))
    #expect(list.keys == ["right", "up", "cmd-p@driver-pin"])
  }

  @Test("Selection on a non-driver row that won't move: no ⌘P is sent")
  func stuckOnOwnerRow() throws {
    let list = FakeList(rows: Self.rows, selected: 2)  // an owner's pin
    list.arrowsMove = false
    #expect(try !list.press("driver-pin"))
    #expect(!list.keys.contains { $0.hasPrefix("cmd-p") })
  }

  @Test("The list changes under the driver: it reads the store again and presses only on the driver's row")
  func listChangedUnderTheDriver() throws {
    let list = FakeList(rows: Self.rows, selected: 5)
    // After the first ↑ an owner pin lands where the driver's pin was.
    list.afterFirstMove = { list in
      list.rows = PinKeyGuard.TextRows(pins: ["owner-pin-1", "owner-pin-2", "owner-new-pin", "driver-pin"],
                                       unpinned: ["driver-new", "owner-item"])
    }
    let pressed = try list.press("driver-pin")
    // Either it reaches the driver's pin at its new row, or it stops; it never presses on another row.
    #expect(list.keys.filter { $0.hasPrefix("cmd-p") }.allSatisfy { $0 == "cmd-p@driver-pin" })
    #expect(pressed == list.keys.contains("cmd-p@driver-pin"))
  }

  @Test("No selection, a heading, or an item that isn't the driver's: no ⌘P is sent")
  func refusals() throws {
    let none = FakeList(rows: Self.rows, selected: nil)
    #expect(try !none.press("driver-new"))
    #expect(!none.keys.contains { $0.hasPrefix("cmd-p") })

    let owner = FakeList(rows: Self.rows, selected: 2)
    #expect(try !owner.press("owner-pin-2"))  // selected, but not one of the driver's items
    #expect(owner.keys == ["right"])

    #expect(PinKeyGuard.step(selectedRow: 4, item: "driver-new", rows: Self.rows, driverItems: Self.driver) == .down)
    let headingTarget = PinKeyGuard.TextRows(pins: [], unpinned: [])
    #expect(PinKeyGuard.step(selectedRow: 0, item: "driver-new", rows: headingTarget, driverItems: Self.driver)
      == .refuse)
  }

  @Test("501 pins in either panel: no key at all is sent, not even the arrows")
  func overPinLimitSendsNoKey() throws {
    let manyPins = (1...501).map { "owner-pin-\($0)" } + ["driver-pin"]
    let text = FakeList(rows: PinKeyGuard.TextRows(pins: manyPins, unpinned: ["driver-new"]), selected: 503)
    guard case .overPinLimit(let reason) = try text.outcome("driver-new") else {
      Issue.record("501 text pins did not stop the guard")
      return
    }
    #expect(text.keys.isEmpty)
    #expect(reason.contains("more than 500 pins"))

    let images = FakeList(rows: Self.rows, selected: 5)
    images.imagePins = 501
    #expect(try images.outcome("driver-new") == .overPinLimit(reason))
    #expect(images.keys.isEmpty)

    #expect(PinKeyGuard.pinLimit == 500)
    #expect(PinKeyGuard.overPinLimit(textPins: 500, imagePins: 500) == nil)
    #expect(PinKeyGuard.overPinLimit(textPins: 501, imagePins: 0) == reason)
    #expect(PinKeyGuard.overPinLimit(textPins: 0, imagePins: 501) == reason)

    let atLimit = FakeList(rows: PinKeyGuard.TextRows(pins: Array(manyPins.dropFirst(2)), unpinned: ["driver-new"]),
                           selected: 502)
    #expect(try atLimit.press("driver-new"))  // 500 pins: modelled, so the guard runs as usual
    #expect(atLimit.keys == ["right", "cmd-p@driver-new"])
  }

  @Test("Item-changing keys are ⌘P, Delete and ⌥⌘↑/↓; navigation and Return are not")
  func itemChangingKeys() {
    #expect(PinKeyGuard.changesItems(.p, .command) && PinKeyGuard.changesItems(.delete, .command))
    #expect(PinKeyGuard.changesItems(.up, [.option, .command]) && PinKeyGuard.changesItems(.down, [.option, .command]))
    #expect(!PinKeyGuard.changesItems(.p, []) && !PinKeyGuard.changesItems(.up, []) && !PinKeyGuard.changesItems(.down, .option))
    #expect(!PinKeyGuard.changesItems(.returnKey, []) && !PinKeyGuard.changesItems(.right, []))
    #expect(!PinKeyGuard.changesItems(.escape, []) && !PinKeyGuard.changesItems(.y, .command))
  }

  @Test("Over the pin limit the check is skipped with the reason, whatever else it reported")
  func overPinLimitSkipsTheCheck() {
    let reason = try? #require(PinKeyGuard.overPinLimit(textPins: 501, imagePins: 0))
    let failed = CheckResult(id: "A019", status: .fail, reason: "setup: x", details: ["n": .int(1)], durationMs: 4)
    let skipped = PinKeyGuard.apply(refused: true, overPinLimit: reason, to: failed)
    #expect(skipped.status == .skipped && skipped.reason == reason)
    #expect(skipped.details == failed.details && skipped.durationMs == 4)
    #expect(PinKeyGuard.apply(refused: false, overPinLimit: nil, to: failed) == failed)
  }

  @Test("A refused ⌘P fails the check with the reason, even one that reported pass or skipped")
  func refusalFailsTheCheck() {
    let pass = CheckResult(id: "A003", status: .pass, reason: "ok", details: ["textPins": .int(3)], durationMs: 9)
    #expect(PinKeyGuard.apply(refused: false, to: pass) == pass)
    let failed = PinKeyGuard.apply(refused: true, to: pass)
    #expect(failed.status == .fail && failed.reason == PinKeyGuard.refusal)
    #expect(failed.details == pass.details && failed.durationMs == 9)
    let skipped = PinKeyGuard.apply(refused: true, to: .skipped("A020", "needs a separate owner run"))
    #expect(skipped.status == .fail && skipped.reason == PinKeyGuard.refusal)
    let already = PinKeyGuard.apply(refused: true, to: CheckResult(id: "A019", status: .fail, reason: "1 of 5 failed"))
    #expect(already.reason == "1 of 5 failed; " + PinKeyGuard.refusal)
  }

  @Test("Leftover synthetic pins are listed in the summary by label and search key")
  func leftoverSummary() {
    #expect(PinKeyGuard.leftoverLines([]).isEmpty)
    let lines = PinKeyGuard.leftoverLines([("pinb", "tag-pinb"), ("pina", "tag-pina")])
    #expect(lines.count == 3 && lines[0].hasPrefix("Synthetic pins left in Orbit (2)"))
    #expect(lines[1] == "  pina: tag-pina" && lines[2] == "  pinb: tag-pinb")
  }

  @Test("The driver sends ⌘P from one place, inside the selection guard")
  func oneGuardedPinKey() throws {
    let session = try #require(try PrivacyTests.sources("orbit-acceptance").first { $0.name == "Session.swift" }?.text)
    #expect(session.components(separatedBy: "kVK_ANSI_P").count - 1 == 1)
    let guardCall = try #require(session.range(of: "try PinKeyGuard.press("))
    let key = try #require(session.range(of: "pressPinKey: { try Input.key(kVK_ANSI_P"))
    #expect(guardCall.lowerBound < key.lowerBound)
    #expect(!session.contains("restorePins"))
    #expect(session.contains("throw DriverError(PinKeyGuard.refusal)"))
  }

  @Test("Every row action checks the pin limit before it sends anything")
  func pinLimitBeforeRowActions() throws {
    let all = try PrivacyTests.sources("orbit-acceptance")
    func body(_ file: String, from start: String, length: Int = 400) throws -> Substring {
      let text = try #require(all.first { $0.name == file }?.text)
      let range = try #require(text.range(of: start), "\(start) in \(file)")
      return text[range.lowerBound...].prefix(length)
    }
    // Row clicks (writes and the menu): `point(for:in:)` checks first.
    #expect(try body("Slice1Driver.swift", from: "func point(for spot:").contains("try requireModelledRows()"))
    let menu = try body("Slice2Driver.swift", from: "func contextMenu(on spot:", length: 1600)
    let menuCheck = try #require(menu.range(of: "try requireModelledRows()"))
    let rightClick = try #require(menu.range(of: "Input.rightClick("))
    #expect(menuCheck.lowerBound < rightClick.lowerBound)
    // ⌘P, Delete and ⌥⌘↑/↓ from the checks.
    #expect(try body("Slice2Driver.swift", from: "func sendKey(_ key: PanelKey")
      .contains("if PinKeyGuard.changesItems(key, modifiers) { try requireModelledRows() }"))
    // The pin helpers: the guard reads both panels' pin counts before any key.
    #expect(try body("Session.swift", from: "try PinKeyGuard.press(")
      .contains("pinCounts: { (try store.pinCount(panel: Panel.text.rawValue), try store.pinCount(panel: Panel.images.rawValue)) }"))
  }
}
