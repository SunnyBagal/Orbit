import AppKit
import ClipCore
import ClipCoreTestSupport

/// Someone copies and Orbit writes the clipboard before the next poll, or while the copy is still being
/// saved. The copy must be in the history afterwards, however Orbit writes. Synthetic clips, private
/// pasteboards, own stores and defaults.
@main @MainActor
enum UnsavedCopyAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  /// Waits up to four seconds. Only a failure uses all of it.
  static func wait(_ done: () -> Bool) async -> Bool {
    for _ in 0..<800 { if done() { return true }; await pause(5) }
    return done()
  }

  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    func check() throws { if lock.withLock({ on }) { throw POSIXError(.ENOSPC) } }
  }
  /// Text that its app hands over late, as a busy app does.
  final class Slow: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      Thread.sleep(forTimeInterval: 0.3)
      item.setString("synthetic slow", forType: type)
    }
  }

  @MainActor final class Rig {
    static let handled = "OrbitLastHandledPasteboardChangeCount"
    let suite = "orbit-unsaved-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, fault = Fault()
    let older: ItemID
    init(_ edit: @Sendable (inout Settings) -> Void = { _ in }) async throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("unsaved"))
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      capture.start()
      board.clearContents(); board.setString("synthetic older", forType: .string)
      capture.captureNow(); await capture.drain()
      guard let id = try store.page(.text, limit: 1).items.first?.id else { throw Failure(what: "older") }
      older = id
      try store.update(settings: edit)
    }
    func copy(_ text: String, _ marker: String? = nil) {
      board.clearContents(); board.setString(text, forType: .string)
      if let marker { board.setString("", forType: NSPasteboard.PasteboardType(marker)) }
    }
    func copyPicture() {
      board.clearContents()
      board.setData(Synthetic.image(width: 1600, height: 1200, format: .png, seed: 358), forType: .png)
    }
    func has(_ title: String) -> Bool { (try? store.page(.text, limit: 50).items.contains { $0.title == title }) == true }
    var pictures: Int { (try? store.page(.images, limit: 50).items.count) ?? -1 }
    var isOlder: Bool { board.string(forType: .string) == "synthetic older" }
    func settle() async { await capture.drain(); await UnsavedCopyAppProbe.pause(30); capture.captureNow(); await capture.drain() }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    /// Keeps the save queue busy, as an index rewrite or a slow disk does.
    func hold() -> DispatchSemaphore {
      let hold = DispatchSemaphore(value: 0)
      capture.workQueue.async { hold.wait() }
      return hold
    }
  }

  enum Way: String, CaseIterable { case paste, plain, copyOnly, libraryCopy, joined, queue }
  /// Every way Orbit writes. Answers whether it wrote; nil while it hasn't said.
  static func write(_ way: Way, _ rig: Rig, _ said: @escaping @MainActor (Bool) -> Void) async {
    switch way {
    case .paste, .plain, .copyOnly:
      Paster.paste(rig.older, mode: way == .paste ? .normal : way == .plain ? .plainText : .copyOnly, store: rig.store,
                   destination: Paster.Destination(pid: 41), decision: PasteDecision { true }, pasteboard: rig.board,
                   frontmostApp: { 41 }, postCommandV: {}) { said($0.didWrite) }
    case .libraryCopy:
      Paster.copy(rig.older, plainText: false, store: rig.store, pasteboard: rig.board) { said($0.didWrite) }
    case .joined:
      let write = Paster.textCopy(to: rig.board)
      await pause(250) // the clips are read
      said(write("synthetic joined") == .copied)
    case .queue:
      let hub = OrbitWorkspace.shared
      hub.update { $0.queue = [rig.older.rawValue] }
      var environment = PasteQueueMode.Environment()
      environment.pasteboard = rig.board
      environment.isTrusted = { true }
      environment.pasteKey = { 9 }
      environment.ownsKeyboard = { false }
      environment.startTap = { _ in true }
      let mode = PasteQueueMode(hub: hub, store: rig.store, environment: environment)
      mode.turnOn()
      await pause(60)
      said(await mode.pressed(claim: { true }) == .paste)
      mode.turnOff()
      hub.update { $0.queue = [] }
    }
  }

  static func fresh() async throws {
    for way in Way.allCases {
      let rig = try await Rig(); defer { rig.end() }
      rig.copy("synthetic fresh")
      var wrote: Bool?
      await write(way, rig) { wrote = $0 }
      _ = await wait { wrote != nil }
      check(wrote == true, "\(way): written", "\(String(describing: wrote))")
      await rig.settle()
      check(rig.has("synthetic fresh"), "\(way): a copy the poll hadn't seen is in the history")
    }
  }

  static func pictureAndSlow() async throws {
    for way in [Way.paste, .libraryCopy] {
      let rig = try await Rig(); defer { rig.end() }
      rig.copyPicture()
      var wrote: Bool?
      await write(way, rig) { wrote = $0 }
      _ = await wait { wrote != nil }
      await rig.settle()
      check(wrote == true && rig.pictures == 1, "\(way): a big picture is saved first", "\(rig.pictures) pictures")
    }
    let rig = try await Rig(); defer { rig.end() }
    let item = NSPasteboardItem(), slow = Slow()
    item.setDataProvider(slow, forTypes: [.string])
    rig.board.clearContents(); rig.board.writeObjects([item])
    var wrote: Bool?
    await write(.paste, rig) { wrote = $0 }
    _ = await wait { wrote != nil }
    await rig.settle()
    check(wrote == true && rig.has("synthetic slow"), "a copy that its app hands over late is saved first")
    withExtendedLifetime(slow) {}
  }

  /// The save queue is busy for longer than Orbit waits.
  static func busy() async throws {
    let rig = try await Rig(); defer { rig.end() }
    let hold = rig.hold()
    rig.copyPicture()
    let count = rig.board.changeCount, start = ContinuousClock.now
    var wrote: Bool?, answers = 0
    await write(.paste, rig) { wrote = $0; answers += 1 }
    _ = await wait { wrote != nil }
    let took = ContinuousClock.now - start
    check(wrote == false && rig.board.changeCount == count, "a picture that isn't saved in time stays on the clipboard")
    check(took > .seconds(1.5) && took < .seconds(3), "…and the wait ends", "\(took)")
    hold.signal()
    await rig.settle()
    check(rig.pictures == 1, "…and it is saved later")
    await write(.paste, rig) { wrote = $0; answers += 1 }
    check(wrote == true && rig.isOlder && answers == 2, "the next press pastes at once")
  }

  static func newer() async throws {
    let rig = try await Rig(); defer { rig.end() }
    let hold = rig.hold()
    rig.copy("synthetic first")
    var wrote: Bool?
    await write(.paste, rig) { wrote = $0 }
    await pause(60)
    rig.copy("synthetic second") // copied while the first is being saved
    await pause(60)
    hold.signal()
    _ = await wait { wrote != nil }
    await rig.settle()
    check(rig.has("synthetic first") && rig.has("synthetic second"), "another copy during the wait: both are saved")

    let twice = try await Rig(); defer { twice.end() }
    let second = twice.hold()
    twice.copy("synthetic fresh")
    var said: [Bool] = []
    await write(.paste, twice) { said.append($0) }
    await write(.paste, twice) { said.append($0) }
    second.signal()
    _ = await wait { said.count == 2 }
    check(said.filter { $0 }.count == 1, "two presses during the wait: one is written", "\(said)")
  }

  /// Copies that aren't to be saved: nothing is saved and nothing waits, even while the queue is busy.
  static func unwanted() async throws {
    let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    let cases: [(String, String?, @Sendable (inout Settings) -> Void)] = [
      ("secret", PasteboardTypes.concealed, { _ in }), ("transient", PasteboardTypes.transient, { _ in }),
      ("paused", nil, { $0.paused = true }), ("Ignore Next Copy", nil, { $0.ignoreNextCopy = true }),
      ("ignored app", nil, { if let app { $0.ignoredApps = [app] } }),
    ]
    for (name, marker, edit) in cases {
      if name == "ignored app", app == nil { print("info no frontmost app: ignored app not checked"); continue }
      let rig = try await Rig(edit); defer { rig.end() }
      let hold = rig.hold()
      rig.copy("synthetic unwanted", marker)
      let start = ContinuousClock.now
      var wrote: Bool?
      await write(.paste, rig) { wrote = $0 }
      _ = await wait { wrote != nil }
      let took = ContinuousClock.now - start
      hold.signal()
      await rig.settle()
      check(wrote == true && took < .milliseconds(200), "\(name): nothing waits for it", "\(took)")
      check(!rig.has("synthetic unwanted"), "\(name): not saved")
    }
    // Ignore Next Copy covers one copy. The one after it is wanted, also when both are in line.
    let rig = try await Rig { $0.ignoreNextCopy = true }; defer { rig.end() }
    let hold = rig.hold()
    rig.copy("synthetic ignored"); rig.capture.captureNow()
    await pause(50) // it is read, and waits in line
    rig.copyPicture()
    var wrote: Bool?
    await write(.paste, rig) { wrote = $0 }
    await pause(100)
    hold.signal()
    _ = await wait { wrote != nil }
    await rig.settle()
    check(rig.pictures == 1 && !rig.has("synthetic ignored"), "Ignore Next Copy skips one copy, and the next one is saved before the write")
  }

  static func fullDisk() async throws {
    let rig = try await Rig(); defer { rig.end() }
    rig.fault.set(true)
    rig.copy("synthetic on a full disk")
    let count = rig.board.changeCount, start = ContinuousClock.now
    var wrote: Bool?
    await write(.paste, rig) { wrote = $0 }
    _ = await wait { wrote != nil }
    check(wrote == false && rig.board.changeCount == count, "a copy that couldn't be saved stays on the clipboard")
    check(ContinuousClock.now - start < .seconds(1), "…without waiting for the limit")
  }

  /// Another app copies right after Orbit's write. Only Orbit's own write is marked as handled.
  static func foreignAfter() async throws {
    let rig = try await Rig(); defer { rig.end() }
    Paster.paste(rig.older, mode: .normal, store: rig.store, destination: Paster.Destination(pid: 41),
                 decision: PasteDecision { true }, pasteboard: rig.board, frontmostApp: { 41 },
                 postCommandV: { rig.copy("synthetic foreign") }) { _ in }
    let own = rig.board.changeCount - 1
    check(rig.defaults.integer(forKey: Rig.handled) == own, "Orbit's own write is marked as handled, the copy after it isn't",
          "\(rig.defaults.integer(forKey: Rig.handled) - own)")
    await rig.settle()
    check(rig.has("synthetic foreign"), "…and that copy is saved")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      try await fresh()
      try await pictureAndSlow()
      try await busy()
      try await newer()
      try await unwanted()
      try await fullDisk()
      try await foreignAfter()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("Unsaved copy: \(good) ok, \(bad) BAD")
    if bad > 0 { exit(1) }
  }
}
