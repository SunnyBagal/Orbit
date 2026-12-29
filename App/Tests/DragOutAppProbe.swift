import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3
import os

/// A row of the Library dragged into another app: what it offers, and what it must not do.
/// No drag is ever started. The table's own delegate functions run, with a private drag pasteboard.
/// Synthetic clips, own stores and defaults.
@main @MainActor
enum DragOutAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  /// One Library window on its own store, and one drag at a time.
  @MainActor final class Rig {
    let suite = "orbit-drag-out-" + UUID().uuidString, defaults: UserDefaults
    let folder: URL, store: ClipStore, library = LibraryWindow(), drag = NSPasteboard.withUniqueName()
    private var change = 0
    /// The private board that a running capture looks at, while there is one.
    var clipboard: NSPasteboard?

    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("drag-out")
      store = try ClipStore(directory: folder)
    }
    func add(_ items: [(String, Provider)]...) throws -> ItemID {
      change += 1
      let snapshot = RecordingSnapshot(changeCount: change, items: items.map(RecordingItem.init))
      let context = CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date(timeIntervalSinceNow: Double(change) - 900))
      guard case .stored(let id) = try store.ingest(snapshot, context: context) else { throw Failure(what: "seed") }
      return id
    }
    func text(_ words: String) throws -> ItemID { try add([(PasteboardTypes.plainText, .text(words))]) }
    func picture(_ seed: UInt64) throws -> (id: ItemID, png: Data) {
      let png = Synthetic.image(width: 40, height: 30, format: .png, seed: seed)
      return (try add([(PasteboardTypes.png, .bytes(png))]), png)
    }
    var model: LibraryViewModel { library.activeModel! }
    var page: OrbitLibraryViewController { library.probeController! }
    var table: NSTableView { page.probeFeedTable! }
    var toast: String { model.statusBanner?.message ?? "" }

    func open(_ rows: Int) async throws {
      library.show(store: store, settings: AppSettings(defaults: defaults), section: .library, onCopy: { _, _, _ in },
                   onStoreMutated: {}, onCopyText: { { _ in .copied } })
      for _ in 0..<250 where model.items.count != rows { await pause(20) }
      guard model.items.count == rows else { throw Failure(what: "rows") }
    }
    /// What the table does when a drag begins. False: the row can't be dragged.
    @discardableResult func begin(_ id: ItemID) throws -> Bool {
      guard let row = page.probeRow(of: id) else { throw Failure(what: "row") }
      drag.clearContents()
      guard let writer = page.tableView(table, pasteboardWriterForRow: row) else { return false }
      return drag.writeObjects([writer])
    }
    func end(_ operation: NSDragOperation) {
      page.tableView(table, draggingSession: NSDraggingSession(), endedAt: .zero, operation: operation)
    }
    func data(_ type: String) -> Data? { drag.pasteboardItems?.first?.data(forType: .init(type)) }
    var types: Set<String> { Set(drag.pasteboardItems?.first?.types.map(\.rawValue) ?? []) }
    /// `id` gets what `other` holds, without Orbit knowing: whoever read it before still has the old bytes.
    func swap(_ id: ItemID, with other: ItemID) throws {
      try execute("UPDATE representation SET (data, blobHash) = (SELECT data, blobHash FROM representation WHERE itemId = '\(other.rawValue)') WHERE itemId = '\(id.rawValue)'")
    }
    func execute(_ sql: String) throws {
      var db: OpaquePointer?
      defer { sqlite3_close(db) }
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK,
            sqlite3_busy_timeout(db, 2000) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
    }
    func finish() {
      ClipDrag.end([])
      library.close()
      drag.releaseGlobally()
      defaults.removePersistentDomain(forName: suite)
    }
  }
  static func with(_ body: (Rig) async throws -> Void) async throws {
    let rig = try Rig()
    defer { rig.finish() }
    try await body(rig)
  }

  // MARK: What an app gets

  static func text() async throws {
    try await with { rig in
      let html = Synthetic.html("synthetic one")
      let id = try rig.add([(PasteboardTypes.plainText, .text("synthetic one")), (PasteboardTypes.html, .bytes(html))])
      let later = try rig.text("synthetic later")
      let plain = try rig.text("synthetic plain")
      try await rig.open(3)
      let before = NSPasteboard.general.changeCount
      try check(rig.begin(id), "a text can be dragged")
      check(rig.types.isSuperset(of: [PasteboardTypes.plainText, PasteboardTypes.html, ClipDrag.type.rawValue]), "…with its types")
      check(!rig.types.contains { $0.contains("promise") || $0 == PasteboardTypes.fileURL || $0 == PasteboardTypes.orbitItemID }, "…and no file")
      check(rig.data(PasteboardTypes.plainText) == Data("synthetic one".utf8) && rig.data(PasteboardTypes.html) == html, "an app gets the text")
      rig.end(.copy)
      try rig.begin(plain)
      try rig.swap(plain, with: later)
      check(rig.data(PasteboardTypes.plainText) == Data("synthetic later".utf8), "nothing of a text is read before an app asks")
      rig.end(.copy)
      check(NSPasteboard.general.changeCount == before, "the clipboard isn't touched")
    }
  }

  static func picture() async throws {
    try await with { rig in
      let (id, png) = try rig.picture(1), (other, otherPNG) = try rig.picture(2)
      try await rig.store.drainBackgroundWork()
      try await rig.open(2)
      try check(rig.begin(id), "a picture can be dragged")
      check(rig.types.isSuperset(of: [PasteboardTypes.png, PasteboardTypes.tiff, ClipDrag.type.rawValue]), "…as a picture")
      check(rig.drag.canReadObject(forClasses: [NSFilePromiseReceiver.self]), "…and as a file for whoever wants one")
      check(ClipDrag.clips(in: rig.drag) == [id.rawValue], "…and Orbit knows its clip")
      check(rig.data(PasteboardTypes.png) == png, "an app gets the picture as it was copied")
      check(rig.data(PasteboardTypes.tiff).flatMap(NSBitmapImageRep.init(data:))?.pixelsWide == 40, "…or converted")
      rig.end(.copy)
      try rig.begin(id)
      try rig.swap(id, with: other)
      check(rig.data(PasteboardTypes.png) == otherPNG, "nothing of a picture is read before an app asks")
      rig.end(.copy)
    }
  }

  static func file() async throws {
    try await with { rig in
      let there = rig.folder.appendingPathComponent("made-up.txt"), gone = rig.folder.appendingPathComponent("gone.txt")
      try Data("x".utf8).write(to: there)
      let id = try rig.add([(PasteboardTypes.fileURL, .bytes(there.dataRepresentation)), (PasteboardTypes.plainText, .text("made-up.txt"))])
      let missing = try rig.add([(PasteboardTypes.fileURL, .bytes(gone.dataRepresentation)), (PasteboardTypes.plainText, .text("gone.txt"))])
      let several = try rig.add([(PasteboardTypes.fileURL, .bytes(there.dataRepresentation))], [(PasteboardTypes.fileURL, .bytes(gone.dataRepresentation))])
      try await rig.open(3)
      try check(rig.begin(id) && rig.data(PasteboardTypes.fileURL) == there.dataRepresentation, "a file is dragged as that file")
      check(!rig.types.contains(PasteboardTypes.plainText), "…and not as its name")
      rig.end(.copy)
      await pause(50)
      check(rig.toast.isEmpty, "control: no note")
      try rig.begin(missing)
      check(rig.data(PasteboardTypes.fileURL) == nil, "a missing file isn't handed over")
      rig.end([])
      await pause(100)
      check(rig.toast == "File not found. It was moved or deleted.", "…and the usual note says so")
      try check(rig.begin(several) && rig.types == [ClipDrag.type.rawValue], "several files offer nothing outside")
      check(ClipDrag.clips(in: rig.drag) == [several.rawValue], "…and still go to a shelf")
      rig.end([])
      check(rig.toast == "This clip has several parts. Copy it and paste instead.", "…and a note says why")
      let mask = { (table: NSTableView, place: NSDraggingContext) in (table as NSDraggingSource).draggingSession(NSDraggingSession(), sourceOperationMaskFor: place) }
      check(mask(rig.table, .outsideApplication) == .copy && mask(rig.table, .withinApplication) == .copy, "rows may leave Orbit, as a copy")
      check(mask(rig.page.probeCollections.table, .outsideApplication) == .copy, "…from Collections too")
    }
  }

  /// A disk that takes 400 ms to say whether the file is there.
  static func disk() async throws {
    try await with { rig in
      let there = rig.folder.appendingPathComponent("made-up.txt").dataRepresentation
      let id = try rig.add([(PasteboardTypes.fileURL, .bytes(there)), (PasteboardTypes.plainText, .text("made-up.txt"))])
      let onMain = OSAllocatedUnfairLock(initialState: false), answers = OSAllocatedUnfairLock(initialState: [FileLinkStatus]())
      let files = FileLinkChecker(status: { _ in
        if Thread.isMainThread { onMain.withLock { $0 = true } }
        Thread.sleep(forTimeInterval: 0.4)
        return answers.withLock { $0.isEmpty ? .missing : $0.removeFirst() }
      })
      @MainActor func time(_ body: () throws -> Void) rethrows -> Duration { let start = ContinuousClock.now; try body(); return .now - start }
      @MainActor func begin() throws {
        rig.drag.clearContents()
        guard let writer = ClipDrag.item(for: id, in: rig.store, files: files, tell: { _ in }), rig.drag.writeObjects([writer]) else { throw Failure(what: "drag") }
      }
      answers.withLock { $0 = [.present] }
      let start = try time(begin)
      check(start < .milliseconds(300), "a slow disk doesn't hold up the start of a drag", "\(start)")
      await pause(700)
      var got: Data?
      let drop = time { got = rig.data(PasteboardTypes.fileURL) }
      check(got == there && drop < .milliseconds(300), "…nor the drop: it was asked when the drag started", "\(drop)")
      ClipDrag.end([])
      answers.withLock { $0 = [.unavailable, .present] }
      try begin()
      await pause(700)
      check(rig.data(PasteboardTypes.fileURL) == there, "a disk that woke up during the drag is asked again")
      ClipDrag.end([])
      check(!onMain.withLock { $0 }, "no disk is asked on the main thread")
    }
  }

  // MARK: What nobody gets

  static func hidden() async throws {
    try await with { rig in
      let ids = try (0..<7).map { try rig.text("synthetic \($0)") }, picture = try rig.picture(3).id
      try await rig.open(8)
      let asked = PasteboardTypes.plainText
      @MainActor func gone(_ what: String, _ id: ItemID, _ hide: () throws -> Void) throws {
        try hide()
        try check(!rig.begin(id), "a clip that is \(what) can't be dragged")
      }
      @MainActor func during(_ what: String, _ id: ItemID, _ hide: () throws -> Void) throws {
        try check(rig.begin(id), "control: a clip is dragged")
        try hide()
        check(rig.data(asked) == nil, "\(what) during the drag, an app gets nothing")
        check(ClipDrag.clips(in: rig.drag).isEmpty, "…and no shelf either")
        rig.end([])
      }
      try gone("waiting for its delete", ids[0]) { _ = rig.store.beginStagingDelete([ids[0]]) }
      try gone("known as secret", ids[1]) { rig.store.removeSecret(ids[1]) }
      try gone("deleted", ids[2]) { try rig.store.delete(ids[2]) }
      try during("staged for a delete", ids[3]) { _ = rig.store.beginStagingDelete([ids[3]]) }
      // Capture removes a secret by itself. The app then has the hub look which clips are gone, away from the main thread.
      try check(rig.begin(ids[4]), "control: a clip is dragged")
      rig.store.removeSecret(ids[4])
      check(rig.data(asked) == nil, "known as secret during the drag, an app gets nothing")
      OrbitWorkspace.shared.reconcile(rig.store)
      for _ in 0..<100 where !ClipDrag.clips(in: rig.drag).isEmpty { await pause(10) }
      check(ClipDrag.clips(in: rig.drag).isEmpty, "…and no shelf either, also when it stands on none")
      rig.end([])
      try during("deleted", ids[5]) { try rig.store.delete(ids[5]); OrbitWorkspace.shared.forget([ids[5].rawValue]) }

      try rig.begin(ids[6])
      rig.end([])
      check(rig.data(asked) == nil, "after a cancelled drag nobody gets the clip")
      try rig.begin(ids[6])
      rig.end(.copy)
      check(rig.data(asked) != nil, "after a drop an app may read a little later")

      try rig.begin(picture)
      let out = ClipDrag.out!, target = try makeTemporaryStoreDirectory("drag-hidden").appendingPathComponent("x.png")
      _ = rig.store.beginStagingDelete([picture])
      check(await write(out, to: target) != nil && !FileManager.default.fileExists(atPath: target.path), "a picture deleted during the drag leaves no file")
      check((rig.data(PasteboardTypes.png) ?? Data()).isEmpty, "…and an app gets nothing of it")
      rig.end([])
    }
  }

  /// The delegate function that the receiving app's wish ends in.
  static func write(_ out: DragOut, to url: URL) async -> Error? {
    let provider = NSFilePromiseProvider(fileType: PasteboardTypes.png, delegate: out)
    return await withCheckedContinuation { done in
      out.operationQueue(for: provider).addOperation {
        out.filePromiseProvider(NSFilePromiseProvider(), writePromiseTo: url) { done.resume(returning: $0) }
      }
    }
  }

  // MARK: A mark as secret that comes late

  /// Holds the queue that saves copies, as a long index write does.
  final class Hold: Sendable {
    private let isOn = OSAllocatedUnfairLock(initialState: false)
    func set(_ on: Bool) { isOn.withLock { $0 = on } }
    func pause() { if isOn.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.6) } }
  }
  /// Saves one copy as the running app does, then hands over what marks that copy as secret, too late.
  /// Until the first `await` of `body` no timed poll can look at the copy, so only the drag does.
  static func copied(_ type: String, _ data: Data, _ body: @MainActor (Rig, ItemID, _ mark: @MainActor () -> Void, _ judge: @MainActor () async throws -> Void) async throws -> Void) async throws {
    try await with { rig in
      let board = NSPasteboard.withUniqueName(), hold = Hold()
      board.clearContents()
      let capture = CaptureService(store: rig.store, defaults: rig.defaults, pasteboard: board, beforeIngest: { hold.pause() })
      capture.start()
      defer { capture.stop(); board.releaseGlobally() }
      @MainActor func judge() async throws {
        hold.set(false)
        _ = ClipboardDoor.pass(board)
        for _ in 0..<1000 where capture.gate.capturesInFlight > 0 { await pause(4) }
        guard capture.gate.capturesInFlight == 0 else { throw Failure(what: "the copy") }
      }
      board.clearContents() // a new copy, not a late part of what was there at the start
      board.setData(data, forType: .init(type))
      rig.clipboard = board
      try await judge()
      guard let id = try rig.store.page(type == PasteboardTypes.png ? .images : .text, limit: 1).items.first?.id else { throw Failure(what: "no copy") }
      try await body(rig, id, { hold.set(true); board.setString("", forType: .init(PasteboardTypes.concealed)) }, judge)
    }
  }
  static func late() async throws {
    let words = Data("made up password".utf8)
    var notes: [PasteNotice] = []
    // A row asks for the same, but would need time to show up.
    @MainActor func begin(_ rig: Rig, _ id: ItemID) -> Bool {
      rig.drag.clearContents()
      guard let writer = ClipDrag.item(for: id, in: rig.store, tell: { notes.append($0) }) else { return false }
      return rig.drag.writeObjects([writer])
    }
    func isBusy() -> Bool { notes.count == 1 && notes[0].title == "Not yet. Try again." }

    try await copied(PasteboardTypes.plainText, words) { rig, id, mark, judge in
      check(begin(rig, id), "control: a clip that was just copied can be dragged")
      ClipDrag.end([])
      mark()
      check(!begin(rig, id), "marked as secret, but not judged yet, it can't")
      check(isBusy(), "…and a note says to try again", "\(notes.count) notes")
      try await judge()
      check(rig.store.isHidden(id) || (try? rig.store.dragKind(of: id)) == nil, "control: it was secret")
    }
    notes = []
    try await copied(PasteboardTypes.plainText, words) { rig, id, mark, judge in
      // From 100 ms on, a look at the clipboard can be the last one at this copy. The drag's isn't.
      usleep(120_000)
      check(begin(rig, id), "control: a clip is dragged")
      mark()
      check((rig.data(PasteboardTypes.plainText) ?? Data()).isEmpty, "marked as secret during the drag, an app gets nothing")
      await pause(50)
      check(isBusy(), "…and a note says to try again", "\(notes.count) notes")
      ClipDrag.end([])
      try await judge()
      check(rig.store.isHidden(id) || (try? rig.store.dragKind(of: id)) == nil, "control: it was secret")
    }
    try await copied(PasteboardTypes.plainText, words) { rig, id, mark, judge in
      // The app adds a format late, and the mark only after the drag's look has read that one.
      usleep(120_000)
      rig.clipboard?.setData(Synthetic.html("made up password"), forType: .init(PasteboardTypes.html))
      check(!begin(rig, id), "a drag waits for the rest of a copy")
      // Saved on another thread meanwhile. The timed poll gets no turn, so the mark is there before its look.
      var isRead = false
      for _ in 0..<200 where !isRead {
        await pause(10)
        if case .text(let types)? = try? rig.store.dragKind(of: id) { isRead = types.contains(PasteboardTypes.html) }
      }
      check(isRead, "control: the rest was read, without the mark")
      mark()
      try await judge()
      try await judge()
      check(rig.store.isHidden(id) || (try? rig.store.dragKind(of: id)) == nil, "a drag's look isn't the last one: a mark that comes after it is seen")
    }
    try await copied(PasteboardTypes.png, Synthetic.image(width: 40, height: 30, format: .png, seed: 6)) { rig, id, mark, judge in
      check(begin(rig, id), "control: a picture is dragged")
      mark()
      let out = ClipDrag.out!, target = try makeTemporaryStoreDirectory("drag-late").appendingPathComponent("x.png")
      check(await write(out, to: target) != nil && !FileManager.default.fileExists(atPath: target.path), "marked as secret during the drag, it leaves no file")
      ClipDrag.end([])
      try await judge()
    }
  }

  // MARK: Files

  /// Every name a folder showed while it was watched: what a kill at that moment would leave behind.
  final class Watch: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = [], isDone = false
    private let ended = DispatchSemaphore(value: 0)
    private(set) var looks = 0
    init(_ folder: URL) {
      Thread.detachNewThread { [self] in
        while !lock.withLock({ isDone }) {
          let found = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
          lock.withLock { names.formUnion(found); looks += 1 }
        }
        ended.signal()
      }
    }
    func stop() -> Set<String> { lock.withLock { isDone = true }; ended.wait(); return names }
  }
  static func everyFile(_ folder: URL) -> Set<String> {
    Set(FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? [])
  }

  static func files() async throws {
    try await with { rig in
      let words = "synthetic-words-in-a-title"
      // Made of noise, so it is large enough to be seen while it is written.
      let png = Synthetic.image(width: 1600, height: 1200, format: .png, seed: 4)
      let id = try rig.add([(PasteboardTypes.png, .bytes(png)), (PasteboardTypes.html, .text("<p>\(words)</p>"))])
      try await rig.store.drainBackgroundWork()
      try await rig.open(1)
      let temporary = FileManager.default.temporaryDirectory
      let kept = everyFile(temporary)
      try rig.begin(id)
      _ = rig.types
      rig.end([])
      check(everyFile(temporary) == kept, "a cancelled drag leaves no file")
      try rig.begin(id)
      check(everyFile(temporary) == kept, "…and one that is under way has none")
      let out = ClipDrag.out!
      let name = out.filePromiseProvider(NSFilePromiseProvider(), fileNameForType: PasteboardTypes.png)
      check(name.range(of: #"^Soltro \d{4}-\d{2}-\d{2}-\d{6}\.png$"#, options: .regularExpression) != nil, "the file is named Soltro, date and time")
      let desk = rig.folder.appendingPathComponent("desk")
      try FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)
      let before = everyFile(temporary), watch = Watch(desk)
      rig.end(.copy)
      let failure = await write(out, to: desk.appendingPathComponent(name)), seen = watch.stop()
      check(failure == nil && (try? Data(contentsOf: desk.appendingPathComponent(name))) == png, "a drop writes the picture where it was dropped")
      check(seen == [name], "…and nothing beside it at any moment", "\(seen.count) names in \(watch.looks) looks")
      check(everyFile(temporary).subtracting(before).allSatisfy { $0.hasSuffix("desk/" + name) }, "…nor anywhere else")
      check(await write(out, to: desk.appendingPathComponent(name)) != nil, "a file that is there already stays")
    }
  }

  // MARK: A busy store

  static func busy() async throws {
    try await with { rig in
      let id = try rig.text("synthetic stays"), goes = try rig.text("synthetic goes")
      try await rig.open(2)
      // A delete that takes seconds, as one of very many clips can.
      try rig.execute("""
        CREATE VIEW slow AS WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 20000000) SELECT count(*) AS c FROM n;
        CREATE TRIGGER slow_delete BEFORE DELETE ON item BEGIN SELECT c FROM slow; END
        """)
      let store = rig.store, isDone = OSAllocatedUnfairLock(initialState: false)
      let job = Task.detached { () -> Bool in
        defer { isDone.withLock { $0 = true } }
        return (try? store.delete(goes)) != nil
      }
      await pause(150)
      let start = ContinuousClock.now, begun = try rig.begin(id), waited = ContinuousClock.now - start
      check(!isDone.withLock { $0 }, "control: the delete is still running")
      check(!begun && waited < .milliseconds(600), "a drag begun during a long delete doesn't hold the pointer", "\(waited)")
      check(rig.toast == "Not yet. Try again. Soltro is busy with your history.", "…and a note says why there is none")
      check(await job.value, "control: the delete goes through")
      try check(rig.begin(id), "afterwards the clip can be dragged")
      rig.end([])
    }
  }

  // MARK: Back on Orbit

  static func home() async throws {
    try await with { rig in
      let ids = try (0..<3).map { try rig.text("synthetic \($0)") }
      try await rig.open(3)
      var saved = 0
      let screen = DropToNotchController.ScreenTarget(
        geometry: NotchGeometry(screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982), menuBarHeight: 32, notchWidth: 192),
        hasPhysicalNotch: true)
      let drag = rig.drag, first = drag.changeCount
      let drops = DropToNotchController(
        store: rig.store, dragChangeCount: { drag.changeCount }, dragAdvertisedTypes: { DropCardView.advertisedTypes(from: drag) },
        screenForPoint: { _ in screen }, isMouseButtonDown: { true }, frontmostAppBundleID: { nil })
      drops.onSaved = { _, _ in saved += 1 }
      defer { drops.stop() }
      try rig.begin(ids[0])
      check(drag.changeCount != first, "control: a new drag")
      drops.handleDragMoved(at: NSPoint(x: 756, y: 940))
      check(!drops.isDragActive && drops.cardPanel == nil, "Orbit's own drag opens no card at the notch")
      check(!drops.handleDrop(snapshot: LivePasteboardSnapshot(drag)), "a clip dropped back isn't taken in again")
      let shelf = OrbitWorkspace.shared.data.shelves[0]
      check(!drops.handleShelfDrop(snapshot: LivePasteboardSnapshot(drag), target: shelf), "…on a shelf neither")
      rig.end([])
      drag.clearContents()
      drag.setString("synthetic from another app", forType: .string)
      drops.handleDragMoved(at: NSPoint(x: 756, y: 940))
      check(drops.isDragActive, "control: the next drag of another app is noticed")
      check(drops.handleDrop(snapshot: LivePasteboardSnapshot(drag)), "…and taken in")
      for _ in 0..<100 where saved == 0 { await pause(20) }
      let count = try rig.store.page(.text, limit: 20).items.count
      check(saved == 1 && count == 4, "…once", "\(count) clips")

      let picked = try [ids[0], ids[2]].map { id in try rig.model.items.first { $0.id == id } ?? { throw Failure(what: "item") }() }
      picked.forEach(rig.model.toggleMark)
      try check(rig.begin(ids[0]) && Set(ClipDrag.clips(in: drag)) == Set(picked.map(\.id.rawValue)), "several ticked clips go to a shelf together")
      check(rig.types == [ClipDrag.type.rawValue], "…and offer nothing outside")
      rig.end([])
      rig.model.resetMarks()
      rig.model.toggleMark(picked[0])
      try check(rig.begin(ids[0]) && rig.data(PasteboardTypes.plainText) != nil, "one ticked clip leaves Orbit like any other")
      rig.end([])
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, () async throws -> Void)] = [
      ("text", text), ("picture", picture), ("file", file), ("disk", disk), ("hidden", hidden), ("late", late), ("files", files), ("busy", busy), ("home", home),
    ]
    for (name, run) in cases {
      do { try requireOrbitGuard(); try await run() } catch { check(false, name, "stopped: \((error as? Failure)?.what ?? "\(type(of: error))")") }
    }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
