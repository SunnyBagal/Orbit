import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

@_silgen_name("orbit_guard_complete") private func childDone()

/// What becomes of each ⌘V of the paste queue: when its clip leaves, how long keys are held, and
/// that a press never vanishes. Synthetic clips, a private pasteboard and synthetic key events.
/// Runs every check before it fails, so one run shows them all.
@main @MainActor
struct PasteQueueTurnsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    var finished = false
    Task { @MainActor in
      do {
        try requireOrbitGuard()
        if let name = ProcessInfo.processInfo.environment["TURNS_BOARD"] { try await child(name) }
        try await verify()
      } catch {
        FileHandle.standardError.write(Data("Paste queue turns stopped: \(error)\n".utf8))
        exit(1)
      }
      guard failed == 0 else {
        FileHandle.standardError.write(Data("Paste queue turns: \(failed) of \(checks) checks failed\n".utf8))
        exit(1)
      }
      print("Paste queue turns: \(checks) checks passed")
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
  }

  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static let hub = OrbitWorkspace.shared
  static var board = NSPasteboard.withUniqueName()
  static let extra = NSPasteboard.PasteboardType("com.example.turns.extra")
  static let more = NSPasteboard.PasteboardType("com.example.turns.more")
  static var store: ClipStore!
  static var mode: PasteQueueMode!
  static var notes: [String] = []
  /// What the stand-in app read: the number of its ⌘V, then the data.
  static var pasted: [String] = []
  static var own = false, change = 0
  nonisolated static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  /// Orbit's main thread is stuck.
  static func block(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

  static func ingest(_ entries: [(String, Provider)]) throws -> String {
    change += 1
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, entries),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure(description: "No clip") }
    return id.rawValue
  }

  /// Three formats, so one paste can read several.
  static func clip(_ s: String) throws -> String {
    try ingest([(PasteboardTypes.plainText, .text(s)), (extra.rawValue, .text(s + "+")), (more.rawValue, .text(s + "++"))])
  }

  static func makeMode() {
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { own }
    environment.repeatDelay = { 0.3 }
    environment.startTap = { _ in true }
    mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    mode.tell = { notes.append($0.title) }
    hub.pasteMode = mode
  }

  static func begin(_ ids: [String]) async {
    mode.turnOff()
    mode.wrote = nil
    await pause(30)
    hub.update { $0.queue = ids }
    pasted = []
    notes = []
    board.clearContents()
    board.setString("before", forType: .string)
    mode.turnOn()
    await pause(80)
  }

  nonisolated static func key(repeated: Bool) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
    event.flags = .maskCommand
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
    return event
  }

  struct Seen: Sendable, CustomStringConvertible {
    let taken: Bool, ms: Int
    var description: String { (taken ? "taken " : "passed ") + "\(ms) ms" }
  }
  struct Read { let after: Int, type: NSPasteboard.PasteboardType }
  static let quick = [Read(after: 5, type: .string)]

  /// Keys struck at these times, on a thread of their own like the tap's. A key struck while the one
  /// before it is held waits behind it. The app reads the pasteboard for each ⌘V that reaches it.
  static func strike(_ at: [Int], reads: [Read] = quick, repeatsFrom: Int = .max) async -> [Seen] {
    guard let tap = mode.tap else { return [] }
    return await withCheckedContinuation { done in
      Thread.detachNewThread {
        let start = now
        var seen: [Seen] = []
        for (n, ms) in at.enumerated() {
          let wait = start + Double(ms) / 1000 - now
          if wait > 0 { Thread.sleep(forTimeInterval: wait) }
          let began = now
          let taken = tap.received(.keyDown, key(repeated: n >= repeatsFrom))
          seen.append(Seen(taken: taken, ms: Int((now - began) * 1000)))
          if !taken { DispatchQueue.main.async { MainActor.assumeIsolated { arrive(n + 1, reads) } } }
        }
        done.resume(returning: seen)
      }
    }
  }

  static func arrive(_ n: Int, _ reads: [Read]) {
    for r in reads {
      Task { @MainActor in
        await pause(r.after)
        let read = board.string(forType: r.type)
        pasted.append("\(n):" + (r.type == .fileURL && read != nil ? "file" : read ?? "nothing"))
      }
    }
  }

  static func verify() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    defer { board.releaseGlobally() }
    let folder = try makeTemporaryStoreDirectory()
    store = try ClipStore(directory: folder)
    makeMode()
    let ids = try ["one", "two", "three"].map(clip)
    try await files(folder, ids)
    await frozen(ids)
    await stopped(ids)
    await order(ids)
    try await deleted(ids)
    try await library(ids)
    try await dragged(ids)
    await bar()
    try await crash()
  }

  // MARK: A clip leaves when an app has read it, in any form

  static func files(_ folder: URL, _ ids: [String]) async throws {
    let file = folder.appendingPathComponent("synthetic.txt")
    try Data("x".utf8).write(to: file)
    let bare = try ingest([(PasteboardTypes.fileURL, .bytes(file.dataRepresentation))])
    // As Finder copies a file: its link and its name. An app that wants the file reads only the link.
    let named = try ingest([(PasteboardTypes.fileURL, .bytes(file.dataRepresentation)), (PasteboardTypes.plainText, .text("synthetic.txt"))])
    for (name, id) in [("a file", bare), ("a file with its name", named)] {
      await begin([id, ids[0], ids[1]])
      let first = await strike([0], reads: [Read(after: 20, type: .fileURL)])
      await pause(400)
      let second = await strike([0])
      await pause(100)
      check(pasted == ["1:file", "1:one"] && hub.data.queue == [ids[1]], "\(name): leaves when its link is read, then the next clip",
            "\(pasted), \(first + second), \(hub.data.queue.count) left of 3")
      await begin([id, ids[0]])
      _ = await strike([0], reads: [])
      await pause(1_000)
      check(hub.data.queue == [id, ids[0]], "\(name): stays while no app has read it", "\(hub.data.queue.count) left of 2")
      await begin([id, ids[0]])
      let looked = await strike([0], reads: [])
      await pause(20)
      let sees = board.types?.contains(.fileURL) == true
      await pause(1_000)
      check(looked[0].taken == false && sees && hub.data.queue == [id, ids[0]], "\(name): stays when an app only looks at which types there are",
            "link offered \(sees), \(hub.data.queue.count) left of 2")
      await begin([id, ids[0]])
      let slow = await strike([0, 30], reads: [Read(after: 700, type: .fileURL)])
      await pause(900)
      check(pasted == ["1:file"] && slow.last?.taken == true && hub.data.queue == [ids[0]], "\(name): a slow app still gets it, not the next clip", "\(pasted), \(slow)")
    }

    // Every format an app may ask for is there.
    await begin([ids[0], ids[1]])
    _ = await strike([0], reads: [Read(after: 5, type: .string), Read(after: 10, type: extra), Read(after: 15, type: more)])
    await pause(60)
    check(pasted == ["1:one", "1:one+", "1:one++"], "every format of a clip can be read", "\(pasted)")
  }

  // MARK: Orbit's main thread is stuck

  static func frozen(_ ids: [String]) async {
    // One press, its repeats included, holds the keyboard for one wait.
    await begin(ids)
    async let many = strike([20] + (0..<16).map { 320 + $0 * 33 }, repeatsFrom: 1)
    await pause(5)
    block(3)
    let held = await many
    await pause(200)
    check(held.count == 17 && held.map(\.ms).reduce(0, +) < 700 && held.dropFirst().allSatisfy { $0.ms < 50 }, "stuck for 3 s, ⌘V held for 0.8 s: one wait",
          "\(held.count) keys, longest \(held.map(\.ms).max() ?? 0) ms, together \(held.map(\.ms).reduce(0, +)) ms")
    check(held.allSatisfy(\.taken) && notes == ["Not pasted yet. Press ⌘V again."], "stuck: the press is taken away, with one note", "\(notes)")
    check(board.string(forType: .string) == "before" && hub.data.queue == ids, "stuck: nothing is written after the tap gave up", "\(hub.data.queue.count) left of 3")

    await begin(ids)
    mode.wrote = { _ in block(0.9) } // longer than a press waits, shorter than a clip waits to be read
    let late = await strike([0])
    mode.wrote = nil
    await pause(50)
    check(late[0].taken && late[0].ms < 700, "stuck just after the write: one wait", "\(late)")
    check(notes == ["Not pasted yet. Press ⌘V again."] && hub.data.queue == ids, "stuck just after the write: a note, and the clip stays next", "\(notes), \(hub.data.queue.count) left of 3")
    let again = await strike([0])
    await pause(50)
    check(!again[0].taken && again[0].ms < 200 && pasted == ["1:one"], "the next ⌘V pastes that clip at once", "\(again), \(pasted)")

    // After the last clip ⌘V is normal, but a press the tap gave up on never reached the app.
    await begin([ids[0]])
    _ = await strike([0])
    await pause(100)
    let before = notes.count
    async let after = strike([20])
    await pause(5)
    block(1.2)
    let normal = await after
    await pause(50)
    check(normal[0].taken && notes.count == before + 1, "stuck just after the last clip: a note for the press", "\(normal), \(notes)")

    // Orbit's own window has the keyboard: an ordinary ⌘V, and an ordinary held key.
    await begin(ids)
    own = true
    let ordinary = await strike([0, 300, 330], reads: [], repeatsFrom: 1)
    own = false
    check(ordinary.allSatisfy { !$0.taken } && hub.data.queue == ids, "a held ⌘V in Orbit's own window repeats as usual", "\(ordinary)")
  }

  // MARK: Stop and Clear

  static func stopped(_ ids: [String]) async {
    for name in ["Stop", "Clear"] {
      await begin(ids)
      async let waiting = strike([0, 30], reads: [Read(after: 700, type: .string)])
      await pause(200)
      if name == "Stop" { mode.turnOff() } else { hub.editQueue { $0 = [] } }
      let seen = await waiting
      await pause(30)
      check(seen.count == 2 && seen[1].taken && notes == ["Nothing pasted. ⌘V is normal again."], "\(name) while a ⌘V waits: a note", "\(seen), \(notes)")
      await pause(600) // the slow read is over before the next check
    }

    await begin(ids)
    _ = await strike([0], reads: [Read(after: 200, type: .string)])
    mode.turnOff()
    await pause(600) // the tap stays as long as a held key could still repeat
    check(pasted == ["1:one"] && hub.data.queue == [ids[1], ids[2]] && !mode.isOn && !mode.hasTap, "Stop before the app reads: the clip is used", "\(pasted), \(hub.data.queue.count) left of 3")
    mode.turnOn()
    await pause(80)
    _ = await strike([0])
    await pause(50)
    check(pasted == ["1:one", "1:two"], "switched on again: the next clip", "\(pasted)")

    // Off and on while the app is still busy with the first press: it must not get the second clip.
    await begin(ids)
    _ = await strike([0], reads: [Read(after: 300, type: .string)])
    mode.turnOff()
    mode.turnOn()
    await pause(80)
    _ = await strike([0])
    await pause(300)
    check(pasted == ["1:one", "1:two"] && hub.data.queue == [ids[2]], "off and on before the app reads: still one each", "\(pasted), \(hub.data.queue.count) left of 3")

    // Nobody read the first clip, and something else has replaced it: there is nothing to wait for.
    await begin(ids)
    _ = await strike([0], reads: [])
    board.clearContents()
    board.setString("new copy", forType: .string)
    let copied = await strike([0])
    await pause(50)
    check(copied[0].ms < 200 && pasted == ["1:one"], "after a new copy the next ⌘V doesn't wait for the clip it replaced", "\(copied), \(pasted)")

    await begin(ids)
    _ = await strike([0], reads: [Read(after: 200, type: .string)])
    hub.editQueue { $0 = [] }
    await pause(300)
    hub.undoQueueEdit()
    check(pasted == ["1:one"] && hub.data.queue == [ids[1], ids[2]], "Clear before the app reads, then Undo: the pasted clip stays out", "\(pasted), \(hub.data.queue.count) of 3 back")
  }

  // MARK: Order

  static func order(_ ids: [String]) async {
    await begin(ids)
    // The last read comes after the shortest time between two clips, so only the reads before it keep the clip there.
    let seen = await strike([0, 60], reads: [Read(after: 290, type: .string), Read(after: 335, type: extra), Read(after: 380, type: more)])
    await pause(600)
    check(pasted.prefix(3) == ["1:one", "1:one+", "1:one++"], "a slow app that reads three formats, 45 ms apart, gets one clip", "\(pasted), \(seen)")

    // Readers whose second read Orbit is not told about, or that come late to a second format.
    for (name, reads, whole) in [
      ("the same format again after 300 ms", [Read(after: 5, type: .string), Read(after: 300, type: .string)], ["1:one", "1:one"]),
      ("two formats 100 ms apart, the first after 200 ms", [Read(after: 200, type: .string), Read(after: 300, type: extra)], ["1:one", "1:one+"]),
    ] {
      await begin(ids)
      let seen = await strike([0, 30], reads: reads)
      await pause(500)
      check(pasted.filter { $0.hasPrefix("1:") } == whole && seen.allSatisfy { !$0.taken && $0.ms <= 392 }, "an app that reads \(name) gets the first clip whole", "\(pasted), \(seen)")
    }
    await begin(ids)
    let burst = await strike([0, 10, 20])
    await pause(100)
    check(pasted == ["1:one", "2:two", "3:three"] && burst.allSatisfy { !$0.taken && $0.ms <= 392 }, "three presses 10 ms apart: in order, none held over 392 ms", "\(pasted), \(burst)")

    // The plain-text setting counts from the next press.
    await begin(ids)
    mode.defaultMode = { .plainText }
    let formats = [Read(after: 5, type: .string), Read(after: 10, type: extra)]
    let plain = await strike([0], reads: formats)
    await pause(80)
    mode.defaultMode = { .normal }
    _ = await strike([0], reads: formats)
    await pause(80)
    check(pasted == ["1:one", "1:nothing", "1:two", "1:two+"], "a change of the plain-text setting counts from the next press", "\(pasted), \(plain)")

    await begin(ids)
    _ = await strike([0], reads: [Read(after: 200, type: .string)])
    hub.editQueue { $0 = [ids[1], ids[0], ids[2]] }
    await pause(400)
    check(pasted == ["1:one"] && hub.data.queue == [ids[1], ids[2]], "reordered before the app reads: the pasted clip leaves", "\(pasted), left \(hub.data.queue.compactMap { ids.firstIndex(of: $0) })")

    // Undo takes back the edit, not a paste made since.
    await begin(ids)
    hub.editQueue { $0.reverse() }
    await pause(80)
    _ = await strike([0])
    await pause(50)
    hub.undoQueueEdit()
    check(pasted == ["1:three"] && hub.data.queue == [ids[0], ids[1]], "Undo after a ⌘V leaves the pasted clip out", "\(hub.data.queue.compactMap { ids.firstIndex(of: $0) })")
    mode.turnOff()
    hub.update { $0.queue = ids }
    hub.editQueue { $0.reverse() }
    hub.update { $0.advance(ids[2], delivered: true) }
    hub.undoQueueEdit()
    check(hub.data.queue == [ids[0], ids[1]], "Undo after Paste next leaves the pasted clip out", "\(hub.data.queue.compactMap { ids.firstIndex(of: $0) })")
  }

  // MARK: A clip deleted while its paste is on the way

  static func deleted(_ ids: [String]) async throws {
    let first = try clip("deleted first"), last = try clip("deleted last")
    await begin([first, ids[0]])
    _ = await strike([0], reads: [Read(after: 200, type: .string)])
    try store.delete(ItemID(first))
    hub.forget([first])
    await pause(300)
    check(pasted == ["1:deleted first"] && notes.isEmpty && hub.data.queue == [ids[0]], "deleted before the app reads: pasted, no note", "\(pasted), \(notes)")

    await begin([last])
    _ = await strike([0], reads: [Read(after: 200, type: .string)])
    try store.delete(ItemID(last))
    hub.forget([last])
    let held = await strike([60, 200, 400, 550], reads: [], repeatsFrom: 0)
    check(held.count == 4 && held.allSatisfy(\.taken) && !mode.isOn && mode.remaining == 0, "the last clip deleted before the app reads: a held key doesn't repeat it", "\(held)")
    await pause(700)
    check(pasted == ["1:deleted last"] && !mode.hasTap && !notes.contains { $0.hasPrefix("Skipped") }, "then the tap goes, without a note about a skipped clip", "\(pasted), \(notes)")

    // Deleted long after a press that nothing read: that one is skipped, and says so.
    let ignored = try clip("deleted unread")
    await begin([ignored, ids[0]])
    _ = await strike([0], reads: [])
    await pause(1_600)
    try store.delete(ItemID(ignored))
    hub.forget([ignored])
    check(notes == ["Skipped a deleted clip."] && hub.data.queue == [ids[0]], "deleted, and never read by an app: skipped with a note", "\(notes)")
  }

  // MARK: The Library

  static func all(_ v: NSView) -> [NSView] { v.isHidden ? [] : [v] + v.subviews.flatMap(all) }

  static func library(_ ids: [String]) async throws {
    let suite = "orbit-paste-queue-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    await begin(ids)
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.queue), onCopy: { _, _, _ in }, onStoreMutated: {})
    func rows() -> [String] {
      (library.activeWindow?.contentView.map(all)?.compactMap { $0 as? QueueCell } ?? [])
        .sorted { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }
        .compactMap { $0.accessibilityValue() as? String }
    }
    await pause(600)
    let before = rows()
    _ = await strike([0])
    await pause(400)
    let after = rows()
    check(before == ["one", "two", "three"] && after == ["two", "three"], "the Library's list follows each ⌘V", "\(before) then \(after)")
    mode.turnOff()
  }

  // MARK: A clip pasted while it is dragged

  static let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)

  static func dragged(_ ids: [String]) async throws {
    let notch = WorkspaceNotch()
    hub.onChange = { if !$0 { notch.refresh() } } // what OrbitApp does while the page is open
    defer { hub.onChange = nil; notch.hide() }

    /// Drags the first card by `distance` while an app reads the clips in `used`.
    func drag(_ distance: CGFloat, used: [String]) async throws {
      hub.update { $0.queue = ids }
      _ = notch.showDestination(.tool(.queue), in: geometry, store: store)
      await pause(400)
      let hits = (notch.page as? NotchShelfPage).map(all)?.compactMap { $0 as? NotchHit }.filter { $0.drag != nil } ?? []
      guard let card = hits.min(by: { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }),
            let window = notch.surface else { throw Failure(description: "No card to drag") }
      let from = card.convert(NSPoint(x: 40, y: 50), to: nil), number = window.windowNumber
      func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: from.y), modifierFlags: [], timestamp: now,
                           windowNumber: number, context: nil, eventNumber: 5, clickCount: 1, pressure: 1)!
      }
      nonisolated(unsafe) let down = mouse(.leftMouseDown, from.x)
      nonisolated(unsafe) let start = mouse(.leftMouseDragged, from.x + 6) // only begins the drag
      nonisolated(unsafe) let move = mouse(.leftMouseDragged, from.x + distance)
      nonisolated(unsafe) let up = mouse(.leftMouseUp, from.x + distance)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { hub.update { $0.queue.removeAll(where: used.contains) } } }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { NSApp.postEvent(up, atStart: false) } }
      // From a timer, as a real mouse-down: the main queue still runs under the drag's own loop.
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        RunLoop.main.add(Timer(timeInterval: 0.05, repeats: false) { _ in
          MainActor.assumeIsolated {
            NSApp.postEvent(start, atStart: false)
            NSApp.postEvent(move, atStart: false)
            card.mouseDown(with: down)
            done.resume()
          }
        }, forMode: .default)
      }
      await pause(100)
    }
    func left() -> [Int] { hub.data.queue.compactMap { ids.firstIndex(of: $0) } }
    try await drag(130, used: [])
    check(left() == [1, 0, 2], "a card dragged in the notch moves", "\(left())")
    try await drag(130, used: [ids[0]])
    check(left() == [1, 2], "a card pasted while it is dragged stays out", "\(left())")
    try await drag(20, used: [ids[1]])
    check(left() == [0, 2], "the next clip pasted during a drag: the dragged card keeps its place", "\(left())")

    // The Library: a row of the queue only moves, a clip from a list is added.
    let suite = "orbit-paste-queue-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.update { $0.queue = ids }
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.queue), onCopy: { _, _, _ in }, onStoreMutated: {})
    await pause(600)
    guard let page = library.activeWindow?.contentView.map(all)?.compactMap({ $0 as? PinsQueuePage }).first,
          let table = all(page).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityLabel() == "Paste queue" }) else {
      throw Failure(description: "No queue in the Library")
    }
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally(); ClipDrag.end() }
    func drop(_ item: NSPasteboardItem?, at row: Int) {
      pb.clearContents()
      if let item { pb.writeObjects([item]) }
      _ = page.tableView(table, acceptDrop: DropStandIn(pb), row: row, dropOperation: .above)
    }
    drop(page.tableView(table, pasteboardWriterForRow: 0) as? NSPasteboardItem, at: 2)
    check(left() == [1, 0, 2], "a row dragged in the Library moves", "\(left())")
    await pause(300)
    let row = page.tableView(table, pasteboardWriterForRow: 0) as? NSPasteboardItem
    hub.update { $0.queue.removeAll { $0 == ids[1] } }
    await pause(300)
    drop(row, at: 2)
    check(left() == [0, 2], "a row pasted while it is dragged in the Library stays out", "\(left())")
    drop(ClipDrag.item(for: [ids[1]]), at: 0)
    check(left() == [1, 0, 2], "a clip dragged in from a list is added", "\(left())")
  }

  // MARK: The notch's button bar

  /// With the queue's button the bar is as wide as without it: 42 pt for each other icon.
  static func bar() async {
    let notch = WorkspaceNotch()
    defer { notch.hide() }
    mode.turnOff()
    let pages: [WorkspaceNotch.Destination] = [.home, .clipboard, .tool(.calendar), .tool(.shelves), .tool(.agents), .tool(.activity)]
    for page in pages {
      _ = notch.showDestination(page, in: geometry, store: store)
      await pause(50)
      let buttons = (notch.rail?.contentView?.subviews ?? []).compactMap { $0 as? StudyButton }.sorted { $0.frame.minX < $1.frame.minX }
      let selected = buttons.first { !$0.title.isEmpty }?.frame.width ?? 0, before = 9 + 42 * CGFloat(page == .home ? 7 : 6) + selected + 1
      let apart = zip(buttons, buttons.dropFirst()).allSatisfy { $1.frame.minX - $0.frame.maxX == 1 }
      let width = notch.railFrame?.width ?? 0
      check(width == before && apart && buttons.count == (page == .home ? 9 : 8) && buttons.allSatisfy { $0.frame.width >= 35 }
            && buttons.last?.frame.maxX == width - 5, "\(page.name): the button bar is as wide as without the queue", "\(width) pt, before \(before)")
    }
  }

  // MARK: A crash

  /// A second copy of this probe pastes its only clip, and is then killed.
  static func child(_ name: String) async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    board = NSPasteboard(name: .init(name))
    store = try ClipStore(directory: makeTemporaryStoreDirectory())
    makeMode()
    await begin([try clip("last")])
    _ = await strike([0], reads: ProcessInfo.processInfo.environment["TURNS_READ"] == "1" ? quick : [])
    await pause(100)
    print("QUEUED \(hub.data.queue.count)")
    childDone()
    kill(getpid(), SIGKILL)
  }

  static func crash() async throws {
    for read in [true, false] {
      let pb = NSPasteboard.withUniqueName(), p = Process(), out = Pipe()
      defer { pb.releaseGlobally() }
      p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      p.environment = ProcessInfo.processInfo.environment.merging(["TURNS_BOARD": pb.name.rawValue, "TURNS_READ": read ? "1" : "0"]) { $1 }
      p.standardOutput = out
      try p.run()
      while p.isRunning { await pause(20) }
      let queued = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).contains("QUEUED 1")
      let kept = [NSPasteboard.PasteboardType.string, extra, more].map { pb.string(forType: $0) != nil }
      if read {
        check(p.terminationReason == .uncaughtSignal && kept == [true, true, true] && !queued, "killed after the last clip was read: all of it stays on the clipboard", "\(kept)")
      } else {
        // Orbit has to be asked for the data to know it was read, so this one can't be both. It is still queued.
        check(p.terminationReason == .uncaughtSignal && queued, "killed before the last clip was read: it is still in the queue", "on the clipboard \(kept)")
      }
    }
  }
}

private final class DropStandIn: NSObject, NSDraggingInfo {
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
