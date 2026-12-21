import AppKit
import ClipCore
import ClipCoreTestSupport

/// Library problems found in Orbit Classic (T229 review, T231 fixes). Each check names the bug it
/// was written against: plant that bug and the check fails.
/// Synthetic clips, a private store, private pasteboards and off-screen windows only.
@main
@MainActor
enum ClassicLibraryAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<100 { if ok() { return }; try await Task.sleep(for: .milliseconds(30)) }
    throw Failure(description: "Timed out: \(what)")
  }
  static let files = FileManager.default

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await run()
      print("Classic Library: keys after a search, one checked copy, export, add to shelf, floating Open, Paper's appearance button, search on reopen, shelves in the details passed.")
    } catch {
      print("Classic Library probe failed: \(error)")
      exit(1)
    }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("classic-library-probe")
    defer { try? files.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    let privateRoot = folder.appendingPathComponent("Private"), pictures = folder.appendingPathComponent("Pictures")
    for f in [privateRoot, pictures] { try files.createDirectory(at: f, withIntermediateDirectories: true) }

    var change = 0
    let start = Date(timeIntervalSince1970: 1_765_000_000)
    func ingest(_ parts: [(String, Provider)]) throws -> ItemID {
      change += 1
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, parts),
        context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: start.addingTimeInterval(Double(change)))) else { throw Failure(description: "Not stored") }
      return id
    }
    func text(_ s: String) throws -> ItemID { try ingest([(PasteboardTypes.plainText, .text(s))]) }
    for i in 0..<12 { _ = try text("Filler synthetic line \(i)") }
    let beta = try text("beta synthetic"), alpha = try text("alpha synthetic")
    let image = try ingest([(PasteboardTypes.png, .bytes(Synthetic.image(width: 60, height: 40, format: .png, seed: 4)))])
    try await store.drainBackgroundWork()

    let suite = "orbit-classic-library-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.imageExportDirectory = pictures.path
    settings.values.secureTextExportDirectory = privateRoot.path
    let board = NSPasteboard(name: .init("orbit.classic-library.\(UUID())"))
    defer { board.releaseGlobally() }
    let hub = OrbitWorkspace.shared, kept = hub.data
    defer { hub.update { $0 = kept } }
    var copied: [ItemID] = []
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: settings, onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                 onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
    guard let model = library.activeModel else { throw Failure(description: "No Library") }
    try await wait("the history") { model.showsCurrentView && !model.isLoadingPage && model.items.count == 15 }
    func item(_ id: ItemID) throws -> ItemSummary { try store.summary(id) }

    // L1. Return or Command-Delete straight after typing a search reaches the focused row of the earlier
    // results. Planted bug: copyPickedByKey / deletePickedByKey call copyPicked / deletePicked unconditionally.
    model.resetMarks()
    model.selectItem(try item(beta))
    try require(model.selectedID == beta, "Setup: beta is not focused")
    model.updateQuery("alpha")
    try require(!model.showsCurrentView && model.containsItem(beta), "Setup: the search published at once")
    model.copyPickedByKey()
    model.deletePickedByKey()
    try require(copied.isEmpty, "L1: Return copied a clip of the earlier results while the search loaded")
    try require(!model.canUndoDelete && (try store.missingClips([beta.rawValue])).isEmpty, "L1: Command-Delete deleted a clip of the earlier results")
    try await wait("the search") { model.showsCurrentView && model.items.map(\.id) == [alpha] }
    try require(model.selectedID == alpha, "L1: the first result is not focused once it arrives")
    model.copyPickedByKey()
    try require(copied == [alpha], "L1: Return did not copy the search result once it arrived")
    model.updateQuery("")
    try await wait("the whole history") { model.showsCurrentView && model.items.count == 15 }
    copied.removeAll()

    // L15. One checked clip is read back before it is copied; a copy made meanwhile is newer and must stay.
    // Planted bug: copyPicked takes the writer only for several clips, or ignores it for one.
    func mark(_ ids: [ItemID]) throws {
      model.resetMarks(); for id in ids { model.toggleMark(try item(id)) }
      try require(model.marks.ids == ids, "Setup: checks \(model.marks.count) of \(ids.count)")
    }
    try mark([alpha])
    model.copyPicked()
    board.clearContents()
    board.setString("newer, from another app", forType: .string)
    try await Task.sleep(for: .milliseconds(400))
    try require(copied.isEmpty && board.string(forType: .string) == "newer, from another app", "L15: one checked clip overwrote a newer copy")
    model.copyPicked()
    try await wait("one checked clip copied") { copied == [alpha] }
    copied.removeAll()
    model.resetMarks()

    // L2. Export takes what the list shows. Planted bugs: the shelf export skips the shelf's form filter;
    // a sorted Clipboard export walks the store's newest-first order.
    let shelf = Shelf(id: UUID(), group: "Personal", name: "Mixed"), spare = Shelf(id: UUID(), group: "Personal", name: "Spare")
    hub.update { record in
      record.shelves = [shelf, spare]
      record.shelves[0].ids = [alpha, image].map(\.rawValue)
      record.selected = shelf.id
    }
    library.show(store: store, settings: settings, section: .tool(.shelves), onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                 onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
    model.openShelf(shelf.id)
    try await wait("the mixed shelf") { model.showsCurrentView && !model.isLoadingPage && Set(model.items.map(\.id)) == [alpha, image] }
    model.shelfForm = .image
    try await wait("the shelf's images") { model.showsCurrentView && !model.isLoadingPage && model.items.map(\.id) == [image] }
    let hidden = await model.exportCurrentViewToSecureText()
    try require(hidden == nil, "L2: a shelf showing only images exported its text clip")
    model.shelfForm = nil
    library.show(store: store, settings: settings, section: .library, onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                 onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
    change += 1 // beta copied again: two copies, then something newer
    _ = try store.ingest(RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text("beta synthetic"))]),
                         context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: start.addingTimeInterval(Double(change))))
    let gamma = try text("gamma synthetic")
    try await store.drainBackgroundWork()
    model.clipOrder = .frequency
    try await wait("most copied first") { model.showsCurrentView && !model.isLoadingPage && model.items.first?.id == beta }
    guard let sorted = await model.exportCurrentViewToSecureText() else { throw Failure(description: "L2: the sorted export failed") }
    let written = try String(contentsOf: sorted, encoding: .utf8)
    guard let b = written.range(of: "beta synthetic"), let g = written.range(of: "gamma synthetic") else { throw Failure(description: "L2: the sorted export left a clip out") }
    try require(b.lowerBound < g.lowerBound, "L2: a sorted export is not in the list's order")
    model.clipOrder = .recent
    try await wait("the usual order") { model.showsCurrentView && !model.isLoadingPage && model.items.first?.id == gamma }

    // L3. Add to shelf after the chosen shelf is deleted. Planted bug: Add keeps the deleted shelf's ID
    // (`targetShelf ?? current`) while the menu shows the first shelf left, and nothing is added.
    guard let controller = library.probeController else { throw Failure(description: "No controller") }
    func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
    func control<T: NSControl>(_ type: T.Type, _ name: String) throws -> T {
      guard let found = views(controller.view).compactMap({ $0 as? T }).first(where: { $0.accessibilityLabel() == name || ($0 as? NSButton)?.title == name })
      else { throw Failure(description: "No \(name)") }
      return found
    }
    model.resetMarks()
    model.selectItem(try item(gamma))
    let destination = try control(StudyPopUp.self, "Destination shelf"), add = try control(StudyButton.self, "Add to shelf")
    try await wait("both shelves in the menu") { destination.numberOfItems == 2 }
    destination.selectItem(at: 1)
    _ = destination.sendAction(destination.action, to: destination.target)
    hub.update { $0.shelves.removeAll { $0.id == spare.id } }
    try await wait("the menu without the deleted shelf") { destination.numberOfItems == 1 }
    try require(destination.titleOfSelectedItem == shelf.label, "L3: the menu shows \(destination.titleOfSelectedItem ?? "nothing")")
    _ = add.sendAction(add.action, to: add.target)
    try require(hub.data.shelves.first?.ids.contains(gamma.rawValue) == true, "L3: Add to shelf did nothing after the chosen shelf was deleted")

    // S2. A floating shelf's Open shows that shelf's clips, not the Collections grid. The app wires `open`
    // as below (OrbitApp.configureWorkspace). Planted bugs: the card ignores `open` and only opens the
    // Shelves section; LibraryWindow.openShelf leaves the grid up.
    let floating = FloatingShelf()
    floating.open = { shelfID in
      library.show(store: store, settings: settings, section: .tool(.shelves), onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                   onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
      library.openShelf(shelfID)
    }
    hub.update { $0.shelves.append(spare); $0.shelves[1].ids = [beta.rawValue]; $0.selected = shelf.id }
    floating.show(hub.data.shelves[1], store: store, near: NSPoint(x: -5000, y: -5000))
    defer { floating.close(spare.id) }
    var openButton: NSButton?
    try await wait("Open on the floating shelf") {
      openButton = floating.probeCards[spare.id]?.contentView.map(views)?.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Open Spare in the Library" }
      return openButton != nil
    }
    try require(model.activeSection == .library, "Setup: the Library is not on Clipboard")
    _ = openButton!.sendAction(openButton!.action, to: openButton!.target)
    try require(model.tool == .shelves && hub.data.current?.id == spare.id, "S2: Open did not go to the floating shelf")
    try await wait("the floating shelf's clips") { model.showsCurrentView && !model.isLoadingPage && model.items.map(\.id) == [beta] }
    try require(controller.probeCollections.isHidden, "S2: Open on a floating shelf shows the Collections grid")

    // L4. Paper is always light: its moon would only turn Match system off. Planted bugs: the toolbar
    // button stays enabled as "Dark appearance"; toggleAppearance runs on Paper.
    let designBefore = LibraryTheme.current.design
    LibraryTheme.select(.paper, defaults: defaults, persist: false)
    defer { LibraryTheme.select(designBefore, defaults: defaults, persist: false) }
    func appearanceButton() -> StudyButton? {
      library.probeController.map { views($0.view) }?.compactMap { $0 as? StudyButton }.first { $0.accessibilityLabel() == "Paper is always light" }
    }
    try await wait("Paper's appearance button") { LibraryTheme.current.design == .paper && appearanceButton() != nil }
    try require(appearanceButton()?.isEnabled == false, "L4: Paper offers a light/dark button that does nothing")
    LibraryTheme.toggleAppearance(defaults)
    try require(LibraryDesign.matchesSystem(in: defaults) && LibraryTheme.current.design == .paper, "L4: the moon on Paper turned Match system off")

    // L6. A shelf's search does not follow the person to Clipboard, in the field or in the results.
    // Planted bugs: selectSection clears the query only after the toolbar was drawn (the field keeps
    // the shelf's search); selectScope keeps a shelf's query for the history.
    guard let page = library.probeController else { throw Failure(description: "No controller") }
    func searchField() -> NSTextField? {
      views(page.view).compactMap { $0 as? NSTextField }.first { $0.isEditable && ($0.accessibilityLabel() == "Search clips" || $0.accessibilityLabel() == "Search this shelf") }
    }
    func searchShelf() async throws {
      library.show(store: store, settings: settings, section: .tool(.shelves), onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                   onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
      library.openShelf(shelf.id)
      try await wait("the shelf") { model.tool == .shelves && model.showsCurrentView && !model.isLoadingPage && !model.items.isEmpty }
      guard let field = searchField() else { throw Failure(description: "No search field") }
      field.stringValue = "alpha"
      model.updateQuery("alpha")
      try await wait("the shelf's search") { model.showsCurrentView && !model.isLoadingPage && model.items.map(\.id) == [alpha] }
    }
    try await searchShelf()
    library.show(store: store, settings: settings, section: .library, onCopy: { id, _, done in copied.append(id); done(.init(result: .copiedOnly)) },
                 onStoreMutated: {}, onCopyText: { Paster.textCopy(to: board) })
    try await wait("Clipboard") { model.activeSection == .library && model.showsCurrentView && !model.isLoadingPage }
    try require(model.query.isEmpty && model.items.count > 1, "L6: Clipboard reopened with the shelf's search")
    try require(searchField()?.stringValue == "", "L6: the search field still shows the shelf's search over unfiltered results")
    try await searchShelf()
    model.selectScope(.all)
    try await wait("Clipboard from the sidebar") { model.activeSection == .library && model.showsCurrentView && !model.isLoadingPage }
    try require(model.query.isEmpty && searchField()?.stringValue == "", "L6: the sidebar's Clipboard carried the shelf's search into history")

    // L11. The details' Shelves row follows an add while the clip stays shown. Planted bug:
    // workspaceChanged refreshes only the inspector tools, so the row still says None.
    guard let loose = model.items.first(where: { item in !hub.data.shelves.contains { $0.ids.contains(item.id.rawValue) } }) else {
      throw Failure(description: "Setup: every loaded clip is on a shelf")
    }
    model.selectItem(loose)
    func shelvesRow() -> String? { page.probeDetailRows.first { $0.label == "Shelves" }?.value }
    try await wait("the clip's details") { model.selectedID == loose.id && page.probeDetailRows.count > 1 }
    if shelvesRow() == nil, let more = views(page.view).compactMap({ $0 as? StudyButton }).first(where: { $0.title == "Show More" }) {
      _ = more.sendAction(more.action, to: more.target)
    }
    try await wait("the Shelves row") { shelvesRow() == "None" }
    model.addPicked(to: shelf.id)
    try require(hub.data.shelves.first { $0.id == shelf.id }?.ids.contains(loose.id.rawValue) == true, "Setup: the add did not happen")
    try require(shelvesRow() == shelf.name, "L11: the details say \(shelvesRow() ?? "nothing") after a successful add")
  }
}
