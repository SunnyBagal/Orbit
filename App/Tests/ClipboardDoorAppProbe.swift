import AppKit
import ClipCore
import ClipCoreTestSupport

/// The one way Orbit writes the clipboard: what a look answers, what happens when something else is
/// copied around the write, and what a look costs. Synthetic text, private pasteboards.
@main @MainActor
enum ClipboardDoorAppProbe {
  static let handled = "OrbitLastHandledPasteboardChangeCount"
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func put(_ text: String, _ board: NSPasteboard) { board.clearContents(); board.setString(text, forType: .string) }

  static func verify() async throws {
    let suite = "orbit-door-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("door"))
    defer { defaults.removePersistentDomain(forName: suite); board.releaseGlobally() }
    func saved(_ title: String) throws -> Bool { try store.page(.text, limit: 20).items.contains { $0.title == title } }
    func handledCount() -> Int { defaults.integer(forKey: handled) }

    put("synthetic no capture", board)
    check(ClipboardDoor.pass(board)?.changeCount == board.changeCount, "without a running capture a look answers at once")

    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    put("synthetic one", board)
    check(ClipboardDoor.pass(board) == nil, "a copy the poll hasn't seen: no pass yet")
    await capture.drain()
    guard let pass = ClipboardDoor.pass(board) else { return check(false, "saved: a pass") }
    check(try saved("synthetic one"), "a pass means it is saved")

    let own = ClipboardDoor.write(pass) { $0.setString("synthetic own", forType: .string) }
    check(own == board.changeCount && own == handledCount(), "a write answers its own change count, and that is marked as handled")
    check(ClipboardDoor.pass(board) != nil, "right after Orbit's own write nothing has to be saved")
    check(ClipboardDoor.write(pass) { _ in true } == nil && board.string(forType: .string) == "synthetic own", "an old pass writes nothing")

    // Another app copies between the look and the write.
    guard let late = ClipboardDoor.pass(board) else { return check(false, "a pass") }
    put("synthetic between", board)
    let before = handledCount()
    check(ClipboardDoor.write(late) { $0.setString("synthetic own", forType: .string) } == nil
      && board.string(forType: .string) == "synthetic between" && handledCount() == before,
      "copied between the look and the write: it stays, and isn't marked as handled")

    // Another app takes the clipboard during the write.
    capture.captureNow(); await capture.drain()
    guard let during = ClipboardDoor.pass(board) else { return check(false, "a pass") }
    let mark = handledCount()
    let result = ClipboardDoor.write(during) { board in
      board.setString("synthetic own", forType: .string)
      put("synthetic during", board)
      return true
    }
    check(result == nil && handledCount() == mark, "copied during the write: a foreign copy is never marked as handled")
    capture.captureNow(); await capture.drain()
    check(try saved("synthetic between") && saved("synthetic during"), "…and both foreign copies are saved")

    // A joined copy is new, so it is taken before the next write replaces it.
    let writer = Paster.textCopy(to: board)
    check(writer("synthetic joined") == .copied && ClipboardDoor.pass(board) == nil, "a joined copy is itself saved before the next write")
    await ClipboardDoor.settle()
    check(try saved("synthetic joined"), "settle waits for it")

    // What a paste pays when nothing is new.
    var times: [Double] = [], checks: [Double] = []
    for _ in 0..<2_000 {
      var start = DispatchTime.now().uptimeNanoseconds
      var answered = false
      ClipboardDoor.look(board) { answered = $0 != nil }
      times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000)
      guard answered else { return check(false, "a look with nothing new answers before it returns") }
      start = DispatchTime.now().uptimeNanoseconds
      _ = board.changeCount
      checks.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000)
    }
    times.sort(); checks.sort()
    print(String(format: "info look with nothing new: median %.1f µs, 95%% %.1f µs; one changeCount: median %.1f µs, 95%% %.1f µs",
                 times[1_000], times[1_900], checks[1_000], checks[1_900]))
    check(times[1_900] < 1_000, "a look with nothing new costs under 1 ms")

    capture.stop()
    put("synthetic stopped", board)
    check(ClipboardDoor.pass(board) != nil, "a stopped capture holds nothing up")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      try await verify()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("Clipboard door: \(good) ok, \(bad) BAD")
    if bad > 0 { exit(1) }
  }
}
