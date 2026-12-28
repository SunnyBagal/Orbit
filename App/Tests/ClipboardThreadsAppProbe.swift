import AppKit
import ClipCore
import ClipCoreTestSupport

/// Another app copies quickly while Soltro looks at the clipboard, asks an app for more, and writes. Soltro reads
/// copies in the background, and an `NSPasteboard` must not be used by two threads at once: that ends the app.
/// The other app writes through a reference of its own, so only Soltro's code uses Soltro's object.
/// Synthetic content, private pasteboards, own stores and defaults.
@main @MainActor
enum ClipboardThreadsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  /// What the other app copies: a picture in every second copy, or a text that gets more formats once it is saved.
  enum Habit { case pictures, additions, texts }

  final class OtherApp: @unchecked Sendable {
    private let lock = NSLock(), done = DispatchSemaphore(value: 0), habit: Habit
    private var isStopped = false, count = 0
    private static var item: PasteboardItemID { PasteboardItemID(bitPattern: 1)! }
    private static let picture = Synthetic.image(width: 60, height: 40, format: .png, seed: 5)
    init(_ name: NSPasteboard.Name, _ habit: Habit) {
      self.habit = habit
      var board: Pasteboard?, flavors: CFArray?
      PasteboardCreate(name.rawValue as CFString, &board)
      let own = Board(board!)
      // The first list sets up tables for the whole process, so not on a second thread.
      put(own.board, 0, [(PasteboardTypes.plainText, Data("synthetic start".utf8))])
      PasteboardCopyItemFlavors(own.board, Self.item, &flavors)
      Thread.detachNewThread { [self] in
        while !lock.withLock({ isStopped }) { copy(to: own.board) }
        // The last copy comes when Soltro isn't writing any more.
        put(own.board, 0, [(PasteboardTypes.plainText, Data("synthetic last".utf8))])
        done.signal()
      }
    }
    private struct Board: @unchecked Sendable { let board: Pasteboard; init(_ board: Pasteboard) { self.board = board } }
    private func put(_ board: Pasteboard, _ wait: UInt32, _ formats: [(String, Data)], adds: Bool = false) {
      if !adds { PasteboardClear(board); _ = PasteboardSynchronize(board) }
      for (type, data) in formats { PasteboardPutItemFlavor(board, Self.item, type as CFString, data as CFData, []) }
      usleep(wait)
    }
    private func copy(to board: Pasteboard) {
      let number = lock.withLock { count += 1; return count }, text = Data("synthetic copy \(number)".utf8)
      let own = (0..<24).map { ("com.example.orbit-private\($0)", text) }
      switch habit {
      case .pictures: put(board, .random(in: 300...3_000), own + [number % 2 == 0 ? (PasteboardTypes.png, Self.picture) : (PasteboardTypes.plainText, text)])
      case .texts: put(board, .random(in: 500...6_000), [(PasteboardTypes.plainText, text), (PasteboardTypes.html, Data("<b>".utf8) + text)])
      case .additions:
        put(board, .random(in: 6_000...12_000), [(PasteboardTypes.plainText, text)])
        put(board, .random(in: 300...2_000), own, adds: true)
      }
    }
    /// How many copies there were before the last one.
    func stop() -> Int {
      lock.withLock { isStopped = true }
      done.wait()
      return count
    }
  }

  @MainActor final class Rig {
    let suite = "orbit-clipboard-threads-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("clipboard-threads"))
      capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
      capture.start()
    }
    /// Runs `step` again and again while the other app copies, then looks for its last copy.
    func run(_ habit: Habit, _ time: Duration, _ name: String, _ step: () async -> Void) async throws {
      let other = OtherApp(board.name, habit), end = ContinuousClock.now + time
      var steps = 0
      while ContinuousClock.now < end {
        await step()
        steps += 1
        try await Task.sleep(for: .microseconds(300))
      }
      let copies = other.stop()
      capture.captureNow(); await settle(); capture.captureNow(); await settle()
      let isSaved = try store.page(.text, limit: 5).items.contains { $0.title == "synthetic last" }
      check(copies > 100 && isSaved, name + ": it goes on, and the last copy is saved", "\(copies) copies, \(steps) times")
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
    func settle() async { await capture.drain(); try? await Task.sleep(for: .milliseconds(20)); await capture.drain() }
  }

  static func looks(_ habit: Habit, _ name: String) async throws {
    let rig = try Rig()
    try await rig.run(habit, .seconds(5), name + " while the next copy is listed") { _ = rig.capture.look() }
  }
  static func pictures() async throws { try await looks(.pictures, "a picture is read") }
  static func additions() async throws { try await looks(.additions, "an app is asked for more") }

  /// A clip is copied from the history again and again meanwhile. A newer copy wins, so not every write goes through.
  static func writes() async throws {
    let rig = try Rig()
    guard case .stored(let clip) = try rig.store.ingest(
      RecordingSnapshot(changeCount: 5_000_000, [(PasteboardTypes.plainText, .text("synthetic older clip"))]), context: CaptureContext(now: Date(timeIntervalSinceNow: -3_600)))
    else { throw Failure(what: "no older clip") }
    try await rig.run(.texts, .seconds(3), "Soltro writes while copies are read") {
      _ = await withCheckedContinuation { done in
        Paster.copy(clip, plainText: false, store: rig.store, pasteboard: rig.board) { done.resume(returning: $0) }
      }
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await pictures()
      try await additions()
      try await writes()
    } catch { print("STOPPED \(error)"); exit(2) }
    guard bad == 0 else { print("FAIL ClipboardThreadsAppProbe: \(bad) of \(good + bad) checks"); exit(1) }
    print("PASS ClipboardThreadsAppProbe: \(good) checks")
  }
}
