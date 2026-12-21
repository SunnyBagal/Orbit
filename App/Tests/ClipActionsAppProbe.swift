import AppKit
import ClipCore
import ClipCoreTestSupport

/// What bulk actions, shelves and the queue must never do: replace a file they could not copy, save
/// private text in the pictures folder, act on a clip the search hides, overwrite a newer copy, or
/// lose a clip's places because of a delete that was taken back.
/// Synthetic clips, a private store, private pasteboards and off-screen windows only.
@main
@MainActor
enum ClipActionsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<100 { if ok() { return }; try await Task.sleep(for: .milliseconds(30)) }
    throw Failure(description: "Timed out: \(what)")
  }

  static let files = FileManager.default
  static func partials(in folder: URL) -> Int {
    ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".orbit-partial") }.count
  }
  static func mode(_ url: URL) -> Int { ((try? files.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int) ?? -1 }
  static func labels(_ view: NSView) -> [String] {
    (view.accessibilityLabel().map { [$0] } ?? []) + ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await run()
      print("Clip actions: saves, checks, joined copies, staged deletes, queue undo, archives, sorting, floating and notch shelves and calendar passed.")
    } catch {
      print("Clip actions probe failed: \(error)")
      exit(1)
    }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("clip-actions-probe")
    defer { try? files.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    let pictures = folder.appendingPathComponent("Pictures"), privateRoot = folder.appendingPathComponent("Private"), work = folder.appendingPathComponent("Work")
    for f in [pictures, privateRoot, work] { try files.createDirectory(at: f, withIntermediateDirectories: true) }
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pictures.path)

    var change = 0
    let start = Date(timeIntervalSince1970: 1_765_000_000)
    func ingest(_ parts: [(String, Provider)]) throws -> ItemID {
      change += 1
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, parts),
        context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: start.addingTimeInterval(Double(change)))) else { throw Failure(description: "Not stored") }
      return id
    }
    func text(_ s: String) throws -> ItemID { try ingest([(PasteboardTypes.plainText, .text(s))]) }
    for i in 0..<220 { _ = try text("Older synthetic line \(i)") }
    let oldest = try store.libraryPage(filter: LibraryFilter(), after: nil, limit: 200).items.last!.id
    let source = work.appendingPathComponent("report.txt")
    try Data("new report".utf8).write(to: source)
    let file = try ingest([(PasteboardTypes.fileURL, .bytes(source.dataRepresentation)), (PasteboardTypes.plainText, .text("report.txt"))])
    let beta = try text("beta synthetic"), alpha = try text("alpha synthetic")
    let image = try ingest([(PasteboardTypes.png, .bytes(Synthetic.image(width: 60, height: 40, format: .png, seed: 4)))])
    try await store.drainBackgroundWork()

    let suite = "orbit-clip-actions-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.imageExportDirectory = pictures.path
    settings.values.secureTextExportDirectory = privateRoot.path
    let board = NSPasteboard(name: .init("orbit.clip-actions.\(UUID())"))
    defer { board.releaseGlobally() }
    var copied: [ItemID] = []
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: settings, onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                 onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
    guard let model = library.activeModel else { throw Failure(description: "No Library") }
    try await wait("the history") { model.items.count == 50 && !model.isLoadingPage }
    func item(_ id: ItemID) throws -> ItemSummary { try store.summary(id) }
    func mark(_ ids: [ItemID]) throws { model.resetMarks(); for id in ids { model.toggleMark(try item(id)) }; try require(model.marks.ids == ids, "Setup: checks \(model.marks.count) of \(ids.count)") }

    // 1. Save As over an existing file, when the source is gone by the time it is copied.
    let target = work.appendingPathComponent("existing.txt")
    try Data("keep me".utf8).write(to: target)
    model.askDestination = { _, _ in try? files.removeItem(at: source); return target }
    try mark([file])
    let lost = await model.savePicked(choosing: true)
    try require(lost == nil && (try Data(contentsOf: target)) == Data("keep me".utf8), "A failed Save As changed the file that was there")
    try require(partials(in: work) == 0 && model.statusBanner?.isError == true, "A failed Save As left a partial file or said nothing")
    // The source itself under another spelling, and through a hard link.
    try Data("the source".utf8).write(to: source)
    let link = work.appendingPathComponent("hard-link.txt")
    try files.linkItem(at: source, to: link)
    for same in [work.appendingPathComponent("REPORT.txt"), link] where files.fileExists(atPath: same.path) {
      do { try ClipBundle.copyFile(source, to: same); throw Failure(description: "The source was replaced with itself: \(same.lastPathComponent)") } catch ClipBundle.Failure.sameFile {}
      try require((try Data(contentsOf: source)) == Data("the source".utf8), "The source changed")
    }
    try ClipBundle.copyFile(source, to: target)
    try require((try Data(contentsOf: target)) == Data("the source".utf8) && partials(in: work) == 0, "A good Save As did not replace the file")

    // 2. The selection changes while a mixed save is reading: it still goes to the private folder.
    let before = (mode(pictures), try files.contentsOfDirectory(atPath: pictures.path).count)
    try mark([alpha, image])
    let saving = Task { await model.savePicked() }
    await Task.yield()
    try mark([image])
    guard let archive = await saving.value else { throw Failure(description: "The mixed save failed") }
    let secure = ClipboardExporter.ownedSecureDirectory(for: privateRoot)
    try require(archive.deletingLastPathComponent().standardizedFileURL == secure.standardizedFileURL, "Text went to \(archive.deletingLastPathComponent().lastPathComponent)")
    try require((mode(pictures), try files.contentsOfDirectory(atPath: pictures.path).count) == before, "The pictures folder was changed")

    // 6 (M6). Two joined saves at once keep both files.
    try mark([alpha, beta])
    async let one = model.savePicked()
    async let two = model.savePicked()
    let pair = await [one, two].compactMap { $0 }
    try require(Set(pair).count == 2 && pair.allSatisfy { files.fileExists(atPath: $0.path) }, "Two saves at once kept \(Set(pair).count) files")

    // 3. Checks belong to the rows the view asked for.
    model.resetMarks()
    model.updateQuery("alpha")
    try require(!model.showsCurrentView, "Old rows count as the new view")
    model.toggleMarkAll()
    model.toggleMark(try item(beta))
    try require(model.marks.isEmpty, "Old rows could be checked while a search was loading")
    try await wait("the search") { model.showsCurrentView && model.items.map(\.id) == [alpha] }
    model.toggleMarkAll()
    try require(model.marks.ids == [alpha], "Select all reached past the search")
    model.loadFirstPage(keepingLoadedCount: true)
    try await wait("a refresh") { !model.isLoadingPage }
    try require(model.marks.ids == [alpha], "A refresh of the same view dropped its checks")
    model.updateQuery("")
    try await wait("the whole history") { model.showsCurrentView && model.items.count == 50 }

    // 9 (M4). One checked clip past the loaded rows still copies.
    try require(!model.items.contains { $0.id == oldest }, "Setup: the oldest clip is loaded")
    model.marks.checkAll([ClipMark(id: oldest, form: .text)])
    model.copyPicked()
    try await wait("a copy of a clip that is not loaded") { copied == [oldest] }

    // 4. A joined copy loses to anything copied while it was reading.
    board.clearContents()
    try mark([alpha, beta])
    model.copyPicked()
    board.clearContents()
    board.setString("newer, from another app", forType: .string)
    try await Task.sleep(for: .milliseconds(400))
    try require(board.string(forType: .string) == "newer, from another app", "A slow joined copy replaced a newer one")
    let write = Paster.textCopy(to: board)
    Paster.copy(beta, plainText: true, store: store, pasteboard: board) { _ in }
    try require(write("late") == .superseded && board.string(forType: .string) == "beta synthetic", "A slow joined copy replaced Orbit's own newer one")
    model.copyPicked()
    try await wait("a joined copy") { board.string(forType: .string) == "alpha synthetic\nbeta synthetic" }

    // 8 (M3). A joined text is all or nothing.
    let gone = try text("gone soon"), both = [try item(alpha), try item(gone)]
    try store.delete(gone)
    do { _ = try ClipBundle.joinedText(both, from: store); throw Failure(description: "A joined text left a clip out") } catch ClipBundle.Failure.nothingLeft {}

    // 6 (M1). A staged delete keeps the clip's places; a final one gives them up.
    let hub = OrbitWorkspace.shared, kept = hub.data
    defer { hub.update { $0 = kept } }
    let shelf = Shelf(id: UUID(), group: "Personal", name: "One"), other = Shelf(id: UUID(), group: "Personal", name: "Two")
    hub.update { record in
      record.shelves = [shelf, other]
      record.shelves[0].ids = [alpha, beta, image].map(\.rawValue)
      record.shelves[1].ids = [beta].map(\.rawValue)
      record.selected = shelf.id
      record.queue = [beta, alpha].map(\.rawValue)
    }
    let token = try store.stageDelete([beta])
    try require((try store.missingClips([beta.rawValue])).isEmpty, "A staged clip counts as gone")
    hub.reconcile(store)
    try await Task.sleep(for: .milliseconds(200))
    _ = try store.undoStagedDelete(token: token)
    try require(hub.data.shelves[0].ids == [alpha, beta, image].map(\.rawValue) && hub.data.queue == [beta, alpha].map(\.rawValue), "A delete that was taken back lost the clip's places")

    // 7 (M2). Undo takes back the edit, and only the edit.
    hub.editQueue { $0.reverse() }
    hub.update { $0.advance(alpha.rawValue, delivered: true) }
    hub.editQueue { _ in }
    hub.update { $0.add(image.rawValue, to: nil) }
    hub.undoQueueEdit()
    try require(hub.data.queue == [beta, image].map(\.rawValue) && !hub.canUndoQueue, "Queue Undo brought back a pasted clip or dropped a new one")
    hub.editQueue { $0.removeAll() }
    hub.forget([beta.rawValue])
    hub.undoQueueEdit()
    try require(hub.data.queue == [image.rawValue], "Queue Undo brought back a deleted clip")
    hub.update { $0.shelves[0].ids = [alpha, image].map(\.rawValue); $0.shelves[1].ids = [alpha.rawValue] }

    // 12, 13 (M7, M8). The notch shelf forgets its picks with its shelf, and goes away when closed.
    weak var weakPage: NotchShelfPage?
    do {
      let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 696, height: 382), styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let page = NotchShelfPage(store: store, queue: false)
      weakPage = page
      page.frame = NSRect(x: 0, y: 0, width: 696, height: 350)
      window.contentView?.addSubview(page)
      page.refresh()
      try await wait("the shelf's clips") { labels(page).contains("Select text clip") }
      let hit = all(page).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Select text clip" }
      hit?.performClick(nil)
      try require(labels(page).contains("1 selected"), "Setup: nothing was picked")
      hub.update { $0.selected = other.id }
      page.refresh()
      try require(!labels(page).contains { $0.hasSuffix("selected") }, "A pick carried over to another shelf")
      try require(!labels(page).contains { $0.contains("alpha") && $0 != "alpha synthetic" }, "A label carries clip text")
      page.removeFromSuperview()
      window.contentView = nil
    }
    try await wait("the notch shelf to go away") { weakPage == nil }

    // A mixed archive, unpacked by the system: every name, byte and count, with two files of one name.
    let twin = work.appendingPathComponent("twin"); try files.createDirectory(at: twin, withIntermediateDirectories: true)
    let firstFile = work.appendingPathComponent("same.txt"), secondFile = twin.appendingPathComponent("same.txt")
    try Data("first file".utf8).write(to: firstFile); try Data("second file".utf8).write(to: secondFile)
    let f1 = try ingest([(PasteboardTypes.fileURL, .bytes(firstFile.dataRepresentation)), (PasteboardTypes.plainText, .text("same.txt"))])
    let f2 = try ingest([(PasteboardTypes.fileURL, .bytes(secondFile.dataRepresentation)), (PasteboardTypes.plainText, .text("same.txt "))])
    try await store.drainBackgroundWork()
    let bundle = work.appendingPathComponent("bundle.zip"), out = work.appendingPathComponent("out")
    try ClipBundle.writeArchive(try [alpha, beta, image, f1, f2].map(item), from: store, to: bundle, replacing: false)
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    unzip.arguments = ["-x", "-k", bundle.path, out.path]
    try unzip.run(); unzip.waitUntilExit()
    let stored = try store.exportableImage(for: image)
    let expected: [String: Data] = ["Text-1.txt": Data("alpha synthetic".utf8), "Text-2.txt": Data("beta synthetic".utf8),
                                    "Image-1.\(stored?.fileExtension ?? "png")": stored?.data ?? Data(), "same.txt": Data("first file".utf8), "same 2.txt": Data("second file".utf8)]
    let names = try files.contentsOfDirectory(atPath: out.path)
    try require(unzip.terminationStatus == 0 && Set(names) == Set(expected.keys) && names.count == 5, "The archive holds \(names.sorted())")
    for (name, data) in expected { try require(!data.isEmpty && (try Data(contentsOf: out.appendingPathComponent(name))) == data, "\(name) is not what was saved") }

    // Two floating shelves: each acts for itself, whatever the Library has selected.
    let floating = FloatingShelf()
    var taken: [ItemID] = []
    floating.copy = { taken.append($0) }
    hub.update { $0.shelves[0].ids = [alpha.rawValue]; $0.shelves[1].ids = [beta.rawValue]; $0.selected = shelf.id }
    for s in hub.data.shelves { floating.show(s, store: store, near: NSPoint(x: -5000, y: -5000)) }
    defer { floating.close(shelf.id); floating.close(other.id) }
    func press(_ label: String, on id: UUID) async throws {
      var found: NSButton?
      try await wait("\(label) on a floating shelf") {
        found = floating.probeCards[id]?.contentView.map(all)?.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label || $0.title == label }
        return found != nil
      }
      _ = found!.sendAction(found!.action, to: found!.target)
    }
    hub.update { for i in $0.shelves.indices { $0.shelves[i].asGrid = true } }
    for s in hub.data.shelves { floating.show(s, store: store, near: .zero) }
    try await press("Copy text clip", on: other.id)
    try await press("Copy text clip", on: shelf.id)
    try require(taken == [beta, alpha], "A floating shelf copied another shelf's clip")
    let drag = NSPasteboard(name: .init("orbit.clip-drag.\(UUID())"))
    defer { drag.releaseGlobally(); ClipDrag.end() }
    drag.clearContents(); drag.writeObjects([ClipDrag.item(for: [image.rawValue])])
    _ = floating.probeCards[other.id]!.contentView!.performDragOperation(DragStandIn(drag))
    try require(hub.data.shelves[1].ids == [beta, image].map(\.rawValue) && hub.data.shelves[0].ids == [alpha.rawValue], "A drop landed on another shelf")

    // Sorting: the exact order, ties by the newest copy, past the store's page of 200.
    let index = try ClipOrder.index(LibraryFilter(), in: store)
    try require(index.count > 200 && index.map(\.last) == index.map(\.last).sorted(by: >), "Setup: \(index.count) clips")
    for id in index.map(\.id).enumerated().filter({ $0.offset % 7 == 3 }).map(\.element) {
      change += 1
      guard let text = try? store.exportableText(for: id) else { continue }
      _ = try store.ingest(RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))]),
                           context: CaptureContext(frontmostAppBundleID: change % 2 == 0 ? "com.example.zeta" : "com.example.alpha", now: start.addingTimeInterval(Double(change))))
    }
    let entries = try ClipOrder.index(LibraryFilter(), in: store)
    func requireSorted(_ order: ClipOrder, _ before: (ClipOrder.Entry, ClipOrder.Entry) -> Bool) async throws {
      let wanted = entries.sorted(by: before).map(\.id)
      try require(entries.ordered(by: order).map(\.id) == wanted, "\(order.rawValue): wrong order")
      model.clipOrder = order
      try await wait("\(order.rawValue)") { model.showsCurrentView && model.items.count == 50 }
      model.loadMore()
      try await wait("\(order.rawValue), page 2") { model.items.count == 100 }
      try require(model.items.map(\.id) == Array(wanted.prefix(100)), "\(order.rawValue): the list differs from the order")
    }
    func label(_ bundle: String) -> String { bundle.split(separator: ".").last.map(String.init) ?? "Unknown" }
    try require(Set(entries.map(\.copies)).count > 1 && Set(entries.map(\.app)).count > 1 && Set(entries.map(\.category)).count > 1, "Setup: nothing to sort")
    try await requireSorted(.frequency) { $0.copies != $1.copies ? $0.copies > $1.copies : $0.last > $1.last }
    try await requireSorted(.category) { let c = $0.category.localizedCaseInsensitiveCompare($1.category); return c == .orderedSame ? $0.last > $1.last : c == .orderedAscending }
    let appNames = model.appInfos.mapValues(\.name)
    func app(_ e: ClipOrder.Entry) -> String { appNames[e.app] ?? label(e.app) }
    try await requireSorted(.app) { let c = app($0).localizedCaseInsensitiveCompare(app($1)); return c == .orderedSame ? $0.last > $1.last : c == .orderedAscending }
    model.clipOrder = .recent
    try await wait("the usual order") { model.showsCurrentView }

    // In a notch shelf one click picks, and only a double-click pastes, once.
    do {
      let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 696, height: 382), styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      hub.update { $0.selected = shelf.id }
      let page = NotchShelfPage(store: store, queue: false)
      var pasted: [ItemID] = []
      page.paste = { pasted.append($0) }
      page.frame = NSRect(x: 0, y: 0, width: 696, height: 350)
      window.contentView?.addSubview(page)
      page.refresh()
      func click(_ count: Int) async throws {
        var hit: NSButton?
        try await wait("a clip to click") { hit = all(page).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Select text clip" }; return hit != nil }
        page.layoutSubtreeIfNeeded() // as the next frame does: a pick rebuilds the cards
        let at = hit!.convert(NSPoint(x: 30, y: 40), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
          NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, eventNumber: 3, clickCount: count, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        hit!.mouseDown(with: event(.leftMouseDown))
      }
      try await click(1)
      try require(pasted.isEmpty && labels(page).contains("1 selected"), "One click pasted, or picked nothing")
      try await click(2)
      try require(pasted == [alpha], "A double-click pasted \(pasted.count) times")
      window.contentView = nil
    }

    // 14 (M12). Calendar holds no events while it is hidden.
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 900, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let calendar = CalendarPage(inNotch: false)
    calendar.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    window.contentView?.addSubview(calendar)
    let today = Calendar.current.startOfDay(for: Date())
    calendar.offscreenAgenda = [Appointment(title: "Synthetic review", startDate: today.addingTimeInterval(36_000), endDate: today.addingTimeInterval(39_600), isAllDay: false, color: .blue)]
    let shown = all(calendar).count
    try require(shown > 20, "Setup: the calendar is empty")
    calendar.isHidden = true
    try require(calendar.subviews.isEmpty, "A hidden calendar keeps its events")
    calendar.palette = .light
    try require(calendar.subviews.isEmpty, "A hidden calendar reads events again")
    calendar.isHidden = false
    try require(all(calendar).count == shown, "The calendar did not come back")

    // S1: global drag recognition used to dismiss the shelf, leaving only a painted invitation.
    let orbit = OrbitApp(), notch = orbit.workspaceNotch
    defer { withExtendedLifetime(orbit) {} }
    let geometry = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900),
                                 menuBarHeight: 32, notchWidth: 200)
    var sequence = 0
    let drops = DropToNotchController(store: store, dragChangeCount: { sequence },
      dragAdvertisedTypes: { [PasteboardTypes.plainText] },
      screenForPoint: { _ in .init(geometry: geometry, hasPhysicalNotch: true) },
      frontmostAppBundleID: { "com.example.synthetic" }, watchdogInterval: 0)
    orbit.configureShelfDrops(drops)
    let empty = Shelf(id: UUID(), group: "Test", name: "Empty")
    hub.update { $0.shelves.append(empty); $0.selected = empty.id }
    _ = notch.show(.shelves, in: geometry, store: store)
    defer { drops.cancel(); notch.hide() }
    sequence += 1
    drops.handleDragMoved(at: NSPoint(x: -4500, y: 300))
    guard let root = notch.surface?.contentView,
          let tray = all(root).first(where: { $0.registeredDraggedTypes.contains(.fileURL) }) else {
      throw Failure(description: "S1 empty shelf vanished or did not register for file drops")
    }
    let center = tray.convert(NSPoint(x: tray.bounds.midX, y: tray.bounds.midY), to: nil)
    try require(root.hitTest(center) === tray && tray.registeredDraggedTypes.contains(ClipDrag.type),
                "S1 tray is covered or ignores local clips")
    drag.clearContents()
    drag.setString("Synthetic shelf drop", forType: .string)
    let info = DragStandIn(drag)
    try require(tray.draggingEntered(info) == .copy && tray.performDragOperation(info), "S1 tray refused a drop")
    try await wait("S1 saved drop on the displayed shelf") { hub.data.current?.id == empty.id && hub.data.current?.ids.count == 1 }
    try require(hub.data.shelves[0].ids == [alpha.rawValue], "S1 drop changed another shelf")
  }
}

/// Just enough of a drag for a drop: its own private pasteboard.
private final class DragStandIn: NSObject, NSDraggingInfo {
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
