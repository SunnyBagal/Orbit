import AppKit
import ClipCore
import ClipCoreTestSupport

/// A saved copy is marked as secret while something else happens: the next copy, a drag, a look for a file, a
/// pause, the end of Orbit, or an open Quick Look. Each case has a control without the mark, or before it.
/// Synthetic content, private pasteboards, own stores and defaults, windows off screen.
@main @MainActor
enum LateMarkRaceAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  @MainActor final class Rig {
    let suite = "orbit-late-race-" + UUID().uuidString, defaults: UserDefaults, folder: URL
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    init(_ edit: (inout Settings) -> Void = { _ in }) throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("late-race")
      store = try ClipStore(directory: folder)
      try store.update(settings: edit)
      capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func put(_ data: Data, _ type: String) { board.setData(data, forType: .init(type)) }
    func mark() { put(Data(), PasteboardTypes.concealed) }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    /// A look at once, or the last timed one: that takes 100 ms.
    func look(last: Bool = false) async {
      if last { await pause(130) }
      capture.captureNow(); await settle()
    }
    /// The look before a write. It sees a copy whose timed looks are over too, so Orbit's own timer can't get ahead of it.
    func lookBeforeWrite() async { _ = capture.look(); await settle() }
    func settle() async { await capture.drain(); await pause(20); await capture.drain() }
    func clips() throws -> [ItemSummary] { try store.page(.text, limit: 90).items }
    func saved() throws -> ItemSummary {
      guard let clip = try clips().first else { throw Failure(what: "nothing saved") }
      return clip
    }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  // MARK: 1. The next copy

  /// The next copy comes before the look in the background has read this one. That is a race, so it is run often.
  static func nextCopy() async throws {
    for isMarked in [false, true] {
      let rig = try Rig(), rounds = 25
      for n in 0..<rounds {
        rig.copy("first \(n)"); await rig.look()
        if isMarked { rig.mark() }
        _ = rig.capture.look()
        rig.copy("next \(n)")
        await rig.settle(); await rig.look()
      }
      let kept = try rig.clips().filter { $0.title.contains("first") }.count, next = try rig.clips().count - kept
      if isMarked { check(kept == 0 && next == rounds, "1: the mark was seen, then the next copy came: the first isn’t kept", "\(kept) of \(rounds) kept, \(next) next") }
      else { check(kept == rounds && next == rounds, "control 1: not marked: both are kept", "\(kept) and \(next)") }
      rig.end()
    }
  }

  // MARK: 2. A drag

  static func drag() async throws {
    for isMarked in [false, true] {
      let rig = try Rig()
      rig.copy("dragged"); await rig.look(); await rig.look(last: true)
      let clip = try rig.saved()
      if isMarked { rig.mark() }
      let out = DragOut(clip.id, store: rig.store, files: FileLinkChecker(status: { _ in .present }, deadline: 1), tell: { _ in })
      let data = out?.data(for: PasteboardTypes.plainText)
      if isMarked { check(data == nil, "2: marked after the last timed look: a drag gives nothing", "given \(data != nil)") }
      else { check(data != nil, "control 2: not marked: a drag gives the text") }
      await rig.settle()
      if isMarked { check(try rig.clips().isEmpty, "2: and it isn’t kept", "\(try rig.clips().count) clips") }
      rig.end()
    }
  }

  // MARK: 3. A promised text during the look for a file

