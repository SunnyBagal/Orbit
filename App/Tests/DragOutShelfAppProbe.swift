import AppKit
import ClipCore
import ClipCoreTestSupport

/// A clip on a floating shelf dragged into another app. No drag is ever started: the shelf's start is
/// replaced by one that keeps what would be dragged, and a private pasteboard takes it.
/// Synthetic clips and an own store.
@main @MainActor
enum DragOutShelfAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

  static func run() async throws {
    let hub = OrbitWorkspace.shared, folder = try makeTemporaryStoreDirectory("drag-shelf"), store = try ClipStore(directory: folder)
    if hub.data.shelves.count < 2 { hub.update { $0.shelves.append(Shelf(id: UUID(), group: $0.shelves[0].group, name: "Next")) } } // a new Orbit has one
    var change = 0
    func add(_ items: [(String, Provider)]...) throws -> ItemID {
      change += 1
      let snapshot = RecordingSnapshot(changeCount: change, items: items.map(RecordingItem.init))
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSinceNow: Double(change) - 900))) else {
        throw Failure(what: "seed")
      }
      return id
    }
    let link = folder.appendingPathComponent("gone.txt").dataRepresentation
    let png = Synthetic.image(width: 60, height: 20, format: .png, seed: 5)
    let words = try add([(PasteboardTypes.plainText, .text("synthetic words"))]), picture = try add([(PasteboardTypes.png, .bytes(png))])
    let missing = try add([(PasteboardTypes.fileURL, .bytes(link)), (PasteboardTypes.plainText, .text("gone.txt"))])
    try await store.drainBackgroundWork()

    let floating = FloatingShelf(), drag = NSPasteboard.withUniqueName(), shelf = hub.data.shelves[0].id, other = hub.data.shelves[1].id
    var started: [(view: NSView, item: NSDraggingItem, source: any NSDraggingSource)] = [], notes: [PasteNotice] = [], copied: [ItemID] = []
    floating.startDrag = { started.append(($0, $1, $3)) }
    floating.tell = { notes.append($0) }
    floating.copy = { copied.append($0) }
    defer { ClipDrag.end([]); floating.close(shelf); floating.close(other); drag.releaseGlobally() }

    func card(_ id: UUID) -> NSView { floating.probeCards[id]!.contentView! }
    func hits(_ prefix: String, on id: UUID) -> [NotchHit] {
      all(card(id)).compactMap { $0 as? NotchHit }.filter { $0.accessibilityLabel()?.hasPrefix(prefix) == true }
    }
    func show(_ ids: [ItemID], asGrid: Bool) async throws {
      hub.update { $0.shelves[0].ids = ids.map(\.rawValue); $0.shelves[0].asGrid = asGrid; $0.shelves[1].ids = [] }
      for s in hub.data.shelves.prefix(2) { floating.show(s, store: store, near: NSPoint(x: -5000, y: -5000)) }
      for _ in 0..<150 {
        if asGrid ? hits("Copy", on: shelf).count == ids.count : all(card(shelf)).contains(where: { $0 is NotchPile }) { break }
        await pause(20)
      }
      await pause(200) // small pictures
    }
    func event(at point: NSPoint, in view: NSView) -> NSEvent {
      NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    /// Presses there and pulls: what would be dragged is on the private pasteboard. False: no drag.
    func pull(_ hit: NotchHit, at point: NSPoint? = nil) -> Bool {
      started = []
      hit.drag?(event(at: point ?? NSPoint(x: hit.bounds.midX, y: hit.bounds.midY), in: hit))
      drag.clearContents()
      guard started.count == 1, let writer = started[0].item.item as? NSPasteboardWriting else { return false }
      return drag.writeObjects([writer])
    }
    func data(_ type: String) -> Data? { drag.pasteboardItems?.first?.data(forType: .init(type)) }
    func end(_ operation: NSDragOperation) { floating.draggingSession(NSDraggingSession(), endedAt: .zero, operation: operation) }

    // As a grid, every clip by itself. The newest stands first.
    try await show([words, picture, missing], asGrid: true)
    let tiles = hits("Copy", on: shelf)
    guard tiles.count == 3 else { throw Failure(what: "\(tiles.count) tiles") }
    let before = NSPasteboard.general.changeCount
    check(pull(tiles[2]) && data(PasteboardTypes.plainText) == Data("synthetic words".utf8), "a text on a floating shelf can be dragged into an app")
    check(tiles.allSatisfy(\.dragsAnyWay), "…in any direction")
    check(started[0].view === card(shelf) && started[0].source === floating, "…from the card, which stays when the shelf is drawn anew")
    check(floating.draggingSession(NSDraggingSession(), sourceOperationMaskFor: .outsideApplication) == .copy, "…as a copy")
    end(.copy)
    check(pull(tiles[1]) && data(PasteboardTypes.png) == png, "a picture too")
    check(drag.canReadObject(forClasses: [NSFilePromiseReceiver.self]), "…also as a file")
    let frame = started[0].item.draggingFrame
    check(abs(frame.width / frame.height - 3) < 0.1, "…and it keeps its shape under the pointer", "\(Int(frame.width)) by \(Int(frame.height))")
    let first = ClipDrag.clips(in: drag)
    check(first == [picture.rawValue] && card(other).performDragOperation(ShelfDragStandIn(drag)), "another floating shelf takes it")
    check(hub.data.shelves[1].ids == [picture.rawValue] && hub.data.shelves[0].ids.count == 3, "…as the same clip")
    end(.copy)
    let count = try store.page(.images, limit: 20).items.count
    check(count == 1, "…and no second one is made", "\(count)")
    check(copied.isEmpty && NSPasteboard.general.changeCount == before, "nothing is copied to the clipboard")
    tiles[1].performClick(nil)
    check(copied == [picture], "a click still copies")

    check(pull(tiles[0]) && data(PasteboardTypes.fileURL) == nil, "a missing file isn't handed over")
    end([])
    await pause(100)
    check(notes == [.noFiles(1, unavailable: false)], "…and the usual note says so", "\(notes.count) notes")

    check(pull(tiles[2]), "control: the text again")
    _ = store.beginStagingDelete([words])
    check(data(PasteboardTypes.plainText) == nil, "deleted during the drag, an app gets nothing")
    // As the app wires it: what isn't a clip of Orbit's would be taken in as a new one.
    let drops = DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                                      isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    floating.drop = { drops.handleShelfDrop(snapshot: $1, target: $0) }
    check(!card(other).performDragOperation(ShelfDragStandIn(drag)), "…and no shelf either")
    end([])
    check(!pull(tiles[2]), "waiting for its delete, it can't be dragged at all")

    // As a pile, the print under the pointer.
    let a = try add([(PasteboardTypes.plainText, .text("synthetic a"))]), b = try add([(PasteboardTypes.plainText, .text("synthetic b"))])
    let c = try add([(PasteboardTypes.plainText, .text("synthetic c"))])
    try await show([a, b, c], asGrid: false)
    var opened = 0
    floating.open = { _ in opened += 1 }
    guard let hit = hits("Open shelf", on: shelf).first else { throw Failure(what: "pile") }
    hit.window?.layoutIfNeeded()
    for (name, x, id) in [("front", 0, c), ("left", -68, a), ("right", 68, b)] as [(String, CGFloat, ItemID)] {
      check(pull(hit, at: NSPoint(x: hit.bounds.midX + x, y: hit.bounds.midY)) && ClipDrag.clips(in: drag) == [id.rawValue], "the \(name) print of a pile is the one that is dragged")
      end([])
    }
    check(!pull(hit, at: NSPoint(x: 2, y: 2)), "beside the prints nothing is")
    check(opened == 0, "a drag doesn't open the shelf")
    hit.performClick(nil)
    check(opened == 1, "a click still does")
    try await inside(card(other), store, picture, drag)
  }

  /// Dropped on any place in Orbit, a clip hasn't left it: nobody can ask for it afterwards.
  static func inside(_ floating: NSView, _ store: ClipStore, _ clip: ItemID, _ drag: NSPasteboard) async throws {
    let hub = OrbitWorkspace.shared, suite = "orbit-drag-inside-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let library = LibraryWindow(), notch = WorkspaceNotch(), info = ShelfDragStandIn(drag)
    defer { library.close(); notch.hide(); defaults.removePersistentDomain(forName: suite) }
    func check(_ place: String, _ drop: () -> Bool) {
      drag.clearContents()
      guard let writer = ClipDrag.item(for: clip, in: store, tell: { _ in }) else { return self.check(false, "\(place): no drag") }
      drag.writeObjects([writer])
      let isTaken = drop()
      ClipDrag.end(.copy)
      let left = drag.pasteboardItems?.first?.data(forType: .png) ?? Data()
      self.check(isTaken && left.isEmpty == (place != "an app"), "dropped on \(place), a clip can\(place == "an app" ? "" : "’t") be asked for later")
    }
    func open(_ tool: WorkspaceTool) async throws -> [NSView] {
      library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(tool), onCopy: { _, _, _ in }, onStoreMutated: {})
      await pause(600)
      return library.activeWindow?.contentView.map(all) ?? []
    }
    func takes(_ view: NSView) -> Bool { view.registeredDraggedTypes.contains(ClipDrag.type) }

    check("an app") { true }
    check("a floating shelf") { floating.performDragOperation(info) }
    guard let folder = try await open(.shelves).first(where: { $0 is ShelfCard }) else { throw Failure(what: "no shelf in the Library") }
    check("a shelf in the Library") { folder.performDragOperation(info) }
    let queue = try await open(.queue)
    guard let page = queue.compactMap({ $0 as? PinsQueuePage }).first, let table = queue.compactMap({ $0 as? NSTableView }).first(where: takes),
          let pane = queue.first(where: { takes($0) && !($0 is NSTableView) }) else { throw Failure(what: "no queue in the Library") }
    check("the queue's rows") { page.tableView(table, acceptDrop: info, row: 0, dropOperation: .above) }
    check("the queue's pane") { pane.performDragOperation(info) }
    let empty = Shelf(id: UUID(), group: "Test", name: "Empty")
    hub.update { $0.shelves.append(empty); $0.selected = empty.id }
    _ = notch.show(.shelves, in: NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200), store: store)
    guard let tray = notch.surface?.contentView.map(all)?.first(where: takes) else { throw Failure(what: "no empty shelf in the notch") }
    check("an empty shelf in the notch") { tray.performDragOperation(info) }
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      await verify()
      finished = true
    }
    // Button tracking can stop the loop an async main runs on, which exits zero early.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static func verify() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await run() } catch { check(false, "stopped", (error as? Failure)?.what ?? "\(type(of: error))") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}

private final class ShelfDragStandIn: NSObject, NSDraggingInfo {
  let draggingPasteboard: NSPasteboard
  let draggingDestinationWindow: NSWindow? = nil
  let draggingSourceOperationMask: NSDragOperation = .copy
  let draggingLocation = NSPoint.zero, draggedImageLocation = NSPoint.zero
  let draggedImage: NSImage? = nil
  let draggingSource: Any? = nil
  let draggingSequenceNumber = 1
  var draggingFormation: NSDraggingFormation = .default
  var animatesToDestination = false
  var numberOfValidItemsForDrop = 1
  let springLoadingHighlight: NSSpringLoadingHighlight = .none
  @MainActor init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
  func slideDraggedImage(to screenPoint: NSPoint) {}
  func resetSpringLoading() {}
  func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                              searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
