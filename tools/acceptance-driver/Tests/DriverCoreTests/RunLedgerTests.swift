@testable import DriverCore
import Testing

/// A made-up store that notes the order of reads. `copyOn` lands a copy just before that read.
private final class FakeStore: ClipStoreReads {
  struct Broken: Error {}
  var items: [(id: String, time: Double)] = [("old", 10)]
  var marked = 0
  var broken = false
  var reads: [String] = []
  var copyOn: String?

  private func note(_ read: String) throws {
    if broken { throw Broken() }
    if read == copyOn { copyOn = nil; items.insert(("real", 99), at: 0) }
    reads.append(read)
  }
  func newestCopyTime() throws -> Double? { try note("newest"); return items.map(\.time).max() }
  func pinnedIDs(panel: String) throws -> [String] { try note("pins"); return [] }
  func unpinnedIDs(panel: String) throws -> [String] { try note("unpinned"); return panel == "text" ? items.map(\.id) : [] }
  func quickSlotIDs() throws -> [String] { try note("slots"); return items.map(\.id) }
  func itemCount(panel: String) throws -> Int { try note("count"); return panel == "text" ? items.count : 0 }
  func capturedIDs(after time: Double) throws -> [String] { try note("captured"); return items.filter { $0.time > time }.map(\.id) }
  func markedItems(_ key: String) throws -> Int { try note("marked"); return marked }
}

/// The wiring T304 broke without a test noticing (its driver bugs d10 to d14).
@Suite("Which copies and which pasteboard are the run's")
struct RunLedgerTests {
  private func begun(_ store: FakeStore, change: Int = 5) throws -> RunLedger {
    var ledger = RunLedger()
    try ledger.begin(store, change: change)
    return ledger
  }

  @Test("d10, d11: only the run's last write, or Orbit's write of one of its items, is the run's pasteboard")
  func pasteboard() throws {
    var ledger = try begun(FakeStore())
    func ours(_ change: Int, _ marker: String?) -> Bool { ledger.pasteboardIsOurs(created: ["mine"], change: { change }, marker: { marker }) }
    #expect(ours(5, nil))
    #expect(!ours(6, nil) && !ours(4, nil), "any later or earlier pasteboard")
    #expect(!ours(6, "real"), "marked, but not an item of the run")
    #expect(ours(6, "mine") && ours(6, nil), "Orbit's own write is noted")
    var reads = [7, 8]
    let whileReading = ledger.pasteboardIsOurs(created: ["mine"], change: { reads.removeFirst() }, marker: { "mine" })
    #expect(!whileReading, "changed while reading")
  }

  @Test("The pasteboard is emptied at the end only when a clip of the run is on it, never what was there before")
  func clearing() throws {
    var ledger = try begun(FakeStore())
    func own(_ change: Int) -> Bool { ledger.holdsOwnClip(created: ["mine"], change: { change }, marker: { nil }) }
    #expect(!own(5), "the run never wrote")
    ledger.ownChange = 6
    #expect(own(6))
    #expect(!own(7), "someone else's copy")
  }

  @Test("d12: captures are read last, so a copy during any other read is seen")
  func capturesLast() throws {
    for read in ["pins", "unpinned", "slots", "count", "captured"] {
      let store = FakeStore()
      let ledger = try begun(store)
      store.reads = []
      store.copyOn = read
      #expect(try ledger.storeView(store, historyLimit: 1_000).captured == ["real"], "\(read)")
      #expect(store.reads.last == "captured" && store.reads.filter { $0 == "captured" }.count == 1)
    }
  }

  @Test("d13: the run starts at the store's newest copy, so every later one is seen and no older one is")
  func start() throws {
    let store = FakeStore()
    let ledger = try begun(store)
    #expect(ledger.startedAfter == 10)
    #expect(try ledger.storeView(store, historyLimit: 1_000).captured.isEmpty)
    store.items.insert(("later", 10.001), at: 0)
    #expect(try ledger.storeView(store, historyLimit: 1_000).captured == ["later"])
    let empty = FakeStore()
    empty.items = []
    #expect(try begun(empty).startedAfter == 0)
  }

