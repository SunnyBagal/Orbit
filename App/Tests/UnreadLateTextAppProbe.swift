import AppKit
import ClipCore
import ClipCoreTestSupport

/// A copy is saved while its app hasn't given the text it named. Before the second look the person tells
/// Orbit to ignore one of the copy's types. From then on Orbit may not ask for its text any more.
/// Synthetic text, a private pasteboard, own store and defaults.
@main @MainActor
enum UnreadLateTextAppProbe {
  enum Failure: Error { case notSaved, notAsked, asked(Int) }

  /// The app of the copy: it is asked for the text and gives none. Counts how often.
  final class Source: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var asked: Int { lock.withLock { n } }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      lock.withLock { n += 1 }
    }
  }

  /// How often the text was asked for in the first look and after it.
  static func looks(ignoring: Bool) async throws -> (first: Int, later: Int) {
    let suite = "orbit-unread-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), source = Source()
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("unread-late-text"))
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }

    let item = NSPasteboardItem()
    guard item.setDataProvider(source, forTypes: [.string]),
          item.setData(Data("<b>synthetic</b>".utf8), forType: .html) else { throw Failure.notSaved }
    board.clearContents(); board.writeObjects([item])
    capture.captureNow(); await capture.drain()
    guard try store.page(.text).items.count == 1 else { throw Failure.notSaved }
    let first = source.asked
    if ignoring { try store.update { $0.ignoredTypes.append(PasteboardTypes.html) } }
    try? await Task.sleep(for: .milliseconds(150))
    capture.captureNow(); await capture.drain()
    return (first, source.asked - first)
  }

  static func run() async throws {
    let control = try await looks(ignoring: false)
    print("note not ignored: asked \(control.first) times, then \(control.later)")
    guard control.first > 0 else { throw Failure.notAsked }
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
