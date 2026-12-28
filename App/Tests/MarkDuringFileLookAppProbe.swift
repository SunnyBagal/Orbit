import AppKit
import ClipCore
import ClipCoreTestSupport

/// A clip with a file link is pasted while the newest copy is on the clipboard, and that copy is marked as
/// secret during the look for the file. After Orbit's write nobody could see the mark any more, so Orbit
/// looks at the clipboard again before it writes, from the panel and from the queue.
/// Synthetic clips, private pasteboards, own stores and defaults, no live tap.
@main @MainActor
enum MarkDuringFileLookAppProbe {
  enum Failure: Error { case notStored, noLook }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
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
    let suite = "orbit-mark-look-" + UUID().uuidString, defaults: UserDefaults, look = DuringLook()
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, file: ItemID
    let link = Synthetic.fileURL("/synthetic/file")
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("mark-look"))
      let snapshot = RecordingSnapshot(changeCount: 1_000_000, [(PasteboardTypes.fileURL, .bytes(link))])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext()) else { throw Failure.notStored }
      file = id
      capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
      capture.start()
    }
    var checker: FileLinkChecker { FileLinkChecker(status: { [look] _ in look.run(); return .present }, deadline: 5) }
    /// The newest copy. `isOld`: the polls have looked at it for the last time.
    func copy(isOld: Bool) async {
      board.clearContents(); board.setString("synthetic password", forType: .string)
      capture.captureNow(); await capture.drain()
      if isOld {
        try? await Task.sleep(for: .milliseconds(150))
        capture.captureNow(); await capture.drain()
      }
    }
    func markDuringLook() {
      let name = board.name
      look.arm {
        DispatchQueue.main.sync {
          _ = NSPasteboard(name: name).setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed))
        }
      }
    }
    func settle() async { try? await Task.sleep(for: .milliseconds(100)); await capture.drain() }
    /// A query that fails must not look like an empty history.
    var hasPassword: Bool {
      do { return try store.page(.text, limit: 50).items.contains { $0.title.hasSuffix("password") } } catch { print("STOPPED \(error)"); exit(2) }
    }
    var isWritten: Bool { board.pasteboardItems?.first?.data(forType: .fileURL) == link }
    var shape: String { "copy \(hasPassword ? "kept" : "gone"), file \(isWritten ? "written" : "not written")" }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func panel(isOld: Bool, marks: Bool) async throws {
    let rig = try Rig(), when = isOld ? "after its last look" : "just made"
    await rig.copy(isOld: isOld)
    guard rig.hasPassword else { throw Failure.notStored }
    if marks { rig.markDuringLook() }
    let outcome = await withCheckedContinuation { done in
      Paster.copy(rig.file, plainText: false, store: rig.store, pasteboard: rig.board, files: rig.checker) { done.resume(returning: $0) }
    }
    await rig.settle()
    if marks, rig.look.isArmed { throw Failure.noLook }
    check(outcome.didWrite && rig.isWritten && rig.hasPassword != marks,
          marks ? "panel, a copy \(when), marked during the look: not kept" : "control: panel, a copy \(when), not marked: kept", rig.shape)
    rig.end()
  }

  static func queue(isOld: Bool, marks: Bool) async throws {
    let hub = OrbitWorkspace.shared, rig = try Rig(), when = isOld ? "after its last look" : "just made"
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = rig.board
    environment.files = rig.checker
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: rig.store, environment: environment), capture = rig.capture
    hub.pasteMode = mode
    mode.captureNow = { capture.captureNow() }
    mode.isCapturing = { capture.isSaving }
    hub.update { $0.queue = [rig.file.rawValue] }
    mode.turnOn()
    try? await Task.sleep(for: .milliseconds(300)) // the clip has been read by now
    await rig.copy(isOld: isOld)
    guard rig.hasPassword else { throw Failure.notStored }
    if marks { rig.markDuringLook() }
    let answer = await mode.pressed(claim: { true })
    await rig.settle()
    if marks, rig.look.isArmed { throw Failure.noLook }
    check(answer == .paste && rig.isWritten && rig.hasPassword != marks,
          marks ? "queue, a copy \(when), marked during the look: not kept" : "control: queue, a copy \(when), not marked: kept", rig.shape)
    mode.turnOff()
    hub.update { $0.queue = [] }
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      for marks in [false, true] {
        for isOld in [false, true] {
          try await panel(isOld: isOld, marks: marks)
          try await queue(isOld: isOld, marks: marks)
        }
      }
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
