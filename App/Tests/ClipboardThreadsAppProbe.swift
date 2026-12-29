import AppKit
import ClipCore
import ClipCoreTestSupport
@_silgen_name("orbit_guard_complete") private func childDone()

/// Another app copies quickly while Soltro looks at the clipboard, asks an app for more, and writes. Soltro reads
/// copies in the background, and an `NSPasteboard` must not be used by two threads at once: that ends the app.
/// The other app is a process of its own: writing through Carbon beside a reader in the same process ends that process
/// (HIServices keeps a table for a clipboard that the process owns so), and Soltro never writes that way.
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
  enum Habit: String { case pictures, additions, texts }

  /// Copies until its input ends. Runs in the other process.
  final class Copier {
    private let habit: Habit, board: Pasteboard
    private var count = 0
    private static var item: PasteboardItemID { PasteboardItemID(bitPattern: 1)! }
    private static let picture = Synthetic.image(width: 60, height: 40, format: .png, seed: 5)
    init(_ name: String, _ habit: Habit) {
      self.habit = habit
      var board: Pasteboard?
      PasteboardCreate(name as CFString, &board)
      self.board = board!
    }
    func run() {
      let ended = DispatchSemaphore(value: 0)
      Thread.detachNewThread { _ = readLine(); ended.signal() }
      while ended.wait(timeout: .now()) == .timedOut { copy(to: board) }
      // The last copy comes when Soltro isn't writing any more.
      put(board, 0, [(PasteboardTypes.plainText, Data("synthetic last".utf8))])
      print("COPIES \(count)")
      childDone()
      exit(0)
    }
    private func put(_ board: Pasteboard, _ wait: UInt32, _ formats: [(String, Data)], adds: Bool = false) {
      if !adds { PasteboardClear(board); _ = PasteboardSynchronize(board) }
      for (type, data) in formats { PasteboardPutItemFlavor(board, Self.item, type as CFString, data as CFData, []) }
      usleep(wait)
    }
    private func copy(to board: Pasteboard) {
      count += 1
      let number = count, text = Data("synthetic copy \(number)".utf8)
      let own = (0..<24).map { ("com.example.orbit-private\($0)", text) }
      switch habit {
      case .pictures: put(board, .random(in: 300...3_000), own + [number % 2 == 0 ? (PasteboardTypes.png, Self.picture) : (PasteboardTypes.plainText, text)])
      case .texts: put(board, .random(in: 500...6_000), [(PasteboardTypes.plainText, text), (PasteboardTypes.html, Data("<b>".utf8) + text)])
      case .additions:
        put(board, .random(in: 6_000...12_000), [(PasteboardTypes.plainText, text)])
        put(board, .random(in: 300...2_000), own, adds: true)
      }
    }
  }

  @MainActor final class OtherApp {
    private let process = Process(), into = Pipe(), out = Pipe()
    init(_ name: NSPasteboard.Name, _ habit: Habit) throws {
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.environment = ProcessInfo.processInfo.environment.merging(["CLIPBOARD_THREADS_CHILD": "\(habit.rawValue) \(name.rawValue)"]) { $1 }
      (process.standardInput, process.standardOutput) = (into, out)
      try process.run()
    }
    /// How many copies there were before the last one.
    func stop() -> Int {
      try? into.fileHandleForWriting.close()
      let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      return text.split(separator: "\n").first { $0.hasPrefix("COPIES ") }.flatMap { Int($0.dropFirst(7)) } ?? 0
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
      let other = try OtherApp(board.name, habit), end = ContinuousClock.now + time
      var steps = 0
      while ContinuousClock.now < end {
        await step()
        for _ in 0..<5 { useAsAppKit() }
        steps += 1
        try await Task.sleep(for: .microseconds(300))
      }
      let copies = other.stop()
      capture.captureNow(); await settle(); capture.captureNow(); await settle()
      let isSaved = try store.page(.text, limit: 5).items.contains { $0.title == "synthetic last" }
      check(copies > 100 && isSaved, name + ": it goes on, and the last copy is saved", "\(copies) copies, \(steps) times")
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
    /// The main thread uses the clipboard too, whatever Soltro is reading: AppKit lists it for Paste in a menu or a text field.
    private func useAsAppKit() {
      autoreleasepool {
        _ = board.availableType(from: [.string, .png])
        _ = board.pasteboardItems?.first?.types
      }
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
    if let line = ProcessInfo.processInfo.environment["CLIPBOARD_THREADS_CHILD"] {
      let words = line.split(separator: " ").map(String.init)
      return Copier(words[1], Habit(rawValue: words[0])!).run()
    }
    do {
      try await pictures()
      try await additions()
      try await writes()
    } catch { print("STOPPED \(error)"); exit(2) }
    guard bad == 0 else { print("FAIL ClipboardThreadsAppProbe: \(bad) of \(good + bad) checks"); exit(1) }
    print("PASS ClipboardThreadsAppProbe: \(good) checks")
  }
}
