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

  static var written: String {
    let types = board.types ?? []
    return types.contains(.html) ? "the whole copy" : types.contains(.string) ? "a plain clip" : "nothing"
  }
  static func order(_ clips: Clips) -> String {
    hub.data.queue.map { $0 == clips.half ? "half" : $0 == clips.whole ? "whole" : $0 == clips.next ? "next" : "?" }.joined(separator: ", ")
  }
  static func seen(_ clips: Clips) -> String { "\(written) written, queue: \(order(clips))" }

  // MARK: Cases

  static func bothInHistory() async throws {
    for way in Way.allCases {
      let clips = try pair("one \(way)")
      // From the list another clip may stand before it, and the whole copy is queued by itself.
      hub.update { $0.queue = way.takesAnyPlace ? [clips.next, clips.half, clips.whole] : [clips.half, clips.next] }
      await give(way, clips.half)
      let left = way.takesAnyPlace ? [clips.next, clips.whole] : [clips.next]
      check(outcomes.count == 1 && written == "the whole copy", "\(way.rawValue): the whole copy is given out", seen(clips))
      check(hub.data.queue == left, "\(way.rawValue): the clip leaves the queue, and only that one", seen(clips))
      guard way == .next else { continue }
      await give(way, clips.next)
      check(written == "a plain clip" && hub.data.queue.isEmpty, "\(way.rawValue) again: the clip after it, not the same one", seen(clips))
    }
    let clips = try pair("two")
    hub.update { $0.queue = [clips.half, clips.whole, clips.next] }
    await give(.next, clips.half)
    check(hub.data.queue == [clips.whole, clips.next], "Paste next with the whole copy queued as well: that one keeps its place", seen(clips))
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
      check(written == "the whole copy" && hub.data.queue == [clips.next],
            "control: the half joins an older clip during the paste, the queue hears of it \(early ? "before" : "after") the end: its place is empty", seen(clips))
    }
  }

  static func nothingGivenOut() async throws {
    var clips = try pair("refused")
    hub.update { $0.queue = [clips.half, clips.next] }
    refuses = true
    await give(.next, clips.half)
    refuses = false
    check(hub.data.queue == [clips.half, clips.next], "control: the paste fails: the queue is unchanged", seen(clips))

    clips = try pair("taken out")
    hub.update { $0.queue = [clips.half, clips.next] }
    var looks = 0
    await give(.back, clips.half, front: {
      looks += 1
      if looks == 2 { hub.update { $0.queue.removeFirst() } }
      return looks < 4 ? nil : .current
    })
    check(outcomes.isEmpty && written == "nothing" && hub.data.queue.last == clips.next,
          "control: taken out by hand while Soltro waits for the app: nothing is pasted", seen(clips))
  }

  static func wholeDeleted() async throws {
    let clips = try pair("deleted")
    hub.update { $0.queue = [clips.half, clips.next] }
    _ = try store.stageDelete([ItemID(clips.whole)], asked: true)
    await give(.back, clips.half)
    check(written == "a plain clip" && hub.data.queue == [clips.next], "control: the whole copy is deleted: the clip itself is pasted, and leaves", seen(clips))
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
      try await bothInHistory()
      try await joinsDuringPaste()
      try await nothingGivenOut()
      try await wholeDeleted()
      hub.update { $0.queue = [] }
      defaults.removePersistentDomain(forName: suite)
      board.releaseGlobally()
    } catch { print("STOPPED \(error)"); exit(2) }
    guard failed == 0 else { print("FAIL PasteNextTakesItsClipAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS PasteNextTakesItsClipAppProbe: \(checks) checks")
  }
}
