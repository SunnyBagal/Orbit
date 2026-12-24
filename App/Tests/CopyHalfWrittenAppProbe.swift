import AppKit
import ClipCore
import ClipCoreTestSupport

/// A poll lands while an app is still writing its copy: after it emptied the clipboard, or between two
/// types. Orbit looks once more at the same change count, and never keeps on looking.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum CopyHalfWrittenAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
  }

  @MainActor final class Rig {
    let suite = "orbit-half-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, reads = Count()
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("half"))
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [reads] in reads.add() })
      capture.start()
    }
    func write(_ text: String) { board.setString("synthetic " + text, forType: .string) }
    func addRich() { board.setData(Data(#"{\rtf1 synthetic \b rich}"#.utf8), forType: .rtf) }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    /// Lets the ordinary polls run: 0.5 s apart, or 2 s when nobody is at the Mac.
    func polls() async { try? await Task.sleep(for: .seconds(5)); await capture.drain() }
    var clips: [ItemSummary] { (try? store.page(.text, limit: 50).items) ?? [] }
    var isRich: Bool { clips.first?.representationTypes.contains(PasteboardTypes.rtf) == true }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func run() async throws {
    var rig = try Rig()
    rig.board.clearContents(); await rig.look()
    rig.write("late"); await rig.look()
    check(rig.clips.count == 1, "a look between clear and write: the next look saves the copy", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); await rig.look()
    rig.write("late"); await rig.polls()
    check(rig.clips.count == 1 && rig.clips.first?.numberOfCopies == 1, "…and so does an ordinary poll, once", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.declareTypes([.string], owner: nil); await rig.look()
    rig.write("late"); await rig.polls()
    check(rig.clips.count == 1, "a look after a type was named and before its text: saved", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); await rig.look(); await rig.polls()
    check(rig.reads.value <= 2, "a clipboard that stays empty is read twice at most", "\(rig.reads.value) reads")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.write("plain"); await rig.look()
    let first = rig.clips.first?.id
    rig.addRich(); await rig.polls()
    check(rig.isRich, "a look between two types: the clip gets its formatting", "\(rig.clips.first?.representationTypes ?? [])")
    check(rig.clips.count == 1 && rig.clips.first?.id == first && rig.clips.first?.numberOfCopies == 1,
          "…and stays one clip, copied once", "\(rig.clips.count) saved, \(rig.clips.first?.numberOfCopies ?? 0) copies")
    rig.board.clearContents(); rig.write("plain"); rig.addRich(); await rig.look()
    check(rig.clips.count == 1 && rig.clips.first?.numberOfCopies == 2, "…which the same copy joins later", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.write("plain"); await rig.look(); await rig.polls()
    check(rig.reads.value == 1 && rig.clips.first?.numberOfCopies == 1, "a finished copy is read once", "\(rig.reads.value) reads")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.write("password"); await rig.look()
    rig.board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed)); await rig.polls()
    check(rig.clips.isEmpty, "a copy that is marked as secret a moment later: not kept", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.write("password"); await rig.look()
    rig.board.clearContents(); rig.write("password"); await rig.look()
    rig.board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed)); await rig.polls()
    check(rig.clips.count == 1, "…but a clip from an earlier copy stays", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.write("plain"); await rig.look()
    try rig.store.update { $0.ignoreNextCopy = true }
    rig.addRich(); await rig.polls()
    check(rig.clips.count == 1 && rig.store.settings.ignoreNextCopy, "the second look doesn’t use up Ignore Next Copy")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.write("plain"); await rig.look()
    if let id = rig.clips.first?.id { try rig.store.delete(id) }
    rig.addRich(); await rig.polls()
    check(rig.clips.isEmpty, "a clip deleted in between doesn’t come back", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); await rig.look()
    rig.board.clearContents(); rig.write("newer"); await rig.look(); await rig.polls()
    check(rig.clips.count == 1 && rig.clips.first?.numberOfCopies == 1, "a newer copy instead: saved once", "\(rig.clips.count) saved")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
