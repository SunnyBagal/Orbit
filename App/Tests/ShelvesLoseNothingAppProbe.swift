import AppKit
import ClipCore
import SQLite3
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Shelves, pins and checked clips lose nothing by a quick key: ⌘⌫ twice on the same selection can be undone,
/// ⌘⌫ on another choice meanwhile waits and says so, a key while a shelf still looks for the clip it was opened on
/// reaches no other clip, a pin that is gone is neither shown nor queued, and only the clip shown as the next
/// one is copied or pasted. Synthetic clips, own stores and defaults, offscreen.
@main @MainActor
enum ShelvesLoseNothingAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  @MainActor final class Rig {
    let folder: URL, store: ClipStore, library = LibraryWindow(), model: LibraryViewModel, controller: OrbitLibraryViewController
    var ids: [ItemID] = []

    init(_ defaults: UserDefaults, clips: Int) throws {
      folder = try makeTemporaryStoreDirectory("shelves-lose-nothing")
      store = try ClipStore(directory: folder)
      for n in 1...clips {
        let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("Synthetic line \(n)"))])
        let context = CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date(timeIntervalSince1970: 1_765_600_000 + Double(n)))
        guard case .stored(let id) = try store.ingest(snapshot, context: context) else { throw Failure(what: "a clip wasn't stored") }
        ids.insert(id, at: 0)
      }
      library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
      guard let model = library.activeModel, let controller = library.probeController else { throw Failure(what: "no Library") }
      (self.model, self.controller) = (model, controller)
      library.activeWindow?.setContentSize(NSSize(width: 1250, height: 815))
    }

    func wait(_ what: String, seconds: Double = 10, _ ok: () -> Bool) async throws {
      let end = ContinuousClock.now + .seconds(seconds)
      while ContinuousClock.now < end { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
      throw Failure(what: "timed out: " + what)
    }
    var stored: Int { ids.filter { (try? store.summary($0)) != nil }.count }
    func page<V: NSView>(_ type: V.Type) -> V? {
      func search(_ view: NSView) -> V? { view as? V ?? view.subviews.lazy.compactMap(search).first }
      return library.activeWindow?.contentView.flatMap(search)
    }
  }

  /// The order in which the two reads end is up to the machine, so three rounds.
  static func deleteTwice(_ defaults: UserDefaults) async throws {
    for round in 1...3 {
      let rig = try Rig(defaults, clips: 300)
      defer { rig.library.close() }
      try await rig.wait("the first page") { rig.model.items.count == 50 }
      while rig.model.items.count < 300 {
        let before = rig.model.items.count
        rig.model.loadMore()
        try await rig.wait("the next page") { rig.model.items.count > before && !rig.model.isLoadingMore }
      }
      for row in 20..<270 { rig.model.toggleMark(rig.model.items[row]) }
      rig.model.deletePickedByKey()
      rig.model.deletePickedByKey()
      try await rig.wait("the delete") { rig.model.canUndoDelete }
      try await Task.sleep(for: .milliseconds(500))
      check(rig.stored == 50, "control, round \(round): 250 clips are out of the history", "\(rig.stored) left")
      check(rig.model.statusBanner?.isUndoDelete == true, "⌘⌫ twice, round \(round): Undo is on offer")
      _ = rig.model.undoPendingDelete()
      try await Task.sleep(for: .milliseconds(500))
      check(rig.stored == 300, "⌘⌫ twice, round \(round): Undo brings every clip back", "\(rig.stored) of 300")
    }
  }

  static func deleteWhileLooking(_ defaults: UserDefaults) async throws {
    let rig = try Rig(defaults, clips: 300), hub = OrbitWorkspace.shared
    defer { rig.library.close() }
    let shelf = Shelf(id: UUID(), tint: .blue, group: "Personal", name: "Synthetic"), wanted = rig.ids[290]
    hub.update { record in
      record.shelves = [shelf]
      for id in rig.ids { record.add(id.rawValue, to: shelf.id) }
    }
    rig.model.selectSection(.tool(.shelves))
    try await Task.sleep(for: .milliseconds(300))
    // The first page has chosen a clip, and the one that was asked for isn't read yet.
    var early = 0
    let draw = rig.model.onChange
    rig.model.onChange = { kind in
      draw?(kind)
      guard rig.model.focusWanted == wanted, let chosen = rig.model.selectedID, chosen != wanted, rig.model.showsCurrentView, early == 0 else { return }
      early += 1
      rig.model.deletePickedByKey()
    }
    rig.controller.openShelf(shelf.id, focusing: wanted)
    try await rig.wait("the clip that was asked for") { rig.model.focusWanted == nil }
    try await Task.sleep(for: .milliseconds(300))
    check(early == 1, "control: ⌘⌫ came while the shelf was looking", "\(early) times")
    check(rig.stored == 300 && !rig.model.canUndoDelete, "⌘⌫ while the shelf is looking deletes nothing", "\(rig.stored) of 300")
    check(rig.model.selectedID == wanted, "the clip that was asked for is chosen")
    rig.model.deletePickedByKey()
    try await Task.sleep(for: .milliseconds(200))
    check(rig.stored == 299 && (try? rig.store.summary(wanted)) == nil, "control: then ⌘⌫ deletes that clip", "\(rig.stored) of 300")
    _ = rig.model.undoPendingDelete()
    hub.update { $0.shelves = [] }
  }

  /// While the checked clips are read for a delete, another one does nothing and says so. The checks stay.
  static func deleteOthers(_ defaults: UserDefaults) async throws {
    for way in ["another clip is checked", "one more clip is checked", "a clip is chosen"] {
      let rig = try Rig(defaults, clips: 300)
      defer { rig.library.close() }
      try await rig.wait("the first page") { rig.model.items.count == 50 }
      while rig.model.items.count < 300 {
        let before = rig.model.items.count
        rig.model.loadMore()
        try await rig.wait("the next page") { rig.model.items.count > before && !rig.model.isLoadingMore }
      }
      for row in 20..<270 { rig.model.toggleMark(rig.model.items[row]) }
      let other = rig.model.items[285]
      rig.model.deletePickedByKey()
      if way != "one more clip is checked" { rig.model.resetMarks() }
      if way == "a clip is chosen" { rig.model.selectItem(other) } else { rig.model.toggleMark(other) }
      rig.model.deletePickedByKey()
      let said = rig.model.statusBanner?.message ?? "nothing"
      check(said.hasPrefix("Still deleting"), "\(way), ⌘⌫ meanwhile: the page says that it waits", said)
      try await rig.wait("the delete") { rig.model.canUndoDelete }
      try await Task.sleep(for: .milliseconds(1_000))
      check((try? rig.store.summary(rig.ids[100])) == nil, "control, \(way): the first choice is out of the history")
      check((try? rig.store.summary(other.id)) != nil, "\(way): only the first choice is deleted", "\(rig.stored) left")
      check(rig.model.canUndoDelete && rig.model.statusBanner?.isUndoDelete == true, "\(way): Undo is on offer for it")
      if way != "a clip is chosen" { check(rig.model.marks.ids == [other.id], "\(way): it stays checked", "\(rig.model.marks.count) checked") }
      _ = rig.model.undoPendingDelete()
      try await Task.sleep(for: .milliseconds(500))
      check(rig.stored == 300, "\(way): Undo brings every clip back", "\(rig.stored) of 300")
    }
  }

  /// ⇧Space and ⌘⌫ while a shelf still looks for its clip: nothing is checked or deleted, and the page says why.
  static func checkWhileLooking(_ defaults: UserDefaults) async throws {
    let rig = try Rig(defaults, clips: 300), hub = OrbitWorkspace.shared
    defer { rig.library.close() }
    let shelf = Shelf(id: UUID(), tint: .blue, group: "Personal", name: "Synthetic"), wanted = rig.ids[290]
    hub.update { record in
      record.shelves = [shelf]
      for id in rig.ids { record.add(id.rawValue, to: shelf.id) }
    }
    rig.model.selectSection(.tool(.shelves))
    try await Task.sleep(for: .milliseconds(300))
    var early = 0, said: String?
    let draw = rig.model.onChange
    rig.model.onChange = { kind in
      draw?(kind)
      guard rig.model.focusWanted == wanted, let chosen = rig.model.selectedID, chosen != wanted, rig.model.showsCurrentView, early == 0,
            let list = rig.library.activeWindow?.firstResponder as? NSTableView,
            let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: 0, context: nil,
                                         characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) else { return }
      early += 1
      list.keyDown(with: space)
      rig.model.deletePickedByKey()
      said = rig.model.statusBanner?.message
    }
    rig.controller.openShelf(shelf.id, focusing: wanted)
    try await rig.wait("the clip that was asked for") { rig.model.focusWanted == nil }
    try await Task.sleep(for: .milliseconds(500))
    check(early == 1, "control: ⇧Space and ⌘⌫ came while the shelf was looking", "\(early) times")
    check(rig.stored == 300, "⇧Space and ⌘⌫ while the shelf is looking delete nothing", "\(rig.stored) of 300")
    check(rig.model.marks.isEmpty, "and nothing stays checked", "\(rig.model.marks.count) checked")
    check(said != nil, "the page says why nothing happened")
    check(rig.model.selectedID == wanted, "the clip that was asked for is chosen after that")
    // A click on a checkbox is a choice of its own: it counts, and the page stops looking.
    let first = rig.ids[0]
    rig.model.focusWanted = wanted
    rig.model.toggleMark(try rig.store.summary(first))
    check(rig.model.focusWanted == nil && rig.model.marks.ids == [first], "a checkbox clicked meanwhile ends the search and counts")
    rig.model.resetMarks()
    hub.update { $0.shelves = [] }
  }

  /// The history panel deletes the first clip of the queue while the page shows it as the next one.
  static func nextAfterDelete(_ defaults: UserDefaults) async throws {
    let rig = try Rig(defaults, clips: 5), hub = OrbitWorkspace.shared
    defer { rig.library.close() }
    let (first, second) = (rig.ids[0], rig.ids[1])
    hub.update { record in
      record.shelves = []
      record.queue = [first.rawValue, second.rawValue]
    }
    rig.model.selectSection(.tool(.queue))
    try await rig.wait("the queue") { rig.model.queueHead?.id == first && !rig.model.isLoadingPage }
    func button(_ view: NSView) -> NSButton? { (view as? NSButton).flatMap { $0.title == "Copy Next" ? $0 : nil } ?? view.subviews.lazy.compactMap(button).first }
    guard let page = rig.page(PinsQueuePage.self), let next = button(page) else { throw Failure(what: "no Copy Next") }
    var copied: [(shown: ItemID?, sent: String?)] = []
    let before = hub.copyNext
    defer { hub.copyNext = before }
    hub.copyNext = { copied.append((rig.model.queueHead?.id, hub.data.queue.first)) }
    try rig.store.delete(first)
    hub.forget([first.rawValue])
    rig.library.removeDeletedItemIfOpen(first) // as the app does after a delete in the panel
    check(rig.model.queueHead?.id == first && hub.data.queue == [second.rawValue], "control: the deleted clip is still shown as the next one")
    next.performClick(nil)
    check(copied.isEmpty, "Copy Next right after that delete copies no clip that isn't shown", "\(copied.count) sent")
    try await rig.wait("the next clip") { rig.model.queueHead?.id == second && !rig.model.isLoadingPage }
    let sent = copied.count
    next.performClick(nil)
    check(copied.count == sent + 1 && copied.last?.sent == second.rawValue, "control: then it copies the clip shown")
    hub.update { $0.queue = [] }
  }

  /// Clear All took the pins, and their tiles stand until the page has read again.
  static func queueGonePin(_ defaults: UserDefaults) async throws {
    let hub = OrbitWorkspace.shared
    for cleared in [false, true] {
      let rig = try Rig(defaults, clips: 5)
      defer { rig.library.close() }
      hub.update { record in
        record.shelves = []
        record.queue = []
      }
      for id in rig.ids.prefix(3) { try rig.store.pin(id) }
      rig.model.selectSection(.tool(.queue))
      try await rig.wait("the pins") { rig.page(PinsQueuePage.self)?.pins.count == 3 && rig.page(PinTile.self) != nil }
      try await Task.sleep(for: .milliseconds(300))
      if cleared {
        try rig.store.clearAll()
        hub.reconcile(rig.store)
        rig.library.invalidateAfterDestructiveAttemptIfOpen()
      }
      let tile = rig.page(PinTile.self), id = tile?.item.id.rawValue
      check(tile != nil, cleared ? "control: right after Clear All a tile still stands" : "control: a pin's tile stands")
      (tile?.parts.last as? NSButton)?.performClick(nil)
      if !cleared { check(id != nil && hub.data.queue == [id!], "control: its button adds a pin that is there, at once", "\(hub.data.queue.count) queued") }
      try await Task.sleep(for: .milliseconds(1_000))
      if cleared { check(hub.data.queue.isEmpty, "a pin that Clear All took can't be queued", "\(hub.data.queue.count) queued") }
      hub.update { $0.queue = [] }
    }
  }

  /// A pin is added to the queue while the pins are read again, and the queue changes before the store has answered.
  static func queueChangesMeanwhile(_ defaults: UserDefaults) async throws {
    let hub = OrbitWorkspace.shared
    for cleared in [false, true] {
      let rig = try Rig(defaults, clips: 5), queued = [rig.ids[3].rawValue, rig.ids[4].rawValue]
      defer { rig.library.close() }
      hub.update { record in
        record.shelves = []
        record.queue = queued
      }
      for id in rig.ids.prefix(3) { try rig.store.pin(id) }
      rig.model.selectSection(.tool(.queue))
      try await rig.wait("the pins") { rig.page(PinsQueuePage.self)?.pins.count == 3 && rig.page(PinTile.self) != nil }
      try await Task.sleep(for: .milliseconds(300))
      hub.editQueue { $0.reverse() } // the page reads its pins again
      let tile = rig.page(PinTile.self), id = tile?.item.id.rawValue ?? "no tile"
      (tile?.parts.last as? NSButton)?.performClick(nil)
      if cleared { hub.editQueue { $0.removeAll() } }
      try await Task.sleep(for: .milliseconds(500))
      if cleared {
        check(hub.data.queue.isEmpty, "a pin added just before Clear doesn't come after it", "\(hub.data.queue.count) queued")
        hub.undoQueueEdit()
        check(hub.data.queue == queued.reversed(), "Undo then takes back the Clear", "\(hub.data.queue.count) queued")
      } else { check(hub.data.queue == queued.reversed() + [id], "control: a pin that is there is added, also while the pins are read", "\(hub.data.queue.count) queued") }
      hub.update { $0.queue = [] }
    }
  }

  /// The store can't be read any more while Clipboard looks for a clip further down.
  static func searchFails(_ defaults: UserDefaults) async throws {
    let rig = try Rig(defaults, clips: 300)
    defer { rig.library.close() }
    try await rig.wait("the first page") { rig.model.items.count == 50 && !rig.model.isLoadingPage && rig.model.selectedID != nil }
    try await Task.sleep(for: .milliseconds(300))
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(rig.folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK, sqlite3_busy_timeout(db, 2_000) == SQLITE_OK,
          sqlite3_exec(db, "ALTER TABLE item RENAME TO item_away", nil, nil, nil) == SQLITE_OK else { throw Failure(what: "the table wasn't renamed") }
    var reads = 0
    let draw = rig.model.onChange
    rig.model.onChange = { kind in
      if case .loadMoreState = kind { reads += 1 }
      draw?(kind)
    }
    rig.model.focusWanted = rig.ids[200]
    rig.model.loadMore()
    try await Task.sleep(for: .milliseconds(1_000))
    let seen = reads, looks = rig.model.focusWanted != nil, said = rig.model.statusBanner?.message
    rig.model.focusWanted = nil
    check(rig.model.items.count == 50, "control: no page could be read", "\(rig.model.items.count) rows")
    check(seen == 1, "a page that can't be read is read once", "\(seen) times")
    check(!looks && said != nil, "the search ends and the page says so")
    try await Task.sleep(for: .milliseconds(200))
  }

  static func clearAll(_ defaults: UserDefaults) async throws {
    let rig = try Rig(defaults, clips: 5), hub = OrbitWorkspace.shared
    defer { rig.library.close() }
    hub.update { record in
      record.shelves = []
      record.queue = []
    }
    for id in rig.ids.prefix(3) { try rig.store.pin(id) }
    rig.model.selectSection(.tool(.queue))
    try await rig.wait("the pins") { rig.page(PinsQueuePage.self)?.pins.count == 3 }
    try rig.store.clearAll()
    rig.library.invalidateAfterDestructiveAttemptIfOpen()
    try await Task.sleep(for: .milliseconds(1_000))
    let left = rig.page(PinsQueuePage.self)?.pins.count ?? -1
    check(rig.stored == 0, "control: the history is empty")
    check(left == 0, "after Clear All the page shows no pin", "\(left) pins")
  }

  static func pasteNext(_ defaults: UserDefaults) async throws {
    let rig = try Rig(defaults, clips: 5), hub = OrbitWorkspace.shared
    defer { rig.library.close() }
    let (first, second) = (rig.ids[0], rig.ids[1])
    hub.update { record in
      record.shelves = []
      record.queue = [first.rawValue, second.rawValue]
    }
    rig.model.selectSection(.tool(.queue))
    try await rig.wait("the queue") { rig.model.queueHead?.id == first && !rig.model.isLoadingPage }
    func button(_ view: NSView) -> NSButton? { (view as? NSButton).flatMap { $0.title == "Paste next" ? $0 : nil } ?? view.subviews.lazy.compactMap(button).first }
    guard let page = rig.page(PinsQueuePage.self), let next = button(page) else { throw Failure(what: "no Paste next") }
    // Which clip was shown as the next one, and which one would be pasted.
    var pasted: [(shown: ItemID?, sent: String?)] = []
    let before = hub.pasteNext
    defer { hub.pasteNext = before }
    hub.pasteNext = { pasted.append((rig.model.queueHead?.id, hub.data.queue.first)) }
    hub.editQueue { $0.reverse() }
    check(rig.model.queueHead?.id == first, "control: the earlier clip is still shown as the next one")
    next.performClick(nil)
    check(pasted.allSatisfy { $0.shown?.rawValue == $0.sent }, "Paste next right after Reverse sends no clip but the one shown", "\(pasted.count) sent")
    try await rig.wait("the next clip") { rig.model.queueHead?.id == second && !rig.model.isLoadingPage }
    let sent = pasted.count
    next.performClick(nil)
    check(pasted.count == sent + 1 && pasted.last?.sent == second.rawValue, "control: then it sends the clip shown")
    hub.update { $0.queue = [] }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "orbit-shelves-lose-nothing-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    do { try requireOrbitGuard() } catch { check(false, "stopped", "\(error)") }
    for part in [deleteTwice, deleteOthers, deleteWhileLooking, checkWhileLooking, clearAll, queueGonePin, queueChangesMeanwhile, pasteNext, nextAfterDelete, searchFails] where bad == 0 || good > 0 {
      do { try await part(defaults) } catch { check(false, "stopped", "\(error)") }
    }
    defaults.removePersistentDomain(forName: suite)
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
