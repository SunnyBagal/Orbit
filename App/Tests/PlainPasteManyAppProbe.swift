import AppKit
import ClipCore
import ClipCoreTestSupport

/// A copy of thousands of formatted items is pasted as plain text. Reading them takes a while: Orbit's windows
/// go on meanwhile, and a copy that is marked as secret during it isn't kept, though Orbit's write hides the mark.
/// Synthetic clips, private pasteboards, own stores and defaults, no key is sent.
@main @MainActor
enum PlainPasteManyAppProbe {
  enum Failure: Error { case notStored }
  static let count = 2_000
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  /// The longest time the main thread answered nothing.
  final class Standstill: @unchecked Sendable {
    private let lock = NSLock()
    private var longest = 0.0, isOver = false
    func start() {
      Thread.detachNewThread { [self] in
        while !lock.withLock({ isOver }) {
          let asked = Date()
          DispatchQueue.main.sync {}
          lock.withLock { longest = max(longest, Date().timeIntervalSince(asked)) }
          usleep(1_000)
        }
      }
    }
    func stop() -> Double { lock.withLock { isOver = true; return longest } }
  }

  @MainActor final class Rig {
    let suite = "orbit-plain-many-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, folder: URL
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("plain-many")
      store = try ClipStore(directory: folder)
      capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func save(_ items: [[(String, Provider)]]) throws -> ItemID {
      let snapshot = RecordingSnapshot(changeCount: 1_000_000, items: items.map { RecordingItem($0) })
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext()) else { throw Failure.notStored }
      return id
    }
    func many() throws -> ItemID {
      let rtf = Provider.text("{\\rtf1\\ansi " + String(repeating: "synthetic words ", count: 300) + "}")
      return try save([[(PasteboardTypes.plainText, .text("harbour"))]] + (0..<PlainPasteManyAppProbe.count).map { _ in [(PasteboardTypes.rtf, rtf)] })
    }
    func copy() async {
      board.clearContents(); board.setString("synthetic password", forType: .string)
      capture.captureNow(); await capture.drain()
    }
    /// From another thread, as another app does it: the main thread may be busy.
    func mark(after seconds: Double) {
      let name = board.name
      DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        _ = NSPasteboard(name: name).setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed))
      }
    }
    func settle() async { try? await Task.sleep(for: .milliseconds(150)); await capture.drain() }
    var hasPassword: Bool {
      do { return try store.page(.text, limit: 50).items.contains { $0.title.hasSuffix("password") } } catch { print("STOPPED \(error)"); exit(2) }
    }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func copy(_ id: ItemID, _ rig: Rig) async -> Paster.Outcome {
    await withCheckedContinuation { done in Paster.copy(id, plainText: true, store: rig.store, pasteboard: rig.board) { done.resume(returning: $0) } }
  }

  static func many() async throws {
    let rig = try Rig(), id = try rig.many(), still = Standstill()
    await rig.copy()
    // What a paste of as many plain texts holds up: reading the clip and writing it, which this isn't about.
    let plain = try rig.save([[(PasteboardTypes.plainText, .text("keeper"))]] + (0..<count).map { [(PasteboardTypes.plainText, .text("synthetic \($0)"))] })
    let base = Standstill()
    base.start()
    _ = await copy(plain, rig)
    let usual = base.stop()
    await rig.settle()
    still.start()
    let outcome = await copy(id, rig), longest = still.stop()
    let texts = rig.board.pasteboardItems?.compactMap { $0.string(forType: .string) } ?? []
    check(outcome.didWrite && texts.count == count + 1 && texts.first == "harbour" && texts.last?.hasPrefix("synthetic words") == true,
          "all \(count + 1) texts are written", "\(texts.count)")
    check(longest < usual + 0.1, "the main thread isn't held up by reading them",
          "\(Int(longest * 1000)) ms, as many plain texts \(Int(usual * 1000)) ms")
    rig.end()
  }

  static func marked(_ marks: Bool) async throws {
    let rig = try Rig(), id = try rig.many()
    await rig.copy()
    guard rig.hasPassword else { throw Failure.notStored }
    if marks { rig.mark(after: 0.06) }
    let start = Date(), outcome = await copy(id, rig), took = Date().timeIntervalSince(start)
    await rig.settle()
    check(took > 0.12, "control: the mark comes while they are read", "\(Int(took * 1000)) ms")
    check(outcome.didWrite && rig.hasPassword != marks, marks ? "marked meanwhile: not kept" : "control: not marked: kept",
          "copy \(rig.hasPassword ? "kept" : "gone")")
    rig.end()
  }

  /// The clip itself is the newest copy, and turns out to be secret while its texts are read: nothing is written.
  static func itself(_ marks: Bool) async throws {
    let rig = try Rig(), board = rig.board
    let rtf = Data(("{\\rtf1\\ansi " + String(repeating: "synthetic words ", count: 300) + "}").utf8)
    board.clearContents()
    board.writeObjects((0..<count).map { _ in
      let item = NSPasteboardItem()
      item.setData(rtf, forType: .rtf)
      return item
    })
    rig.capture.captureNow(); await rig.capture.drain()
    guard let id = try rig.store.page(.text, limit: 1).items.first?.id else { throw Failure.notStored }
    let before = board.changeCount
    if marks { rig.mark(after: 0.06) }
    let start = Date(), outcome = await copy(id, rig), took = Date().timeIntervalSince(start)
    await rig.settle()
    check(took > 0.12, "control: the mark comes while its own texts are read", "\(Int(took * 1000)) ms")
    let isGone = try rig.store.page(.text, limit: 1).items.isEmpty
    check(outcome.didWrite != marks && isGone == marks && (board.changeCount == before) == marks,
          marks ? "a secret clip isn't pasted, and it is gone" : "control: without a mark it is", "\(outcome.result), \(isGone ? "gone" : "kept")")
    rig.end()
  }

  /// Something copied while they are read is newer and wins.
  static func newer() async throws {
    let rig = try Rig(), id = try rig.many()
    await rig.copy()
    let board = rig.board
    async let outcome = copy(id, rig)
    try? await Task.sleep(for: .milliseconds(20))
    board.clearContents(); board.setString("synthetic newer", forType: .string)
    let result = await outcome
    check(!result.didWrite && board.string(forType: .string) == "synthetic newer", "a newer copy stays", "\(result.result)")
    rig.end()
  }

  /// A file that doesn't answer for four seconds: the paste gives up after two, and the next one goes through at once.
  static func slowFile() async throws {
    let rig = try Rig(), short = try rig.save([[(PasteboardTypes.plainText, .text("harbour"))]])
    let id = try rig.save((0..<20).map { [(PasteboardTypes.rtf, .text("{\\rtf1\\ansi \($0) " + String(repeating: "synthetic words ", count: 300) + "}"))] })
    let files = FileManager.default.enumerator(at: rig.folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { $0.lastPathComponent.count == 64 } ?? []
    guard files.count == 20 else { throw Failure.notStored }
    try FileManager.default.removeItem(at: files[7])
    let path = files[7].path
    guard mkfifo(path, 0o600) == 0 else { throw Failure.notStored }
    DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
      let end = open(path, O_WRONLY | O_NONBLOCK) // whoever waits for the file reads its end now
      if end >= 0 { close(end) }
    }
    let start = Date(), first = await copy(id, rig), gaveUp = Date().timeIntervalSince(start)
    let again = Date(), second = await copy(short, rig), took = Date().timeIntervalSince(again)
    check(!first.didWrite && first.notice != nil && (1.5...3).contains(gaveUp), "a file that doesn't answer: the paste gives up and says so", "\(Int(gaveUp * 1000)) ms")
    check(second.didWrite && rig.board.string(forType: .string) == "harbour" && took < 0.5, "the next paste doesn't wait for it", "\(Int(took * 1000)) ms")
    try? await Task.sleep(for: .milliseconds(2_500))
    check(rig.board.string(forType: .string) == "harbour", "and the first one writes nothing later")
    rig.end()
  }

  /// One short formatted text is written before the call returns, as ever.
  static func short() throws {
    let rig = try Rig(), id = try rig.save([[(PasteboardTypes.rtf, .text("{\\rtf1\\ansi harbour}"))]])
    var outcome: Paster.Outcome?
    Paster.copy(id, plainText: true, store: rig.store, pasteboard: rig.board) { outcome = $0 }
    check(outcome?.didWrite == true && rig.board.string(forType: .string) == "harbour", "a short one is written at once")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try short()
      try await many()
      try await marked(false)
      try await marked(true)
      try await itself(false)
      try await itself(true)
      try await newer()
      try await slowFile()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
