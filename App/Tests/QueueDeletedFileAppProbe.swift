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

    // A clip that was the first half of a copy is pasted as the whole of it, which is a clip of its own.
    func copy(_ count: Int, _ name: String, whole: Bool, completing half: ItemID? = nil, wasOlder: Bool = false) throws -> ItemID {
      let types: [(String, Provider)] = [(PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/synthetic/\(name)")))]
        + (whole ? [(PasteboardTypes.html, .bytes(Synthetic.html(name)))] : [])
      let polled = PolledCapture(changeCount: count, context: CaptureContext())
      switch try store.ingest(RecordingSnapshot(changeCount: count, types), polled: polled, completing: half, halfWasOlder: wasOlder) {
      case .stored(let id)?, .merged(let id)?: return id
      default: throw Failure.notStored
      }
    }
    func pasted() -> (link: Data?, isWhole: Bool) {
      let items = board.pasteboardItems ?? []
      return (items.lazy.compactMap { $0.data(forType: .fileURL) }.first, items.contains { $0.types.contains(.html) })
    }

    let half = try copy(3_000_001, "half", whole: false), whole = try copy(3_000_002, "half", whole: true)
    guard try copy(3_000_003, "half", whole: false) == half,
          try copy(3_000_003, "half", whole: true, completing: half, wasOlder: true) == whole else { throw Failure.notStored }
    let next = try copy(3_000_004, "next", whole: false)
    notes = []
    board.clearContents()
    hub.update { $0.queue = [half.rawValue, next.rawValue] }
    mode.turnOn()
    try? await Task.sleep(for: .milliseconds(300))
    look.arm { _ = store.beginStagingDelete([whole]) }
    let answer = await mode.pressed(claim: { true })
    guard !look.isArmed else { throw Failure.noLook }
    // The half was a clip before that copy and is still in the history, so it is pasted as itself.
    check(answer == .paste && !pasted().isWhole && pasted().link == Synthetic.fileURL("/synthetic/half")
            && hub.data.queue.contains(next.rawValue) && !notes.contains("Skipped a deleted clip."),
          "the whole copy is deleted during the look: ⌘V doesn't paste it, but the half, which is a clip of its own",
          "answer \(answer), \(pasted().isWhole ? "the deleted clip" : pasted().link == Synthetic.fileURL("/synthetic/half") ? "the half" : "another clip"), \(notes.count) notes")
    mode.turnOff()
    try? await Task.sleep(for: .milliseconds(100))

    // The half of a new copy joins an older clip during the look. It isn't deleted, and its place is the other's now.
    let older = try copy(4_000_001, "joins", whole: true), first = try copy(4_000_002, "joins", whole: false)
    let last = try copy(4_000_003, "last", whole: false)
    notes = []
    board.clearContents()
    hub.update { $0.queue = [first.rawValue, last.rawValue] }
    mode.turnOn()
    try? await Task.sleep(for: .milliseconds(300))
    let saving = Saving()
    mode.isCapturing = { saving.isOn }
    look.arm {
      saving.set(true)
      _ = try? store.ingest(RecordingSnapshot(changeCount: 4_000_002, [
        (PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/synthetic/joins"))), (PasteboardTypes.html, .bytes(Synthetic.html("joins")))
      ]), polled: PolledCapture(changeCount: 4_000_002, context: CaptureContext()), completing: first)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
        MainActor.assumeIsolated { hub.join([first: older]) }
        saving.set(false)
      }
    }
    let joined = await mode.pressed(claim: { true })
    guard !look.isArmed, store.current(first) == older else { throw Failure.noLook }
    check(joined == .paste && pasted().link == Synthetic.fileURL("/synthetic/joins") && notes.isEmpty,
          "the clip joins an older one during the look: ⌘V pastes it, without a note", "answer \(joined), \(notes.count) notes")
    mode.turnOff()
  }

  /// Whether a copy is being saved, set from the thread of the look.
  final class Saving: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.withLock { on } }
    func set(_ value: Bool) { lock.withLock { on = value } }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await verify() } catch { print("FAIL QueueDeletedFileAppProbe", error as? Failure as Any); exit(1) }
    guard failed == 0 else { print("FAIL QueueDeletedFileAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS QueueDeletedFileAppProbe: \(checks) checks")
  }
}
