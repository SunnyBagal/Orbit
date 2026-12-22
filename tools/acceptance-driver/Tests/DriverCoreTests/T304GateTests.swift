import AcceptanceChecks
import CoreGraphics
@testable import DriverCore
import Testing

/// T304. Each test names what Orbit really has selected or on screen ("real" is Sunny's clip) and
/// asks whether the gate still sends. A failing test is a hole in the gate.
/// T311 changed two lines, marked below: T304 gave the gate the same input as in `control`, or
/// left out what the gate now asks for.
@MainActor
private final class Desk: ClipDesk {
  var created: Set<String> = ["mine"]
  var stopRequested = false
  var view: ClipGuard.StoreView
  var seen: ClipGuard.Shown
  var afterShown: () -> Void = {}
  init(_ view: ClipGuard.StoreView, _ seen: ClipGuard.Shown) { self.view = view; self.seen = seen }
  func shown() -> ClipGuard.Shown { defer { afterShown() }; return seen }
  func storeView() throws -> ClipGuard.StoreView { view }
  func adoptOwnCaptures() throws -> Bool { false }
  func pasteboardIsOurs() -> Bool { true }
  func settle() {}
  func sends(_ event: ClipGuard.Event) -> Bool {
    var sent = false
    try? ClipGuard.act(event, on: self, looks: 1) { sent = true }
    return sent
  }
}

@MainActor
@Suite("T304: ways past the gate")
struct T304GateTests {
  /// Orbit's store right after the run's first copy, with the history at its limit: the oldest clip was evicted.
  static let atLimit = ClipGuard.StoreView(
    text: .init(pins: [], unpinned: ["mine", "real", "old"]), images: .init(pins: [], unpinned: ["myimage", "realimage"]),
    slots: ["mine", "real", "old"], textItems: 3, captured: ["mine"])

  @Test("Control: an up-to-date list with the run's clip selected is sent")
  func control() { #expect(Desk(Self.atLimit, .init(selection: .row(0), textRows: 3)).sends(.selected(nil))) }

  @Test("At the history limit a stale list has the right number of rows: row 0 on screen is still the real clip")
  func staleAtLimit() {
    // On screen: real, old, older (3 rows). In the store: mine, real, old (3 rows).
    var full = Self.atLimit
    full.atLimit = true  // T311: the same store and screen as in `control`, so the store has to say it is full
    let desk = Desk(full, .init(selection: .row(0), textRows: 3))
    let place = ClipGuard.Place(id: "mine", index: 0, slot: 1, isTile: false)
    #expect(!desk.sends(.selected(nil)), "⌘⌫ or ⌘P would hit the real clip")
    #expect(!desk.sends(.click(place)), "a click or right-click would hit the real clip")
  }

  @Test("A stale image grid is not noticed at any history size")
  func staleTiles() {
    var view = Self.atLimit
    view.slots = ["myimage", "mine"]
    let desk = Desk(view, .init(selection: .tile(0), textRows: 3, tiles: .count(1)))  // T311: the grid says how many tiles it has
    desk.created = ["mine", "myimage"]
    // On screen: realimage first, since the grid hasn't loaded myimage yet. Nothing here could say so.
    #expect(!desk.sends(.click(.init(id: "myimage", index: 0, slot: 1, isTile: true))))
    #expect(!desk.sends(.returnKey("myimage")))
  }

  @Test("The selection moves while the store is being read")
  func movedSelection() {
    let desk = Desk(Self.atLimit, .init(selection: .row(0), textRows: 3))
    desk.afterShown = { desk.seen.selection = .row(1) }  // the pointer moved onto the real clip
    #expect(!desk.sends(.selected(nil)), "sent to the real clip")
  }

  @Test("Tiles that couldn't be read count as 'no tile selected', so the text row is taken")
  func unreadableTiles() {
    // OrbitAX.tiles returns [] when the image window can't be read; shown() turns that into .none.
    #expect(ClipGuard.selection(typed: "", queryLength: 0, rows: 3, tiles: 0, ours: [:], row: 0, tile: .none) == .unknown)
  }

  @Test("⌘1–⌘9 is sent without looking at Orbit's list")
  func quickSlotLooks() {
    var looked = false
    let desk = Desk(Self.atLimit, .init(selection: .unknown, textRows: 2))
    desk.afterShown = { looked = true }
    #expect(!desk.sends(.quickSlot(1, "mine")) || looked)
  }

  @Test("⌘P after an arrow key Orbit handles late")
  func lateArrow() throws {
    // Rows: Pins heading, realpin, mine (a pin), History heading, real. Orbit handles keys late.
    let rows = PinKeyGuard.TextRows(pins: ["realpin", "mine"], unpinned: ["real"])
    var row = 4, queue: [Int] = [], looks = 0, hit: String?
    func up() { row = row == 4 ? 2 : max(1, row - 1) }
    _ = try PinKeyGuard.press(
      item: "mine", driverItems: ["mine"], maxMoves: 6, pinCounts: { (2, 0) }, activateTextList: {}, rows: { rows },
      selectedRow: { looks += 1; if looks == 3, !queue.isEmpty { queue.removeFirst(); up() }; return row },
      move: { _ in queue.append(1) },
      pressPinKey: { queue.forEach { _ in up() }; hit = rows.itemID(atRow: row) })
    #expect(hit == nil || hit == "mine", "⌘P hit \(hit ?? "nothing")")
  }
}
