import AcceptanceChecks
import CoreGraphics
@testable import DriverCore
import Testing

/// A made-up Orbit: its store in display order, the row it shows as selected, and a hook that lets
/// another copy land, or Ctrl-C arrive, at any point while the gate is looking.
@MainActor
private final class FakeOrbit: ClipDesk {
  enum Look: CaseIterable { case shown, store, pasteboard }

  var created: Set<String> = []
  var stopRequested = false
  var pins: [String] = []
  var texts: [String] = []
  var imagePins: [String] = []
  var images: [String] = []
  /// Newest first, across both panels.
  var newest: [String] = []
  var captured: [String] = []
  var selection = ClipGuard.Selection.unknown
  /// Rows on screen while the list still shows an older store.
  var staleRows: Int?
  var foreignChange = false
  /// The run's copies that aren't in `created` yet.
  var unlisted: Set<String> = []
  var onLook: (Look) -> Void = { _ in }
  var onSettle: () -> Void = {}
  private(set) var settles = 0

  /// A history of someone's own clips from before the run, then the run's newest text item, "mine".
  init(pins: [String] = [], mine: Bool = true) {
    self.pins = pins
    texts = ["old1", "old2", "old3"]
    images = ["oldimage"]
    newest = ["old1", "oldimage", "old2", "old3"]
    if mine { copy("mine") }
    selection = .row(firstRow)
  }

  var firstRow: Int { TextRows.firstHistoryRow(pinCount: pins.count) }

  func copy(_ id: String, image: Bool = false, own: Bool = true) {
    if image { images.insert(id, at: 0) } else { texts.insert(id, at: 0) }
    newest.insert(id, at: 0)
    captured.insert(id, at: 0)
    if own { created.insert(id) } else { foreignChange = true }
  }

  var view: ClipGuard.StoreView {
    .init(text: .init(pins: pins, unpinned: texts), images: .init(pins: imagePins, unpinned: images),
          slots: Array(newest.prefix(9)), textItems: pins.count + texts.count, captured: captured)
  }

  func shown() -> ClipGuard.Shown {
    defer { onLook(.shown) }
    return .init(selection: selection, textRows: staleRows ?? view.textRows)
  }
  func storeView() throws -> ClipGuard.StoreView {
    defer { onLook(.store) }
    return view
  }
  func adoptOwnCaptures() throws -> Bool {
    guard Set(captured).subtracting(created).isSubset(of: unlisted) else { return false }
    created.formUnion(captured)
    return true
  }
  func pasteboardIsOurs() -> Bool {
    defer { onLook(.pasteboard) }
    return !foreignChange
  }
  func settle() {
    settles += 1
    onSettle()
  }

  /// What `act` threw, or nil when the event was sent.
  func refusal(of event: ClipGuard.Event, looks: Int = 1) -> ClipGuard.Refusal? {
    var sent = 0
    do {
      try ClipGuard.act(event, on: self, looks: looks) { sent += 1 }
      #expect(sent == 1)
      return nil
    } catch {
      #expect(sent == 0, "refused, but still sent")
      return error as? ClipGuard.Refusal
    }
  }
}

@MainActor
@Suite("The gate before every event that can act on a clip")
struct ClipGuardTests {
  static let text = CGRect(x: 756, y: 37, width: 440, height: 473)
  static let images = CGRect(x: 316, y: 37, width: 440, height: 473)

  private static func row(_ orbit: FakeOrbit) -> ClipGuard.Place {
    .init(id: "mine", index: orbit.firstRow, slot: 1, isTile: false)
  }

  /// Every event the driver sends, aimed at "mine", the run's newest text item.
  private static func events(_ orbit: FakeOrbit) -> [ClipGuard.Event] {
    [.noClip, .selected(nil), .selected("mine"), .returnKey(nil), .returnKey("mine"), .quickSlot(1, "mine"),
     .click(row(orbit)), .menuEntry(row(orbit))]
  }

