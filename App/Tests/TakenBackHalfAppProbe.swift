import AppKit
import ClipCore
import ClipCoreTestSupport

/// A queued clip equalled the first half of a copy, whose whole joined another older clip. The copy is marked as
/// secret before the queued clip is given out: from then on it means itself again. So Paste next, Copy Next, ⌘V
/// and a drag give out that clip, nothing that the secret copy brought, and only its own place is taken.
/// Each case has a control without the mark. Synthetic content, a private pasteboard, own store and defaults.
@main @MainActor
enum TakenBackHalfAppProbe {
  struct Failure: Error { let what: String }
  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static let own = "com.example.orbit-private"
  static let hub = OrbitWorkspace.shared, board = NSPasteboard.withUniqueName()
  static var app: OrbitApp!, store: ClipStore!, capture: CaptureService!
  static var outcomes: [Paster.Outcome] = []

  // MARK: Clips

  struct Clips { let half: ItemID, whole: ItemID, next: ItemID }
  static var others = 5_000_000

  /// A clip from before, an hour old, not from this pasteboard.
  static func older(_ text: String, whole: Bool = false) throws -> ItemID {
    others += 1
    let types: [(String, Provider)] = [(PasteboardTypes.plainText, .text("synthetic " + text))]
      + (whole ? [(PasteboardTypes.rtf, .bytes(Synthetic.rtf("synthetic " + text)))] : [])
    let context = CaptureContext(frontmostAppBundleID: "com.example.old", now: Date(timeIntervalSinceNow: -3_600 + Double(others % 1_000)))
    switch try store.ingest(RecordingSnapshot(changeCount: others, types), context: context) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "an older clip wasn't stored")
    }
  }

  static func settle() async {
    await capture.drain()
    try? await Task.sleep(for: .milliseconds(20))
    await capture.drain()
  }

  /// The copy is on the board, saved with its first half and then as a whole, and not marked yet.
  static func pair(_ text: String) async throws -> Clips {
    let clips = try Clips(half: older(text), whole: older(text, whole: true), next: older(text + " next"))
    board.clearContents()
    board.setString("synthetic " + text, forType: .string)
    capture.captureNow(); await capture.drain()
    guard try store.summary(clips.half).numberOfCopies == 2 else { throw Failure(what: "the first half didn't equal the clip") }
    board.setData(Synthetic.rtf("synthetic " + text), forType: .rtf)
    board.setData(Data("p".utf8), forType: .init(own))
    capture.captureNow(); await settle()
    guard store.current(clips.half) == clips.whole, store.ownClip(clips.half) == clips.half,
          try store.summary(clips.whole).representationTypes.contains(own) else { throw Failure(what: "the whole didn't join") }
    return clips
  }
  static func mark() { board.setData(Data(), forType: .init(PasteboardTypes.concealed)) }

  // MARK: What is seen

  /// The clip that Soltro's own marker names on the board. Nil: nothing was written.
  static var written: String? {
    data(PasteboardTypes.orbitItemID).map { String(decoding: $0, as: UTF8.self) }
  }
  static func has(_ type: String) -> Bool { LivePasteboardSnapshot(board).allTypes.contains(type) }
  /// Read as Soltro reads: it can be using the board in the background now, and two threads at once end the app.
  static func data(_ type: String) -> Data? { LivePasteboardSnapshot(board).items.first?.data(forType: type) }
  static func name(_ id: String, _ clips: Clips) -> String {
    id == clips.half.rawValue ? "half" : id == clips.whole.rawValue ? "whole" : id == clips.next.rawValue ? "next" : "?"
  }
  static func seen(_ clips: Clips) -> String {
    "written: \(written.map { name($0, clips) } ?? "nothing"), rich \(has(PasteboardTypes.rtf)), private \(has(own)), "
      + "queue: \(hub.data.queue.map { name($0, clips) }.joined(separator: ", "))"
  }
  /// The half alone, or in the control the whole copy.
  static func isRight(_ clips: Clips, isMarked: Bool) -> Bool {
    isMarked ? written == clips.half.rawValue && !has(PasteboardTypes.rtf) && !has(own)
      : written == clips.whole.rawValue && has(PasteboardTypes.rtf) && has(own)
  }

  // MARK: Cases

  /// ⌘V has read the whole copy for the queued clip when the mark comes.
  static func commandV() async throws {
    guard let mode = hub.pasteMode else { throw Failure(what: "no ⌘V mode") }
    for isMarked in [false, true] {
      let clips = try await pair("pressed \(isMarked)")
      hub.update { $0.queue = [clips.half.rawValue, clips.next.rawValue] }
      mode.turnOn()
      for _ in 0..<150 where readAhead(mode) == nil { try await Task.sleep(for: .milliseconds(20)) }
      guard readAhead(mode) == clips.whole else { throw Failure(what: "⌘V hasn't read the whole copy") }
      if isMarked { mark(); _ = capture.look(); await settle() }
      // On a busy Mac the clip isn't read again in time, and the press asks for another one.
      for _ in 0..<5 where written == nil {
        _ = await mode.pressed(claim: { true })
        try await Task.sleep(for: .milliseconds(100))
      }
      check(isRight(clips, isMarked: isMarked), isMarked ? "⌘V, marked after it was read: the clip itself is pasted, nothing of the copy"
            : "control: ⌘V, not marked: the whole copy", seen(clips))
      _ = data(PasteboardTypes.plainText) // as the app does, which takes the clip
      try await Task.sleep(for: .milliseconds(100))
      check(hub.data.queue == [clips.next.rawValue], "\(isMarked ? "" : "control: ")⌘V: only that clip leaves the queue", seen(clips))
      mode.turnOff()
      try await Task.sleep(for: .milliseconds(500)) // until the clip counts as handed over
    }
  }
  /// The clip that ⌘V has read for the next press.
  static func readAhead(_ mode: PasteQueueMode) -> ItemID? {
    func child(_ name: String, of value: Any) -> Any? { Mirror(reflecting: value).children.first { $0.label == name }?.value }
    guard let ready = child("ready", of: mode), let some = child("some", of: ready) else { return nil }
    return (child("plan", of: some) as? WritePlan)?.itemID
  }

  /// Nobody has seen the mark when Paste next or Copy Next is asked for.
  static func next() async throws {
    for (name, give) in [("Paste next", { hub.pasteNext?() }), ("Copy Next", { hub.copyNext?() })] as [(String, () -> Void)] {
      for isMarked in [false, true] {
        let clips = try await pair("\(name) \(isMarked)")
        // The older clip is queued by itself as well.
        hub.update { $0.queue = [clips.half.rawValue, clips.whole.rawValue, clips.next.rawValue] }
        if isMarked { mark() }
        outcomes = []
        give()
        for _ in 0..<150 where outcomes.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(40))
        check(outcomes.count == 1 && isRight(clips, isMarked: isMarked), isMarked ? "\(name), marked before it: the clip itself, nothing of the copy"
              : "control: \(name), not marked: the whole copy", seen(clips))
        check(hub.data.queue == [clips.whole.rawValue, clips.next.rawValue], "\(isMarked ? "" : "control: ")\(name): only that clip leaves the queue", seen(clips))
        await settle()
      }
    }
  }

  /// The mark comes when the clip is on its way to another app.
  static func drag() async throws {
    for isMarked in [false, true] {
      let clips = try await pair("dragged \(isMarked)")
      guard let out = DragOut(clips.half, store: store, files: FileLinkChecker(status: { _ in .present }, deadline: 1), tell: { _ in }),
            out.id == clips.whole else { throw Failure(what: "no drag of the whole copy") }
      if isMarked { mark() }
      let early = out.data(for: own)
      await settle()
      let late = out.data(for: own)
      check(isMarked ? early == nil && late == nil : early != nil && late != nil,
            isMarked ? "a drag, marked during it: another app gets nothing that the copy brought" : "control: a drag, not marked: the copy's private format",
            "at once \(early != nil), later \(late != nil)")
      check(out.own == clips.half && store.ownClip(clips.half) == clips.half, "\(isMarked ? "" : "control: ")inside Soltro the drag stands for the clip itself",
            name(out.own.rawValue, clips))
      if isMarked {
        let again = DragOut(clips.half, store: store, files: FileLinkChecker(status: { _ in .present }, deadline: 1), tell: { _ in })
        check(again?.id == clips.half && again?.data(for: PasteboardTypes.plainText) != nil, "a drag after the mark: the clip itself",
              again.map { name($0.id.rawValue, clips) } ?? "no drag")
        check(try store.summary(clips.whole).numberOfCopies == 1 && store.summary(clips.half).numberOfCopies == 1, "both clips are still there, with one copy each", "")
      }
    }
  }

  // MARK: The app

  /// Its settings, to remove at the end.
  static func start() throws -> (UserDefaults, String) {
    store = try ClipStore(directory: makeTemporaryStoreDirectory("taken-back-half"))
    let suite = "orbit-taken-back-half-" + UUID().uuidString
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
      let done: @MainActor (Paster.Outcome) -> Void = { outcomes.append($0); completion($0) }
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { true }, pasteboard: board,
                   frontmostApp: { 1 }, postCommandV: {}, completion: done)
    }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(
      screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200))
    capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
    capture.start()
    if let mode = hub.pasteMode, let capture {
      mode.captureNow = { capture.captureNow() }
      mode.isCapturing = { capture.isSaving }
    }
    return (defaults, suite)
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      let (defaults, suite) = try start()
      try await commandV() // first: after another paste ⌘V waits a moment
      try await next()
      try await drag()
      hub.update { $0.queue = [] }
      capture.stop()
      defaults.removePersistentDomain(forName: suite)
      board.releaseGlobally()
    } catch { print("STOPPED \(error)"); exit(2) }
    guard failed == 0 else { print("FAIL TakenBackHalfAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS TakenBackHalfAppProbe: \(checks) checks")
  }
}
