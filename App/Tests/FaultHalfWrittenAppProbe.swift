import AppKit
import ClipCore
import ClipCoreTestSupport

/// Orbit looks a second time at a copy that its app was still writing. These are the cases beside the
/// ones in `CopyHalfWrittenAppProbe`: the whole copy, or its first half, equals a clip that is already
/// there; what comes late says that the copy isn't to be kept; the user has already pinned or placed the
/// half; and the second look never comes. Then where Orbit guesses which app something comes from: a drag
/// that ends over another app than it began in, and a change of apps that Orbit hears of late.
/// Prints BAD where the app is wrong. Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum FaultHalfWrittenAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  @MainActor final class Rig {
    let suite = "orbit-fault-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("fault"))
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func start(_ text: String) { board.clearContents(); write(text) }
    func write(_ text: String) { board.setString("synthetic " + text, forType: .string) }
    func addRich() { board.setData(Data(#"{\rtf1 synthetic \b rich}"#.utf8), forType: .rtf) }
    func addPicture() { board.setData(Synthetic.image(width: 40, height: 30, format: .png, seed: 7), forType: .png) }
    func addHTML() { board.setData(Data("<b>synthetic</b>".utf8), forType: .html) }
    func addUnknown() { board.setString("synthetic", forType: NSPasteboard.PasteboardType("com.example.orbit-probe")) }
    func addSecretMark() { board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed)) }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    /// Lets the ordinary polls run: 0.5 s apart, or 2 s (and a fifth) when nobody is at the Mac.
    func polls() async { try? await Task.sleep(for: .seconds(3)); await capture.drain() }
    func screens(_ name: Notification.Name) { NSWorkspace.shared.notificationCenter.post(name: name, object: NSWorkspace.shared) }
    func clips(_ panel: Panel = .text) -> [ItemSummary] { (try? store.page(panel, limit: 50).items) ?? [] }
    var shape: String {
      "\(clips().count) texts, \(clips(.images).count) pictures, copies \((clips() + clips(.images)).map(\.numberOfCopies))"
    }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func isRich(_ clip: ItemSummary?) -> Bool { clip?.representationTypes.contains(PasteboardTypes.rtf) == true }

  static func equalClips() async throws {
    var rig = try Rig()
    rig.start("text"); rig.addRich(); await rig.look()
    rig.start("text"); rig.addRich(); await rig.look()
    check(rig.clips().count == 1 && rig.clips().first?.numberOfCopies == 2, "control: the same rich copy twice is one clip", rig.shape)
    rig.start("text"); await rig.look()
    rig.addRich(); await rig.polls()
    check(rig.clips().count == 1 && rig.clips().first?.numberOfCopies == 3, "the same rich copy again, read half written: still one clip, one copy more", rig.shape)
    rig.start("text"); await rig.look(); await rig.polls()
    rig.start("text"); await rig.look()
    rig.addRich(); await rig.polls()
    check(rig.clips().map(\.numberOfCopies).sorted() == [1, 4], "the half equals one clip and the whole another: each keeps its own copies", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("text"); rig.addUnknown(); await rig.look(); await rig.polls()
    rig.start("text"); await rig.look()
    rig.addUnknown(); await rig.polls()
    check(rig.clips().count == 1 && rig.clips().first?.numberOfCopies == 2, "the half and the whole equal the same clip: one copy more, not two", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("text"); await rig.look(); await rig.polls()
    let plain = rig.clips().first?.id
    if let plain { try rig.store.pin(plain) }
    rig.start("text"); rig.addPicture(); await rig.look()
    check(rig.clips().map(\.id) == [plain].compactMap { $0 } && rig.clips(.images).count == 1,
          "control: a text and later the same text with a picture are two clips", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("text"); await rig.look(); await rig.polls()
    let pinned = rig.clips().first?.id
    if let pinned { try rig.store.pin(pinned) }
    let was = rig.clips()
    rig.start("text"); await rig.look()
    rig.addPicture(); await rig.polls()
    check(rig.clips() == was, "a pinned text, then the same with a picture, read half written: the text is as it was, copies and time too", rig.shape)
    check(rig.clips().map(\.id) == [pinned].compactMap { $0 } && rig.clips(.images).count == 1,
          "the same, read half written: the older, pinned text is still a text", rig.shape)
    if let pinned, let text = try? rig.store.exportableText(for: pinned) {
      check(text == "synthetic text", "…and its text can still be read from it")
      let found = (try? rig.store.search("synthetic", in: .text).unpinned.items.count) ?? 0
      let pins = (try? rig.store.pins(.text).count) ?? 0
      print("info the older clip now: \(pins) pinned texts, \(found) found in Text, \((try? rig.store.pins(.images).count) ?? 0) pinned pictures")
    } else { check(false, "…and its text can still be read from it") }
    rig.end()

    rig = try Rig()
    rig.start("text"); await rig.look(); await rig.polls()
    let old = rig.clips().first?.id
    rig.start("text"); await rig.look()
    rig.addRich(); await rig.polls()
    check(!isRich(rig.clips().first { $0.id == old }) && rig.clips().count == 2,
          "…and an older plain clip doesn’t get the formatting of the new one", rig.shape)
    rig.end()
  }

  static func notToBeKept() async throws {
    var rig = try Rig()
    try rig.store.update { $0.regexRules = ["secret-[0-9]+"] }
    rig.start("secret-12"); rig.addRich(); await rig.look()
    check(rig.clips().isEmpty, "control: a copy that an ignore rule names isn’t kept", rig.shape)
    // For RTF macOS lists a plain text at once, made from the RTF. For HTML it doesn't.
    rig.board.clearContents(); rig.addHTML(); await rig.look()
    check(rig.clips().count == 1, "control: its first half is a clip", rig.shape)
    rig.write("secret-12"); await rig.polls()
    check(rig.clips().isEmpty, "the same, its text written after its formatting: not kept", rig.shape)
    rig.board.clearContents(); rig.board.setData(Data(#"{\rtf1 synthetic secret-12}"#.utf8), forType: .rtf); await rig.look()
    check(rig.clips().isEmpty, "the same as RTF, before its text is written: the rule sees the text in the RTF", rig.shape)
    rig.board.clearContents(); rig.addRich(); await rig.look()
    rig.write("secret-12"); await rig.polls()
    print("note RTF first, then a text that says something else: the list of types stays the same, so no second look, \(rig.shape)")
    rig.end()

    rig = try Rig()
    rig.start("password"); await rig.look()
    rig.addSecretMark()
    CapturePauseController(store: rig.store, defaults: rig.defaults).pause(.untilResumed)
    await rig.polls()
    check(rig.clips().isEmpty, "marked as secret, then Pause at once: not kept", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("password"); await rig.look()
    rig.screens(NSWorkspace.screensDidSleepNotification)
    rig.addSecretMark(); await rig.polls()
    rig.screens(NSWorkspace.screensDidWakeNotification); await rig.polls()
    check(rig.clips().isEmpty, "marked as secret while the screen sleeps: gone after it wakes", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("password"); await rig.look()
    rig.addRich(); rig.capture.captureNow() // the panel opens
    try? await Task.sleep(for: .milliseconds(30))
    rig.addSecretMark(); await rig.polls()
    check(rig.clips().isEmpty, "formatting, the panel opens, then the secret mark: not kept", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("password"); await rig.look()
    try? await Task.sleep(for: .milliseconds(120))
    rig.addSecretMark()
    await withCheckedContinuation { done in
      ClipboardDoor.look(rig.board) { pass in
        if let pass { _ = ClipboardDoor.write(pass) { $0.setString("synthetic paste", forType: .string) } }
        done.resume()
      }
    }
    await rig.polls()
    check(!rig.clips().contains { $0.title.hasSuffix("password") }, "marked as secret, then Orbit pastes before the next poll: not kept", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("other"); await rig.look(); await rig.polls()
    let other = rig.clips()[0].id
    rig.start("password"); await rig.look()
    rig.addSecretMark()
    let outcome = await withCheckedContinuation { done in
      Paster.copy(other, plainText: false, store: rig.store, pasteboard: rig.board) { done.resume(returning: $0) }
    }
    await rig.polls()
    check(outcome.didWrite && rig.clips().map(\.id) == [other], "marked as secret, then an older clip is copied in Orbit: not kept", rig.shape)
    rig.start("plain"); await rig.look()
    check(ClipboardDoor.pass(rig.board) != nil, "control: a finished copy holds no paste up")
    rig.end()
  }

  /// The user pins the first half, or puts it on a shelf or in the queue, before the second look.
  static func placed() async throws {
    let hub = OrbitWorkspace.shared
    func place(_ id: String) { hub.update { $0.queue = [id]; $0.shelves[0].ids = [id] } }
    func clear() { hub.update { $0.queue = []; $0.shelves[0].ids = [] } }

    var rig = try Rig()
    rig.start("text"); rig.addRich(); await rig.look(); await rig.polls()
    let whole = rig.clips()[0].id
    rig.start("text"); await rig.look()
    guard let half = rig.clips().first?.id, half != whole else { throw Failure(what: "no half") }
    try rig.store.pin(half); place(half.rawValue)
    rig.addRich(); await rig.polls()
    check(rig.clips().map(\.id) == [whole] && rig.clips().first?.isPinned == true && rig.clips().first?.numberOfCopies == 2,
          "a half that was pinned, and the whole equals an older clip: that one is pinned now", rig.shape)
    check(hub.data.queue == [whole.rawValue] && hub.data.shelves[0].ids == [whole.rawValue], "…and has its places on the shelf and in the queue")
    clear(); rig.end()

    rig = try Rig()
    rig.start("text"); await rig.look()
    if let id = rig.clips().first?.id {
      try rig.store.pin(id); place(id.rawValue)
      rig.addPicture(); await rig.polls()
      let now = rig.clips(.images)
      check(now.map(\.id) == [id] && now[0].isPinned && hub.data.queue == [id.rawValue] && hub.data.shelves[0].ids == [id.rawValue],
            "a half that was pinned and placed, and nothing equal: completed in its places", rig.shape)
    }
    clear(); rig.end()

    // Orbit's own look before a paste makes the half join the older clip. The paste still asks for the half.
    for queued in [false, true] {
      rig = try Rig()
      rig.start("text"); rig.addRich(); await rig.look(); await rig.polls()
      let whole = rig.clips()[0].id
      rig.start("text"); await rig.look()
      guard let half = rig.clips().first?.id, half != whole else { throw Failure(what: "no half") }
      rig.addRich()
      let board = rig.board, store = rig.store
      var outcome: Paster.Outcome?, app: OrbitApp?
      if queued {
        hub.update { $0.queue = [half.rawValue, "next"] }
        app = OrbitApp(performPaste: { id, mode, store, done in
          Paster.paste(id, mode: mode, store: store, destination: Paster.Destination(pid: 1), decision: PasteDecision { true },
                       pasteboard: board, frontmostApp: { 1 }, postCommandV: {}) { outcome = $0; done($0) }
        })
        await app?.awaitQueueTarget(.current, first: half.rawValue, mode: .normal, store: store, frontmost: { .current })
      } else {
        Paster.copy(half, plainText: false, store: store, pasteboard: board) { outcome = $0 }
      }
      for _ in 0..<100 where outcome == nil { try await Task.sleep(for: .milliseconds(20)) }
      withExtendedLifetime(app) {} // the paste ends after `awaitQueueTarget`
      check(outcome?.didWrite == true && board.data(forType: .rtf) != nil && rig.clips().map(\.id) == [whole],
            "the look before a \(queued ? "paste from the queue" : "copy in Orbit") makes the half join an older clip: that one is written", rig.shape)
      if queued { check(hub.data.queue == ["next"], "…and it leaves the queue, once", "\(hub.data.queue.count) left") }
      await rig.polls()
      check(rig.clips().count == 1 && rig.clips()[0].numberOfCopies == 2, "…and Orbit's write isn't taken for a new copy", rig.shape)
      clear(); rig.end()
    }

    for how in ["pinned", "on a shelf", "queued"] {
      rig = try Rig()
      try rig.store.update { $0.regexRules = ["secret-[0-9]+"] }
      rig.board.clearContents(); rig.addHTML(); await rig.look()
      guard let id = rig.clips().first?.id else { throw Failure(what: "no half") }
      switch how {
      case "pinned": try rig.store.pin(id)
      case "queued": hub.update { $0.queue = [id.rawValue] }
      default: hub.update { $0.shelves[0].ids = [id.rawValue] }
      }
      rig.write("secret-12"); await rig.polls()
      let clip = rig.clips().first
      check(clip?.id == id && clip?.representationTypes.contains(PasteboardTypes.plainText) == false,
            "a rule matches the rest of a copy whose first half is \(how): the half stays, without the rest", rig.shape)
      clear(); rig.end()
    }

    rig = try Rig()
    rig.start("password"); await rig.look()
    if let id = rig.clips().first?.id { try rig.store.pin(id); place(id.rawValue) }
    rig.addSecretMark(); rig.capture.onEviction = { hub.reconcile(rig.store) }
    await rig.polls()
    check(rig.clips().isEmpty && hub.data.queue.isEmpty && hub.data.shelves[0].ids.isEmpty,
          "marked as secret after it was pinned and placed: gone everywhere", rig.shape)
    clear(); rig.end()

    rig = try Rig()
    rig.start("other"); await rig.look(); await rig.polls()
    let token = try rig.store.stageDelete([rig.clips()[0].id])
    rig.start("password"); await rig.look()
    rig.addSecretMark(); await rig.polls()
    let back = try rig.store.undoStagedDelete(token: token)
    check(back.count == 1 && rig.clips().map(\.title) == ["synthetic other"], "a secret is taken back while another delete can be undone: Undo still works", rig.shape)
    rig.end()

    rig = try Rig()
    rig.start("text"); rig.addRich(); await rig.look(); await rig.polls()
    let deleted = try rig.store.stageDelete([rig.clips()[0].id])
    rig.start("text"); await rig.look()
    rig.addRich(); await rig.polls()
    check(rig.clips().count == 1 && isRich(rig.clips().first), "the equal clip was just deleted: the copy is a clip of its own", rig.shape)
    try rig.store.undoStagedDelete(token: deleted)
    check(rig.clips().count == 1 && rig.clips().first?.numberOfCopies == 2, "…and Undo makes one of the two", rig.shape)
    rig.end()
  }

  static func sleepAndWake() async throws {
    let rig = try Rig()
    rig.start("before the lock")
    rig.screens(NSWorkspace.willSleepNotification); rig.screens(NSWorkspace.screensDidSleepNotification)
    try? await Task.sleep(for: .seconds(3))
    rig.screens(NSWorkspace.didWakeNotification); rig.screens(NSWorkspace.screensDidWakeNotification); await rig.polls()
    check(rig.clips().count == 1 && rig.clips().first?.numberOfCopies == 1, "copied, then asleep before the poll: saved once after waking", rig.shape)
    rig.end()
  }

  nonisolated static let secret = "org.example.secrets", editor = "org.example.editor"

  final class Front: NSRunningApplication, @unchecked Sendable {
    nonisolated(unsafe) static var now = Front(editor)
    let bundle: String
    init(_ bundle: String) { self.bundle = bundle }
    override var bundleIdentifier: String? { bundle }
  }
  static func swapFrontmost() throws {
    guard let old = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.frontmostApplication))
    else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in Front.now }
    method_setImplementation(old, imp_implementationWithBlock(block))
  }
  static func tell() {
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification,
      object: NSWorkspace.shared, userInfo: [NSWorkspace.applicationUserInfoKey: Front.now])
  }

  static func beBusy(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

  static func lateNews(_ delay: TimeInterval) async throws {
    let suite = "orbit-source-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("source"))
    defer { board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    try store.update { $0.ignoredApps = [secret] }
    Front.now = Front(editor)
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop() }
    capture.captureNow(); await capture.drain()
    // The ignored app is in front and the copy is made in it before Orbit's main thread gets to the news.
    Front.now = Front(secret)
    beBusy(delay)
    board.clearContents(); board.setString("synthetic late", forType: .string)
    tell()
    capture.captureNow(); await capture.drain()
    let clips = try store.page(.text, limit: 10).items
    // Known and left as it is: skipping in doubt would lose wanted copies made just before a switch.
    print("note copied in an ignored app \(Int(delay * 1000)) ms after it came to the front, before Orbit heard of it: "
      + "\(clips.count) saved, as from \(clips.first?.sourceApp ?? "none")")
  }

  /// `selecting`: the mouse was already held down near the notch, without anything dragged, in the other app.
  static func drag(from: String, over: String, selecting: Bool = false) async throws -> Int {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("source-drag"))
    try store.update { $0.ignoredApps = [secret] }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents(); board.setString("synthetic dragged", forType: .string)
    let geometry = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), menuBarHeight: 37, notchWidth: 200)
    var count = 1
    Front.now = Front(from)
    let controller = DropToNotchController(
      store: store, dragChangeCount: { count }, dragAdvertisedTypes: { [PasteboardTypes.plainText] },
      screenForPoint: { _ in DropToNotchController.ScreenTarget(geometry: geometry, hasPhysicalNotch: true) },
      isMouseButtonDown: { true }, watchdogInterval: 0)
    if selecting {
      Front.now = Front(over)
      controller.handleDragMoved(at: NSPoint(x: 756, y: 970))
      Front.now = Front(from)
    }
    count = 2
    controller.handleDragMoved(at: NSPoint(x: 200, y: 200))
    guard controller.isDragActive else { throw Failure(what: "no drag") }
    Front.now = Front(over)
    guard controller.handleDrop(snapshot: LivePasteboardSnapshot(board)) else { throw Failure(what: "drop refused at once") }
    await controller.drainForQuit()
    controller.stopForQuit()
    return try store.page(.text, limit: 10).items.count
  }

  static func sources() async throws {
    var saved = try await drag(from: editor, over: editor)
    check(saved == 1, "control: dragged from an ordinary app to the notch: saved", "\(saved) saved")
    saved = try await drag(from: secret, over: secret)
    check(saved == 0, "control: dragged from an ignored app: not saved", "\(saved) saved")
    saved = try await drag(from: secret, over: editor)
    check(saved == 0, "dragged from an ignored app, another app in front at the drop: not saved", "\(saved) saved")
    saved = try await drag(from: editor, over: secret)
    check(saved == 1, "dragged from an ordinary app, an ignored app in front at the drop: saved", "\(saved) saved")
    saved = try await drag(from: secret, over: editor, selecting: true)
    check(saved == 0, "…also when the pointer was near the notch before the drag began", "\(saved) saved")
    try await lateNews(0.05)
    try await lateNews(0.3)
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await equalClips()
      try await notToBeKept()
      try await placed()
      try await sleepAndWake()
      try swapFrontmost()
      try await sources()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
