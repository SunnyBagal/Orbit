import AppKit
import ClipCore
import ClipCoreTestSupport

/// Orbit starts while an app is still writing a copy. The look at the start gets the same one second look
/// as any other copy: what comes a moment later can still keep the copy out, or complete it.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum StartHalfWrittenAppProbe {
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

  /// Orbit has run before. `write` fills the clipboard before it starts again.
  @MainActor final class Rig {
    let suite = "orbit-start-half-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, reads = Count()
    init(_ edit: (inout Settings) -> Void = { _ in }, _ write: (NSPasteboard) -> Void) async throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("start-half"))
      try store.update(settings: edit)
      defaults.set(board.changeCount, forKey: CaptureService.lastHandledChangeCountKey)
      board.clearContents(); write(board)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [reads] in reads.add() })
      capture.start(); await capture.drain()
    }
    /// Lets the ordinary polls run: 0.5 s apart, or 2 s (and a fifth) when nobody is at the Mac.
    func polls() async { try? await Task.sleep(for: .seconds(5)); await capture.drain() }
    /// A query that fails must not look like an empty history.
    var clips: [ItemSummary] {
      do { return try store.page(.text, limit: 50).items } catch { print("STOPPED \(error)"); exit(2) }
    }
    var shape: String { "\(clips.count) saved, copies \(clips.map(\.numberOfCopies)), \(reads.value) reads" }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func run() async throws {
    let rich = Data(#"{\rtf1 synthetic \b rich}"#.utf8), html = Data("<b>synthetic</b>".utf8)

    var rig = try await Rig { $0.setString("synthetic password", forType: .string) }
    check(rig.clips.count == 1, "control: the copy on the clipboard is saved at the start", rig.shape)
    rig.board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed)); await rig.polls()
    check(rig.clips.isEmpty, "marked as secret a moment after the start: not kept", rig.shape)
    rig.end()

    rig = try await Rig({ $0.regexRules = ["secret-[0-9]+"] }) { $0.setData(html, forType: .html) }
    check(rig.clips.count == 1, "control: a first half is saved at the start", rig.shape)
    rig.board.setString("synthetic secret-12", forType: .string); await rig.polls()
    check(rig.clips.isEmpty, "a text for a rule a moment after the start: not kept", rig.shape)
    rig.end()

    rig = try await Rig { $0.setString("synthetic plain", forType: .string) }
    rig.board.setData(rich, forType: .rtf); await rig.polls()
    check(rig.clips.count == 1 && rig.clips.first?.numberOfCopies == 1
          && rig.clips.first?.representationTypes.contains(PasteboardTypes.rtf) == true,
          "formatting a moment after the start: the same clip gets it, copied once", rig.shape)
    rig.end()

    rig = try await Rig { _ in }
    check(rig.clips.isEmpty, "control: an empty clipboard at the start", rig.shape)
    rig.board.setString("synthetic late", forType: .string); await rig.polls()
    check(rig.clips.count == 1 && rig.clips.first?.numberOfCopies == 1, "the whole copy a moment after the start: saved once", rig.shape)
    rig.end()

    rig = try await Rig { $0.setString("synthetic plain", forType: .string) }
    await rig.polls()
    check(rig.clips.count == 1 && rig.reads.value == 1, "a finished copy at the start is read once", rig.shape)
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
