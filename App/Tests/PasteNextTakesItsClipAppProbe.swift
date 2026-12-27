import AppKit
import ClipCore
import ClipCoreTestSupport

/// Paste next and Copy Next with a queued clip that equalled the first half of a copy, whose whole is another
/// clip, and both are in the history. The whole copy is pasted, and the clip that was given out leaves the
/// queue: that one, once. Through the app's own actions, with synthetic clips and a private pasteboard.
@main @MainActor
enum PasteNextTakesItsClipAppProbe {
  struct Failure: Error { let what: String }

  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static let hub = OrbitWorkspace.shared, board = NSPasteboard.withUniqueName()
  static var app: OrbitApp!, store: ClipStore!
  static var outcomes: [Paster.Outcome] = []
  /// Runs once, when the app has asked for the paste and before anything is written.
  static var duringPaste: (() throws -> Void)?
  /// The paste fails.
  static var refuses = false

  // MARK: Clips

  /// The number of the last copy. Far from the board's own counts: a copy with the count of the last paste
  /// counts as that paste.
  static var copies = 1_000_000

  /// `again`: a second look at the last copy.
  static func copy(_ text: String, whole: Bool = false, again: Bool = false, completing half: ItemID? = nil, wasOlder: Bool = false) throws -> ItemID {
    if !again { copies += 1 }
    let types: [(String, Provider)] = [(PasteboardTypes.plainText, .text("synthetic " + text))] + (whole ? [(PasteboardTypes.html, .bytes(Synthetic.html(text)))] : [])
    let polled = PolledCapture(changeCount: copies, context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date()))
    switch try store.ingest(RecordingSnapshot(changeCount: copies, types), polled: polled, completing: half, halfWasOlder: wasOlder) {
    case .stored(let id)?, .merged(let id)?: return id
    default: throw Failure(what: "a copy wasn't stored")
    }
  }

  struct Clips { let half: String, whole: String, next: String }
  /// The half is a clip of its own.
  static func pair(_ text: String) throws -> Clips {
    let half = try copy(text), whole = try copy(text, whole: true)
    guard try copy(text) == half, try copy(text, whole: true, again: true, completing: half, wasOlder: true) == whole,
          store.current(half) == whole else { throw Failure(what: "the half didn't join") }
    let next = try copy(text + " next")
    guard store.current(half) == whole else { throw Failure(what: "the half is itself again") }
    return Clips(half: half.rawValue, whole: whole.rawValue, next: next.rawValue)
  }

  // MARK: What the person does

  enum Way: String, CaseIterable {
    case next = "Paste next", back = "Paste next from a window of Soltro", listed = "pasted from the queue's list"
    case listedBack = "pasted from the queue's list, back to the app first", copied = "Copy Next"
    var takesAnyPlace: Bool { self == .listed || self == .listedBack }
  }

  /// `front`: what is in front while Soltro waits for the app. Nil is nothing yet.
  static func give(_ way: Way, _ id: String, front: @escaping () -> NSRunningApplication? = { .current }) async {
    outcomes = []
    board.clearContents()
    switch way {
    case .next: hub.pasteNext?()
    case .copied: hub.copyNext?()
    case .listed: hub.pasteQueued?(id)
    // The probe stands for the app that Soltro goes back to.
    case .back, .listedBack:
      await app.awaitQueueTarget(.current, first: id, mode: .normal, store: store, anyPlace: way.takesAnyPlace, frontmost: front)
    }
    for _ in 0..<50 where outcomes.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
    try? await Task.sleep(for: .milliseconds(40))
  }

  /// The clip that Soltro's own marker names on the board. Nil: nothing was written.
  static var written: String? {
    board.data(forType: NSPasteboard.PasteboardType(PasteboardTypes.orbitItemID)).map { String(decoding: $0, as: UTF8.self) }
  }
  static func name(_ id: String, _ clips: Clips) -> String {
    id == clips.half ? "half" : id == clips.whole ? "whole" : id == clips.next ? "next" : "?"
  }
  static func seen(_ clips: Clips) -> String {
    "written: \(written.map { name($0, clips) } ?? "nothing"), queue: \(hub.data.queue.map { name($0, clips) }.joined(separator: ", "))"
  }

  // MARK: Cases

  static func bothInHistory() async throws {
    for way in Way.allCases {
      let clips = try pair("one \(way)")
      // From the list another clip may stand before it, and the whole copy is queued by itself.
      hub.update { $0.queue = way.takesAnyPlace ? [clips.next, clips.half, clips.whole] : [clips.half, clips.next] }
      await give(way, clips.half)
      let left = way.takesAnyPlace ? [clips.next, clips.whole] : [clips.next]
      check(outcomes.count == 1 && written == clips.whole && board.types?.contains(.html) == true, "\(way.rawValue): the whole copy is given out", seen(clips))
      check(hub.data.queue == left, "\(way.rawValue): the clip leaves the queue, and only that one", seen(clips))
      guard way == .next else { continue }
      await give(way, clips.next)
      check(outcomes.count == 1 && written == clips.next && hub.data.queue.isEmpty, "\(way.rawValue) again: the clip after it, not the same one", seen(clips))
    }
    let clips = try pair("two")
    hub.update { $0.queue = [clips.half, clips.whole, clips.next] }
    await give(.next, clips.half)
    check(written == clips.whole && hub.data.queue == [clips.whole, clips.next], "Paste next with the whole copy queued as well: that one keeps its place", seen(clips))
  }

  /// The half is no clip of its own, so its place goes to the clip that it joined.
  static func joinsDuringPaste() async throws {
    for early in [true, false] {
      let whole = try copy("late \(early)", whole: true), next = try copy("late next \(early)"), half = try copy("late \(early)")
      guard half != whole else { throw Failure(what: "no half") }
      let clips = Clips(half: half.rawValue, whole: whole.rawValue, next: next.rawValue)
      hub.update { $0.queue = [clips.half, clips.next] }
      duringPaste = {
        guard try copy("late \(early)", whole: true, again: true, completing: half) == whole else { throw Failure(what: "no join") }
        if early { hub.join([half: whole]) }
      }
      await give(.next, clips.half)
      if !early { hub.join([half: whole]) }
      check(written == clips.whole && hub.data.queue == [clips.next],
            "control: the half joins an older clip during the paste, the queue hears of it \(early ? "before" : "after") the end: its place is empty", seen(clips))
    }
  }

  /// The clip is taken out of the queue by hand while Soltro waits for the app. False: the wait ended before that.
  static func giveWhileTakenOut(_ way: Way, _ clips: Clips) async -> Bool {
    var looks = 0, isTakenOut = false
    await give(way, clips.half, front: {
      looks += 1
      if looks == 2 {
        isTakenOut = hub.data.queue.contains(clips.half)
        hub.update { $0.queue.removeAll { $0 == clips.half } }
      }
      return looks < 4 ? nil : .current
    })
    return isTakenOut
  }

  /// Collect queued the first half. While it is given out the whole copy comes, and Collect puts that in its place.
  static func collectSwaps() async throws {
    let hadClipboard = hub.collector.clipboard
    defer { hub.collector.clipboard = hadClipboard }
    hub.collector.clipboard = { copies }
    // On the way back to the app, or as the paste looks at the clipboard first.
    for (way, isQueuedToo) in [(Way.next, false), (.listed, false), (.copied, false), (.back, false), (.listedBack, false), (.next, true)] {
      let text = "collected \(way) \(isQueuedToo)", half = try copy(text), whole = try copy(text, whole: true), next = try copy(text + " next")
      let clips = Clips(half: half.rawValue, whole: whole.rawValue, next: next.rawValue)
      hub.update { $0.queue = [] }
      hub.collector.turnOn()
      guard try copy(text) == half else { throw Failure(what: "no half") }
      hub.collector.copied(copies, half)
      guard hub.data.queue == [clips.half] else { throw Failure(what: "not collected") }
      hub.update { $0.queue += isQueuedToo ? [clips.next, clips.whole] : [clips.next] }
      var isSwapped = false
      func swap() throws {
        guard try copy(text, whole: true, again: true, completing: half, wasOlder: true) == whole else { throw Failure(what: "no join") }
        hub.collector.copied(copies, whole)
        isSwapped = !hub.data.queue.contains(clips.half) && hub.data.queue.contains(clips.whole)
      }
      if way == .back || way == .listedBack {
        var looks = 0
        await give(way, clips.half, front: {
          looks += 1
          if looks == 2 { try? swap() }
          return looks < 4 ? nil : .current
        })
      } else {
        duringPaste = swap
        await give(way, clips.half)
      }
      check(isSwapped && outcomes.count == 1 && written == clips.whole && hub.data.queue == (isQueuedToo ? [clips.next, clips.whole] : [clips.next]),
            "\(way.rawValue): Collect puts the whole copy in the clip's place meanwhile: it is given out once"
              + (isQueuedToo ? ", and keeps a place of its own" : " and leaves"), seen(clips))
      hub.collector.turnOff()
    }
  }

  static func nothingGivenOut() async throws {
    var clips = try pair("refused")
    hub.update { $0.queue = [clips.half, clips.next] }
    refuses = true
    await give(.next, clips.half)
    refuses = false
    check(outcomes.count == 1 && written == nil && hub.data.queue == [clips.half, clips.next], "control: the paste fails: the queue is unchanged", seen(clips))

    clips = try pair("taken out")
    hub.update { $0.queue = [clips.half, clips.next] }
    let isTakenOut = await giveWhileTakenOut(.back, clips)
    check(isTakenOut && outcomes.isEmpty && written == nil && hub.data.queue == [clips.next],
          "control: taken out by hand while Soltro waits for the app: nothing is pasted", seen(clips))
  }

  /// The whole copy is queued by itself as well, so it must not go in the place of the clip that was taken out.
  static func takenOutBesideTheWhole() async throws {
    for way in [Way.back, .listedBack] {
      let clips = try pair("beside \(way)")
      hub.update { $0.queue = way.takesAnyPlace ? [clips.next, clips.half, clips.whole] : [clips.half, clips.whole, clips.next] }
      let isTakenOut = await giveWhileTakenOut(way, clips)
      check(isTakenOut && outcomes.isEmpty && written == nil
              && hub.data.queue == (way.takesAnyPlace ? [clips.next, clips.whole] : [clips.whole, clips.next]),
            "\(way.rawValue): taken out by hand meanwhile: nothing is pasted, and the whole copy keeps its place", seen(clips))
    }
  }

  /// The clip waits for its delete. Its place waits too, for Undo.
  static func halfDeleted() async throws {
    for way in Way.allCases {
      let clips = try pair("staged \(way)")
      hub.update { $0.queue = [clips.half, clips.next] }
      let token = try store.stageDelete([ItemID(clips.half)], asked: true)
      await give(way, clips.half)
      let isKept = written == nil && hub.data.queue == [clips.half, clips.next]
      check(isKept, "\(way.rawValue): the clip is deleted, Undo is still there: nothing is given out, and it keeps its place", seen(clips))
      _ = try store.undoStagedDelete(token: token)
    }
  }

  /// The clip that ⌘V has read for the next press.
  static func readAhead(_ mode: PasteQueueMode) -> ItemID? {
    func child(_ name: String, of value: Any) -> Any? { Mirror(reflecting: value).children.first { $0.label == name }?.value }
    guard let ready = child("ready", of: mode), let some = child("some", of: ready) else { return nil }
    return (child("plan", of: some) as? WritePlan)?.itemID
  }

  /// ⌘V has read the first half already when the look at the whole copy finds the other clip.
  static func readTooEarly() async throws {
    guard let mode = hub.pasteMode else { throw Failure(what: "no ⌘V mode") }
    let half = try copy("early"), whole = try copy("early", whole: true), next = try copy("early next")
    let clips = Clips(half: half.rawValue, whole: whole.rawValue, next: next.rawValue)
    guard try copy("early") == half, store.current(half) == half else { throw Failure(what: "no half") }
    hub.update { $0.queue = [clips.half, clips.next] }
    board.clearContents()
    mode.turnOn()
    for _ in 0..<150 where readAhead(mode) == nil { try await Task.sleep(for: .milliseconds(20)) }
    guard readAhead(mode) == half else { throw Failure(what: "⌘V hasn't read the first half") }
    guard try copy("early", whole: true, again: true, completing: half, wasOlder: true) == whole else { throw Failure(what: "no join") }
    let answer = await mode.pressed(claim: { true })
    check(answer == .paste && written == clips.whole, "⌘V: the whole copy came after the clip was read: it is pasted, as by Paste next", seen(clips))
    _ = board.data(forType: .string) // as the app does, which takes the clip
    try await Task.sleep(for: .milliseconds(100))
    check(hub.data.queue == [clips.next], "control: ⌘V: the clip leaves the queue, and only that one", seen(clips))
    mode.turnOff()
    try await Task.sleep(for: .milliseconds(500)) // until the clip counts as handed over
  }

  static func wholeDeleted() async throws {
    let clips = try pair("deleted")
    hub.update { $0.queue = [clips.half, clips.next] }
    _ = try store.stageDelete([ItemID(clips.whole)], asked: true)
    await give(.back, clips.half)
    check(written == clips.half && board.types?.contains(.html) == false && hub.data.queue == [clips.next], "control: the whole copy is deleted: the clip itself is pasted, and leaves", seen(clips))
  }

  // MARK: The app

  /// Its settings, to remove at the end.
  static func start() throws -> (UserDefaults, String) {
    store = try ClipStore(directory: makeTemporaryStoreDirectory("paste-next-takes-its-clip"))
    let suite = "orbit-takes-its-clip-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(what: "defaults") }
    let settings = AppSettings(defaults: defaults)
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.makePasteMode = { store in
      var environment = PasteQueueMode.Environment()
      environment.pasteboard = board
      environment.isTrusted = { true }
      environment.pasteKey = { 9 }
      environment.ownsKeyboard = { false }
      environment.startTap = { _ in true }
      return PasteQueueMode(hub: hub, store: store, environment: environment)
    }
    app = OrbitApp(environment: environment) { id, mode, store, completion in
      do { try duringPaste?() } catch { print("STOPPED \(error)"); exit(2) }
      duringPaste = nil
      let done: @MainActor (Paster.Outcome) -> Void = { outcomes.append($0); completion($0) }
      if refuses { return done(Paster.Outcome(result: .failed)) }
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { true }, pasteboard: board,
                   frontmostApp: { 1 }, postCommandV: {}, completion: done)
    }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(
      screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200))
    return (defaults, suite)
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      let (defaults, suite) = try start()
      try await readTooEarly() // first: after another paste ⌘V waits a moment
      try await bothInHistory()
      try await joinsDuringPaste()
      try await collectSwaps()
      try await nothingGivenOut()
      try await takenOutBesideTheWhole()
      try await halfDeleted()
      try await wholeDeleted()
      hub.update { $0.queue = [] }
      defaults.removePersistentDomain(forName: suite)
      board.releaseGlobally()
    } catch { print("STOPPED \(error)"); exit(2) }
    guard failed == 0 else { print("FAIL PasteNextTakesItsClipAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS PasteNextTakesItsClipAppProbe: \(checks) checks")
  }
}
