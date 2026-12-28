import AppKit
import ClipCore
import ClipCoreTestSupport

/// A copy is saved while its app hasn't given the text it named. Before the second look the person tells
/// Orbit to ignore one of the copy's types. From then on Orbit may not ask for its text any more.
/// Synthetic text, a private pasteboard, own store and defaults.
@main @MainActor
enum UnreadLateTextAppProbe {
  enum Failure: Error { case notSaved, notSameCopy, counterDead, asked(Int) }

  /// The app of the copy: it is asked for the text and gives none. Counts how often.
  final class Source: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var asked: Int { lock.withLock { n } }
    @objc func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) { lock.withLock { n += 1 } }
  }

  /// How often the text was asked for in the first look and after it.
  static func looks(ignoring: Bool) async throws -> (first: Int, later: Int) {
    let suite = "orbit-unread-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), early = Source(), late = Source()
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("unread-late-text"))
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }

    board.declareTypes([.string, .html], owner: early)
    board.setData(Data("<b>synthetic</b>".utf8), forType: .html)
    capture.captureNow(); await capture.drain()
    guard try store.page(.text).items.count == 1 else { throw Failure.notSaved }
    if ignoring { try store.update { $0.ignoredTypes.append(PasteboardTypes.html) } }

    // The app promises the text again. macOS asks an owner once only, so the second look needs a new one to be seen.
    let count = board.changeCount, types = LivePasteboardSnapshot(board).allTypes
    board.addTypes([.string], owner: late)
    guard board.changeCount == count, LivePasteboardSnapshot(board).allTypes == types else { throw Failure.notSameCopy }
    try? await Task.sleep(for: .milliseconds(150))
    capture.captureNow(); await capture.drain()
    let seen = late.asked
    // Nobody asked: then this read must be counted, or the count says nothing.
    if seen == 0 {
      _ = board.data(forType: .string)
      guard late.asked == 1 else { throw Failure.counterDead }
    }
    return (early.asked, seen)
  }

  static func run() async throws {
    let usual = try await looks(ignoring: false)
    print("note not ignored: asked \(usual.first) times, then \(usual.later)")
    let ignored = try await looks(ignoring: true)
    print("note ignored in between: asked \(ignored.first) times, then \(ignored.later)")
    guard ignored.later == 0 else { throw Failure.asked(ignored.later) }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run(); print("PASS UnreadLateTextAppProbe") }
    catch { print("FAIL UnreadLateTextAppProbe \(error)"); exit(1) }
  }
}
