import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Far down the Library's list, an action on one clip leaves the list where it is and chooses no clip that
/// nobody pointed at: Undo brings back the clip it is about, and when a delete is final, a pin is set or a new
/// copy comes, the newest clip isn't chosen instead. Return, Copy and ⌘⌫ act on the chosen one.
/// Synthetic clips, own stores and defaults, offscreen. Every check is reported before the probe fails.
@main @MainActor
enum LibraryKeepsPlaceAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0, badNames: [String] = []
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1; badNames.append(name) }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  /// How often the Library said that the store has changed.
  @MainActor final class Changes { var count = 0 }

  /// One Library window on its own store of numbered texts, `ids[0]` the newest, read to 300 rows and scrolled
  /// down to the clip that is chosen.
  @MainActor final class Rig {
    let store: ClipStore, library = LibraryWindow(), model: LibraryViewModel
    var ids: [ItemID] = [], copies = 0
    let changes = Changes()

    init(_ defaults: UserDefaults, order: ClipOrder = .recent, chosen: Int) async throws {
      store = try ClipStore(directory: makeTemporaryStoreDirectory("keeps-place"))
      library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: { [changes] in changes.count += 1 })
      guard let model = library.activeModel, let window = library.activeWindow else { throw Failure(what: "no Library") }
      self.model = model
      window.setContentSize(NSSize(width: 1250, height: 815))
      for _ in 0..<400 { try copy() }
      model.clipOrder = order
      model.loadFirstPage()
      try await wait("the first page") { model.showsCurrentView && model.items.count == 50 }
      while model.items.count < 300 {
        let before = model.items.count
        model.loadMore()
        try await wait("the next page") { model.items.count > before && !model.isLoadingMore }
      }
      library.probeScrollFeed(toRow: chosen)
      model.selectItem(try item(chosen))
      try await settle()
    }

    func copy() throws {
      copies += 1
      let snapshot = RecordingSnapshot(changeCount: copies, [(PasteboardTypes.plainText, .text("Synthetic line \(copies)"))])
      let context = CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date(timeIntervalSince1970: 1_765_600_000 + Double(copies)))
      guard case .stored(let id) = try store.ingest(snapshot, context: context) else { throw Failure(what: "a clip wasn't stored") }
      ids.insert(id, at: 0)
    }

    /// The same text once more. The clip keeps its ID, and its number here.
    func copyAgain(_ row: Int, from app: String) throws {
      let snapshot = RecordingSnapshot(changeCount: copies + 1, [(PasteboardTypes.plainText, .text("Synthetic line \(copies - row)"))])
      let context = CaptureContext(frontmostAppBundleID: app, now: Date(timeIntervalSince1970: 1_765_600_001 + Double(copies)))
      guard case .merged(let id) = try store.ingest(snapshot, context: context), id == ids[row] else { throw Failure(what: "it wasn't the same clip") }
    }

    func item(_ row: Int) throws -> ItemSummary {
      guard let item = model.items.first(where: { $0.id == ids[row] }) else { throw Failure(what: "clip \(row) isn't listed") }
      return item
    }
    func wait(_ what: String, seconds: Double = 5, _ ok: () -> Bool) async throws {
      let end = ContinuousClock.now + .seconds(seconds)
      while ContinuousClock.now < end { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
      throw Failure(what: "timed out: " + what)
    }
    func settle() async throws {
      try await wait("the list and the preview") { !self.model.isLoadingPage && !self.model.isLoadingDetail }
      try await Task.sleep(for: .milliseconds(100))
    }
    /// The time for Undo is over, the store has deleted the clip, which can take a slow machine a while, and the
    /// list was read again after that: the Library tells of the change and starts to read in one step.
    func outlastUndo() async throws {
      let before = changes.count
      try await wait("the end of Undo", seconds: LibraryWindow.deleteUndoWindow + 4) { !self.model.canUndoDelete }
      try await wait("the final delete", seconds: 30) { self.changes.count > before }
      try await settle()
    }

    /// Down is 125, Up is 126.
    func press(_ code: UInt16) throws {
      guard let table = library.probeController?.probeFeedTable,
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) else { throw Failure(what: "no key") }
      table.keyDown(with: event)
    }

    /// Where a clip's row is in the visible part of the list. Nil: it isn't listed.
    func place(_ id: ItemID) -> CGFloat? {
      guard let table = library.probeController?.probeFeedTable, let row = library.probeRow(of: id) else { return nil }
      return table.rect(ofRow: row).minY - table.visibleRect.minY
    }
    /// The chosen clip, by its number from the newest. No text of a clip is printed.
    var chosen: String { model.selectedID.map { id in ids.firstIndex(of: id).map { "clip \($0)" } ?? "a clip that is gone" } ?? "none" }

    func expect(_ what: String, chosen wanted: Int, still anchor: ItemID, at before: CGFloat?) {
      check(model.selectedID == ids[wanted], "\(what): clip \(wanted) is chosen", chosen)
      let now = place(anchor)
      check(before != nil && now != nil && abs(now! - before!) < 1, "\(what): the list stays where it is",
            now == nil ? "that row is no longer listed, \(model.items.count) rows" : "moved \(Int(now! - (before ?? 0))) pt")
    }
  }

  static func verify(_ defaults: UserDefaults) async throws {
    for order in [ClipOrder.recent, .app] {
      let name = order == .recent ? "newest first" : "by app"
      do {
        let rig = try await Rig(defaults, order: order, chosen: 250), anchor = rig.ids[249], before = rig.place(anchor)
        defer { rig.library.close() }
        check(rig.chosen == "clip 250" && before != nil, "control, \(name): clip 250 is chosen", rig.chosen)
        rig.model.delete(try rig.item(250))
        check(!rig.model.containsItem(rig.ids[250]) && rig.model.canUndoDelete, "control, \(name): it is deleted, with Undo")
        _ = rig.model.undoPendingDelete()
        try await rig.settle()
        rig.expect("Undo, \(name)", chosen: 250, still: anchor, at: before)
      }
      do {
        let rig = try await Rig(defaults, order: order, chosen: 250), anchor = rig.ids[249], before = rig.place(anchor)
        defer { rig.library.close() }
        rig.model.delete(try rig.item(250))
        try await rig.outlastUndo()
        check(!rig.store.isPendingDelete(rig.ids[250]) && (try? rig.store.summary(rig.ids[250])) == nil, "control, \(name): the delete is final")
        rig.expect("a final delete, \(name)", chosen: 251, still: anchor, at: before)
      }
    }
    for (key, code, wanted) in [("Down", UInt16(125), 251), ("Up", UInt16(126), 249)] {
      let rig = try await Rig(defaults, chosen: 250), anchor = rig.ids[248], before = rig.place(anchor)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(250))
      check(rig.model.selectedID == nil, "control, \(key): nothing is chosen right after the delete", rig.chosen)
      try rig.press(code)
      try await rig.settle()
      rig.expect("\(key) right after a delete", chosen: wanted, still: anchor, at: before)
    }
    for (key, code) in [("Down", UInt16(125)), ("Up", UInt16(126))] {
      // No clip came into the place of the last one: its neighbour is the one above, and the next ⌘⌫ deletes that.
      let rig = try await Rig(defaults, chosen: 299)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(299))
      try rig.press(code)
      try await rig.settle()
      check(rig.model.selectedID == rig.ids[298], "\(key) right after the last row is deleted: the row above is chosen", rig.chosen)
    }
    do {
      // More clips than a refresh looks for past the rows it has.
      let rig = try await Rig(defaults, chosen: 285)
      defer { rig.library.close() }
      rig.model.delete(try (40..<290).map(rig.item))
      check(rig.model.items.count == 50, "control: 250 clips are deleted at once", "\(rig.model.items.count) rows")
      _ = rig.model.undoPendingDelete()
      try await rig.settle()
      check(rig.model.selectedID == rig.ids[285], "Undo of many: clip 285 is chosen", rig.chosen)
    }
    do {
      // A refresh chose the next clip and read its text. Undo shows the text of the clip that is back.
      let rig = try await Rig(defaults, chosen: 250)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(250))
      try rig.copy()
      rig.library.refreshIfOpen()
      try await rig.wait("the new clip") { rig.model.containsItem(rig.ids[0]) }
      try await rig.settle()
      check(rig.chosen == "clip 252" && rig.model.selectedTextPreview == "Synthetic line 149", "control: the next clip and its text are shown", rig.chosen)
      _ = rig.model.undoPendingDelete()
      try await rig.settle()
      check(rig.chosen == "clip 251" && rig.model.selectedTextPreview == "Synthetic line 150", "Undo after a refresh: the text is the returned clip's", rig.chosen)
    }
    for order in [ClipOrder.recent, .app] {
      // Nearly the whole history, and a refresh while Undo is on offer finds few rows.
      let name = order == .recent ? "newest first" : "by app"
      let rig = try await Rig(defaults, order: order, chosen: 250)
      defer { rig.library.close() }
      while rig.model.items.count < 400 {
        let before = rig.model.items.count
        rig.model.loadMore()
        try await rig.wait("the next page") { rig.model.items.count > before && !rig.model.isLoadingMore }
      }
      rig.model.selectItem(try rig.item(390))
      rig.model.delete(try (40..<395).map(rig.item))
      try rig.copy()
      rig.library.refreshIfOpen()
      try await rig.wait("the new clip") { rig.model.containsItem(rig.ids[0]) }
      try await rig.settle()
      check(rig.model.items.count == 46 && rig.model.canUndoDelete, "control, \(name): 46 clips are left, with Undo", "\(rig.model.items.count) rows")
      _ = rig.model.undoPendingDelete()
      try await rig.settle()
      check(rig.model.selectedID == rig.ids[391], "Undo of many after a refresh, \(name): clip 391 is chosen", rig.chosen)
    }
    do {
      let rig = try await Rig(defaults, chosen: 250), anchor = rig.ids[249], before = rig.place(anchor)
      defer { rig.library.close() }
      rig.model.togglePin(try rig.item(250))
      try await rig.wait("the pin") { (try? rig.store.summary(rig.ids[250]).isPinned) == true }
      try await Task.sleep(for: .milliseconds(300))
      try await rig.settle()
      rig.expect("Pin", chosen: 250, still: anchor, at: before)
    }
    do {
      let rig = try await Rig(defaults, chosen: 250), anchor = rig.ids[249], before = rig.place(anchor)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(250))
      try rig.copy()
      rig.library.refreshIfOpen()
      try await rig.wait("the new clip") { rig.model.containsItem(rig.ids[0]) }
      try await rig.settle()
      // Every number is one higher now.
      rig.expect("a new copy after a delete", chosen: 252, still: anchor, at: before)
      check(rig.model.canUndoDelete, "control: Undo was still on offer")
    }
    do {
      // The last row that was read, and a new copy that pushes it one further before Undo.
      let rig = try await Rig(defaults, chosen: 299)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(299))
      try rig.copy()
      rig.library.refreshIfOpen()
      try await rig.wait("the new clip") { rig.model.containsItem(rig.ids[0]) }
      try await rig.settle()
      _ = rig.model.undoPendingDelete()
      try await rig.settle()
      check(rig.model.selectedID == rig.ids[300], "Undo of the last row after a new copy: that clip is chosen", rig.chosen)
    }
    do {
      // The history limit, a panel or another window took the chosen clip, and the Library only hears of a change.
      let rig = try await Rig(defaults, chosen: 250), anchor = rig.ids[249], before = rig.place(anchor)
      defer { rig.library.close() }
      try rig.store.delete(rig.ids[250])
      rig.library.refreshIfOpen()
      try await rig.wait("the refresh") { !rig.model.containsItem(rig.ids[250]) }
      try await rig.settle()
      rig.expect("the chosen clip goes from outside", chosen: 251, still: anchor, at: before)
    }
    for order in [ClipOrder.recent, .app] {
      let name = order == .recent ? "newest first" : "by app"
      let rig = try await Rig(defaults, order: order, chosen: 0)
      defer { rig.library.close() }
      for id in rig.ids { try rig.store.pin(id) }
      rig.model.selectScope(.pinned)
      try await rig.wait("the pinned clips") { rig.model.showsCurrentView && rig.model.items.count == 50 }
      var counts: [Int] = []
      for _ in 0..<3 {
        let unpinned = rig.model.items[30]
        rig.model.selectItem(unpinned)
        rig.model.togglePin(unpinned)
        try await rig.wait("the unpinned clip to go") { !rig.model.containsItem(unpinned.id) }
        try await rig.settle()
        counts.append(rig.model.items.count)
      }
      check(counts == [50, 50, 50], "Unpin three times, \(name): the list stays 50 rows long", "\(counts)")
    }
    do {
      let rig = try await Rig(defaults, chosen: 0)
      defer { rig.library.close() }
      for id in rig.ids.prefix(150) { try rig.store.pin(id) }
      rig.model.selectScope(.pinned)
      try await rig.wait("the pinned clips") { rig.model.showsCurrentView && rig.model.items.count == 50 }
      while rig.model.items.count < 100 {
        let before = rig.model.items.count
        rig.model.loadMore()
        try await rig.wait("more pinned clips") { rig.model.items.count > before && !rig.model.isLoadingMore }
      }
      let unpinned = rig.model.items[80], next = rig.model.items[81].id
      rig.model.selectItem(unpinned)
      rig.model.togglePin(unpinned)
      try await rig.wait("the unpinned clip to go") { !rig.model.containsItem(unpinned.id) }
      try await rig.settle()
      check(rig.model.selectedID == next, "Unpin under Pinned: the next clip is chosen", rig.chosen)
    }
    do {
      // The check of a clip that has left the list can't be seen, and ⌘⌫ would delete that clip.
      let rig = try await Rig(defaults, chosen: 0)
      defer { rig.library.close() }
      for id in rig.ids.prefix(3) { try rig.store.pin(id) }
      rig.model.selectScope(.pinned)
      try await rig.wait("the pinned clips") { rig.model.showsCurrentView && rig.model.items.count == 3 }
      let unpinned = try rig.item(1)
      rig.model.toggleMark(unpinned)
      rig.model.togglePin(unpinned)
      try await rig.wait("the unpinned clip to go") { !rig.model.containsItem(unpinned.id) }
      try await rig.settle()
      try? await rig.wait("its check to go", seconds: 2) { rig.model.marks.isEmpty }
      check(rig.model.marks.isEmpty, "Unpin under Pinned: the clip's check goes with it", "\(rig.model.marks.count) checked")
      rig.model.deletePickedByKey()
      try await Task.sleep(for: .milliseconds(500))
      check((try? rig.store.summary(unpinned.id)) != nil, "…and the next ⌘⌫ doesn't delete it")
    }
    do {
      // Checks on rows that are not loaded: a plain reload keeps them, an unpin elsewhere takes just its own.
      let rig = try await Rig(defaults, chosen: 0)
      defer { rig.library.close() }
      for id in rig.ids.prefix(150) { try rig.store.pin(id) }
      rig.model.selectScope(.pinned)
      try await rig.wait("the pinned clips") { rig.model.showsCurrentView && rig.model.items.count == 50 }
      rig.model.toggleMarkAll()
      try await rig.wait("every pinned clip checked") { rig.model.marks.count == 150 }
      rig.model.reloadAll()
      try await rig.settle()
      try await Task.sleep(for: .milliseconds(500))
      check(rig.model.marks.count == 150, "control: a plain reload keeps every check", "\(rig.model.marks.count) checked")
      try rig.store.unpin(rig.ids[120])
      rig.library.refreshIfOpen()
      try? await rig.wait("its check to go", seconds: 3) { rig.model.marks.count < 150 }
      try await rig.settle()
      check(rig.model.marks.count == 149 && !rig.model.marks.contains(rig.ids[120]), "an unpin elsewhere takes the check of that clip, and no other",
            "\(rig.model.marks.count) checked")
    }
    do {
      // Copied again in another app, a clip belongs to that one.
      let rig = try await Rig(defaults, chosen: 0)
      defer { rig.library.close() }
      rig.model.selectScope(.app("com.apple.Notes"))
      try await rig.wait("the app's clips") { rig.model.showsCurrentView && rig.model.items.count == 50 }
      for row in [5, 7] { rig.model.toggleMark(try rig.item(row)) }
      try rig.copyAgain(5, from: "com.apple.TextEdit")
      rig.library.refreshIfOpen()
      try await rig.wait("the clip to leave the app's list") { !rig.model.containsItem(rig.ids[5]) }
      try? await rig.wait("its check to go", seconds: 2) { rig.model.marks.count < 2 }
      check(rig.model.marks.ids == [rig.ids[7]], "a clip leaves its app's list: its check goes, the other stays", "\(rig.model.marks.count) checked")
    }
    do {
      let rig = try await Rig(defaults, chosen: 250)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(250))
      rig.model.selectSection(.tool(.queue))
      try await rig.settle()
      rig.model.selectSection(.library)
      try await rig.settle()
      check(rig.model.selectedID == rig.ids[251], "a delete, then the queue and back: the next clip is chosen", rig.chosen)
    }
    do {
      // The empty queue has none of the rows it asks for. That is nothing Clipboard's list has to make up for.
      let rig = try await Rig(defaults, chosen: 250)
      defer { rig.library.close() }
      func visitQueue(_ meanwhile: () async throws -> Void = {}) async throws {
        rig.model.selectSection(.tool(.queue))
        try await rig.settle()
        try await meanwhile()
        rig.model.selectSection(.library)
        try await rig.settle()
      }
      check(OrbitWorkspace.shared.data.queue.isEmpty, "control: the queue is empty")
      var counts: [Int] = []
      for _ in 0..<3 { try await visitQueue(); counts.append(rig.model.items.count) }
      check(counts == [300, 300, 300], "the empty queue and back, three times: the list stays 300 rows long", "\(counts)")
      try await visitQueue {
        try rig.store.delete(rig.ids[200])
        rig.library.refreshIfOpen()
        try await Task.sleep(for: .milliseconds(500))
        try await rig.settle()
      }
      check(!rig.model.containsItem(rig.ids[200]) && rig.model.items.count == 300, "a clip goes while the queue is open: the list is 300 rows long again",
            "\(rig.model.items.count) rows")
    }
    do {
      // The rows a large delete took out of Clipboard still count after a visit to the queue.
      let rig = try await Rig(defaults, chosen: 250)
      defer { rig.library.close() }
      while rig.model.items.count < 400 {
        let before = rig.model.items.count
        rig.model.loadMore()
        try await rig.wait("the next page") { rig.model.items.count > before && !rig.model.isLoadingMore }
      }
      rig.model.selectItem(try rig.item(390))
      rig.model.delete(try (40..<395).map(rig.item))
      rig.model.selectSection(.tool(.queue))
      try await rig.settle()
      rig.model.selectSection(.library)
      try await rig.settle()
      check(rig.model.canUndoDelete, "control: Undo is still on offer after the queue")
      _ = rig.model.undoPendingDelete()
      try await rig.settle()
      check(rig.model.selectedID == rig.ids[390], "a large delete, the queue and back, then Undo: clip 390 is chosen", rig.chosen)
    }
    do {
      // A clear leaves the pinned clips and starts at the top, whatever was deleted before it.
      let rig = try await Rig(defaults, chosen: 250)
      defer { rig.library.close() }
      for row in [100, 251] { try rig.store.pin(rig.ids[row]) }
      rig.model.delete(try rig.item(250))
      try rig.store.clearHistory()
      rig.library.invalidateAfterDestructiveAttemptIfOpen()
      try await rig.wait("what a clear leaves") { rig.model.items.count == 2 }
      try await rig.settle()
      check(rig.model.selectedID == rig.model.items.first?.id, "after a clear the first clip is chosen", rig.chosen)
    }
    do {
      let rig = try await Rig(defaults, chosen: 0)
      defer { rig.library.close() }
      rig.model.delete(try rig.item(0))
      try await rig.outlastUndo()
      check(rig.model.selectedID == rig.ids[1], "control: after the newest clip the next one is chosen", rig.chosen)
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "orbit-keeps-place-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    do { try requireOrbitGuard(); try await verify(defaults) } catch { check(false, "stopped", "\(error)") }
    defaults.removePersistentDomain(forName: suite)
    if !badNames.isEmpty { print("BAD: " + badNames.joined(separator: "; ")) } // GitHub keeps only the last lines
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
