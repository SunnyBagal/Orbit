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
      try PinKeyGuard.press(
        item: item, driverItems: driverItems, maxMoves: rows.pins.count + 4,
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
}
