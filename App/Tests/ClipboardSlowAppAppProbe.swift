import AppKit
import ClipCore
import ClipCoreTestSupport
@_silgen_name("orbit_guard_complete") private func childDone()

/// An app names formats and takes seconds to give them, or hangs. Soltro lists each copy on its main thread, which must
/// not wait for that app: not at a look, not when a drop is listed, and not at the next copy, which is saved once the
/// app has answered. The slow app is a process of its own. Synthetic content, private pasteboards, own store and defaults.
@main @MainActor
enum ClipboardSlowAppAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  // MARK: The slow app

  final class Slow: NSObject, NSPasteboardItemDataProvider {
    let seconds: Double
    init(_ seconds: Double) { self.seconds = seconds }
    func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      print("ASKED")
      Thread.sleep(forTimeInterval: seconds)
      item.setData(Data("synthetic slow".utf8), forType: type)
    }
  }
  /// Copies once, and ends when its input does.
  static func child(_ line: String) {
    let words = line.split(separator: " ").map(String.init), slow = Slow(Double(words[1])!), item = NSPasteboardItem()
    item.setDataProvider(slow, forTypes: [.string, .html])
    let board = NSPasteboard(name: .init(words[0]))
    board.clearContents(); board.writeObjects([item])
    print("COPIED")
    Thread.detachNewThread { _ = readLine(); childDone(); _exit(0) }
    withExtendedLifetime(slow) { while true { CFRunLoopRun() } }
  }

  @MainActor final class OtherApp {
    private let process = Process(), into = Pipe(), out = Pipe()
    private var text = ""
    init(_ board: NSPasteboard, answersAfter seconds: Double) throws {
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.environment = ProcessInfo.processInfo.environment.merging(["SLOW_APP_CHILD": "\(board.name.rawValue) \(seconds)"]) { $1 }
      (process.standardInput, process.standardOutput) = (into, out)
      try process.run()
    }
    /// Until it has written `word`.
    func says(_ word: String) async throws {
      let handle = out.fileHandleForReading
      while !text.contains(word) {
        let data = await Task.detached { handle.availableData }.value
        if data.isEmpty { throw Failure(what: "the other app ended before \(word)") }
        text += String(decoding: data, as: UTF8.self)
      }
    }
    func end() async { try? into.fileHandleForWriting.close(); while process.isRunning { await pause(10) } }
  }

  // MARK: Checks

  /// The longest that `step` kept the main thread, in ms.
  static func longest(_ times: Int, _ step: () -> Void) -> Double {
    var longest = 0.0
    for _ in 0..<times {
      let start = ContinuousClock.now
      step()
      longest = max(longest, (ContinuousClock.now - start) / .milliseconds(1))
    }
    return longest
  }

  static func run(_ name: String, answersAfter seconds: Double) async throws {
    let suite = "orbit-clipboard-slow-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("clipboard-slow"))
    let capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
    capture.start()
    let app = try OtherApp(board, answersAfter: seconds)
    try await app.says("COPIED")
    let start = ContinuousClock.now
    var times = ["first look": longest(1) { capture.captureNow() }]
    try await app.says("ASKED") // the background waits for it from here on
    let asked = ContinuousClock.now
    times["looks"] = longest(20) { capture.captureNow(); _ = capture.look(); capture.glance() }
    times["a drop is listed"] = longest(20) { _ = LivePasteboardSnapshot(board).allTypes; _ = DropCardView.advertisedTypes(from: board) }
    board.clearContents(); board.setString("synthetic next", forType: .string)
    times["next copy"] = longest(1) { capture.captureNow() }
    let isOpen = ContinuousClock.now - asked < .seconds(seconds), slowest = times.values.max()!
    // A wait for the app would last until it answers. The Mac may be busy, so not a tight limit.
    check(isOpen && slowest < min(seconds, 2) * 500, "\(name): the main thread doesn’t wait for it",
          times.sorted { $0.key < $1.key }.map { "\($0) \(String(format: "%.1f", $1)) ms" }.joined(separator: ", "))
    func isSaved() throws -> Bool { try store.page(.text, limit: 5).items.contains { $0.title == "synthetic next" } }
    if seconds > 60 { await app.end() } // it is shut by the user
    for _ in 0..<1_000 { if try isSaved() { break }; await pause(10) }
    check(try isSaved(), "\(name): the next copy is saved", "after \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
    await app.end(); await capture.drain()
    capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    if let line = ProcessInfo.processInfo.environment["SLOW_APP_CHILD"] { return child(line) }
    do {
      try await run("an app that needs 2 s", answersAfter: 2)
      try await run("an app that hangs", answersAfter: 600)
    } catch { print("STOPPED \(error)"); exit(2) }
    guard bad == 0 else { print("FAIL ClipboardSlowAppAppProbe: \(bad) of \(good + bad) checks"); exit(1) }
    print("PASS ClipboardSlowAppAppProbe: \(good) checks")
  }
}
