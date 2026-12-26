import AppKit
import ClipCore
import ClipCoreTestSupport

/// ⌘Z on the Library's Pins & Queue takes back the last change to the queue, as its Undo button does.
/// A deleted clip that waits for Undo goes first: that offer ends after a few seconds, the queue's stays.
/// Synthetic clips, own store and defaults, offscreen.
@main @MainActor
enum LibraryQueueUndoAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static let library = LibraryWindow(), hub = OrbitWorkspace.shared

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<500 { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
    throw Failure(what: what)
  }
  static func undo(_ flags: NSEvent.ModifierFlags = .command) {
    let window = library.activeWindow!
    _ = window.contentView!.performKeyEquivalent(with: NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
      context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)!)
  }

  static func run() async throws {
    let suite = "orbit-queue-undo-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite); hub.update { $0.queue = [] } }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("queue-undo")), settings = AppSettings(defaults: defaults)
    var ids: [String] = []
    for i in 1...4 {
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("synthetic \(i)"))]),
                                                    context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i)))) else { throw Failure(what: "seed") }
      ids.append(id.rawValue)
    }
    let extra = ids.removeLast(), turned = Array(ids.reversed())
    hub.update { $0.queue = ids }
    library.show(store: store, settings: settings, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let model = library.activeModel else { throw Failure(what: "no Library") }
    try await wait("the clips") { model.items.count == 4 && !model.isLoadingPage }
    func queuePage() async throws {
      model.selectSection(.tool(.queue))
      try await wait("the queue") { model.items.count == 3 && !model.isLoadingPage }
    }

    try await queuePage()
    undo()
    check(hub.data.queue == ids, "control: with nothing to take back, ⌘Z leaves the queue")
    hub.editQueue { $0.reverse() }
    check(hub.data.queue == turned && hub.canUndoQueue, "control: the queue is turned round")
    undo([.command, .shift])
    check(hub.data.queue == turned, "control: ⇧⌘Z leaves it")
    undo()
    check(hub.data.queue == ids && !hub.canUndoQueue, "⌘Z takes the change back")

    // A clip is deleted, and then the queue is changed: the clip comes back first, and the queue next.
    hub.editQueue { $0.reverse() }
    model.selectSection(.library)
    try await wait("Clipboard") { model.items.count == 4 && !model.isLoadingPage }
    undo()
    check(hub.data.queue == turned && hub.canUndoQueue, "control: in Clipboard, ⌘Z leaves the queue, which isn't seen there")
    guard let clip = model.items.first(where: { $0.id.rawValue == extra }) else { throw Failure(what: "no clip") }
    model.delete(clip)
    try await queuePage()
    check(model.canUndoDelete, "control: the delete waits for Undo")
    undo()
    check(!model.canUndoDelete && hub.data.queue == turned, "the first ⌘Z brings the clip back and leaves the queue")
    check(try store.missingClips([extra]).isEmpty, "…and the store has the clip")
    undo()
    check(hub.data.queue == ids && !hub.canUndoQueue, "the second ⌘Z takes the queue's change back")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await run() } catch { check(false, "stopped", "\(error)") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
