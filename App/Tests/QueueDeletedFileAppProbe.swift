import AppKit
import ClipCore
import ClipCoreTestSupport

/// "Paste with ⌘V" looks for a clip's file before it pastes. A clip that is deleted during that look isn't
/// pasted, also while Undo could still bring it back. Synthetic clips, a private pasteboard, no live tap.
@main @MainActor
enum QueueDeletedFileAppProbe {
  enum Failure: Error { case notStored, noLook }

  /// Runs once, during the next look for a file, on the thread of that look.
  final class DuringLook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    func arm(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
    func run() { lock.withLock { defer { action = nil }; return action }?() }
    var isArmed: Bool { lock.withLock { action != nil } }
  }

  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static func verify() async throws {
    let hub = OrbitWorkspace.shared, board = NSPasteboard.withUniqueName(), look = DuringLook()
    defer { board.releaseGlobally() }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("queue-deleted-file"))
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.files = FileLinkChecker(status: { _ in look.run(); return .present }, deadline: 5)
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    hub.pasteMode = mode
    var notes: [String] = []
    mode.tell = { notes.append($0.title) }

    for deletes in [false, true] {
      let what = deletes ? "deleted during the look" : "control: not deleted"
      func clip(_ n: Int) throws -> ItemID {
        // Far from the board's own counts: a copy with the count of the last paste counts as that paste.
        let snapshot = RecordingSnapshot(changeCount: (deletes ? 2_000_000 : 1_000_000) + n, [
          (PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/synthetic/\(deletes)-\(n)")))
        ])
        guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext()) else { throw Failure.notStored }
        return id
      }
      let first = try clip(1), second = try clip(2)
      notes = []
      board.clearContents()
      hub.update { $0.queue = [first.rawValue, second.rawValue] }
      mode.turnOn()
      try? await Task.sleep(for: .milliseconds(300)) // the first clip has been read by now
      look.arm { if deletes { _ = store.beginStagingDelete([first]) } }
      let answer = await mode.pressed(claim: { true })
      guard !look.isArmed else { throw Failure.noLook }
      let types = board.pasteboardItems?.first?.types ?? []
      let link = types.contains(.fileURL) ? board.pasteboardItems?.first?.data(forType: .fileURL) : nil
      let wanted = Synthetic.fileURL("/synthetic/\(deletes)-\(deletes ? 2 : 1)")
      check(answer == .paste && link == wanted, "\(what): ⌘V pastes the \(deletes ? "next" : "first") clip",
            "answer \(answer), \(link == wanted ? "the right file" : link == nil ? "no file" : "another file")")
      if deletes {
        check(!hub.data.queue.contains(first.rawValue) && notes == ["Skipped a deleted clip."], "\(what): it leaves the queue, with one note",
              "\(hub.data.queue.count) left, \(notes.count) notes")
      }
      mode.turnOff()
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await verify() } catch { print("FAIL QueueDeletedFileAppProbe", error as? Failure as Any); exit(1) }
    guard failed == 0 else { print("FAIL QueueDeletedFileAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS QueueDeletedFileAppProbe: \(checks) checks")
  }
}
