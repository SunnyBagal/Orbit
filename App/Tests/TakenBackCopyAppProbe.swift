import AppKit
import ClipCore
import ClipCoreTestSupport

/// A copy that is already saved, or has joined an older clip, turns out to be secret, or gets the rest of
/// itself late. Whatever happens in between, nothing of a secret copy may stay in the history or be pasted.
/// Each case first checks that it got to the moment it is about ("not reached" is a failure of the probe).
/// Controls are the same steps without the thing the case is about.
/// Synthetic content, private pasteboards, own stores and defaults, no live tap.
@main @MainActor
enum TakenBackCopyAppProbe {
  struct NotReached: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func reach(_ ok: Bool, _ what: String) throws { if !ok { throw NotReached(what: what) } }
  static func must<T>(_ body: () throws -> T) -> T {
    do { return try body() } catch { print("STOPPED \(error)"); exit(2) }
  }

  nonisolated static let own = "com.example.orbit-private", vault = "org.example.vault"
  nonisolated static let link = Synthetic.fileURL("/synthetic/file"), html = Data("<b>synthetic</b>".utf8)

  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    func check() throws { if lock.withLock({ on }) { throw POSIXError(.ENOSPC) } }
  }
  /// Runs once, during the next look for a file, on the thread of that look.
  final class DuringLook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    func arm(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
    func run() { lock.withLock { defer { action = nil }; return action }?() }
    var isArmed: Bool { lock.withLock { action != nil } }
  }

  @MainActor final class Rig {
    let suite = "orbit-taken-back-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, fault = Fault(), look = DuringLook()
    private var other = 5_000_000
    init(_ edit: (inout Settings) -> Void = { _ in }, startWith: ((ClipStore, NSPasteboard) throws -> Void)? = nil) throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("taken-back"))
      try store.update(settings: edit)
      if let startWith {
        defaults.set(board.changeCount, forKey: CaptureService.lastHandledChangeCountKey)
        board.clearContents()
        try startWith(store, board)
      }
      capture = CaptureService(store: store, captureCurrentOnStart: startWith != nil, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      capture.start()
    }
    /// A clip from before, an hour old, not from this pasteboard.
    func older(_ types: [(String, Provider)]) throws -> ItemSummary {
      other += 1
      let context = CaptureContext(frontmostAppBundleID: "com.example.old", now: Date(timeIntervalSinceNow: -3_600 + Double(other % 1_000)))
      switch try store.ingest(RecordingSnapshot(changeCount: other, types), context: context) {
      case .stored(let id), .merged(let id): return try store.summary(id)
      default: throw NotReached(what: "older")
      }
    }
    func announce(_ types: [String]) { board.declareTypes(types.map { .init($0) }, owner: nil) }
    func put(_ data: Data, _ type: String) { board.setData(data, forType: .init(type)) }
    func mark() { put(Data(), PasteboardTypes.concealed) }
    /// A look at once, or the last one: that takes 100 ms.
    func look(last: Bool = false) async {
      if last { try? await Task.sleep(for: .milliseconds(130)) }
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    var clips: [ItemSummary] { must { try store.page(.text, limit: 50).items } }
    func summary(_ clip: ItemSummary) -> ItemSummary { must { try store.summary(clip.id) } }
    var checker: FileLinkChecker { FileLinkChecker(status: { [look] _ in look.run(); return .present }, deadline: 5) }
    func paste(_ id: ItemID) async -> Paster.Outcome {
      await withCheckedContinuation { done in
        Paster.copy(id, plainText: false, store: store, pasteboard: board, files: checker) { done.resume(returning: $0) }
      }
    }
    var types: [String] { (board.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) } }
    func end() { fault.set(false); capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func has(_ clip: ItemSummary, _ type: String) -> Bool { clip.representationTypes.contains(type) }
  static func shape(_ clips: [ItemSummary]) -> String {
    "\(clips.count) clips, copies \(clips.map(\.numberOfCopies)), private \(clips.filter { has($0, own) }.count)"
  }

  // MARK: Pasted

  static func pasted() async throws {
    // Finding 1: from the panel, marked during the look for the file.
    var rig = try Rig(), old = try rig.older([(PasteboardTypes.fileURL, .bytes(link))])
    rig.board.clearContents(); rig.put(link, PasteboardTypes.fileURL); rig.put(Data("p".utf8), own); await rig.look()
    try reach(has(rig.summary(old), own), "1: joined")
    let name = rig.board.name
    rig.look.arm { DispatchQueue.main.sync { _ = NSPasteboard(name: name).setData(Data(), forType: .init(PasteboardTypes.concealed)) } }
    let outcome = await rig.paste(old.id)
    try reach(!rig.look.isArmed, "1: look")
    check(!rig.types.contains(own), "1: marked while its file is looked for: the paste has no private format",
          "written \(outcome.didWrite), private \(rig.types.contains(own))")
    rig.end()

    // Finding 2: the queue had read the clip before the mark.
    let hub = OrbitWorkspace.shared
    for isMarked in [false, true] {
      rig = try Rig(); old = try rig.older([(PasteboardTypes.fileURL, .bytes(link))])
      var environment = PasteQueueMode.Environment()
      environment.pasteboard = rig.board; environment.files = rig.checker
      environment.isTrusted = { true }; environment.pasteKey = { 9 }; environment.ownsKeyboard = { false }; environment.startTap = { _ in true }
      let mode = PasteQueueMode(hub: hub, store: rig.store, environment: environment), capture = rig.capture
      hub.pasteMode = mode
      mode.captureNow = { capture.captureNow() }; mode.isCapturing = { capture.isSaving }
      rig.board.clearContents(); rig.put(link, PasteboardTypes.fileURL); rig.put(Data("p".utf8), own); await rig.look()
      try reach(has(rig.summary(old), own), "2: joined")
      hub.update { $0.queue = [old.id.rawValue] }
      mode.turnOn(); try? await Task.sleep(for: .milliseconds(300))
      if isMarked { rig.mark() }
      await rig.look(last: true)
      let answer = await mode.pressed(claim: { true })
      if isMarked { check(!rig.types.contains(own), "2: marked after the queue read it: ⌘V has no private format", "answer \(answer)") }
      else { check(rig.types.contains(own), "control 2: not marked: ⌘V has the private format", "answer \(answer)") }
      mode.turnOff(); hub.update { $0.queue = [] }; rig.end()
    }

    // Finding 3: the worker is busy, so the saved clip is still there when the paste asks for it.
    for isMarked in [false, true] {
      rig = try Rig()
      rig.board.clearContents(); rig.board.setString("synthetic password", forType: .string); await rig.look()
      guard let secret = rig.clips.first else { throw NotReached(what: "3: saved") }
      let hold = DispatchSemaphore(value: 0)
      rig.capture.workQueue.async { hold.wait() }
      if isMarked { rig.mark() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { hold.signal() }
      let late = await rig.paste(secret.id)
      if isMarked { check(!late.didWrite, "3: marked, and the worker is busy: the copy isn’t pasted", "written \(late.didWrite)") }
      else { check(late.didWrite, "control 3: not marked, and the worker is busy: pasted") }
      await rig.look(); rig.end()
    }
  }

  // MARK: Kept

  static func kept() async throws {
    let rule: (inout Settings) -> Void = { $0.regexRules = ["secret-[0-9]+"] }

    // Controls: the mark, the rule and the app work here when nothing comes in between.
    var rig = try Rig()
    var old = try rig.older([(PasteboardTypes.html, .bytes(html))])
    rig.board.clearContents(); rig.put(html, PasteboardTypes.html); rig.put(Data("p".utf8), own); await rig.look()
    try reach(has(rig.summary(old), own), "control: joined")
    rig.mark(); await rig.look(last: true)
    check(rig.summary(old) == old, "control: joined, then the mark: the older clip is as it was", shape(rig.clips))
    rig.board.clearContents(); rig.board.setString("synthetic password", forType: .string); await rig.look()
    try reach(rig.clips.count == 2, "control: a new clip")
    rig.mark(); await rig.look(last: true)
    check(rig.clips.map(\.id) == [old.id], "control: a new clip, then the mark: not kept", shape(rig.clips))
    rig.end()
    rig = try Rig { $0.ignoredApps.append(vault) }
    rig.board.clearContents(); rig.board.setString("synthetic password", forType: .string); rig.put(Data(vault.utf8), PasteboardTypes.source)
    await rig.look()
    check(rig.clips.isEmpty, "control 8: the copy names its app at once, and that one is ignored: not kept", shape(rig.clips))
    rig.end()

    // Finding 4: of two items, both without their text, one gets it and the other never does.
    for count in [1, 2] {
      rig = try Rig(rule)
      let items = (0..<count).map { _ in NSPasteboardItem() }, giver = Giver()
      for item in items { _ = item.setDataProvider(giver, forTypes: [.string]); _ = item.setData(html, forType: .html) }
      rig.board.clearContents(); rig.board.writeObjects(items); await rig.look()
      try reach(rig.clips.count == 1 && !has(rig.clips[0], PasteboardTypes.plainText), "4: saved without a text")
      let change = rig.board.changeCount
      rig.put(Data("synthetic secret-12".utf8), PasteboardTypes.plainText)
      try reach(rig.board.changeCount == change && rig.board.pasteboardItems?.first?.string(forType: .string) == "synthetic secret-12", "4: the text came")
      await rig.look(last: true)
      check(rig.clips.isEmpty, count == 1 ? "control 4: the only item’s text comes, and a rule matches it: not kept"
            : "4: one of two late texts comes, and a rule matches it: not kept", shape(rig.clips))
      rig.end()
    }

    // Finding 5
    for off in ["Pause", "Ignore Next Copy"] {
      rig = try Rig()
      let old = try rig.older([(PasteboardTypes.html, .bytes(html))])
      rig.board.clearContents(); rig.put(html, PasteboardTypes.html); rig.put(Data("p".utf8), own); await rig.look()
      try reach(has(rig.summary(old), own), "5: joined")
      try rig.store.update { if off == "Pause" { $0.paused = true } else { $0.ignoreNextCopy = true } }
      rig.mark(); await rig.look(last: true)
      check(rig.summary(old) == old, "5: \(off), then the mark: the older clip is as it was", shape(rig.clips))
      rig.end()
    }

    // Finding 6: something else joins another clip in between.
    rig = try Rig()
    old = try rig.older([(PasteboardTypes.html, .bytes(html))])
    _ = try rig.older([(PasteboardTypes.plainText, .text("synthetic other"))])
    rig.board.clearContents(); rig.put(html, PasteboardTypes.html); rig.put(Data("p".utf8), own); await rig.look()
    try reach(has(rig.summary(old), own), "6: joined")
    try reach(try rig.older([(PasteboardTypes.plainText, .text("synthetic other"))]).numberOfCopies == 2, "6: the other joined")
    rig.mark(); await rig.look(last: true)
    check(rig.summary(old) == old, "6: another clip was joined in between, then the mark: the older clip is as it was", shape(rig.clips))
    rig.end()

    // Finding 7: a first half of its own, then the whole joins an older clip, then the mark.
    rig = try Rig()
    let rtf = Synthetic.rtf("synthetic")
    old = try rig.older([(PasteboardTypes.plainText, .text("synthetic")), (PasteboardTypes.rtf, .bytes(rtf))])
    rig.board.clearContents(); rig.board.setString("synthetic", forType: .string); rig.capture.captureNow(); await rig.capture.drain()
    try reach(rig.clips.count == 2, "7: a half of its own")
    rig.put(rtf, PasteboardTypes.rtf); rig.put(Data("p".utf8), own); rig.capture.captureNow(); await rig.capture.drain()
    try reach(rig.clips.count == 1 && has(rig.summary(old), own), "7: the whole joined")
    rig.mark(); await rig.look(last: true)
    check(rig.summary(old) == old, "7: three looks, the second joined an older clip: it is as it was", shape(rig.clips))
    rig.end()

    // Finding 8
    rig = try Rig { $0.ignoredApps.append(vault) }
    rig.announce([PasteboardTypes.plainText, PasteboardTypes.source]); rig.put(Data("synthetic password".utf8), PasteboardTypes.plainText); await rig.look()
    try reach(rig.clips.count == 1, "8: saved")
    rig.put(Data(vault.utf8), PasteboardTypes.source); await rig.look(last: true)
    check(rig.clips.isEmpty, "8: the copy names its app late, and that one is ignored: not kept", shape(rig.clips))
    rig.end()

    // Finding 9
    rig = try Rig(rule)
    old = try rig.older([(PasteboardTypes.plainText, .text("synthetic other"))])
    rig.announce([PasteboardTypes.plainText, PasteboardTypes.html]); rig.put(html, PasteboardTypes.html); rig.capture.captureNow(); await rig.capture.drain()
    try reach(rig.clips.count == 2, "9: saved")
    rig.put(Data("synthetic secret-12".utf8), PasteboardTypes.plainText)
    let wrote = await rig.paste(old.id)
    await rig.look()
    check(rig.clips.map(\.id) == [old.id], "9: the text comes at once, and Orbit writes before the next poll: the rule sees it",
          shape(rig.clips) + ", written \(wrote.didWrite)")
    rig.end()

    // Finding 11
    for next in ["a newer copy", "Pause"] {
      rig = try Rig()
      rig.board.clearContents(); rig.board.setString("synthetic password", forType: .string); await rig.look()
      try reach(rig.clips.count == 1, "11: saved")
      rig.fault.set(true); rig.mark(); await rig.look(last: true)
      try reach(rig.clips.count == 1 && rig.capture.failures == 1, "11: refused")
      if next == "Pause" { try rig.store.update { $0.paused = true }; await rig.look() } else {
        rig.board.clearContents(); rig.board.setString("synthetic newer", forType: .string); await rig.look()
      }
      rig.fault.set(false); await rig.look(last: true); try? await Task.sleep(for: .seconds(5)); await rig.look()
      check(!rig.clips.contains { $0.title == "synthetic password" }, "11: the store refused to take it back, then \(next): not kept", shape(rig.clips))
      rig.end()
    }
  }

  // MARK: Lost, or back again

  static func lostOrBack() async throws {
    // Finding 12
    var rig: Rig
    for isCleared in [false, true] {
      rig = try Rig()
      _ = try rig.older([(PasteboardTypes.html, .bytes(html))])
      rig.announce([PasteboardTypes.plainText, PasteboardTypes.html]); rig.put(html, PasteboardTypes.html); await rig.look()
      try reach(rig.clips.map(\.numberOfCopies) == [2], "12: joined")
      if isCleared { rig.capture.giveUp(); try rig.store.clearAll(); rig.capture.passOver() }
      rig.put(Data("synthetic late".utf8), PasteboardTypes.plainText); await rig.look(last: true)
      if isCleared { check(rig.clips.isEmpty, "12: cleared, then the late text comes: the copy stays away", shape(rig.clips)) }
      else { check(rig.clips.contains { has($0, PasteboardTypes.plainText) }, "control 12: not cleared: the late text is saved", shape(rig.clips)) }
      rig.end()
    }

    // Finding 14, both ways
    rig = try Rig(startWith: { store, board in
      _ = try store.ingest(RecordingSnapshot(changeCount: 5_000_000, [(PasteboardTypes.html, .bytes(html))]), context: CaptureContext())
      board.declareTypes([.string, .html], owner: nil); board.setData(html, forType: .html)
    })
    await rig.look()
    try reach(rig.clips.map(\.numberOfCopies) == [1], "14: known at the start")
    rig.put(Data("synthetic late".utf8), PasteboardTypes.plainText); await rig.look(last: true)
    check(rig.clips.contains { has($0, PasteboardTypes.plainText) }, "14: at the start the half equals an older clip, then the text comes: saved", shape(rig.clips))
    rig.end()

    rig = try Rig(startWith: { store, _ in
      _ = try store.ingest(RecordingSnapshot(changeCount: 5_000_000, [(PasteboardTypes.html, .bytes(html))]),
                           context: CaptureContext(now: Date(timeIntervalSinceNow: -3_600)))
    })
    await rig.look()
    let before = rig.clips
    try reach(before.count == 1, "14: empty at the start")
    rig.put(html, PasteboardTypes.html); await rig.look(last: true)
    check(rig.clips == before, "14: empty at the start, then the content of an older clip: that one is as it was", shape(rig.clips))
    rig.end()
  }

  /// The app of a copy that promises a text and gives none when it is asked.
  final class Giver: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {}
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    for part in [pasted, kept, lostOrBack] {
      do { try await part() } catch let error as NotReached { bad += 1; print("BAD  not reached: \(error.what)") } catch { print("STOPPED \(error)"); exit(2) }
    }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
