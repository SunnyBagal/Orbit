import AppKit
import ClipCore
import ClipCoreTestSupport

/// An app names its text and its HTML at once, gives the HTML, and the text only later. The list of types
/// stays the same, so Orbit has to remember that the text was missing. It looks once more, not again and again.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum AnnouncedTextAppProbe {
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
    let suite = "orbit-announced-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, reads = Count()
    private(set) var saves = 0
    init(_ edit: (inout Settings) -> Void = { _ in }) throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("announced"))
      try store.update(settings: edit)
      capture = CaptureService(store: store, defaults: defaults, pasteboard: board, beforeIngest: { [reads] in reads.add() })
      capture.onSaved = { [weak self] in self?.saves += 1 }
      capture.start()
    }
    func announce() {
      board.declareTypes([.string, .html], owner: nil)
      board.setData(Data("<b>synthetic</b>".utf8), forType: .html)
    }
    func look() async { capture.captureNow(); await capture.drain() }
    /// Lets the ordinary polls run: 0.5 s apart, or 2 s (and a fifth) when nobody is at the Mac.
    func polls() async { try? await Task.sleep(for: .seconds(5)); await capture.drain() }
    /// A query that fails must not look like an empty history.
    var clips: [ItemSummary] {
      do { return try store.page(.text, limit: 50).items } catch { print("STOPPED \(error)"); exit(2) }
    }
    var hasText: Bool { clips.first?.representationTypes.contains(PasteboardTypes.plainText) == true }
    var shape: String { "\(clips.count) clips, copies \(clips.map(\.numberOfCopies)), text \(hasText), \(reads.value) reads, \(saves) saves" }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func run() async throws {
    var rig = try Rig()
    rig.announce(); await rig.look()
    check(rig.clips.count == 1 && !rig.hasText, "control: saved from the HTML, without the text", rig.shape)
    rig.board.setString("synthetic late", forType: .string); await rig.polls()
    check(rig.clips.count == 1 && rig.hasText && rig.clips.first?.numberOfCopies == 1, "the text comes later: the clip gets it, copied once", rig.shape)
    rig.end()

    rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }
    rig.announce(); await rig.look()
    check(rig.clips.count == 1, "control: nothing for the rule yet", rig.shape)
    rig.board.setString("synthetic secret-12", forType: .string); await rig.polls()
    check(rig.clips.isEmpty, "the text comes later and a rule matches it: not kept", rig.shape)
    rig.end()

    rig = try Rig()
    rig.announce(); await rig.look(); await rig.polls()
    check(rig.clips.count == 1 && rig.clips.first?.numberOfCopies == 1 && rig.reads.value <= 2 && rig.saves == 1,
          "the text never comes: read twice at most, saved once", rig.shape)
    rig.end()

    rig = try Rig()
    rig.board.clearContents(); rig.board.setString("synthetic text", forType: .string)
    rig.board.setData(Data("<b>synthetic</b>".utf8), forType: .html)
    await rig.look(); await rig.polls()
    check(rig.clips.count == 1 && rig.reads.value == 1, "control: a finished copy is read once", rig.shape)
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
