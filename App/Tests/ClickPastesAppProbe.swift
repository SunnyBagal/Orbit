import AppKit
import ClipCore
import ClipCoreTestSupport

/// One click on a row of the open panel pastes that clip. Made-up clips, a private pasteboard, windows off screen;
/// ⌘V is only counted. The mouse events go through the panel's window, as a real click comes in.
@main
@MainActor
enum ClickPastesAppProbe {
  struct Failure: Error { let what: String }

  static let hub = OrbitWorkspace.shared, board = NSPasteboard.withUniqueName()
  static var app: OrbitApp!, store: ClipStore!, panel: NSWindow!
  static var clips: [ItemID] = [], posts = 0, outcomes = 0, passed = 0, failed = 0

  static func check(_ ok: Bool, _ what: String, _ more: String = "") {
    if ok { passed += 1 } else { failed += 1 }
    print((ok ? "ok   " : "BAD  ") + what + (more.isEmpty ? "" : " | " + more))
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func eventually(_ done: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(5)
    while !done() {
      guard ContinuousClock.now < end else { return false }
      await pause(10)
    }
    return true
  }

  // MARK: The panel

  static func table(in view: NSView?) -> HistoryTableView? {
    guard let view else { return nil }
    return view as? HistoryTableView ?? view.subviews.lazy.compactMap { table(in: $0) }.first
  }
  static func row(of id: ItemID) -> Int? {
    guard let table = table(in: panel.contentView) else { return nil }
    return (0..<table.numberOfRows).first { (table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? HistoryCell)?.itemID == id }
  }

  static func open() async throws {
    hub.openClipboard?()
    guard await eventually({ panel.isVisible && clips.allSatisfy { row(of: $0) != nil } }) else { throw Failure(what: "the panel isn't open with every clip") }
  }

  /// `place` is in the table. The mouse-up waits in the queue, where the table looks for it.
  static func click(_ place: NSPoint, on table: HistoryTableView) throws {
    func event(_ type: NSEvent.EventType) throws -> NSEvent {
      guard let event = NSEvent.mouseEvent(with: type, location: table.convert(place, to: nil), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { throw Failure(what: "no event") }
      return event
    }
    panel.postEvent(try event(.leftMouseUp), atStart: false)
    panel.sendEvent(try event(.leftMouseDown))
    while NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {}
  }

  /// The clip that Soltro's own marker names on the board.
  static var written: String? { board.data(forType: .init(PasteboardTypes.orbitItemID)).map { String(decoding: $0, as: UTF8.self) } }

  static func reset() -> Int {
    (posts, outcomes) = (0, 0)
    board.clearContents()
    board.setString("what was there", forType: .string)
    return board.changeCount
  }

  // MARK: Checks

  /// A click below the last row: nothing to paste there.
  static func clickBeside() async throws {
    guard let table = table(in: panel.contentView), table.numberOfRows > 0 else { throw Failure(what: "no table") }
    let last = table.rect(ofRow: table.numberOfRows - 1), place = NSPoint(x: last.midX, y: last.maxY + 40)
    check(table.visibleRect.contains(place) && table.row(at: place) == -1, "control: there is room below the last row")
    let count = reset()
    try click(place, on: table)
    await pause(400)
    check(posts == 0 && outcomes == 0, "a click beside the clips pastes nothing", "\(posts) ⌘V")
    check(board.changeCount == count && board.string(forType: .string) == "what was there", "…and leaves the clipboard alone")
    check(panel.isVisible, "…and the panel stays open")
  }

  static func clickClip(_ index: Int) async throws {
    guard let table = table(in: panel.contentView), let row = row(of: clips[index]) else { throw Failure(what: "no row") }
    let first = clips.compactMap { Self.row(of: $0) }.min()
    check(row != first && row != table.selectedRow, "control: clip \(index) is neither the first one nor the chosen one", "row \(row), chosen \(table.selectedRow)")
    _ = reset()
    let rect = table.rect(ofRow: row)
    try click(NSPoint(x: rect.midX, y: rect.midY), on: table)
    check(await eventually { outcomes > 0 }, "a click on clip \(index) pastes")
    await pause(400) // room for a second one
    check(posts == 1 && outcomes == 1, "…once", "\(posts) ⌘V, \(outcomes) pastes")
    check(written == clips[index].rawValue && board.string(forType: .string) == "synthetic clip \(index)", "…exactly that clip",
          "clip \(clips.firstIndex { $0.rawValue == written }.map(String.init) ?? "none")")
    check(await eventually { !panel.isVisible }, "…and the panel closes")
  }

  // MARK: The app

  static func start(_ defaults: UserDefaults, _ folder: URL) throws {
    store = try ClipStore(directory: folder)
    for index in 0..<4 {
      let context = CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date(timeIntervalSinceNow: Double(index - 60)))
      let snapshot = RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text("synthetic clip \(index)"))])
      guard case .stored(let id) = try store.ingest(snapshot, context: context) else { throw Failure(what: "a clip wasn't stored") }
      clips.append(id)
    }
    guard let screen = NSScreen.main else { throw Failure(what: "no screen") }
    let settings = AppSettings(defaults: defaults)
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    app = OrbitApp(environment: environment) { id, mode, store, completion in
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { true }, pasteboard: board, frontmostApp: { 1 },
                   postCommandV: { posts += 1 }) { outcomes += 1; completion($0) }
    }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(screen: screen))
    panel = NSApp.windows.first { $0.accessibilityLabel() == "Soltro Text History" }
    guard panel != nil else { throw Failure(what: "no panel") }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "orbit-click-pastes-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { print("STOPPED no defaults"); exit(2) }
    var stopped = false
    do {
      try requireOrbitGuard()
      let folder = try makeTemporaryStoreDirectory("click-pastes")
      defer { try? FileManager.default.removeItem(at: folder) }
      try start(defaults, folder)
      try await open()
      try await clickBeside()
      // The same open panel, so the click beside the clips could have pasted.
      try await clickClip(1)
      try await open()
      try await clickClip(2)
    } catch {
      print("STOPPED \(error)")
      stopped = true
    }
    defaults.removePersistentDomain(forName: suite)
    board.releaseGlobally()
    print("\(passed) of \(passed + failed) ok")
    if stopped || failed > 0 { exit(1) }
  }
}
