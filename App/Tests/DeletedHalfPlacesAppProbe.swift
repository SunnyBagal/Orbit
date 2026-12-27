import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// A clip equalled the first half of a copy whose whole is another clip, and both are in the history. What is
/// done to the one doesn't happen to the other: in the real app with outside services replaced.
/// Synthetic clips, a private pasteboard, own stores and defaults.
@main @MainActor
enum DeletedHalfPlacesAppProbe {
  struct Failure: Error { let what: String }
  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static let hub = OrbitWorkspace.shared
  static func pause(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

  /// Waits up to 5 s. The checks that follow say what is wrong if it doesn't come.
  static func settle(_ ok: () throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: 5)
    while try !ok(), Date() < end { try await pause(15) }
    try await pause(200)
  }

  @MainActor final class Rig {
    let app: OrbitApp, suite = "orbit-half-places-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    let half: ItemID, whole: ItemID, other: ItemID

    init(_ name: String) async throws {
      let folder = try makeTemporaryStoreDirectory("half-places-" + name), board = board
      defaults = UserDefaults(suiteName: suite)!
      let defaults = defaults
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
      settings.values.clearOnQuit = false
      var opened: ClipStore?, made: CaptureService?
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      e.openStore = { let s = try ClipStore(directory: $0, settings: $1); opened = s; return s }
      e.makeCapture = { store, _ in let c = CaptureService(store: store, defaults: defaults, pasteboard: board); made = c; return c }
      e.startCapture = { $0.start() } // on the private pasteboard
      e.makeDrops = { store in
        DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                              isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
      }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.explainUnavailable = { _ in false }
      app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened, let made else { throw Failure(what: "launch") }
      (store, capture) = (opened, made)

      func look() async throws { try await Self.look(made) }
      func copy(_ text: String, rich: Bool = false) async throws -> ItemID { try await Self.copy(text, rich: rich, board, made, opened) }
      other = try await copy("other")
      half = try await copy("same")
      whole = try await copy("same", rich: true)
      guard try await copy("same") == half, half != whole else { throw Failure(what: "the half is no clip of its own") }
      Self.addRich(board)
      try await look()
      guard opened.current(half) == whole, try Set(opened.page(.text, limit: 9).items.map(\.id)) == [other, half, whole] else {
        throw Failure(what: "the half didn't join")
      }
    }
    static func look(_ capture: CaptureService) async throws { capture.captureNow(); await capture.drain(); try await pause(20); await capture.drain() }
    static func copy(_ text: String, rich: Bool = false, _ board: NSPasteboard, _ capture: CaptureService, _ store: ClipStore) async throws -> ItemID {
      board.clearContents()
      board.setString("synthetic " + text, forType: .string)
      if rich { addRich(board) }
      try await look(capture)
      guard let id = try store.page(.text, limit: 1).items.first?.id else { throw Failure(what: "copy") }
      return id
    }
    static func addRich(_ board: NSPasteboard) { board.setData(Data(#"{\rtf1 synthetic \b rich}"#.utf8), forType: .rtf) }

    func child<T>(_ name: String, _ type: T.Type) throws -> T {
      guard let value = Mirror(reflecting: app).children
        .first(where: { $0.label == name || $0.label == "$__lazy_storage_$_" + name })?.value as? T else { throw Failure(what: name) }
      return value
    }
    func library() async throws -> LibraryViewModel {
      _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
      guard let model = try child("libraryWindow", LibraryWindow.self).activeModel else { throw Failure(what: "library") }
      try await settle { model.items.count == 3 }
      return model
    }
    /// The half and another clip, in the queue and on a shelf.
    func place() { hub.update { $0.queue = [half.rawValue, other.rawValue]; $0.shelves[0].ids = [half.rawValue, other.rawValue] } }
    var isPlaced: Bool { hub.data.queue.contains(half.rawValue) && hub.data.shelves[0].ids.contains(half.rawValue) }
    var isOutOfPlaces: Bool { hub.data.queue == [other.rawValue] && hub.data.shelves[0].ids == [other.rawValue] }
    var places: String { "\(hub.data.queue.count) queued, \(hub.data.shelves[0].ids.count) on the shelf" }
    func isStored(_ id: ItemID) throws -> Bool { try store.missingClips([id.rawValue]).isEmpty }

    func end() {
      try? child("libraryWindow", LibraryWindow.self).close() // there is none if it was never opened
      capture.stop()
      board.releaseGlobally()
      hub.update { $0.queue = []; for i in $0.shelves.indices { $0.shelves[i].ids = [] } }
      defaults.removePersistentDomain(forName: suite)
    }
  }

  // MARK: The deleted clip leaves its places

  static func leavesPlaces() async throws {
    for undone in [true, false] {
      let rig = try await Rig("library"), model = try await rig.library()
      rig.place()
      model.delete(try rig.store.summary(rig.half))
      if undone {
        check(model.undoPendingDelete() && rig.isPlaced, "control: deleted in the Library, then Undo: it is where it was", rig.places)
      } else {
        try await pause(Int(LibraryWindow.deleteUndoWindow * 1_000))
        try await settle { try !rig.isStored(rig.half) && rig.isOutOfPlaces }
        check(try !rig.isStored(rig.half) && rig.isStored(rig.whole), "control: deleted in the Library: it is gone, and the whole copy stays")
        check(rig.isOutOfPlaces, "deleted in the Library: it leaves the queue and the shelf", rig.places)
      }
      rig.end()
    }

    let rig = try await Rig("limit")
    rig.place()
    hub.reconcile(rig.store)
    try await pause(300)
    check(rig.isPlaced, "control: nothing is deleted: a look for clips that are gone leaves it where it is", rig.places)
    try rig.store.delete(rig.half) // as the history limit does: the app is then only told to look
    hub.reconcile(rig.store)
    try await settle { rig.isOutOfPlaces }
    check(rig.isOutOfPlaces, "removed by the history limit: it leaves the queue and the shelf", rig.places)
    rig.end()
  }

  // MARK: The whole copy keeps its row

  static func keepsRow() async throws {
    for inPanel in [false, true] {
      let rig = try await Rig("rows"), model = try await rig.library(), name = "deleted in \(inPanel ? "a panel" : "the Library")"
      model.toggleMark(try rig.store.summary(rig.whole)) // which selects it as well
      check(model.marks.ids == [rig.whole] && model.selectedID == rig.whole, "control: the whole copy is checked and selected in the Library")
      if inPanel {
        let menu = try rig.child("textList", TextListController.self).table.onContextMenu?(rig.half)
        guard let menu, menu.indexOfItem(withTitle: "Delete") >= 0 else { throw Failure(what: "menu") }
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Delete"))
        try await settle { try !rig.isStored(rig.half) && !model.containsItem(rig.half) }
      } else {
        model.delete(try rig.store.summary(rig.half))
      }
      check(!model.containsItem(rig.half), "control: \(name): its row goes")
      check(model.containsItem(rig.whole) && model.marks.ids == [rig.whole] && model.selectedID == rig.whole,
            "\(name): the whole copy keeps its row, its check and the selection",
            "row \(model.containsItem(rig.whole)), \(model.marks.count) checked, selected \(model.selectedID == rig.whole)")
      rig.end()
    }
  }

  // MARK: The clip that is dragged is the one that lands

  static func dragged() async throws {
    let rig = try await Rig("drag"), drag = NSPasteboard.withUniqueName()
    defer { ClipDrag.end([]); drag.releaseGlobally(); rig.end() }
    guard let writer = ClipDrag.item(for: rig.half, in: rig.store, tell: { _ in }), drag.writeObjects([writer]) else { throw Failure(what: "drag") }
    let ids = ClipDrag.clips(in: drag)
    check(ids == [rig.half.rawValue], "dragged inside Soltro: a shelf or the queue gets that clip", ids == [rig.whole.rawValue] ? "the whole copy" : "\(ids.count) clips")
    check(drag.pasteboardItems?.first?.data(forType: .rtf) != nil, "control: another app gets the whole copy, as with a paste")

    drag.clearContents()
    guard let again = ClipDrag.item(for: rig.half, in: rig.store, tell: { _ in }), drag.writeObjects([again]) else { throw Failure(what: "second drag") }
    let token = try rig.store.stageDelete([rig.half], asked: true)
    let late = ClipDrag.clips(in: drag)
    check(late.isEmpty, "deleted during the drag: no shelf and no queue gets it", "\(late.count) clips")
    check((drag.pasteboardItems?.first?.data(forType: .rtf) ?? Data()).isEmpty, "deleted during the drag: another app gets nothing")
    check(ClipDrag.item(for: rig.half, in: rig.store, tell: { _ in }) == nil, "waiting for its delete: it can't be dragged")
    _ = try rig.store.undoStagedDelete(token: token)
  }

  // MARK: A menu that was open

  /// The menu was opened for the first half, which is no clip of its own and has joined an older clip since.
  static func openMenu() async throws {
    for title in ["Add to Queue", "Add to Shelf"] {
      let rig = try await Rig("menu")
      defer { rig.end() }
      _ = try await rig.library()
      func copy(_ text: String, rich: Bool = false) async throws -> ItemID { try await Rig.copy(text, rich: rich, rig.board, rig.capture, rig.store) }
      let whole = try await copy("menu", rich: true), half = try await copy("menu")
      guard half != whole, let menu = try rig.child("textList", TextListController.self).table.onContextMenu?(half),
            let item = menu.item(withTitle: title) else { throw Failure(what: "menu") }
      Rig.addRich(rig.board)
      try await Rig.look(rig.capture)
      try await settle { try !rig.isStored(half) }
      guard try !rig.isStored(half), rig.store.current(half) == whole else { throw Failure(what: "the half didn't join") }
      let (from, place) = item.submenu.map { ($0, 0) } ?? (menu, menu.index(of: item))
      from.performActionForItem(at: place)
      let ids = item.submenu == nil ? hub.data.queue : hub.data.shelves[0].ids
      check(ids == [whole.rawValue], "\(title), from a menu opened before the half joined its clip: that clip gets the place",
            ids == [half.rawValue] ? "the half that is gone" : "\(ids.count) clips")
    }
  }

  // MARK: What is read out

  static func spoken() async throws {
    let rig = try await Rig("spoken")
    defer { rig.end() }
    guard let screen = NSScreen.main else { throw Failure(what: "screen") }
    rig.app.open(.keyboard, in: NotchGeometry(screen: screen))
    let list = try rig.child("textList", TextListController.self)
    try await settle { list.table.numberOfRows >= 3 }
    guard let row = (0..<list.table.numberOfRows).first(where: {
      list.table.selectRowIndexes([$0], byExtendingSelection: false)
      return list.selectedItemID == rig.half
    }) else { throw Failure(what: "row") }
    let before = await list.spokenSelection()
    check(before?.contains("synthetic same") == true, "control: the chosen row is read out with its title")
    try rig.store.delete(rig.half) // the rows don't know it yet
    let after = await list.spokenSelection()
    check(list.table.selectedRow == row && after != nil && after?.contains("synthetic") == false, "deleted meanwhile: its title isn't read out any more")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("The deleted clip leaves its places", leavesPlaces),
      ("The whole copy keeps its row", keepsRow),
      ("The clip that is dragged is the one that lands", dragged),
      ("A menu that was open meanwhile", openMenu),
      ("What is read out", spoken),
    ]
    var finished = false
    Task { @MainActor in
      for (name, run) in cases {
        print("== \(name)")
        do { try await run() } catch { check(false, "\(name) stopped", "\(error)") }
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    guard failed == 0 else { print("FAIL DeletedHalfPlacesAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS DeletedHalfPlacesAppProbe: \(checks) checks")
  }
}
