import AppKit
import ClipCore
import ClipCoreTestSupport

/// Orbit ends, or can't write, while a copy waits to be saved. The next launch takes the copy that is
/// still on the clipboard, and nothing that wasn't to be saved or was cleared.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum CopyRelaunchAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    func check() throws { if lock.withLock({ on }) { throw POSIXError(.ENOSPC) } }
  }
  final class Front: NSRunningApplication, @unchecked Sendable {
    nonisolated(unsafe) static var bundle: String?
    nonisolated(unsafe) static let one = Front()
    override var bundleIdentifier: String? { Self.bundle }
  }
  static func swapFrontmost() throws {
    guard let old = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.frontmostApplication))
    else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in Front.one }
    method_setImplementation(old, imp_implementationWithBlock(block))
  }

  @MainActor final class Rig {
    let suite = "orbit-relaunch-" + UUID().uuidString, defaults: UserDefaults, folder: URL
    let board = NSPasteboard.withUniqueName(), fault = Fault()
    private(set) var store: ClipStore, capture: CaptureService
    init(_ edit: @Sendable (inout Settings) -> Void = { _ in }) async throws {
      Front.bundle = "org.example.editor"
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("relaunch")
      store = try ClipStore(directory: folder)
      try store.update(settings: edit)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      capture.start()
      copy("older"); await look()
    }
    /// What a new process finds: the store, the saved count and the clipboard.
    func relaunch(_ edit: @Sendable (inout Settings) -> Void = { _ in }) async throws {
      capture.stop()
      store = try ClipStore(directory: folder)
      try store.update(settings: edit)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      capture.start()
      await capture.drain()
    }
    func copy(_ text: String, _ marker: String? = nil) {
      board.clearContents(); board.setString("synthetic " + text, forType: .string)
      if let marker { board.setString("", forType: NSPasteboard.PasteboardType(marker)) }
    }
    /// Clear All from the menu, confirmed.
    func clear() async throws {
      var environment = LaunchEnvironment()
      environment.makeCapture = { [capture] _, _ in capture }
      environment.makeDrops = { store in
        DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
          screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
      }
      let writers = HistoryWriters(environment: environment, store: store, isBench: false, confirm: { _ in true },
                                   onRefresh: { _ in }, onError: { _, _ in })
      guard writers.clears.run(.clearAll) == .started(.clearAll) else { throw Failure(what: "clear") }
      await writers.clears.drain()
      try? await Task.sleep(for: .milliseconds(20))
    }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    /// The process ends while the copy waits: its queue never gets to it.
    func crash(_ edit: @Sendable (inout Settings) -> Void = { _ in }) async throws {
      let old = capture, hold = DispatchSemaphore(value: 0)
      old.workQueue.async { hold.wait() }
      old.captureNow()
      try await relaunch(edit)
      held.append((old, hold))
    }
    private var held: [(CaptureService, DispatchSemaphore)] = []
    var titles: [String] { ((try? store.page(.text, limit: 50).items) ?? []).map { $0.title.replacingOccurrences(of: "synthetic ", with: "") }.sorted() }
    func end() async {
      capture.stop()
      board.clearContents() // so what the old queue still holds is dropped
      for (old, hold) in held { hold.signal(); await old.drain() }
      board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
  }

  static func run() async throws {
    var rig = try await Rig()
    rig.copy("new"); try await rig.crash()
    check(rig.titles == ["new", "older"], "a crash while a copy waits: the next launch saves it", "\(rig.titles)")
    try await rig.relaunch()
    check(rig.titles == ["new", "older"], "…once", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.fault.set(true); rig.copy("new"); await rig.look()
    check(rig.titles == ["older"], "control: a full disk: the copy isn’t saved", "\(rig.titles)")
    try await rig.relaunch()
    check(rig.titles == ["older"], "control: …nor at a launch with the disk still full", "\(rig.titles)")
    rig.fault.set(false); try await rig.relaunch()
    check(rig.titles == ["new", "older"], "…but at the first launch with room again", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.copy("new"); await rig.look()
    try rig.store.clearAll(); try await rig.relaunch()
    check(rig.titles.isEmpty, "a saved copy, then a clear: the next launch doesn’t bring it back", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.fault.set(true); rig.copy("new"); await rig.look(); rig.fault.set(false)
    try await rig.clear(); try await rig.relaunch()
    check(rig.titles.isEmpty, "a copy that couldn’t be saved, then a clear: the next launch doesn’t bring it back", "\(rig.titles)")
    await rig.end()

    // What wasn't to be saved stays out, also if Orbit ends before it got to it.
    rig = try await Rig { $0.ignoredApps = ["org.example.secrets"] }
    Front.bundle = "org.example.secrets"
    rig.copy("ignored")
    let old = rig.capture, hold = DispatchSemaphore(value: 0)
    old.workQueue.async { hold.wait() }
    old.captureNow()
    Front.bundle = "org.example.editor"
    try await rig.relaunch { $0.ignoredApps = ["org.example.secrets"] }
    check(rig.titles == ["older"], "a crash after a copy in an ignored app: not saved at the next launch", "\(rig.titles)")
    rig.board.clearContents(); hold.signal(); await old.drain()
    await rig.end()

    rig = try await Rig { $0.paused = true }
    try rig.store.update { $0.paused = true }
    rig.copy("paused"); try await rig.crash()
    check(!rig.titles.contains("paused"), "a crash after a copy while paused: not saved at the next launch", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.store.update { $0.ignoreNextCopy = true }
    rig.copy("ignored next"); try await rig.crash()
    check(rig.titles == ["older"], "a crash after Ignore Next Copy and a copy: not saved at the next launch", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.copy("password", PasteboardTypes.concealed); try await rig.crash()
    check(rig.titles == ["older"], "a crash after a secret copy: not saved at the next launch", "\(rig.titles)")
    await rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try swapFrontmost(); try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
