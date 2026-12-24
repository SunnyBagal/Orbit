import AppKit
import ClipCore
import ClipCoreTestSupport

/// A paste that never reached the clipboard moves no clip to the top.
/// Synthetic text, private pasteboards, own stores.
@main @MainActor
enum CopyNeverWrittenAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func add(_ store: ClipStore, _ text: String, _ n: Int, file: URL? = nil) throws -> ItemID {
    let entry: (String, Provider) = file.map { (PasteboardTypes.fileURL, .text($0.absoluteString)) }
      ?? (PasteboardTypes.plainText, .text("synthetic " + text))
    switch try store.ingest(RecordingSnapshot(changeCount: n, [entry]),
                            context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)))) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "seed")
    }
  }

  /// Orbit wrote A. Before the poll, a paste of B is refused because its file isn't there.
  static func neverWritten() async throws {
    let store = try ClipStore(directory: try makeTemporaryStoreDirectory("never"))
    let suite = "orbit-never-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    let a = try add(store, "a", 1)
    let gone = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-" + UUID().uuidString)
    let b = try add(store, "b", 2, file: gone)
    _ = try add(store, "c", 3)
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    capture.start(); defer { capture.stop() }
    func paste(_ id: ItemID) async -> Paster.Outcome {
      await withCheckedContinuation { done in
        Paster.paste(id, mode: .copyOnly, store: store, pasteboard: board) { done.resume(returning: $0) }
      }
    }
    check(await paste(a).didWrite, "control: the first paste is written")
    check(await !paste(b).didWrite, "control: the second isn’t, its file is gone")
    capture.captureNow(); await capture.drain()
    let top = try store.page(.text, limit: 1).items.first?.id
    check(top == a, "the clip on the clipboard moves to the top, not the one never written", top == b ? "the one never written" : top == a ? "it" : "neither")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await neverWritten() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
