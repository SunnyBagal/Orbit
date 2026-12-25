import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// Repairs of the faults that two searches found: a failed Undo in the Library, ↓ on a shelf that is
/// still being read, a half on its way into an older clip, a copy that was completed under the same ID
/// while pages show it, and the place of a floating grid. Each has a control.
/// Prints BAD where the app is wrong. Synthetic clips, private pasteboards, own stores and defaults.
@main @MainActor
enum FaultRepairsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  static let hub = OrbitWorkspace.shared

  static func text(_ text: String, _ n: Int, rich: Bool = false) -> RecordingSnapshot {
    var types: [(String, Provider)] = [(PasteboardTypes.plainText, .text("synthetic " + text))]
    if rich { types.append((PasteboardTypes.html, .bytes(Data("<b>synthetic</b>".utf8)))) }
    return RecordingSnapshot(changeCount: n, types)
  }
  static func context(_ n: Int) -> CaptureContext {
    CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
  }
  static func add(_ store: ClipStore, _ snapshot: RecordingSnapshot, _ n: Int) throws -> ItemID {
    switch try store.ingest(snapshot, context: context(n)) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "seed")
    }
  }
  static func clean() { hub.update { $0.queue = []; $0.shelves[0].ids = []; $0.shelves[0].asGrid = false } }

  // MARK: A failed Undo

  static func sql(_ folder: URL, _ sql: String) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
    sqlite3_busy_timeout(db, 5_000)
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
  }

  enum After: String { case time = "its time for Undo runs out", quit = "Orbit quits", stuckQuit = "Orbit quits and the store still refuses" }

  /// Undo is refused once. The person asked for the clip, so nothing that happens next deletes it.
  static func failedUndo(_ after: After) async throws {
    let folder = try makeTemporaryStoreDirectory("repairs-undo"), store = try ClipStore(directory: folder)
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let id = try add(store, text("wanted", 1), 1), deletes = PendingUserDeletes()
    var failures = 0
    deletes.deferFailure = { _ in failures += 1; return true }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                 onStoreMutated: {}, onOpenSettings: {}, userDeletes: deletes, deleteUndoWindow: 1)
    func isShown() -> Bool { (try? store.page(.text, limit: 5).items.contains { $0.id == id }) == true }
    model.delete(try store.summary(id))
    try sql(folder, "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END")
    check(!isShown() && !model.undoPendingDelete() && !isShown(), "control: Undo is refused, then \(after.rawValue)")
    check(model.canUndoDelete && model.statusBanner?.isUndoDelete == true, "…it can be tried again, from its note too")
    if after != .stuckQuit { try sql(folder, "DROP TRIGGER refuse") }
    switch after {
    case .time:
      await pause(1_500)
      check(model.canUndoDelete && model.undoPendingDelete() && isShown(), "…and Undo still brings the clip back")
      check(model.statusBanner == nil && deletes.isEmpty, "…with no note and no delete left open")
    case .quit:
      deletes.flushStaged()
      check(isShown() && deletes.isEmpty && failures == 0, "…the clip is back, and the quit waits for nothing")
    case .stuckQuit:
      deletes.flushStaged()
      check(deletes.isEmpty && failures == 1, "…the quit goes on, and the failure is noted once", "\(failures)")
      try sql(folder, "DROP TRIGGER refuse")
    }
    model.teardown()
    await pause(200)
  }

  /// After a refused Undo the person deletes another clip, or closes the Library. `asked` false: nobody
  /// pressed Undo, so both commit the delete as always.
  static func nextStep(closes: Bool, works: Bool, asked: Bool = true) async throws {
    let folder = try makeTemporaryStoreDirectory("repairs-next"), store = try ClipStore(directory: folder)
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = try add(store, text("first", 1), 1), second = try add(store, text("second", 2), 2), deletes = PendingUserDeletes()
    _ = try add(store, text("third", 3), 3)
    func library() -> LibraryViewModel {
      LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                       onStoreMutated: {}, onOpenSettings: {}, userDeletes: deletes, deleteUndoWindow: 60)
    }
    func shown() -> Set<ItemID> { Set((try? store.page(.text, limit: 5).items.map(\.id)) ?? []) }
    var model = library()
    model.delete(try store.summary(first))
    if asked {
      try sql(folder, "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END")
      _ = model.undoPendingDelete()
      if works { try sql(folder, "DROP TRIGGER refuse") }
    }
    if closes { model.teardown() } else { model.delete(try store.summary(second)) }
    await pause(300)
    let name = (asked ? "" : "control: no Undo, ") + (closes ? "the Library closes" : "a second delete") + (!asked ? "" : works ? ", the store works again" : ", the store still refuses")
    if !asked {
      check(try !shown().contains(first) && store.missingClips([first.rawValue]) == [first.rawValue], "\(name): the first clip is deleted for good")
      if closes { check(deletes.isEmpty && !library().canUndoDelete, "\(name): nothing is left open") }
    } else if works {
      check(shown().contains(first), "\(name): the first clip is back")
      check(closes ? deletes.isEmpty : model.canUndoDelete && model.statusBanner?.isError == false, "\(name): only the second delete can be undone now, or none")
    } else {
      check(try !shown().contains(first) && store.missingClips([first.rawValue]).isEmpty, "\(name): the first clip isn't deleted")
      try sql(folder, "DROP TRIGGER refuse")
      if closes {
        model = library()
        check(model.canUndoDelete && model.statusBanner?.isError == true, "\(name): a Library opened later still says so")
      } else {
        check(!shown().contains(second) && model.undoPendingDelete() && shown().contains(second) && !shown().contains(first), "\(name): Undo is for the second delete first")
        check(model.statusBanner?.isError == true, "\(name): then the note about the first is back")
      }
      check(model.undoPendingDelete() && shown().contains(first), "\(name): Try again brings the first clip back")
      check(!model.canUndoDelete && deletes.isEmpty && model.statusBanner == nil, "\(name): nothing is left open")
    }
    if !closes || !works { model.teardown() }
    await pause(200)
    if asked { check(try ClipStore(directory: folder).missingClips([first.rawValue]).isEmpty, "\(name): the first clip is there after a restart") }
  }

  /// After a refused Undo the person deletes another clip in a panel, once while the store refuses that
  /// too and once when it works. `later`: the Library was closed and another one is open by then.
  /// `flush`: the store works again before the panel asks, so its last try brings the clip back.
  static func panelDelete(flush: Bool, later: Bool) async throws {
    let folder = try makeTemporaryStoreDirectory("repairs-panel"), store = try ClipStore(directory: folder)
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let wanted = try add(store, text("wanted", 1), 1), other = try add(store, text("other", 2), 2), deletes = PendingUserDeletes()
    var told = 0
    func library() -> LibraryViewModel {
      let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                   onStoreMutated: { told += 1 }, onOpenSettings: {}, userDeletes: deletes, deleteUndoWindow: 60)
      model.reloadAll()
      return model
    }
    var model = library()
    model.delete(try store.summary(wanted))
    try sql(folder, "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END")
    _ = model.undoPendingDelete()
    if later { model.teardown(); model = library() }
    await pause(200)
    let name = (later ? "another Library is open" : "the Library is open") + (flush ? ", the store works again" : ", a panel's delete works, Undo doesn't")
    check(model.canUndoDelete && model.statusBanner?.isError == true && !model.containsItem(wanted), "control: \(name): the note is there")
    // As OrbitApp.delete and didDeleteItem do. If the last try worked, the open Library is reading its page by
    // now, with or without the other clip: that read ends first, and then the app takes the row away. The app's
    // own refresh after that is left out, so only the Undo can have brought the wanted clip back.
    func panelDelete() async -> Bool {
      deletes.flushStaged()
      if flush { for _ in 0..<200 where model.isLoadingPage { await pause(10) } }
      let token = deletes.begin()
      let worked = (try? store.delete(other)) != nil
      if flush, worked { model.removeDeletedItem(other) }
      _ = deletes.end(token, failure: nil)
      await pause(300)
      return worked
    }
    if !flush {
      try sql(folder, "CREATE TRIGGER refuse_item BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END")
      check(await !panelDelete(), "control: \(name): first the panel's delete fails")
      check(model.canUndoDelete && !deletes.isEmpty, "\(name): Undo can still be tried again, and a quit still waits for it")
      try sql(folder, "DROP TRIGGER refuse_item")
    } else { try sql(folder, "DROP TRIGGER refuse") }
    told = 0
    check(await panelDelete(), "control: \(name): the panel's delete works")
    check(try store.page(.text, limit: 5).items.map(\.id) == [wanted], "\(name): the wanted clip is back, the other one is gone")
    check(!model.canUndoDelete && model.statusBanner == nil && deletes.isEmpty, "\(name): the note is gone and nothing is left open")
    check(model.containsItem(wanted) && !model.containsItem(other) && told > 0, "\(name): the open Library and the panels read again")
    model.teardown()
    await pause(100)
    check(try ClipStore(directory: folder).missingClips([wanted.rawValue]).isEmpty, "\(name): the clip is there after a restart")
  }

  /// Undo failed, and then the clip left the store another way. Nothing is left to try.
  static func nothingLeft() async throws {
    let folder = try makeTemporaryStoreDirectory("repairs-left"), store = try ClipStore(directory: folder)
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let id = try add(store, text("wanted", 1), 1), deletes = PendingUserDeletes()
    func library() -> LibraryViewModel {
      LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                       onStoreMutated: {}, onOpenSettings: {}, userDeletes: deletes, deleteUndoWindow: 60)
    }
    let model = library()
    model.delete(try store.summary(id))
    try sql(folder, "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END")
    check(!model.undoPendingDelete(), "control: Undo is refused")
    try store.clearAll()
    model.teardown() // before the store's word about it has come
    let next = library()
    check(!next.canUndoDelete && next.statusBanner == nil && deletes.isEmpty, "a wanted clip that a clear deleted leaves no note in the next Library")
    await pause(200)
    next.teardown()
  }

  // MARK: ↓ while a shelf is read

  final class KeyPanel: NSPanel {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
  }
  static func panel(_ page: NSView, _ size: NSSize) -> NSPanel {
    let window = KeyPanel(contentRect: NSRect(origin: NSPoint(x: -6_000, y: 0), size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    page.frame = NSRect(origin: .zero, size: size)
    window.contentView?.addSubview(page)
    return window
  }

  static func downWhileReading(waits: Bool) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-down"))
    let ids = try (1...5).map { try add(store, text("down \($0)", $0), $0).rawValue }
    let next = Shelf(id: UUID(), group: hub.data.shelves[0].group, name: "Next")
    hub.update { $0.shelves[0].ids = ids; $0.shelves.append(next); $0.selected = $0.shelves[0].id }
    let page = NotchShelfPage(store: store, queue: false), window = panel(page, NSSize(width: 696, height: 350))
    defer { hub.update { $0.shelves.removeAll { $0.id == next.id } }; clean() }
    func press(_ code: UInt16) -> Bool {
      page.handleShelfKey(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                           characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
    }
    let name = waits ? "control: the clips are there" : "the clips are still being read"
    page.refresh()
    if waits { await pause(400) }
    page.takeKeyboard()
    check(press(125), "\(name): ↓ is one of the shelf's keys")
    _ = press(124)
    check(hub.data.current?.id == hub.data.shelves[0].id, "\(name): → after ↓ doesn't change the shelf")
    page.refresh() // the queue changed, or anything else drew the page again
    await pause(400)
    let focus = window.firstResponder as? NotchHit
    check(focus?.accessibilityLabel()?.hasPrefix("Select ") == true, "\(name): the keyboard is on a clip")
  }

  // MARK: A half joins an older clip

  static func placeOfAHalf(joins: Bool) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-join"))
    let old = try add(store, text("whole", 1, rich: true), 1), half = try add(store, text("whole", 2), 2), gone = try add(store, text("gone", 3), 3)
    hub.update { $0.queue = [half.rawValue, gone.rawValue]; $0.shelves[0].ids = [gone.rawValue, half.rawValue] }
    defer { clean() }
    if joins {
      // The rest of the copy came. The store has joined the two, and the message about it is on its way.
      let polled = PolledCapture(changeCount: 4, context: context(4))
      guard case .merged(old)? = try store.ingest(text("whole", 4, rich: true), polled: polled, completing: half) else { throw Failure(what: "no join") }
    } else { try store.delete(half) }
    try store.delete(gone)
    hub.reconcile(store) // the history limit removed something at the same time
    await pause(400)
    if joins { hub.join([half: old]) }
    let wanted = joins ? [old.rawValue] : []
    check(hub.data.queue == wanted && hub.data.shelves[0].ids == wanted,
          joins ? "a half that has just joined an older clip keeps its places, and a deleted clip loses them" : "control: two deleted clips lose their places",
          "\(hub.data.queue.count) queued, \(hub.data.shelves[0].ids.count) on the shelf")
  }

  // MARK: Completed under the same ID

  enum Page: String, CaseIterable { case shelf = "an open shelf", queue = "the open queue", home = "the notch's home", floating = "a floating shelf" }

  /// The formatting comes first and is read, then the text, which gives the clip another title.
  static func completed(_ place: Page) async throws {
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-whole"))
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite); clean() }
    func look() async { capture.captureNow(); await capture.drain(); await pause(20); await capture.drain() }
    board.clearContents()
    board.setData(Data("<b>synthetic first</b>".utf8), forType: .html)
    await look()
    guard let half = try store.page(.text, limit: 5).items.first else { throw Failure(what: "no half") }
    hub.update { $0.queue = [half.id.rawValue]; $0.shelves[0].ids = [half.id.rawValue]; $0.selected = $0.shelves[0].id; $0.shelves[0].asGrid = true }

    let floating = FloatingShelf()
    var window: NSWindow?, page: (any NotchPage)?
    switch place {
    case .shelf, .queue:
      let p = NotchShelfPage(store: store, queue: place == .queue)
      window = panel(p, NSSize(width: 696, height: 350)); page = p
    case .home:
      let p = NotchHomePage(store: store)
      window = panel(p, NSSize(width: 900, height: 195)); page = p
    case .floating:
      floating.show(hub.data.shelves[0], store: store, near: NSPoint(x: -5_000, y: -5_000))
      window = floating.probeCards[hub.data.shelves[0].id]
    }
    defer { floating.close(hub.data.shelves[0].id) }
    page?.refresh()
    func titles() -> [String] {
      window?.contentView.map(all)?.compactMap { $0 as? NotchHit }
        .filter { ["Select", "Paste", "Copy"].contains($0.accessibilityLabel()?.split(separator: " ").first.map(String.init)) }
        .compactMap { $0.accessibilityValue() as? String } ?? []
    }
    // Not longer than it takes: the ordinary poll, 0.5 s after the start, would be the last look.
    for _ in 0..<30 where titles().isEmpty { await pause(10) }
    check(titles() == [half.title], "control: \(place.rawValue) shows the half", "\(titles().count) clips")
    board.setString("synthetic whole", forType: .string)
    await look()
    let whole = try store.summary(half.id)
    check(whole.title != half.title && whole.title == "synthetic whole", "control: the same clip now has another title")
    await pause(400)
    check(titles() == [whole.title], "\(place.rawValue) shows the whole copy, without being opened again", titles() == [half.title] ? "still the half" : "\(titles().count) clips")
    withExtendedLifetime(page) {}
  }

  /// The same in the Library: the preview and the row picture of the selected clip.
  static func completedInLibrary() async throws {
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-library"))
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    func look() async { capture.captureNow(); await capture.drain(); await pause(20); await capture.drain() }
    let other = try add(store, text("another", 1), 1)
    board.clearContents()
    board.setData(Data("<b>synthetic first</b>".utf8), forType: .html)
    await look()
    guard let half = try store.page(.text, limit: 5).items.first(where: { $0.id != other }) else { throw Failure(what: "no half") }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }
    model.reloadAll()
    for _ in 0..<30 where !model.containsItem(half.id) { await pause(10) }
    model.selectItem(half)
    for _ in 0..<30 where model.selectedTextPreview == nil { await pause(10) }
    let before = model.selectedTextPreview
    check(model.selectedItem?.title == half.title && before != nil, "control: the Library shows the half")
    board.setString("synthetic whole", forType: .string)
    await look()
    await pause(300)
    check(try store.summary(half.id).title == "synthetic whole", "control: the same clip now has another title")
    check(model.selectedItem?.title == "synthetic whole", "the Library's row shows the whole copy")
    check(model.selectedID == half.id && model.selectedTextPreview == "synthetic whole", "the Library's preview shows the whole copy", model.selectedTextPreview == before ? "still the half" : "another text")
    // The row picture, which text rows have only in some themes, is kept by ID like the preview.
    let png = Synthetic.image(width: 64, height: 48, format: .png, seed: 7)
    let picture = try add(store, RecordingSnapshot(changeCount: 9, [(PasteboardTypes.png, .bytes(png))]), 9), item = try store.summary(picture)
    model.reloadAll()
    for _ in 0..<50 where !model.containsItem(picture) { await pause(10) }
    for _ in 0..<50 where model.thumbnail(for: item) == nil { await pause(10) }
    check(model.thumbnail(for: item) != nil, "control: a row picture is kept")
    hub.completed([other])
    check(model.thumbnail(for: item) != nil, "control: another clip's completion leaves it")
    hub.completed([picture])
    check(model.thumbnail(for: item) == nil, "a completed clip's row picture is read again")
    await pause(200)
  }

  /// The same on the Library's Collections page and on Pins and Queue.
  static func completedInPages() async throws {
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-pages"))
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite); clean() }
    func look() async { capture.captureNow(); await capture.drain(); await pause(20); await capture.drain() }
    board.clearContents()
    board.setData(Data("<b>synthetic first</b>".utf8), forType: .html)
    await look()
    guard let half = try store.page(.text, limit: 5).items.first else { throw Failure(what: "no half") }
    try store.pin(half.id)
    hub.update { $0.queue = [half.id.rawValue]; $0.shelves[0].ids = [half.id.rawValue] }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), initialSection: .tool(.queue), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    let shelves = CollectionsPage(), queue = PinsQueuePage()
    defer { shelves.stop(); queue.stop(); model.teardown() }
    model.onChange = { _ in queue.syncQueue() } // as the Library does
    model.reloadAll()
    shelves.store = store
    queue.model = model
    let windows = [panel(shelves, NSSize(width: 900, height: 600)), panel(queue, NSSize(width: 900, height: 600))]
    shelves.reload(group: nil)
    queue.reload()
    func next() -> String? { all(queue).first { $0.accessibilityLabel()?.hasPrefix("Up next") == true }?.accessibilityValue() as? String }
    func seen() -> [String?] { [shelves.rows.first?.entry.print.title, queue.pins.first?.title, next()] }
    for _ in 0..<30 where seen().contains(nil) || seen().contains("") { await pause(10) }
    let before = seen()
    check(before == [half.title, half.title, half.title], "control: Collections, the pins and Up next show the half")
    board.setString("synthetic whole", forType: .string)
    await look()
    model.scheduleRefresh() // as the app does after every copy
    check(try store.summary(half.id).title == "synthetic whole", "control: the same clip now has another title")
    await pause(800)
    for (i, name) in ["Collections shows", "the pins show", "Up next shows"].enumerated() {
      check(seen()[i] == "synthetic whole", "\(name) the whole copy, without being opened again", seen()[i] == before[i] ? "still the half" : "something else")
    }
    withExtendedLifetime(windows) {}
  }

  /// A page asks for a clip's picture right after the save, before the store has made the small one.
  static func pictureRightAfterSave() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-picture"))
    let png = Synthetic.image(width: 5_000, height: 4_000, format: .png, seed: 11)
    let id = try add(store, RecordingSnapshot(changeCount: 1, [(PasteboardTypes.png, .bytes(png))]), 1)
    let thumbs = ClipThumbs()
    thumbs.store = store
    var got = false
    check(try store.thumbnailURL(id) == nil, "control: right after the save there is no small picture yet")
    _ = thumbs.picture(id) { _ in got = true }
    for _ in 0..<250 where try store.thumbnailURL(id) == nil { await pause(20) }
    check(try store.thumbnailURL(id) != nil, "control: the store makes it soon after")
    await pause(300)
    check(got, "a page that asked too early gets the picture once it is made")
  }

  // MARK: The place of a floating grid

  static func floatingGrid() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-grid")), floating = FloatingShelf()
    let ids = try (1...12).map { try add(store, text("grid \($0)", $0), $0).rawValue }
    hub.update { $0.shelves[0].ids = ids; $0.shelves[0].asGrid = true }
    let shelf = hub.data.shelves[0]
    floating.show(shelf, store: store, near: NSPoint(x: -5_000, y: -5_000))
    defer { floating.close(shelf.id); clean() }
    func strip() -> NSScrollView? { floating.probeCards[shelf.id]?.contentView.map(all)?.compactMap { $0 as? NSScrollView }.first }
    var x: CGFloat { strip()?.contentView.bounds.minX ?? -1 }
    await pause(400)
    guard let first = strip() else { throw Failure(what: "no grid") }
    check(x == 0, "control: a floating grid starts at its start")
    first.contentView.scroll(to: NSPoint(x: 500, y: 0))
    await pause(200)
    check(x == 500, "control: it stays where it was scrolled to")
    hub.update { $0.queue = [ids[0]] }
    floating.refresh() // as OrbitApp does at every change of the workspace
    await pause(400)
    check(x == 500 && strip() !== first, "it stays there when the queue changes", "at \(x)")
    floating.refresh(); floating.refresh()
    await pause(400)
    check(x == 500, "and after two changes at once", "at \(x)")
    hub.update { $0.shelves[0].ids = Array(ids.prefix(4)) }
    floating.refresh()
    await pause(400)
    let end = (strip()?.documentView?.frame.width ?? 0) - (strip()?.contentView.bounds.width ?? 0)
    check(x == end, "with fewer clips it stops at its end", "at \(x), end \(end)")
  }

  // MARK: A drop on a shelf while the screens change

  static func shelfDrop(cancels: Bool) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-drop")), shelf = hub.data.shelves[0]
    let drops = DropToNotchController(
      store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false },
      frontmostAppBundleID: { nil }, ingest: { ingestor, snapshot, context in
        Thread.sleep(forTimeInterval: 0.2) // a large picture
        return try ingestor.ingest(snapshot, context: context)
      })
    var placed: [UUID] = []
    drops.onShelfDrop = { id, shelf in placed.append(shelf); hub.update { $0.add(id.rawValue, to: shelf) } }
    defer { drops.stop(); clean() }
    let name = cancels ? "the screens change while a drop on a shelf is saved" : "control: a drop on a shelf"
    check(drops.handleShelfDrop(snapshot: text("drop", 1), target: shelf), "\(name): it is taken")
    await pause(50)
    if cancels { drops.cancel() } // as OrbitApp does when the screens change
    await pause(500)
    let clip = try store.page(.text, limit: 5).items.first
    check(clip != nil && hub.data.shelves[0].ids == [clip?.id.rawValue] && placed == [shelf.id], "\(name): the clip is on its shelf, once", "\(placed.count) times")
  }

  /// The same with the new shelf that a shake starts, connected as the app connects it.
  static func newShelfDrop() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-draft"))
    let app = OrbitApp(environment: LaunchEnvironment()) { _, _, _, _ in }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200))
    let drops = DropToNotchController(
      store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false },
      frontmostAppBundleID: { nil }, ingest: { ingestor, snapshot, context in
        Thread.sleep(forTimeInterval: 0.2)
        return try ingestor.ingest(snapshot, context: context)
      })
    app.configureShelfDrops(drops)
    hub.floatShelf = nil
    let before = hub.data.shelves.count
    defer { drops.stop(); hub.update { $0.shelves.removeLast($0.shelves.count - before) } }
    guard let draft = drops.shelfDestination?()?.0 else { throw Failure(what: "no new shelf") }
    check(hub.data.shelves.count == before, "control: a shake's new shelf isn't kept before its clip is saved")
    check(drops.handleShelfDrop(snapshot: text("draft", 1), target: draft), "control: the drop on it is taken")
    await pause(50)
    drops.cancel()
    drops.onDragActiveChange?(false) // what cancel says when a drag was under way
    await pause(500)
    check(hub.data.shelves.count == before + 1 && hub.data.shelves.last?.id == draft.id && hub.data.shelves.last?.ids.count == 1,
          "the screens change while a drop on a new shelf is saved: the shelf is there, with its clip", "\(hub.data.shelves.count - before) new")
    drops.onDragActiveChange?(false)
    check(drops.shelfDestination?()?.0.id != draft.id, "control: the next shake starts another shelf")
  }

  /// While a drop on one shelf is saved, another drag starts a new shelf.
  static func twoDrops() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("repairs-two-drops"))
    let app = OrbitApp(environment: LaunchEnvironment()) { _, _, _, _ in }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200))
    let drops = DropToNotchController(
      store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false },
      frontmostAppBundleID: { nil })
    app.configureShelfDrops(drops)
    hub.floatShelf = nil
    let before = hub.data.shelves.count, old = hub.data.shelves[0]
    defer { drops.stop(); hub.update { $0.shelves.removeLast($0.shelves.count - before) }; clean() }
    guard let draft = drops.shelfDestination?()?.0 else { throw Failure(what: "no new shelf") }
    let first = try add(store, text("old shelf", 1), 1), second = try add(store, text("new shelf", 2), 2)
    drops.onShelfDrop?(first, old.id) // the earlier drop is saved now
    check(hub.data.shelves[0].ids == [first.rawValue], "control: the earlier drop is on its shelf")
    drops.onShelfDrop?(second, draft.id)
    check(hub.data.shelves.count == before + 1 && hub.data.shelves.last?.id == draft.id && hub.data.shelves.last?.ids == [second.rawValue],
          "a drop on a new shelf is on it, also when an earlier drop was saved meanwhile", "\(hub.data.shelves.count - before) new")
  }

  // MARK: Saving a clip of several files

  enum Meanwhile: String, CaseIterable { case nothing = "nothing", edited = "is edited", replaced = "is replaced by another file" }

  /// The second file can't be copied. What happened to the first copy while Orbit tried?
  static func copiesMeanwhile(_ what: Meanwhile) throws {
    let root = try makeTemporaryStoreDirectory("repairs-copies"), files = FileManager.default, out = root.appendingPathComponent("out")
    try files.createDirectory(at: out, withIntermediateDirectories: true)
    let one = root.appendingPathComponent("one.txt"), copy = out.appendingPathComponent("one.txt")
    try Data("synthetic".utf8).write(to: one)
    var step = 0, theirs = Data()
    let sources = AnySequence { AnyIterator { () -> URL? in
      step += 1
      if step == 1 { return one }
      if step == 2 {
        switch what {
        case .nothing: break
        case .edited: // the same length, so only the date tells
          theirs = Data("SYNTHETIC".utf8)
          if let handle = try? FileHandle(forWritingTo: copy) { try? handle.write(contentsOf: theirs); try? handle.close() }
        case .replaced:
          theirs = Data("their own".utf8)
          let new = root.appendingPathComponent("new.txt")
          try? theirs.write(to: new)
          if let date = try? files.attributesOfItem(atPath: copy.path)[.modificationDate] { try? files.setAttributes([.modificationDate: date], ofItemAtPath: new.path) }
          _ = rename(new.path, copy.path)
        }
        return root.appendingPathComponent("missing.txt")
      }
      return nil
    } }
    check((try? ClipBundle.copyFiles(sources, into: out)) == nil, "control: the save fails, and the first copy \(what == .nothing ? "is as it was" : what.rawValue) meanwhile")
    let left = try? Data(contentsOf: copy)
    check(what == .nothing ? left == nil : left == theirs, what == .nothing ? "…the copy is removed" : "…the person's file stays")
  }

  static func saveFiles(refused: Bool, library: Bool) async throws {
    let root = try makeTemporaryStoreDirectory("repairs-files"), files = FileManager.default
    let store = try ClipStore(directory: root.appendingPathComponent("store")), out = root.appendingPathComponent("out")
    let urls = ["one.txt", "two.txt"].map { root.appendingPathComponent($0) }
    for url in urls { try Data("synthetic".utf8).write(to: url) }
    let id = try add(store, RecordingSnapshot(changeCount: 1, items: urls.map { RecordingItem([(PasteboardTypes.fileURL, .bytes($0.dataRepresentation))]) }), 1)
    let folder = ClipboardExporter.ownedSecureDirectory(for: out), theirs = folder.appendingPathComponent("one.txt")
    try ClipboardExporter.prepareSecureTextDirectory(folder)
    try Data("theirs".utf8).write(to: theirs)
    if refused { try files.setAttributes([.posixPermissions: 0], ofItemAtPath: urls[1].path) }
    var saved: URL?
    if library {
      let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
      defer { defaults.removePersistentDomain(forName: suite) }
      let settings = AppSettings(defaults: defaults)
      settings.values.secureTextExportDirectory = out.path
      let model = LibraryViewModel(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
      model.reloadAll()
      for _ in 0..<100 where !(model.containsItem(id) && model.showsCurrentView) { await pause(20) }
      model.toggleMark(try store.summary(id))
      saved = await model.savePicked()
      model.teardown()
    } else { saved = try? ClipBundle.save([id], from: store, images: out, texts: out) }
    let left = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") || $0.hasSuffix("partial") }.sorted()
    let name = (library ? "the Library" : "the notch") + (refused ? ", the second of two files can't be read" : "")
    check((saved == nil) == refused, "control: \(name): the save \(refused ? "fails" : "works")")
    check(left == (refused ? ["one.txt"] : ["one 2.txt", "one.txt", "two.txt"]), "\(refused ? "" : "control: ")\(name): \(refused ? "no copy stays behind" : "two copies are there")", "\(left.count) files")
    check(try Data(contentsOf: theirs) == Data("theirs".utf8), "\(name): the file that was there is as it was")
  }

  // MARK: The last app of an allowlist

  static func lastListedApp() throws {
    let suite = "orbit-repairs-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults), one = "org.example.one", two = "org.example.two"
    settings.values.ignoredApps = [one, two]
    settings.values.ignoreAllAppsExceptListed = true
    OrbitSettingsViewController.lastSelectedTab = .filters
    let owner = SettingsWindow()
    owner.prepareWindow(settings: settings)
    guard let window = owner.window, let page = window.contentViewController as? OrbitSettingsViewController else { throw Failure(what: "no Settings window") }
    defer { window.close() }
    var said: [String] = []
    page.showRefusal = { said.append($0.messageText) }
    func remove(_ app: String) throws {
      window.layoutIfNeeded()
      guard let button = window.contentView.map(all)?.compactMap({ $0 as? OrbitPillButton }).first(where: { $0.accessibilityName == "Remove " + app })
      else { throw Failure(what: "no Remove") }
      _ = button.accessibilityPerformPress()
    }
    try remove(one)
    check(settings.values.ignoredApps == [two] && said.isEmpty, "control: with two apps listed, one can be removed")
    try remove(two)
    check(settings.values.ignoredApps == [two] && settings.values.ignoreAllAppsExceptListed, "the last listed app stays, and so does the mode")
    check(said == ["Add another app first"], "…and Orbit says why", "\(said.count) notes")
    settings.values.ignoreAllAppsExceptListed = false
    try remove(two)
    check(settings.values.ignoredApps.isEmpty && said.count == 1, "control: with the mode off, the last app can be removed")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("Undo", { for after in [After.time, .quit, .stuckQuit] { try await failedUndo(after) } }),
      ("Next", {
        for closes in [false, true] {
          try await nextStep(closes: closes, works: true, asked: false)
          for works in [true, false] { try await nextStep(closes: closes, works: works) }
        }
      }),
      ("Panel", { for flush in [false, true] { for later in [false, true] { try await panelDelete(flush: flush, later: later) } }; try await nothingLeft() }),
      ("Apps", { try lastListedApp() }),
      ("Drop", { try await shelfDrop(cancels: false); try await shelfDrop(cancels: true) }),
      ("Files", { for library in [false, true] { for refused in [false, true] { try await saveFiles(refused: refused, library: library) } } }),
      ("Copies", { for what in Meanwhile.allCases { try copiesMeanwhile(what) } }),
      ("Down", { try await downWhileReading(waits: true); try await downWhileReading(waits: false) }),
      ("Join", { try await placeOfAHalf(joins: false); try await placeOfAHalf(joins: true) }),
      ("Whole", { for page in Page.allCases { try await completed(page) } }),
      ("Library", { try await completedInLibrary() }),
      ("Pages", { try await completedInPages(); try await pictureRightAfterSave() }),
      ("Grid", { try await floatingGrid() }),
      ("New shelf", { try await newShelfDrop(); try await twoDrops() }),
    ]
    var finished = false
    Task { @MainActor in
      for (name, run) in cases {
        print("== \(name)")
        do { try await run() } catch { check(false, "case \(name) stopped", "\(error)") }
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