  static func promisedText() async throws {
    let link = Synthetic.fileURL("/synthetic/file"), html = Data("<b>synthetic</b>".utf8)
    for text in ["synthetic harmless", "synthetic secret-12"] {
      let rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }
      let context = CaptureContext(now: Date(timeIntervalSinceNow: -3_600))
      guard case .stored(let file)? = Optional(try rig.store.ingest(RecordingSnapshot(changeCount: 5_000_000, [(PasteboardTypes.fileURL, .bytes(link))]), context: context))
      else { throw Failure(what: "no file clip") }
      rig.board.declareTypes([.string, .html], owner: nil); rig.put(html, PasteboardTypes.html)
      await rig.look(); await rig.look(last: true)
      guard let copy = try rig.clips().first(where: { $0.id != file }) else { throw Failure(what: "no copy") }
      let name = rig.board.name, once = Once()
      let checker = FileLinkChecker(status: { _ in
        once.run { DispatchQueue.main.sync { _ = NSPasteboard(name: name).setString(text, forType: .string) } }
        return .present
      }, deadline: 5)
      let outcome = await withCheckedContinuation { done in
        Paster.copy(file, plainText: false, store: rig.store, pasteboard: rig.board, files: checker) { done.resume(returning: $0) }
      }
      await rig.settle()
      let isKept = try rig.clips().contains { $0.id == copy.id }
      if text.contains("secret") { check(!isKept, "3: a promised text comes while a file is looked for, and a rule matches it: not kept", "written \(outcome.didWrite)") }
      else { check(isKept && outcome.didWrite, "control 3: no rule matches it: kept, and the file is written") }
      rig.end()
    }
  }
  final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isDone = false
    func run(_ body: () -> Void) { if lock.withLock({ defer { isDone = true }; return !isDone }) { body() } }
  }

  // MARK: 4. The end of Orbit

  /// Quitting looks at the clipboard and then waits two seconds at most. The worker is stuck for longer here.
  static func quit() async throws {
    for joins in [false, true] {
      let rig = try Rig()
      let own = "com.example.orbit-private"
      if joins { rig.copy("quit"); await rig.look(); await rig.look(last: true) }
      rig.copy("quit"); if joins { rig.put(Data("p".utf8), own) }
      await rig.look()
      let clip = try rig.saved()
      let hold = DispatchSemaphore(value: 0)
      rig.capture.workQueue.async { hold.wait() }
      rig.mark()
      _ = rig.capture.look()
      if !joins {
        let left = try ClipStore(directory: rig.folder).page(.text).items
        check(left.isEmpty, "4: Orbit ends before the worker gets there: gone at the next start", "\(left.count) clips")
      }
      hold.signal()
      await rig.settle()
      if joins {
        let left = try rig.clips()
        check(left.map(\.id) == [clip.id] && left[0].numberOfCopies == 1 && !left[0].representationTypes.contains(own),
              "4: an older clip gives the copy back once the worker gets there, one copy only", "copies \(left.map(\.numberOfCopies))")
      }
      let notes = try FileManager.default.contentsOfDirectory(atPath: rig.folder.path).filter { $0.hasPrefix(".remove-") || $0.hasPrefix(".withdraw-") }
      check(notes.isEmpty, "4: no note is left once it is done", "\(notes.count) notes")
      rig.end()
    }
  }

  // MARK: 5. Paused, a harmless name first

  static func nameThenMark() async throws {
    for off in ["Pause", "Ignore Next Copy"] {
      let rig = try Rig()
      rig.copy("named"); await rig.look()
      let clip = try rig.saved()
      try rig.store.update { if off == "Pause" { $0.paused = true } else { $0.ignoreNextCopy = true } }
      rig.put(Data("com.example.harmless".utf8), PasteboardTypes.source)
      await rig.lookBeforeWrite()
      check(try rig.clips().map(\.id) == [clip.id], "control 5: \(off), then the name of an app that isn’t ignored: kept")
      rig.mark(); await rig.lookBeforeWrite()
      check(try rig.clips().isEmpty, "5: \(off), a harmless name, then the mark: not kept", "\(try rig.clips().count) clips")
      rig.end()
    }
  }

  // MARK: 6. Quick Look

  static func quickLook() async throws {
    LibraryWindow.benchOffscreen = true
    let rig = try Rig(), library = LibraryWindow()
    rig.copy("shown"); await rig.look()
    library.show(store: rig.store, settings: AppSettings(defaults: rig.defaults), section: .library, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    rig.capture.onChange = { library.refreshIfOpen() }
    rig.capture.onEviction = { library.refreshIfOpen() }
    guard let model = library.activeModel, let page = library.probeController else { throw Failure(what: "no Library") }
    for _ in 0..<300 where model.items.isEmpty { await pause(10) }
    guard let item = model.items.first else { throw Failure(what: "no list") }
    page.showQuickLook(item)
    await pause(100)
    library.refreshIfOpen()
    await pause(600)
    check(page.probeQuickLookOpen, "control 6: the Library reads its list again: Quick Look stays open")
    rig.mark(); await rig.lookBeforeWrite()
    let left = try rig.clips().count
    check(left == 0, "control 6: the clip is gone", "\(left) clips")
    for _ in 0..<100 where page.probeQuickLookOpen { await pause(10) }
    check(!page.probeQuickLookOpen, "6: marked while Quick Look shows it: Quick Look closes")
    // A row that the list still shows, though its clip is gone and was asked about before.
    if !page.probeQuickLookOpen {
      page.showQuickLook(item)
      for _ in 0..<100 where page.probeQuickLookOpen { await pause(10) }
    }
    check(!page.probeQuickLookOpen, "6: opened on a row whose clip is gone already: Quick Look closes")
    library.close(); rig.end()
  }

  static func main() {
    alarm(150)
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var isDone = false
    Task { @MainActor in
      for (name, part) in [("1", nextCopy), ("2", drag), ("3", promisedText), ("4", quit), ("5", nameThenMark), ("6", quickLook)] as [(String, @MainActor () async throws -> Void)] {
        do { try await part() } catch { check(false, "\(name) stopped", "\(error)") }
      }
      print("\(good) of \(good + bad) ok")
      if bad > 0 { exit(1) }
      isDone = true
    }
    while !isDone { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }
}