  @Test("With nothing but the run's own copies, every event on the run's item is sent", arguments: [[], ["p1", "p2", "p3"]])
  func ownItems(pins: [String]) {
    let orbit = FakeOrbit(pins: pins)
    for event in Self.events(orbit) { #expect(orbit.refusal(of: event) == nil, "\(event)") }
  }

  // MARK: Finding 1 (T276's repro)

  @Test("A newer real clip in the item's place looks right under the pointer, and is still refused", arguments: [0, 3])
  func newerText(pins: Int) {
    let orbit = FakeOrbit(pins: (0..<pins).map { "p\($0)" })
    let place = Self.row(orbit)
    orbit.copy("real", own: false)
    let frame = ClassicRows.frame(row: place.index, panel: Self.text)
    let seen = ClickTarget.Seen(index: place.index, frame: frame, badges: [1])
    #expect(ClickTarget.refusal(at: frame.center, index: place.index, slot: 1, list: ClassicPanel.textList(in: Self.text),
                                seen: seen) == nil, "place and badge agree: only the store can tell")
    #expect(orbit.refusal(of: .click(place)) == .outsideCopy)
    #expect(orbit.refusal(of: .menuEntry(place)) == .outsideCopy, "Delete in the menu")
  }

  @Test("A newer real image in the tile's place is refused")
  func newerImage() {
    let orbit = FakeOrbit()
    orbit.copy("picture", image: true)
    let place = ClipGuard.Place(id: "picture", index: 0, slot: 1, isTile: true)
    #expect(orbit.refusal(of: .click(place)) == nil)
    orbit.copy("real", image: true, own: false)
    #expect(orbit.refusal(of: .click(place)) == .outsideCopy)
  }

  @Test("A click needs the item still in its place and in its quick slot, whoever made the others")
  func movedItem() {
    let orbit = FakeOrbit()
    let place = Self.row(orbit)
    orbit.copy("later")
    #expect(orbit.refusal(of: .click(place)) == .notOurs)
    #expect(orbit.refusal(of: .menuEntry(place)) == .notOurs)
    let pictured = FakeOrbit()
    pictured.copy("picture", image: true)
    #expect(pictured.refusal(of: .click(Self.row(pictured))) == .notOurs, "same row, but ⌘1 is another item")
    #expect(FakeOrbit().refusal(of: .click(.init(id: "mine", index: 0, slot: nil, isTile: false))) == .notOurs)
  }

  // MARK: Findings 1 to 3: another copy at any moment

  @Test("A copy that lands while the gate is looking stops every event")
  func copyWhileLooking() {
    for look in [FakeOrbit.Look.shown, .store] {
      for index in Self.events(FakeOrbit()).indices {
        let orbit = FakeOrbit()
        let event = Self.events(orbit)[index]
        if look == .shown, [.noClip, .quickSlot(1, "mine"), .menuEntry(Self.row(orbit))].contains(event) { continue }
        orbit.onLook = { if $0 == look, !orbit.captured.contains("real") { orbit.copy("real", own: false) } }
        #expect(orbit.refusal(of: event) == .outsideCopy, "\(event) after \(look)")
      }
    }
  }

  @Test("A copy Orbit hasn't stored yet stops every event: a Return waits for it and would paste it")
  func pendingCopy() {
    let orbit = FakeOrbit()
    orbit.foreignChange = true
    for event in Self.events(orbit) { #expect(orbit.refusal(of: event) == .outsideCopy, "\(event)") }
  }

  @Test("A stored copy stops every event even when the pasteboard already holds the run's own write again")
  func overwrittenCopy() {
    let orbit = FakeOrbit()
    orbit.copy("real", own: false)
    orbit.foreignChange = false
    for event in Self.events(orbit) { #expect(orbit.refusal(of: event) == .outsideCopy, "\(event)") }
  }

  @Test("An old clip that was copied or pinned again counts as another copy")
  func recopied() {
    let orbit = FakeOrbit(pins: ["p1"])
    orbit.captured.append("p1")
    #expect(orbit.refusal(of: .selected("mine")) == .outsideCopy)
  }

  // MARK: Findings 2 and 3: what the key would act on

  @Test("With no copy of the run on top, no key, click or menu acts on the newest real clip")
  func oldClips() {
    let orbit = FakeOrbit(mine: false)
    orbit.created = ["gone"]
    let place = ClipGuard.Place(id: "old1", index: 0, slot: 1, isTile: false)
    for event in [ClipGuard.Event.selected(nil), .returnKey(nil), .quickSlot(1, "old1"), .click(place), .menuEntry(place)] {
      #expect(orbit.refusal(of: event) == .notOurs, "\(event)")
    }
    #expect(orbit.refusal(of: .noClip) == nil)
  }

  @Test("A real row or tile that the pointer selected is refused, by any key")
  func strayedSelection() {
    let orbit = FakeOrbit()
    for selection in [ClipGuard.Selection.row(1), .tile(0), .row(40), .unknown] {
      orbit.selection = selection
      for event in [ClipGuard.Event.selected(nil), .returnKey(nil), .returnKey("mine")] {
        #expect(orbit.refusal(of: event) == .notOurs, "\(event) on \(selection)")
      }
    }
  }

  @Test("Return also needs the store's newest item to be the run's, since Orbit pastes that one")
  func returnTakesTheNewest() {
    let orbit = FakeOrbit()
    orbit.newest = ["old1", "mine"]
    #expect(orbit.refusal(of: .returnKey(nil)) == .notOurs)
    #expect(orbit.refusal(of: .selected(nil)) == nil, "⌘P and ⌘⌫ act on the selected row alone")
  }

  @Test("A list that still shows an older store is refused: its first row is a real clip")
  func staleList() {
    let orbit = FakeOrbit()
    orbit.staleRows = 3
    for event in [ClipGuard.Event.selected(nil), .returnKey("mine"), .click(Self.row(orbit))] {
      #expect(orbit.refusal(of: event) == .notOurs, "\(event)")
    }
    let view = FakeOrbit(pins: ["p1", "p2"]).view
    #expect(view.textRows == 8, "two pins, four texts, two headings")
    #expect(ClipGuard.StoreView(text: .init(pins: ["p1"], unpinned: []), images: .init(pins: [], unpinned: []), slots: [],
                                textItems: 1, captured: []).textRows == 2, "no History heading without history")
  }

  @Test("An event for one of the run's items is not sent to another of them")
  func wrongOwnItem() {
    let orbit = FakeOrbit()
    orbit.copy("later")
    #expect(orbit.refusal(of: .returnKey("mine")) == .notOurs)
    #expect(orbit.refusal(of: .selected("mine")) == .notOurs)
    #expect(orbit.refusal(of: .quickSlot(1, "mine")) == .notOurs)
    #expect(orbit.refusal(of: .quickSlot(2, "mine")) == nil)
    #expect(orbit.refusal(of: .quickSlot(12, "mine")) == .notOurs)
  }

  @Test("⌥⌘↑/↓ need both pins that trade places to be the run's")
  func movePins() {
    let orbit = FakeOrbit(pins: ["real", "a", "b"])
    orbit.created.formUnion(["a", "b"])
    orbit.selection = .row(3)
    #expect(orbit.refusal(of: .movePin(up: true)) == nil && orbit.refusal(of: .movePin(up: false)) == nil)
    orbit.selection = .row(2)
    #expect(orbit.refusal(of: .movePin(up: true)) == .notOurs, "would move the real pin down")
    #expect(orbit.refusal(of: .movePin(up: false)) == nil)
    for selection in [ClipGuard.Selection.row(1), .row(orbit.firstRow), .tile(0), .unknown] {
      orbit.selection = selection
      #expect(orbit.refusal(of: .movePin(up: false)) == .notOurs, "\(selection)")
    }
  }

  @Test("Each panel key goes through the gate as what it does; only Esc is free")
  func panelKeys() {
    #expect(ClipGuard.event(for: .escape, []) == nil)
    for modifiers in [KeyModifiers.shift, .command, []] { #expect(ClipGuard.event(for: .returnKey, modifiers) == .returnKey(nil)) }
    #expect(ClipGuard.event(for: .p, .command) == .selected(nil) && ClipGuard.event(for: .delete, .command) == .selected(nil))
    #expect(ClipGuard.event(for: .space, []) == .selected(nil) && ClipGuard.event(for: .y, .command) == .selected(nil))
    #expect(ClipGuard.event(for: .up, [.option, .command]) == .movePin(up: true))
    #expect(ClipGuard.event(for: .down, [.option, .command]) == .movePin(up: false))
    for key in [PanelKey.left, .right, .up, .down] { #expect(ClipGuard.event(for: key, []) == .noClip) }
  }

  // MARK: What is selected

  private func selected(typed: String = "", length: Int? = 0, rows: Int? = 4, tiles: Int = 1, row: Int? = 0,
                        tile: ClipGuard.TileSelection = .none) -> ClipGuard.Selection {
    ClipGuard.selection(typed: typed, queryLength: length, rows: rows, tiles: tiles, ours: ["tag-a": "a"], row: row, tile: tile)
  }

  @Test("The selection is the tile, else the row; a query counts only once it arrived and matches one item of the run")
  func selection() {
    #expect(selected() == .row(0) && selected(length: nil) == .row(0) && selected(tile: .tile(2)) == .tile(2))
    #expect(selected(row: nil) == .unknown && selected(rows: nil) == .unknown && selected(tile: .unreadable) == .unknown)
    #expect(selected(typed: "tag-a", length: 5, rows: 1, tiles: 0) == .result("a"))
    #expect(selected(typed: "tag-a", length: 5, rows: 2, tiles: 0) == .unknown, "more than the item")
    #expect(selected(typed: "tag-a", length: 5, rows: 1, tiles: 1) == .unknown)
    #expect(selected(typed: "tag-a", length: 3, rows: 1, tiles: 0) == .unknown, "half typed")
    #expect(selected(typed: "tag-a", length: nil, rows: 1, tiles: 0) == .unknown)
    #expect(selected(typed: "tag-b", length: 5, rows: 1, tiles: 0) == .unknown, "not a key of the run")
    #expect(selected(typed: "zqjx", length: 4, rows: 0, tiles: 0, row: nil) == .nothing)
    #expect(selected(typed: "zqjx", length: 0) == .row(0), "the query never arrived (A015): the newest clip is selected")
  }

  @Test("Return on a query: sent for the run's one match or for none, refused when the query didn't arrive")
  func queries() {
    let orbit = FakeOrbit(mine: false)
    orbit.selection = .nothing
    #expect(orbit.refusal(of: .returnKey(nil)) == nil)
    #expect(orbit.refusal(of: .returnKey("mine")) == .notOurs)
    orbit.selection = .row(0)
    #expect(orbit.refusal(of: .returnKey(nil)) == .notOurs)
    let decoyed = FakeOrbit()
    decoyed.copy("decoy")
    decoyed.selection = .result("mine")
    #expect(decoyed.refusal(of: .returnKey("mine")) == nil)
    #expect(decoyed.refusal(of: .returnKey("decoy")) == .notOurs)
  }

  // MARK: Finding 8, waiting and the end of the run

  @Test("Ctrl-C at any point while the gate is looking stops every event, a passing check included")
  func interrupted() {
    for look in FakeOrbit.Look.allCases {
      let orbit = FakeOrbit()
      orbit.onLook = { if $0 == look { orbit.stopRequested = true } }
      #expect(orbit.refusal(of: .click(Self.row(orbit)), looks: 5) == .interrupted, "\(look)")
      #expect(orbit.settles == 0)
    }
    let stopped = FakeOrbit()
    stopped.stopRequested = true
    for event in Self.events(stopped) { #expect(stopped.refusal(of: event) == .interrupted) }
  }

  @Test("Lists that are still filling get another look; another copy ends it at once")
  func settling() {
    let filling = FakeOrbit()
    filling.selection = .unknown
    filling.onSettle = { if filling.settles == 3 { filling.selection = .row(0) } }
    #expect(filling.refusal(of: .returnKey("mine"), looks: 10) == nil && filling.settles == 3)
    let never = FakeOrbit()
    never.selection = .unknown
    #expect(never.refusal(of: .returnKey("mine"), looks: 4) == .notOurs && never.settles == 3)
    let copied = FakeOrbit()
    copied.selection = .unknown
    copied.onSettle = { copied.copy("real", own: false) }
    #expect(copied.refusal(of: .returnKey("mine"), looks: 10) == .outsideCopy && copied.settles == 1)
  }

  @Test("The run's own copies that weren't listed yet are adopted; one stranger among them is not")
  func adoption() {
    let orbit = FakeOrbit()
    orbit.copy("late", own: false)
    orbit.foreignChange = false
    orbit.unlisted = ["late"]
    #expect(orbit.refusal(of: .returnKey("late")) == nil && orbit.created.contains("late"))
    #expect(ClipGuard.allOurs(captured: ["a", "b", "i"], images: ["i"], marked: 2))
    #expect(!ClipGuard.allOurs(captured: ["a", "b", "real"], images: [], marked: 2))
    #expect(!ClipGuard.allOurs(captured: ["a", "real", "i"], images: ["i"], marked: 1))
    #expect(ClipGuard.allOurs(captured: [], images: [], marked: 0))
  }

  @Test("Orbit's ⌘V passes only with the one expected write, marked as the item under test")
  func pasteMarker() {
    func allows(_ changes: [Int], marker: String?) -> Bool {
      var reads = changes
      return ClipGuard.allowsPaste(of: "mine", expectedChange: 7, change: { reads.removeFirst() }, marker: { marker })
    }
    #expect(allows([7, 7], marker: "mine"))
    #expect(!allows([7, 7], marker: "real") && !allows([7, 7], marker: nil))
    #expect(!allows([8, 8], marker: "mine") && !allows([7, 8], marker: "mine"), "changed while reading the marker")
  }

  @Test("A check during which another copy happened never passes, and says to run again")
  func result() {
    #expect(ClipGuard.outsideCopy == "another copy happened, run again")
    let pass = CheckResult(id: "A004", status: .pass, reason: "150/150", details: ["n": .int(1)], durationMs: 5)
    #expect(ClipGuard.apply(outsideCopy: false, to: pass) == pass)
    let failed = ClipGuard.apply(outsideCopy: true, to: pass)
    #expect(failed.status == .fail && failed.reason == ClipGuard.outsideCopy && failed.details == pass.details)
    let already = ClipGuard.apply(outsideCopy: true, to: CheckResult(id: "A004", status: .fail, reason: "1 of 5 failed"))
    #expect(already.reason == "1 of 5 failed; " + ClipGuard.outsideCopy)
    #expect(ClipGuard.apply(outsideCopy: true, to: already) == already)
    #expect(ClipGuard.apply(outsideCopy: true, to: .skipped("A028", "x")).status == .skipped)
  }
}
