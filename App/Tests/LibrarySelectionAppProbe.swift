import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// What Library actions reach when the selection changes underneath them, when a clip is far down the
/// history, and when there are more checks than an action takes. Synthetic clips only. Every case runs
/// and is reported before the probe fails.
@main @MainActor
struct LibrarySelectionAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String, line: Int = #line) throws {
    if !ok { throw Failure(description: "\(what) (line \(line))") }
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Library selection probe passed")
      } catch {
        print("Library selection probe failed: \(error)")
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
  }

  /// One Library window on its own store of `count` numbered text clips, `ids[0]` the newest.
  @MainActor final class Bench {
    let store: ClipStore, settings: AppSettings, output: URL, library = LibraryWindow()
    var ids: [ItemID] = [], copied: [ItemID] = []
    private var change = 0, newest = Date()

    init(_ count: Int, defaults: UserDefaults) throws {
      let folder = try makeTemporaryStoreDirectory("library-selection-probe")
      output = folder.appendingPathComponent("Saved", isDirectory: true)
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
      settings = AppSettings(defaults: defaults)
      settings.values.imageExportDirectory = output.path
      settings.values.secureTextExportDirectory = output.path
      newest = Date().addingTimeInterval(-Double(count) - 600)
      for _ in 0..<count { try add() }
    }

    @discardableResult func add() throws -> ItemID {
      change += 1
      newest += 1
      let snapshot = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text("Synthetic line \(change)"))])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: newest)) else {
        throw Failure(description: "A synthetic clip was not stored")
      }
      ids.insert(id, at: 0)
      return id
    }

    func show(_ section: LibrarySection) {
      library.show(store: store, settings: settings, section: section, onCopy: { [weak self] id, _, done in
        self?.copied.append(id)
        done(.init(result: .copiedOnly))
      }, onStoreMutated: {}, onCopyText: { { _ in .copied } })
    }
    var model: LibraryViewModel { library.activeModel! }
    var controller: OrbitLibraryViewController { library.probeController! }
    var table: NSTableView { controller.probeFeedTable! }
    var toast: String { model.statusBanner?.message ?? "" }

    func wait(_ what: String, seconds: Double = 5, _ ok: () -> Bool) async throws {
      let end = Date().addingTimeInterval(seconds)
      while Date() < end { if ok() { return }; try await Task.sleep(for: .milliseconds(20)) }
      throw Failure(description: "Timed out: \(what)")
    }
    func open(rows: Int) async throws {
      show(.library)
      library.activeWindow?.setContentSize(NSSize(width: 1250, height: 815))
      try await wait("the first page") { self.model.items.count == rows }
    }
    func load(_ rows: Int) async throws {
      while model.items.count < rows {
        let before = model.items.count
        model.loadMore()
        try await wait("the next page") { self.model.items.count > before && !self.model.isLoadingMore }
      }
    }
    func item(_ id: ItemID) throws -> ItemSummary {
      guard let item = model.items.first(where: { $0.id == id }) else { throw Failure(description: "The clip is not in the list") }
      return item
    }
    func check(_ rows: [Int]) throws {
      model.resetMarks()
      for row in rows { model.toggleMark(try item(ids[row])) }
    }
    /// Retention removed a clip: the store no longer has it and the app asks the Library to refresh.
    func evict(_ id: ItemID) async throws {
      let left = model.items.count
      try store.delete(id)
      ids.removeAll { $0 == id }
      library.refreshIfOpen()
      try await wait("the refresh") { !self.model.containsItem(id) && !self.model.marks.contains(id) }
      try await Task.sleep(for: .milliseconds(60))
      _ = left
    }
    func find<V: NSView>(_ type: V.Type, _ name: String) throws -> V {
      func search(_ view: NSView) -> V? {
        if view.isHidden { return nil }
        if let hit = view as? V, hit.accessibilityLabel() == name || (hit as? NSButton)?.title == name { return hit }
        for child in view.subviews { if let hit = search(child) { return hit } }
        return nil
      }
      guard let root = library.activeWindow?.contentView, let hit = search(root) else { throw Failure(description: "No \(name)") }
      return hit
    }
    var saved: Int { (try? FileManager.default.subpathsOfDirectory(atPath: output.path).filter { $0.hasSuffix(".txt") }.count) ?? 0 }
    /// Where a row sits inside the visible part of the list.
    func place(of id: ItemID) throws -> CGFloat {
      guard let row = library.probeRow(of: id) else { throw Failure(description: "The row is gone") }
      return table.rect(ofRow: row).minY - table.visibleRect.minY
    }
    func arrowDown() {
      library.activeWindow?.makeFirstResponder(table)
      let arrow = String(UnicodeScalar(NSDownArrowFunctionKey)!)
      table.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: library.activeWindow!.windowNumber,
                                           context: nil, characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 125)!)
    }
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "orbit-library-selection-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    var failed: [String] = []
    func run(_ name: String, _ body: () async throws -> Void) async {
      do { try await body(); print("CASE ok   \(name)") }
      catch { failed.append(name); print("CASE FAIL \(name): \(error)") }
    }

    // 1 · A checked clip leaves the history while the window is open.
    let small = try Bench(30, defaults: defaults)
    try await small.open(rows: 30)
    await run("L7 one of two checked clips is evicted: said, and Save waits for a second press") {
      try small.check([3, 5])
      let gone = small.ids[3], kept = small.ids[5], before = small.saved
      try await small.evict(gone)
      try require(small.model.marks.ids == [kept], "The other check stays")
      try require(small.toast.contains("no longer in history"), "The loss is announced, not \(small.toast.isEmpty ? "silent" : "something else")")
      let first = await small.model.savePicked()
      try require(first == nil && small.saved == before, "The first Save after the change does nothing")
      let second = await small.model.savePicked()
      try require(second != nil && small.saved == before + 1, "The second Save works")
    }
    await run("L7 the only checked clip is evicted: Copy does not fall on the focused row") {
      try small.check([4])
      try await small.evict(small.ids[4])
      let before = small.copied.count
      small.model.copyPicked()
      try await Task.sleep(for: .milliseconds(80))
      try require(small.model.marks.isEmpty && small.copied.count == before, "Copy did not reach a clip nobody checked")
      small.model.copyPicked()
      try await small.wait("the second Copy") { small.copied.count == before + 1 }
    }
    await run("L7 the only checked clip is evicted: Delete does not fall on the focused row") {
      try small.check([4])
      try await small.evict(small.ids[4])
      let rows = small.model.items.count
      small.model.deletePicked()
      try await Task.sleep(for: .milliseconds(80))
      let kept = small.model.items.count == rows && !small.model.canUndoDelete
      if !kept { _ = small.model.undoPendingDelete() }
      try require(kept, "Delete did not reach a clip nobody checked")
    }
    await run("L7 a clip deleted from another window counts as a change too") {
      try small.check([2, 6])
      let gone = small.ids[2], before = small.saved
      try small.store.delete(gone)
      small.ids.removeAll { $0 == gone }
      small.library.removeDeletedItemIfOpen(gone)
      let first = await small.model.savePicked()
      try require(first == nil && small.saved == before, "The first Save after the change does nothing")
    }
    await run("L7 a new selection made after the change needs no second press") {
      try small.check([4])
      try await small.evict(small.ids[4])
      small.model.resetMarks() // what a click on a row does first
      small.model.selectItem(try small.item(small.ids[1]))
      let before = small.copied.count
      small.model.copyPicked()
      try await small.wait("the copy") { small.copied.count == before + 1 }
      try require(small.copied.last == small.ids[1], "The clicked clip was copied")
    }

    // 2 · Controls that act on one clip while several are checked.
    await run("L16 Pin and Queue are unavailable while the checks are not the shown clip") {
      try small.check([1, 2])
      small.arrowDown()
      try require(small.model.selectedID == small.ids[3] && small.model.marks.count == 2, "The arrow focuses a third, unchecked clip")
      let pin = try small.find(NSButton.self, "Pin"), queue = try small.find(NSButton.self, "Add to queue")
      try require(!pin.isEnabled && !queue.isEnabled, "Pin and Queue would act on the unchecked clip")
      small.model.resetMarks()
      try require(pin.isEnabled && queue.isEnabled, "They return with the checks cleared")
      try small.check([2])
      try require(pin.isEnabled && queue.isEnabled, "One checked clip that is shown is a clear target")
      small.model.resetMarks()
    }

    // 3 · A shelf's search and the Library opened again over it.
    await run("L6 leaving a searched shelf leaves no search text or filter behind") {
      let shelf = Shelf(id: UUID(), tint: .blue, group: "Personal", name: "Synthetic")
      hub.update { record in
        record.shelves = [shelf]
        for id in small.ids.prefix(3) { record.add(id.rawValue, to: shelf.id) }
      }
      for reopen in [{ small.show(.library) }, { small.model.selectScope(.all) }] {
        small.show(.tool(.shelves))
        small.controller.openShelf(shelf.id, focusing: nil)
        try await small.wait("the shelf") { small.model.items.count == 3 }
        let field = try small.find(NSTextField.self, "Search this shelf")
        field.stringValue = "no such line"
        small.controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await small.wait("the shelf search") { small.model.items.isEmpty }
        reopen()
        try require(small.model.query.isEmpty && field.stringValue.isEmpty, "Text and query agree at once")
        try await small.wait("the whole history") { small.model.items.count == small.ids.count }
        try await Task.sleep(for: .milliseconds(300))
        try require(small.model.query.isEmpty && field.stringValue.isEmpty && small.model.items.count == small.ids.count, "They still agree later")
      }
    }
    small.library.close()

    // 4 · A history longer than one action, one refresh and the automatic paging reach.
    let big = try Bench(5_120, defaults: defaults)
    try await big.open(rows: 50)
    for (name, order) in [("newest first", ClipOrder.recent), ("another order", .app)] {
      await run("L12 a refresh keeps a selected row past 200 and its place, \(name)") {
        big.model.clipOrder = order
        try await big.wait("the order") { big.model.showsCurrentView && big.model.items.count == 50 }
        try await big.load(300)
        big.library.probeScrollFeed(toRow: 256)
        let chosen = big.model.items[250].id
        big.model.selectItem(try big.item(chosen))
        let place = try big.place(of: chosen), added = try big.add()
        big.library.refreshIfOpen()
        try await big.wait("the refresh") { big.model.containsItem(added) }
        try await Task.sleep(for: .milliseconds(80))
        try require(big.model.selectedID == chosen, "The selected clip stays selected")
        let moved = abs(try big.place(of: chosen) - place)
        try require(moved < 1, "The list moved \(moved) pt under the reader")
      }
    }
    await run("L12 a refresh keeps the last loaded row selected, and a list at the top stays there") {
      big.model.clipOrder = .recent
      big.model.loadFirstPage()
      try await big.wait("the first page") { big.model.showsCurrentView && big.model.items.count == 50 }
      big.library.probeScrollFeed(toRow: 0)
      let last = big.model.items[49].id
      big.model.selectItem(try big.item(last))
      let added = try big.add()
      big.library.refreshIfOpen()
      try await big.wait("the refresh") { big.model.containsItem(added) }
      try await Task.sleep(for: .milliseconds(80))
      try require(big.model.selectedID == last, "The selected clip stays selected")
      try require(try big.place(of: added) >= 0, "The new clip is in view at the top")
    }
    let deep = Shelf(id: UUID(), tint: .orange, group: "Personal", name: "Deep")
    for (name, depth) in [("within reach", 900), ("past the automatic paging", 5_100)] {
      await run("L12 Show in Clipboard, \(name): shown, or said") {
        let wanted = big.ids[depth]
        hub.update { record in
          record.shelves = [deep]
          record.add(wanted.rawValue, to: deep.id)
        }
        big.show(.tool(.shelves))
        big.controller.openShelf(deep.id, focusing: wanted)
        try await big.wait("the shelf") { big.model.items.count == 1 && big.model.selectedID == wanted }
        try big.find(NSButton.self, "Show in Clipboard").performClick(nil)
        try await big.wait("the end of the search", seconds: 60) { big.model.focusWanted == nil && !big.model.isLoadingPage && !big.model.isLoadingMore }
        try await Task.sleep(for: .milliseconds(80))
        let found = big.model.selectedID == wanted
        if depth < 5_000 { try require(found, "The clip is found") }
        else { try require(found || big.toast.contains("too far back"), "The clip is neither shown nor explained") }
        print("  depth \(depth): \(found ? "shown" : "explained"), \(big.model.items.count) rows loaded")
      }
    }

    // 5 · More checks than Copy, Save and Delete take.
    await run("L8 Select all past the limit says so and turns off what would refuse") {
      big.show(.library)
      big.model.loadFirstPage()
      try await big.wait("the first page") { big.model.showsCurrentView && big.model.items.count == 50 }
      big.model.toggleMarkAll()
      try await big.wait("every clip", seconds: 20) { big.model.marks.count > ClipBundle.limit }
      let limit = ClipBundle.limit.formatted(.number)
      let copy = try big.find(NSButton.self, "Copy"), saveAs = try big.find(NSButton.self, "Save As…")
      let save = try big.find(NSButton.self, "Save .txt")
      try require(big.controller.probeInspector.count.contains(limit), "The count names the limit: \(big.controller.probeInspector.count)")
      try require(!copy.isEnabled && !save.isEnabled && !saveAs.isEnabled, "Copy, Save and Save As are off")
      let menu = big.controller.buildSelectionMenu()
      for word in ["Copy", "Save", "Delete"] {
        guard let item = menu.items.first(where: { $0.title.hasPrefix(word) }) else { throw Failure(description: "No \(word) command") }
        try require(!item.isEnabled, "\(word) is off in the menu")
      }
      var marks = big.model.marks.marks
      marks.removeLast(marks.count - ClipBundle.limit)
      big.model.marks.checkAll(marks)
      try require(copy.isEnabled && save.isEnabled && saveAs.isEnabled, "Exactly the limit works")
      try require(!big.controller.probeInspector.count.contains("at a time"), "Nothing is said at the limit")
    }
    big.library.close()

    try require(failed.isEmpty, "\(failed.count) cases failed")
  }
}
