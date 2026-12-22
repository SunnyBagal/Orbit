import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// "Paste with ⌘V" with synthetic clips and a private pasteboard. No tap listens here: the probe
/// feeds synthetic key events to the tap's handler, and a stand-in app reads the pasteboard late.
@main @MainActor
struct PasteQueueAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0) // whole lines, so the runner finds its own between them
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Paste queue: \(checks) checks passed")
      } catch {
        FileHandle.standardError.write(Data("Paste queue check failed: \(error)\n".utf8))
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static var checks = 0
  static func require(_ ok: Bool, _ message: String) throws {
    checks += 1
    if !ok { throw Failure(description: message) }
  }

  static let hub = OrbitWorkspace.shared
  static let board = NSPasteboard.withUniqueName()
  static var store: ClipStore!
  static var mode: PasteQueueMode!
  static var notes: [String] = []
  static var trusted = true, own = false, explained = 0, taps = 0, change = 0
  /// What the stand-in app pasted, one entry for each ⌘V that reached it.
  static var pasted: [String] = []

  static func ingest(_ entries: [(String, Provider)]) throws -> String {
    change += 1
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, entries),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure(description: "No clip") }
    return id.rawValue
  }

  static func text(_ s: String) throws -> String { try ingest([(PasteboardTypes.plainText, .text(s))]) }

  static func newMode() {
    mode?.turnOff()
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.isTrusted = { trusted }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { own }
    environment.repeatDelay = { 0.3 }
    environment.startTap = { _ in taps += 1; return true }
    mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    mode.tell = { notes.append($0.title) }
    mode.explainAccess = { explained += 1 }
    hub.pasteMode = mode
  }

  static func fill(_ ids: [String]) {
    mode.turnOff()
    hub.update { $0.queue = ids }
    pasted = []
    notes = []
    board.clearContents()
    board.setString("before", forType: .string)
  }

  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  nonisolated static func key(_ code: Int64 = 9, _ flags: CGEventFlags = .maskCommand, repeated: Bool = false, pid: Int64 = 0) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    event.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
    return event
  }

  /// One key press as the tap's thread gets it. An app that gets it reads the pasteboard after `delay` ms.
  @discardableResult
  static func press(_ event: CGEvent = key(), delay: Int = 5) async -> Bool {
    guard let tap = mode.tap else { read(after: delay); return false }
    nonisolated(unsafe) let event = event
    let taken = await withCheckedContinuation { done in
      Thread.detachNewThread { done.resume(returning: tap.received(.keyDown, event)) }
    }
    if !taken { read(after: delay) }
    return taken
  }

  /// An app that got ⌘V but never reads the clipboard.
  static let never = Int.max

  static func read(after delay: Int) {
    guard delay != never else { return }
    Task { @MainActor in
      await pause(delay)
      pasted.append(board.string(forType: .string) ?? (board.types?.contains(.fileURL) == true ? "file" : "nothing"))
    }
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    defer { board.releaseGlobally() }
    let folder = try makeTemporaryStoreDirectory()
    store = try ClipStore(directory: folder)
    newMode()
    let a = try text("alpha"), b = try text("beta"), c = try text("gamma")

    // Off: filling the queue changes nothing, and no tap exists.
    fill([a, b])
    try require(!mode.isOn && !mode.hasTap && taps == 0 && mode.remaining == 0, "Filling the queue turned the mode on")
    await press()
    await pause(40)
    try require(pasted == ["before"] && hub.data.queue == [a, b], "⌘V took a clip while the mode is off")

    // In order, once per press; after the last, ⌘V is normal and pastes what the clipboard holds.
    fill([a, b, c])
    mode.turnOn()
    try require(mode.isOn && mode.hasTap && taps == 1 && mode.remaining == 3, "The mode didn't turn on")
    try require(board.string(forType: .string) == "before", "A clip was on the clipboard before its ⌘V")
    for left in [2, 1, 0] {
      try require(await !press(), "⌘V was taken away")
      await pause(320)
      try require(mode.remaining == left, "\(mode.remaining) left, expected \(left)")
    }
    try require(pasted == ["alpha", "beta", "gamma"] && !mode.isOn, "Wrong order: \(pasted)")
    await pause(400)
    try require(!mode.hasTap, "The tap outlived the mode")
    await press()
    await pause(40)
    try require(pasted.last == "gamma" && pasted.count == 4, "⌘V isn't normal after the last clip")

    // Fast presses into a slow app: never wrong, never doubled. A press that can't wait pastes nothing.
    for (delay, between) in [(5, 10), (80, 30), (200, 30), (300, 80), (700, 30)] {
      fill([a, b, c])
      mode.turnOn()
      await pause(80)
      async let one = press(delay: delay)
      await pause(between)
      async let two = press(delay: delay)
      let (first, second) = await (one, two)
      await pause(delay + 150)
      let expected = second ? ["alpha"] : ["alpha", "beta"]
      try require(!first && pasted == expected && hub.data.queue == (second ? [b, c] : [c]),
                  "App reads after \(delay) ms, presses \(between) ms apart: \(pasted)")
      try require(second == !notes.isEmpty, "A press taken away needs a note, others none")
      try require(delay > 300 || !second, "A press \(between) ms later was refused for a \(delay) ms app")
      print("reads after \(delay) ms, presses \(between) ms apart: \(pasted.count) pasted, second \(second ? "refused" : "waited")")
    }

    // Nothing read the clip: it wasn't pasted, so it keeps its place and is offered again.
    fill([a, b])
    mode.turnOn()
    await pause(80)
    await press(delay: never)
    await pause(1_600)
    try require(hub.data.queue == [a, b], "A clip nobody read left the queue")
    await press()
    await pause(60)
    try require(pasted == ["alpha"] && hub.data.queue == [b], "An unread clip wasn't offered again: \(pasted)")

    // A held key counts once, on the last clip too.
    fill([a])
    mode.turnOn()
    await pause(80)
    await press()
    for _ in 0..<8 {
      await pause(60)
      try require(await press(key(repeated: true)), "A repeat of a held ⌘V went through")
    }
    try require(pasted == ["alpha"] && !mode.isOn, "A held key pasted \(pasted.count) times")
    await pause(600)
    try require(!mode.hasTap, "The tap stayed after the key was let go")

    // Other keys, other shortcuts, Orbit's own ⌘V and other programs' ⌘V are left alone.
    fill([a, b])
    mode.turnOn()
    await pause(80)
    for flags: CGEventFlags in [[.maskCommand, .maskShift], [.maskCommand, .maskAlternate], [.maskCommand, .maskControl], []] {
      try require(await !press(key(9, flags), delay: 1), "Another shortcut was taken")
    }
    try require(await !press(key(8), delay: 1), "⌘C was taken")
    try require(await !press(key(pid: 4242), delay: 1), "Another program's ⌘V was taken")
    let posted = Paster.commandV()
    try require(posted.count == 2 && posted.allSatisfy { PasteQueueTap.key($0, pasteKey: $0.getIntegerValueField(.keyboardEventKeycode)) == nil },
                "Orbit's own ⌘V counts as the person's")
    posted[0].setIntegerValueField(.eventSourceUnixProcessID, value: 0)
    try require(PasteQueueTap.key(posted[0], pasteKey: posted[0].getIntegerValueField(.keyboardEventKeycode)) == nil, "The mark alone doesn't tell Orbit's ⌘V")
    own = true
    try require(await !press(delay: 1), "⌘V in Orbit's own window was taken")
    own = false
    await pause(60)
    try require(hub.data.queue == [a, b] && board.string(forType: .string) == "before", "One of those took a clip")
    try require(PasteQueueTap.key(key(9, [.maskCommand, .maskAlphaShift]), pasteKey: 9) == .press, "Caps Lock hides ⌘V")
    // Another layout: V is where the layout says.
    mode.tap?.use(47)
    try require(await !press(delay: 1), "The QWERTY key still counts")
    try require(hub.data.queue == [a, b], "The QWERTY key took a clip")
    await press(key(47))
    await pause(60)
    try require(hub.data.queue == [b], "The layout's own V key wasn't seen")

    // A new copy midway is saved first; ⌘V keeps following the queue.
    fill([a, b])
    var seen = 0, saving = true
    mode.captureNow = { seen += 1 }
    mode.isCapturing = { saving }
    mode.turnOn()
    await pause(80)
    board.clearContents()
    board.setString("new copy", forType: .string)
    Task { @MainActor in await pause(120); saving = false }
    let began = ProcessInfo.processInfo.systemUptime
    try require(await !press(), "⌘V was refused after a new copy")
    try require(seen == 1 && ProcessInfo.processInfo.systemUptime - began > 0.1, "The new copy was replaced before it was saved")
    await pause(60)
    try require(pasted == ["alpha"], "⌘V pasted the new copy")
    mode.captureNow = nil
    mode.isCapturing = nil

    // Deleted clips: known ahead, only just deleted, and still in Undo.
    let d = try text("delta"), e = try text("epsilon"), f = try text("zeta")
    fill([d, a])
    try store.delete(ItemID(d))
    mode.turnOn()
    await pause(80)
    try require(hub.data.queue == [a] && notes == ["Skipped a deleted clip."], "A deleted clip wasn't skipped with a note: \(notes)")
    await press()
    await pause(60)
    try require(pasted == ["alpha"], "The clip after a deleted one wasn't pasted")
    fill([e, b])
    mode.turnOn()
    await pause(80)
    try store.delete(ItemID(e))
    await press()
    await pause(60)
    try require(pasted == ["beta"] && notes.first == "Skipped a deleted clip.", "Deleted just before: \(pasted) \(notes)")
    fill([f])
    mode.turnOn()
    await pause(80)
    _ = try store.stageDelete([ItemID(f)])
    try require(await press() && !mode.isOn, "The press for a deleted last clip pasted the old clipboard")
    await pause(60)
    try require(pasted.isEmpty && notes == ["Skipped a deleted clip."], "Deleted last clip: \(pasted) \(notes)")

    // A clip whose file is gone is skipped; one with its file is pasted.
    let file = folder.appendingPathComponent("synthetic.txt"), gone = folder.appendingPathComponent("gone.txt")
    try Data("x".utf8).write(to: file)
    try Data("x".utf8).write(to: gone)
    let present = try ingest([(PasteboardTypes.fileURL, .bytes(file.dataRepresentation))])
    let missing = try ingest([(PasteboardTypes.fileURL, .bytes(gone.dataRepresentation))])
    try FileManager.default.removeItem(at: gone)
    fill([missing, present, a])
    mode.turnOn()
    await pause(300)
    try require(hub.data.queue == [present, a] && notes.count == 1, "A clip without its file wasn't skipped: \(notes)")
    await press()
    await pause(20)
    await press()
    await pause(300)
    try require(pasted == ["file", "alpha"], "A file, then text: \(pasted)")

    // A very large clip is promised, not written, so the press doesn't wait for it.
    let large = try text(String(repeating: "synthetic ", count: 2_000_000))
    fill([large, a])
    mode.turnOn()
    await pause(700)
    let start = ProcessInfo.processInfo.systemUptime
    try require(await !press(delay: never), "A large clip was refused")
    let took = ProcessInfo.processInfo.systemUptime - start
    print("20 MB clip: ⌘V held for \(Int(took * 1000)) ms")
    try require(took < 0.2, "A large clip held ⌘V for \(took) s")

    // Orbit's history stays right: preparing ahead isn't a write, and managers are asked to look away.
    try require(board.types?.contains(.init(PasteboardTypes.transient)) == true && board.types?.contains(.init(PasteboardTypes.orbitItemID)) == true,
                "The queue's write isn't marked")

    // No access: explained, never on. An empty queue has nothing to turn on.
    fill([a])
    trusted = false
    mode.turnOn()
    try require(!mode.isOn && !mode.hasTap && explained == 1, "Without access the switch must explain itself")
    trusted = true
    fill([])
    mode.turnOn()
    try require(!mode.isOn, "An empty queue turned on")

    // Stop, clear, and a restart.
    fill([a, b])
    mode.turnOn()
    mode.toggle()
    try require(!mode.isOn && !mode.hasTap && hub.data.queue == [a, b], "Stop left the tap or changed the queue")
    mode.turnOn()
    hub.editQueue { $0 = [] }
    try require(!mode.isOn && !mode.hasTap, "Clearing the queue left the mode on")
    hub.undoQueueEdit()
    try require(hub.data.queue == [a, b] && !mode.isOn, "Undo turned the mode on")
    mode.turnOn()
    let saved = try JSONEncoder().encode(hub.data)
    try require(try JSONDecoder().decode(WorkspaceRecord.self, from: saved).queue == [a, b]
                && !String(decoding: saved, as: UTF8.self).lowercased().contains("pastemode"), "The mode is saved with the queue")
    newMode()
    try require(!mode.isOn && !mode.hasTap && hub.data.queue == [a, b], "The mode is on after a restart")
  }
}