  @Test("A full history is noted, pins and images included")
  func limit() throws {
    let store = FakeStore()
    let ledger = try begun(store)
    #expect(try ledger.storeView(store, historyLimit: 1).atLimit && !ledger.storeView(store, historyLimit: 2).atLimit)
  }

  @Test("Own captures: all or nothing, and none when a copy lands during the look")
  func ownCaptures() throws {
    let store = FakeStore()
    let ledger = try begun(store)
    store.items += [("a", 11), ("picture", 12)]
    store.marked = 1
    #expect(try ledger.ownCaptures(store, images: ["picture"], marker: "k") == ["a", "picture"])
    #expect(try ledger.ownCaptures(store, images: [], marker: "k") == nil)
    store.copyOn = "marked"
    #expect(try ledger.ownCaptures(store, images: ["picture"], marker: "k") == nil)
  }

  @MainActor
  private final class Desk: ClipDesk {
    let store = FakeStore()
    var ledger = RunLedger()
    var created: Set<String> = []
    var stopRequested = false
    func shown() -> ClipGuard.Shown { .init(selection: .unknown, textRows: nil) }
    func storeView() throws -> ClipGuard.StoreView { try ledger.storeView(store, historyLimit: 1_000) }
    func adoptOwnCaptures() throws -> Bool { false }
    func pasteboardIsOurs() -> Bool { true }
    func settle() {}
  }

  @Test("d14: after a check a copy, or a store that can't be read, counts as outside; Ctrl-C alone doesn't")
  @MainActor
  func afterACheck() throws {
    let desk = Desk()
    try desk.ledger.begin(desk.store, change: 0)
    #expect(!ClipGuard.sawOutsideCopy(on: desk))
    desk.stopRequested = true
    #expect(!ClipGuard.sawOutsideCopy(on: desk))
    desk.stopRequested = false
    desk.store.broken = true
    #expect(ClipGuard.sawOutsideCopy(on: desk))
    desk.store.broken = false
    desk.store.items.append(("real", 11))
    #expect(ClipGuard.sawOutsideCopy(on: desk))
  }

  @Test("The driver takes every one of these answers from here")
  func wiring() throws {
    let all = try PrivacyTests.sources("orbit-acceptance")
    let gate = try #require(all.first { $0.name == "ClickGuard.swift" }?.text), session = try #require(all.first { $0.name == "Session.swift" }?.text)
    #expect(gate.contains("func storeView() throws -> ClipGuard.StoreView { try ledger.storeView(store, historyLimit: historyLimit) }"))
    #expect(gate.contains("ledger.pasteboardIsOurs(created: created, change: { board.changeCount }, marker: currentMarkerID)"))
    #expect(gate.contains("if ClipGuard.sawOutsideCopy(on: self) { outsideCopy = true }"))
    #expect(gate.contains("guard let captured = try ledger.ownCaptures(store, images: createdImages,"))
    #expect(gate.contains("tiles: tiles.map { .count($0.count) } ?? .unread)"))
    #expect(session.contains("try ledger.begin(store, change: board.changeCount)"))
  }

  @Test("Tiles: the selected one, none, or unreadable when the grid or any tile doesn't say")
  func tileSelection() {
    #expect(ClipGuard.TileSelection([false, true]) == .tile(1) && ClipGuard.TileSelection([false, false]) == .none)
    #expect(ClipGuard.TileSelection(nil) == .unreadable && ClipGuard.TileSelection([false, nil]) == .unreadable)
  }

  @Test("The grid is current when it shows every image, or as many as fit")
  func grid() {
    func view(_ images: Int) -> ClipGuard.StoreView {
      .init(text: .init(pins: [], unpinned: []), images: .init(pins: [], unpinned: []), slots: [], textItems: 0, captured: [], imageItems: images)
    }
    #expect(view(3).shows(.count(3)) && !view(3).shows(.count(2)) && !view(3).shows(.count(4)) && !view(3).shows(.unread))
    #expect(view(30).shows(.count(12)) && !view(30).shows(.count(8)))
  }
}
