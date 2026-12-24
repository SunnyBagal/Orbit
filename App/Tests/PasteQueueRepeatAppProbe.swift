import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// ⌘V stays down after the last clip or Stop, at every speed keys can repeat: no repeat reaches the app, the listener
/// goes soon after the key is let go, and a new ⌘V always arrives. Synthetic clips, a private pasteboard, synthetic key
/// events and no live tap.
@main @MainActor
struct PasteQueueRepeatAppProbe {
  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    var finished = false
    Task { @MainActor in
      do { try await verify() } catch { print("Paste queue repeats stopped: \(error)"); exit(1) }
      print("Paste queue repeats: \(good) ok, \(bad) BAD")
      if bad > 0 { exit(1) }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
  }
  static var good = 0, bad = 0
  static func check(_ name: String, _ ok: Bool, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok " : "BAD") \(name) | \(seen)")
  }

  static let hub = OrbitWorkspace.shared, board = NSPasteboard.withUniqueName()
  static var mode: PasteQueueMode!
  static var pasted = 0
  /// What the system says about held keys.
  static var said = (delay: 0.0, interval: 0.0)
  nonisolated static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  static func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

  nonisolated static func key(repeated: Bool) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
    event.flags = .maskCommand
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
    return event
  }

  /// The first is a press, the rest are its repeats, each at its time. Says which reached the app: all do once the mode has
  /// closed the listener, as with a real one.
  static func hold(_ at: [TimeInterval]) async -> [Bool] {
    let tap = mode.tap
    return await withCheckedContinuation { done in
      Thread.detachNewThread {
        let start = now
        var arrived: [Bool] = []
        for (n, seconds) in at.enumerated() {
          let wait = start + seconds - now
          if wait > 0 { Thread.sleep(forTimeInterval: wait) }
          let open = DispatchQueue.main.sync { MainActor.assumeIsolated { tap != nil && mode.tap === tap } }
          let taken = open && tap!.received(.keyDown, key(repeated: n > 0))
          arrived.append(!taken)
          if !taken { DispatchQueue.main.async { MainActor.assumeIsolated { pasted += 1; _ = board.string(forType: .string) } } }
        }
        done.resume(returning: arrived)
      }
    }
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let store = try ClipStore(directory: try makeTemporaryStoreDirectory())
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.repeatDelay = { said.delay }
    environment.repeatInterval = { said.interval }
    environment.startTap = { _ in true }
    mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    hub.pasteMode = mode
    let ids = try ["one", "two"].enumerated().map { n, text in
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw CocoaError(.coderInvalidValue) }
      return id.rawValue
    }

    // What the system says, and what the keys then do: usually the same.
    let nan = TimeInterval.nan, inf = TimeInterval.infinity
    typealias Pace = (delay: TimeInterval, interval: TimeInterval)
    let cases: [(String, Pace, Pace)] = [
      ("ordinary", (0.5, 0.083), (0.5, 0.083)), ("repeats every 0.5 s", (0.225, 0.5), (0.225, 0.5)), ("repeats every 1.8 s", (0.5, 1.8), (0.5, 1.8)),
      ("a long delay", (1.8, 0.083), (1.8, 0.083)), ("both slow", (1.8, 1.8), (1.8, 1.8)),
      ("says zero", (0, 0), (0.5, 0.083)), ("says less than zero", (-1, -1), (0.5, 0.083)), ("says no number", (nan, nan), (0.5, 0.083)),
      ("only the delay is no number", (nan, 0.083), (0.5, 0.083)), ("only the pause is zero", (0.3, 0), (0.3, 0.5)),
      ("says without end", (inf, inf), (0.5, 1.8)), ("says hours", (9_000, 9_000), (0.5, 1.8)),
    ]
    for (name, says, does) in cases {
      for stops in [false, true] {
        let what = "\(name), \(stops ? "Stop" : "the last clip")"
        func begin() async {
          mode.turnOff()
          let end = now + 5
          while mode.hasTap, now < end { await pause(0.02) }
          said = says
          hub.update { $0.queue = stops ? ids : [ids[0]] }
          board.clearContents()
          pasted = 0
          mode.turnOn()
          await pause(0.08)
        }
        await begin()
        let times = [0] + (0..<4).map { does.delay + Double($0) * does.interval }
        async let keys = hold(times)
        if stops { await pause(0.12); mode.turnOff() }
        let arrived = await keys, letGo = now
        await pause(0.03)
        check("\(what): one paste, no repeat arrives", arrived == [true, false, false, false, false] && pasted == 1 && !mode.isOn, "\(arrived.dropFirst().filter { $0 }.count) of 4 repeats arrived")
        while mode.hasTap, now - letGo < 6 { await pause(0.01) }
        let took = now - letGo, usable = [says.delay, says.interval].allSatisfy { $0 > 0 && $0 < 2 }
        check("\(what): the listener goes soon after", !mode.hasTap && took < (usable ? max(says.delay, says.interval) : 2) + 0.4, "\(Int(took * 1000)) ms")

        // A new press, while the listener still stays, and its own repeats.
        await begin()
        async let first = hold([0])
        if stops { await pause(0.12); mode.turnOff() }
        _ = await first
        await pause(0.05)
        let stayed = mode.hasTap, second = await hold([0, 0.03, 0.06])
        check("\(what): a new press and its repeats arrive", stayed && second == [true, true, true], "listener there \(stayed), \(second)")
      }
    }
    mode.turnOff()
    board.releaseGlobally()
  }
}
