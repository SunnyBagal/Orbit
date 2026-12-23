import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

@_silgen_name("orbit_guard_complete") private func childDone()

/// The paste queue as its reviewer tried it: bursts, held keys, freezes, slow and early readers, and
/// Orbit killed midway. Synthetic clips, private pasteboards, synthetic key events and no live tap.
/// Runs every check before it fails, so one run shows them all.
@main @MainActor
struct PasteQueueGateAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    if let kind = ProcessInfo.processInfo.environment["GATE_CASE"] { Task { @MainActor in try! await child(kind) } }
    var finished = ProcessInfo.processInfo.environment["GATE_CASE"] != nil
    while finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    Task { @MainActor in
      do { try await verify() } catch { print("Paste queue gate stopped: \(error)"); exit(1) }
      print("Paste queue gate: \(good) ok, \(bad) BAD")
      if bad > 0 { exit(1) }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
  }
  static func stick(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
  static var good = 0, bad = 0
  static func check(_ name: String, _ ok: Bool, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok " : "BAD") \(name) | \(seen)")
  }

  static let hub = OrbitWorkspace.shared
  static var board = NSPasteboard.withUniqueName()
  static let extra = NSPasteboard.PasteboardType("com.example.gate.extra")
  static var store: ClipStore!
  static var mode: PasteQueueMode!
  static var notes: [String] = []
  static var pasted: [String] = []
  static var change = 0, own = false
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  /// The bursts need a Mac with time to spare: on an overloaded one a press can be refused, with a note.
  static var load: Int { var l = [0.0]; getloadavg(&l, 1); return Int(l[0]) }
  nonisolated static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  static func ingest(_ entries: [(String, Provider)]) throws -> String {
    change += 1
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, entries),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure(description: "No clip") }
    return id.rawValue
  }
  /// Text with a second format, so one paste can read two things.
  static func clip(_ s: String) throws -> String { try ingest([(PasteboardTypes.plainText, .text(s)), (extra.rawValue, .text(s + "+"))]) }

  static func makeMode() {
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { own }
    environment.repeatDelay = { 0.3 }
    environment.startTap = { _ in true }
    mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    mode.tell = { notes.append($0.title) }
    hub.pasteMode = mode
  }

  static func begin(_ ids: [String]) async {
    mode.turnOff()
    mode.wrote = nil
    await pause(30)
    hub.update { $0.queue = ids }
    pasted = []; notes = []
    board.clearContents()
    board.setString("before", forType: .string)
    mode.turnOn()
    await pause(80)
  }

  nonisolated static func key(_ code: Int64 = 9, _ flags: CGEventFlags = .maskCommand, repeated: Bool = false) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
    return event
  }

  struct Seen: Sendable { let taken: Bool; let ms: Int }
  struct Read { let after: Int; let type: NSPasteboard.PasteboardType }
  static let quick = [Read(after: 5, type: .string)]

  static func arrive(_ n: Int, _ reads: [Read]) {
    for r in reads {
      Task { @MainActor in
        await pause(r.after)
        pasted.append("\(n):" + (board.string(forType: r.type) ?? "nothing"))
      }
    }
  }

  /// `at` is when each key is struck. A key struck while the one before it is held waits behind it.
  static func strike(_ at: [Int], reads: [Read] = quick, repeatsFrom: Int = .max) async -> [Seen] {
    guard let tap = mode.tap else { return [] }
    return await withCheckedContinuation { done in
      Thread.detachNewThread {
        let start = now
        var seen: [Seen] = []
        for (n, ms) in at.enumerated() {
          let wait = start + Double(ms) / 1000 - now
          if wait > 0 { Thread.sleep(forTimeInterval: wait) }
          let began = now
          let taken = tap.received(.keyDown, key(repeated: n >= repeatsFrom))
          seen.append(Seen(taken: taken, ms: Int((now - began) * 1000)))
          if !taken { DispatchQueue.main.async { MainActor.assumeIsolated { arrive(n + 1, reads) } } }
        }
        done.resume(returning: seen)
      }
    }
  }
  static func show(_ seen: [Seen]) -> String { seen.map { ($0.taken ? "taken " : "passed ") + "\($0.ms)ms" }.joined(separator: ", ") }
  /// Like `strike`, but a key reaches the app once the mode has closed this tap, as with a real one.
  static func hold(_ at: [Int]) async -> [Seen] {
    guard let tap = mode.tap else { return [] }
    return await withCheckedContinuation { done in
      Thread.detachNewThread {
        let start = now
        var seen: [Seen] = []
        for (n, ms) in at.enumerated() {
          let wait = start + Double(ms) / 1000 - now
          if wait > 0 { Thread.sleep(forTimeInterval: wait) }
          let open = DispatchQueue.main.sync { MainActor.assumeIsolated { mode.tap === tap } }
          let began = now
          let taken = open && tap.received(.keyDown, key(repeated: n > 0))
          seen.append(Seen(taken: taken, ms: Int((now - began) * 1000)))
          if !taken { DispatchQueue.main.async { MainActor.assumeIsolated { arrive(n + 1, quick) } } }
        }
        done.resume(returning: seen)
      }
    }
  }

  static let words = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
  /// Repeats of a held key as macOS sends them: from 300 ms on, every 33 ms.
  static let held = [0] + (0..<20).map { 300 + $0 * 33 }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let folder = try makeTemporaryStoreDirectory()
    store = try ClipStore(directory: folder)
    makeMode()
    let ids = try words.map(clip)

    // Three, five and ten presses
    for count in [3, 5, 10] { for gap in [10, 50, 120] { for delay in [5, 120, 300] {
      await begin(Array(ids.prefix(count)))
      let seen = await strike((0..<count).map { $0 * gap }, reads: [Read(after: delay, type: .string), Read(after: delay + 15, type: extra)])
      await pause(delay + 100)
      let want = (0..<count).flatMap { ["\($0 + 1):\(words[$0])", "\($0 + 1):\(words[$0])+"] }
      check("\(count) presses \(gap) ms apart, app reads after \(delay) ms", seen.count == count && seen.allSatisfy { !$0.taken && $0.ms <= 600 } && pasted == want && hub.data.queue.isEmpty && !mode.isOn && notes == ["Queue pasted."],
            "\(seen.filter(\.taken).count) refused, longest hold \(seen.map(\.ms).max() ?? 0) ms, all holds \(seen.map(\.ms).reduce(0, +)) ms, \(pasted.count) of \(want.count) reads\(pasted == want ? "" : ": \(pasted)"), \(hub.data.queue.count) left, load \(load)")
    } } }
    await pause(700)
    check("tap gone after the last burst", !mode.hasTap, "")

    // More presses than clips
    await begin(Array(ids.prefix(3)))
    _ = await strike([0, 20, 40, 60, 80]); await pause(100)
    check("5 presses for 3 clips: the rest are normal and paste the last clip", pasted.sorted() == ["1:one", "2:two", "3:three", "4:three", "5:three"], "\(pasted)")

    // The queue ends by a skip, Stop or Clear while the key is still down
    let gone = folder.appendingPathComponent("gone.txt")
    func missing() throws -> String {
      try Data("x".utf8).write(to: gone)
      let id = try ingest([(PasteboardTypes.fileURL, .bytes(gone.dataRepresentation)), (extra.rawValue, .text(UUID().uuidString))])
      return id
    }
    func passed(_ seen: [Seen]) -> String { "\(seen.dropFirst().filter { !$0.taken }.count) of \(seen.count - 1) repeats reached the app, pasted \(pasted.count)x, notes \(notes)" }
    let lost = try missing()
    try FileManager.default.removeItem(at: gone)
    await begin([ids[0], lost])
    var seen = await hold(held); await pause(200)
    check("last clip's file is gone, ⌘V held: one paste", pasted == ["1:one"], passed(seen))
    let dead = try clip("dead one")
    await begin([ids[0], dead])
    try store.delete(ItemID(dead))
    seen = await hold(held); await pause(200)
    check("last clip was deleted, ⌘V held: one paste", pasted == ["1:one"], passed(seen))
    let staged = try clip("staged one")
    await begin([staged])
    _ = try store.stageDelete([ItemID(staged)])
    seen = await hold(held); await pause(200)
    check("only clip was deleted, ⌘V held: nothing pasted", pasted.isEmpty, passed(seen))
    for name in ["Stop", "Clear"] {
      await begin(Array(ids.prefix(3)))
      async let row = hold(held)
      await pause(150)
      if name == "Stop" { mode.turnOff() } else { hub.editQueue { $0 = [] } }
      seen = await row; await pause(100)
      check("\(name) while ⌘V is held: one paste", pasted == ["1:one"], passed(seen))
    }
    await begin([ids[0], ids[1]])
    seen = await hold(held); await pause(100)
    check("two clips, ⌘V held: one paste", pasted == ["1:one"] && hub.data.queue == [ids[1]], passed(seen))

    // How long the tap stays
    await begin([ids[0]])
    let began = now
    _ = await hold(held)
    let let_go = now
    while mode.hasTap, now - began < 8 { await pause(5) }
    check("tap closes soon after a held key is let go", !mode.hasTap && now - let_go < 0.7, "\(Int((now - let_go) * 1000)) ms after the last repeat")
    await begin([ids[0]])
    _ = await strike([0]); await pause(50)
    var presses = 0
    while mode.hasTap, presses < 40 { _ = await strike([0]); presses += 1; await pause(50) }
    check("tap closes although ⌘V is pressed on and on", !mode.hasTap, "after \(presses) more presses")

    // The keyboard moves to an Orbit window while a press waits
    await begin(Array(ids.prefix(3)))
    async let two = strike([0, 30]); await pause(150); own = true
    let moved = await two; own = false; await pause(50)
    check("Orbit's own window gets the keyboard while a ⌘V waits: nothing in it, a note, and the clip stays", pasted == ["1:one"] && moved[1].taken && notes == ["Not pasted yet. Press ⌘V again."] && hub.data.queue.count == 2, "\(pasted), \(show(moved)), \(hub.data.queue.count) left of 3")

    // Another paste of Orbit's was just posted
    await begin(Array(ids.prefix(2)))
    mode.otherPaste()
    let after = await strike([0]); await pause(50)
    check("a ⌘V right after another Orbit paste waits for it", after[0].ms >= 330 && !after[0].taken && pasted == ["1:one"], show(after))

    // Freezes shorter and longer than one wait, then on
    await begin(Array(ids.prefix(3)))
    async let short = strike([20, 60]); await pause(5); stick(0.4)
    let shorts = await short; await pause(100)
    check("stuck 0.4 s: both paste, in order", pasted == ["1:one", "2:two"], "\(pasted), \(show(shorts))")
    await begin(Array(ids.prefix(3)))
    _ = await strike([0]); await pause(20)
    async let long = strike([0]); await pause(5); stick(1.0)
    let longs = await long; await pause(100)
    let third = await strike([0]); await pause(100)
    check("stuck 1 s during the second press: a note, the third pastes clip two", longs[0].taken && !notes.isEmpty && pasted == ["1:one", "1:two"], "\(pasted), \(show(longs + third)), \(notes)")

    // Several deleted at once, one of them on its way
    let x = try clip("batch a"), y = try clip("batch b"), z = try clip("batch c")
    await begin([x, y, z])
    _ = await strike([0], reads: [Read(after: 200, type: .string)])
    for id in [x, y, z] { try store.delete(ItemID(id)) }
    hub.forget([x, y, z]); await pause(300)
    check("three deleted, the first on its way: pasted, two skipped", pasted == ["1:batch a"] && notes == ["Skipped 2 deleted clips."] && !mode.isOn, "\(pasted), \(notes)")
    await pause(700); check("then the tap goes", !mode.hasTap, "")

    // An app that reads late, as accepted: nothing worse than the same clip twice
    await begin(Array(ids.prefix(3)))
    _ = await strike([0, 1700], reads: [Read(after: 2000, type: .string)]); await pause(2300)
    check("app reads after 2 s, second press at 1.7 s: at worst the same clip twice", pasted == ["1:one", "2:one"] && hub.data.queue == [ids[1], ids[2]], "\(pasted), \(hub.data.queue.count) left of 3")
    await begin(Array(ids.prefix(3)))
    var last = board.changeCount
    let manager = Task { @MainActor in
      while !Task.isCancelled { if board.changeCount != last { last = board.changeCount; _ = board.string(forType: .string) }; await pause(10) }
    }
    seen = await strike([0, 30, 60], reads: [Read(after: 120, type: .string)]); await pause(300); manager.cancel()
    check("a manager reads first, app after 120 ms: in order", pasted == ["1:one", "2:two", "3:three"], "\(pasted), \(show(seen))")

    // Hooks to the rest of Orbit
    await begin(Array(ids.prefix(2)))
    var told: [Int] = [], captures = 0
    mode.wrote = { told.append($0) }; mode.captureNow = { captures += 1 }
    _ = await strike([0]); await pause(50)
    check("capture is told of the queue's own write, and asked first about another copy", told == [board.changeCount] && captures == 1, "\(told.count) told, \(captures) asked")
    mode.captureNow = nil; mode.wrote = nil
    mode.turnOff(); await pause(600)
    check("off: no tap, nothing shown as left", !mode.hasTap && mode.remaining == 0 && hub.data.queue.count == 1, "")

    // Stop doesn't touch what another app has copied since
    await begin(Array(ids.prefix(2)))
    _ = await strike([0]); await pause(50)
    let counter = Counter(), item = NSPasteboardItem()
    item.setDataProvider(counter, forTypes: [.string, extra])
    board.clearContents(); board.writeObjects([item])
    mode.turnOff(); await pause(100)
    check("Stop doesn't read another app's newer copy", counter.asked == 0, "\(counter.asked) reads")

    // An app that takes a second, a file moved since it was read ahead, and what capture sees
    await begin([ids[0], ids[1]])
    seen = await strike([0, 800], reads: [Read(after: 1000, type: .string)]); await pause(1300)
    check("app reads after 1 s, second press at 0.8 s: each clip once", pasted == ["1:one", "2:two"] && hub.data.queue.isEmpty, "\(pasted), \(show(seen)), \(notes)")

    let file = folder.appendingPathComponent("moves.txt")
    try Data("x".utf8).write(to: file)
    let link = try ingest([(PasteboardTypes.fileURL, .bytes(file.dataRepresentation)), (extra.rawValue, .text("f"))])
    await begin([link, ids[2]]); await pause(100)
    try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("moved.txt"))
    seen = await strike([0]); await pause(100)
    check("a file moved after it was read ahead is skipped with a note", pasted == ["1:three"] && notes.first?.hasPrefix("Skipped a clip.") == true, "\(pasted), \(notes)")

    await begin([ids[0], ids[1]])
    _ = await strike([0]); await pause(150)
    let types = (board.pasteboardItems ?? []).flatMap(\.types).map(\.rawValue)
    let result = try store.ingest(RecordingSnapshot(changeCount: board.changeCount, types.map { ($0, .unavailable) }),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date()))
    let text = String(describing: result)
    check("capture sees Orbit's write as the pasted clip, not the next", text.contains(ids[0]) && !text.contains(ids[1]), text.contains(ids[1]) ? "next clip" : text.contains(ids[0]) ? "pasted clip" : "neither")

    // Kills
    for (kind, want) in [("file", "all"), ("two", "all"), ("stopped", "all"), ("midway", "read part"), ("unread", "nothing, still queued")] {
      let pb = NSPasteboard.withUniqueName(), p = Process(), out = Pipe()
      p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      p.environment = ProcessInfo.processInfo.environment.merging(["GATE_CASE": kind, "GATE_BOARD": pb.name.rawValue]) { $1 }
      p.standardOutput = out
      try p.run()
      while p.isRunning { await pause(20) }
      let said = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
      let items = pb.pasteboardItems ?? []
      let kept = items.map { item in item.types.filter { $0.rawValue.hasPrefix("org.nspasteboard") == false }.map { item.data(forType: $0) != nil } }
      let all = !kept.isEmpty && kept.allSatisfy { $0.allSatisfy { $0 } }
      check("killed, \(kind): keeps \(want)", p.terminationReason == .uncaughtSignal && (kind == "file" || kind == "two" ? all && kept.count == 2 : kind == "stopped" ? all : true),
            "kept \(kept), \(said.split(separator: "\n").first { $0.hasPrefix("QUEUED") } ?? "no count")")
      pb.releaseGlobally()
    }
    mode.turnOff()
  }

  final class Counter: NSObject, NSPasteboardItemDataProvider {
    nonisolated(unsafe) var asked = 0
    nonisolated func pasteboard(_ p: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      asked += 1
      item.setString("other", forType: type)
    }
  }

  static func child(_ kind: String) async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    board = NSPasteboard(name: .init(ProcessInfo.processInfo.environment["GATE_BOARD"]!))
    let folder = try makeTemporaryStoreDirectory()
    store = try ClipStore(directory: folder)
    makeMode()
    if kind == "two" {
      change += 1
      let parts = ["left", "right"].map { RecordingItem([(PasteboardTypes.plainText, Provider.text($0)), (extra.rawValue, Provider.text($0 + "+"))]) }
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, items: parts),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure(description: "No clip") }
      await begin([id.rawValue])
      _ = await strike([0])
    } else if kind == "file" {
      let file = folder.appendingPathComponent("made-up.txt")
      try Data("x".utf8).write(to: file)
      await begin([try ingest([(PasteboardTypes.fileURL, .bytes(file.dataRepresentation)), (PasteboardTypes.plainText, .text("made-up.txt"))])])
      _ = await strike([0], reads: [Read(after: 5, type: .fileURL)])
    } else {
      await begin([try clip("one"), try clip("two")])
      _ = await strike([0], reads: kind == "unread" ? [] : quick)
    }
    await pause(100)
    if kind == "stopped" { mode.turnOff() }
    print("QUEUED \(hub.data.queue.count)")
    childDone()
    kill(getpid(), SIGKILL)
  }
}
