import AppKit
import ClipCore
import ClipCoreTestSupport

/// Text copied out of Quick Look is a copy that Soltro's own process makes, and capture reads it in the background.
/// A rich copy is only promised: reading it there while the main thread copies again can stop both threads for good.
/// Synthetic content, private pasteboard, own store and defaults, no window.
@main @MainActor
enum LookCopyAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  /// Ends the probe when the main thread stands still.
  final class Watch: @unchecked Sendable {
    private let lock = NSLock()
    private var beat = ContinuousClock.now
    func alive() { lock.withLock { beat = .now } }
    func start() {
      Thread.detachNewThread { [self] in
        while true {
          usleep(500_000)
          guard lock.withLock({ ContinuousClock.now - beat }) > .seconds(15) else { continue }
          print("BAD  copies out of Quick Look while capture reads: the main thread stands still")
          print("FAIL LookCopyAppProbe: stopped")
          _exit(1)
        }
      }
    }
  }

  static func textView(in view: NSView) -> NSTextView? {
    if let text = view as? NSTextView { return text }
    for next in view.subviews { if let text = textView(in: next) { return text } }
    return nil
  }

  static func run() async throws {
    let suite = "orbit-look-copy-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("look-copy"))
    defer { board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    let body = "synthetic text in Quick Look"
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 5_000_000, [(PasteboardTypes.plainText, .text(body))]), context: CaptureContext(now: Date(timeIntervalSinceNow: -3_600)))
    else { throw Failure(what: "no clip") }
    let look = QuickLookOverlay(item: try store.summary(id), store: store, palette: .light, hint: nil)
    look.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
    look.layoutSubtreeIfNeeded()
    guard let text = textView(in: look) else { throw Failure(what: "no text view") }
    for _ in 0..<200 where text.string.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    check(text.string == body && text.isSelectable, "Quick Look shows the text, and it can be selected", "\(text.string.count) characters")
    let font = text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    check(font?.pointSize == 22, "it keeps its large type", "\(font?.pointSize ?? 0) points")

    text.setSelectedRange(NSRange(location: 0, length: 9))
    check(text.writeSelection(to: board, types: text.writablePasteboardTypes), "its Copy writes", "")
    let types = Set((board.types ?? []).map(\.rawValue)), rich = types.intersection([PasteboardTypes.rtf, "com.apple.flat-rtfd", "NeXT Rich Text Format v1.0 pasteboard type"])
    check(rich.isEmpty && board.string(forType: .string) == "synthetic", "the copy is the selected text, and plain", "\(types.count) types, \(rich.count) rich")

    let capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board), watch = Watch()
    capture.start()
    watch.start()
    let end = ContinuousClock.now + .seconds(6)
    var copies = 0
    while ContinuousClock.now < end {
      watch.alive()
      text.setSelectedRange(NSRange(location: 0, length: 1 + copies % body.count))
      _ = text.writeSelection(to: board, types: text.writablePasteboardTypes)
      copies += 1
      _ = capture.look()
      if copies % 3 == 0 { try await Task.sleep(for: .microseconds(300)) }
    }
    text.setSelectedRange(NSRange(location: 10, length: 4))
    _ = text.writeSelection(to: board, types: text.writablePasteboardTypes)
    for _ in 0..<2 { capture.captureNow(); await capture.drain(); try await Task.sleep(for: .milliseconds(20)); await capture.drain() }
    watch.alive()
    let isSaved = try store.page(.text, limit: 5).items.contains { $0.title == "text" }
    check(copies > 100 && isSaved, "copies out of Quick Look while capture reads: it goes on, and the last one is saved", "\(copies) copies")
    capture.stop()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run() } catch { print("STOPPED \(error)"); exit(2) }
    guard bad == 0 else { print("FAIL LookCopyAppProbe: \(bad) of \(good + bad) checks"); exit(1) }
    print("PASS LookCopyAppProbe: \(good) checks")
  }
}
