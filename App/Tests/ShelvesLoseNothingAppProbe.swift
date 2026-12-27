import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Shelves, pins and checked clips lose nothing by a quick key: ⌘⌫ twice on the same selection can be undone,
/// ⌘⌫ while a shelf still looks for the clip it was opened on reaches no other clip, and after Clear All the
/// pins page shows no pin that is gone. Synthetic clips, own stores and defaults, offscreen.
@main @MainActor
enum ShelvesLoseNothingAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  @MainActor final class Rig {
    let store: ClipStore, library = LibraryWindow(), model: LibraryViewModel, controller: OrbitLibraryViewController
    var ids: [ItemID] = []

    init(_ defaults: UserDefaults, clips: Int) throws {
      store = try ClipStore(directory: makeTemporaryStoreDirectory("shelves-lose-nothing"))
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
    for part in [deleteTwice, deleteWhileLooking, clearAll, pasteNext] where bad == 0 || good > 0 {
      do { try await part(defaults) } catch { check(false, "stopped", "\(error)") }
    }
    defaults.removePersistentDomain(forName: suite)
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
