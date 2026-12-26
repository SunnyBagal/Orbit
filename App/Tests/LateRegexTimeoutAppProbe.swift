import AppKit
import ClipCore
import ClipCoreTestSupport

/// A slow rule must take back an unplaced first half just like a matching rule.
@main @MainActor
enum LateRegexTimeoutAppProbe {
  enum Failure: Error { case firstLook, missedTimeout, retainedHalf }

  static func run() async throws {
    let board = NSPasteboard.withUniqueName()
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("late-timeout"))
    try store.update { $0.regexRules = ["^(a+)+$"] }
    let defaults = UserDefaults(suiteName: "orbit-late-timeout-" + UUID().uuidString)!
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    var timedOut = false, withdrawn = false
    capture.onRegexTimeout = { timedOut = true }
    capture.onCopy = { _, clip in withdrawn = clip == nil }
    capture.start()
    defer { capture.stop(); board.releaseGlobally() }

    board.clearContents()
    board.setData(Data("<b>synthetic</b>".utf8), forType: .html)
    capture.captureNow()
    await capture.drain()
    guard try store.page(.text).items.count == 1 else { throw Failure.firstLook }
    board.setString(String(repeating: "a", count: 40) + "b", forType: .string)
    capture.captureNow()
    await capture.drain()
    guard timedOut else { throw Failure.missedTimeout }
    guard try withdrawn && store.page(.text).items.isEmpty else { throw Failure.retainedHalf }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run(); print("PASS LateRegexTimeoutAppProbe") }
    catch { print("FAIL LateRegexTimeoutAppProbe", error as? Failure as Any); exit(1) }
  }
}
