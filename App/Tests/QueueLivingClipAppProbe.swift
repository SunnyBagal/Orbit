import AppKit
import ClipCore
import ClipCoreTestSupport

/// "Paste with ⌘V" and a queued clip that equalled the first half of a copy, whose whole is another clip. When
/// that other clip is deleted, the queued one is still in the history: ⌘V pastes it, never the clip after it and
/// never the deleted one. Each case also with files, where the delete comes during the look for the file.
/// Synthetic clips, a private pasteboard, no live tap.
@main @MainActor
enum QueueLivingClipAppProbe {
  enum Failure: Error { case notStored, notRedirected, noLook }

  /// Runs once, during the next look for a file, on the thread of that look.
  final class DuringLook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    func arm(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
    func run() { lock.withLock { defer { action = nil }; return action }?() }
    var isArmed: Bool { lock.withLock { action != nil } }
  }

  enum Way: String, CaseIterable {
    case kept = "control: nothing is deleted", staged = "the whole copy is staged for deletion", gone = "the whole copy is deleted for good"
    case undone = "its deletion is undone", both = "the queued clip is deleted as well"
    case onlyWhole = "the half is no clip of its own"
  }
  enum Pasted: String { case whole = "the whole copy", itself = "the queued clip", next = "the next clip", nothing }

  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static func verify() async throws {
    let hub = OrbitWorkspace.shared, board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    for (round, (way, isFile)) in Way.allCases.flatMap({ [($0, false), ($0, true)] }).enumerated() {
      let name = way.rawValue + (isFile ? ", during the look for its file" : ""), look = DuringLook()
      let mainType = isFile ? PasteboardTypes.fileURL : PasteboardTypes.plainText
      func bytes(_ text: String) -> Data { isFile ? Synthetic.fileURL("/synthetic/\(text)") : Data(text.utf8) }
      let store = try ClipStore(directory: makeTemporaryStoreDirectory("queue-living-clip-\(round)"))
      func copy(_ n: Int, _ text: String, whole: Bool = false, completing half: ItemID? = nil, wasOlder: Bool = false) throws -> ItemID {
        // Far from the board's own counts: a copy with the count of the last paste counts as that paste.
        let count = 1_000_000 * (round + 1) + n
        let types: [(String, Provider)] = [(mainType, .bytes(bytes(text)))] + (whole ? [(PasteboardTypes.html, .bytes(Synthetic.html(text)))] : [])
        let polled = PolledCapture(changeCount: count, context: CaptureContext())
        switch try store.ingest(RecordingSnapshot(changeCount: count, types), polled: polled, completing: half, halfWasOlder: wasOlder) {
        case .stored(let id)?, .merged(let id)?: return id
        default: throw Failure.notStored
        }
      }
      let queued: ItemID, whole: ItemID
      if way == .onlyWhole {
        whole = try copy(1, "synthetic first", whole: true)
        queued = try copy(2, "synthetic first")
        guard try copy(2, "synthetic first", whole: true, completing: queued) == whole else { throw Failure.notStored }
      } else {
        queued = try copy(1, "synthetic first")
        whole = try copy(2, "synthetic first", whole: true)
        guard try copy(3, "synthetic first") == queued,
              try copy(3, "synthetic first", whole: true, completing: queued, wasOlder: true) == whole else { throw Failure.notStored }
      }
      let next = try copy(4, "synthetic next")
      guard try store.writePlan(for: queued, mode: .normal, remember: false).itemID == whole else { throw Failure.notRedirected }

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
      board.clearContents()
      hub.update { $0.queue = [queued.rawValue, next.rawValue] }
      mode.turnOn()
      try? await Task.sleep(for: .milliseconds(300)) // the first clip has been read by now

      let delete: @Sendable () -> Void = {
        switch way {
        case .kept: break
        case .staged, .onlyWhole: _ = try? store.stageDelete([whole], asked: true)
        case .gone: try? store.delete(whole)
        case .undone: _ = try? store.undoStagedDelete(token: store.stageDelete([whole], asked: true))
        case .both: _ = try? store.stageDelete([whole, queued])
        }
      }
      if isFile { look.arm(delete) } else { delete() }
      let answer = await mode.pressed(claim: { true })
      guard !look.isArmed else { throw Failure.noLook }
      let items = board.pasteboardItems ?? [], read = items.lazy.compactMap { $0.data(forType: .init(mainType)) }.first
      let pasted: Pasted = items.contains { $0.types.contains(.html) } ? .whole
        : read == bytes("synthetic first") ? .itself : read == bytes("synthetic next") ? .next : .nothing
      let skips = way == .both || way == .onlyWhole
      let wanted: Pasted = skips ? .next : way == .kept || way == .undone ? .whole : .itself
      check(answer == .paste && pasted == wanted, "\(name): ⌘V pastes \(wanted.rawValue)", "answer \(answer), \(pasted.rawValue)")
      check(notes == (skips ? ["Skipped a deleted clip."] : []), "\(name): \(skips ? "one note" : "no note") about a skipped clip", "\(notes.count) notes")
      // Reading it above took the clip, as an app does.
      try? await Task.sleep(for: .milliseconds(100))
      check(hub.data.queue == (skips ? [] : [next.rawValue]), "\(name): what was pasted leaves the queue", "\(hub.data.queue.count) left")
      mode.turnOff()
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await verify() } catch { print("FAIL QueueLivingClipAppProbe", error as? Failure as Any); exit(1) }
    guard failed == 0 else { print("FAIL QueueLivingClipAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS QueueLivingClipAppProbe: \(checks) checks")
  }
}
