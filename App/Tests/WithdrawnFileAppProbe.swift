import AppKit
import ClipCore
import ClipCoreTestSupport

/// File checks return asynchronously. A plan made before a removal must never reach the board.
@main @MainActor
enum WithdrawnFileAppProbe {
  enum Failure: Error { case setup, published }

  static func run() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("withdrawn-file"))
    for staged in [false, true] {
      let snapshot = RecordingSnapshot(changeCount: 1, [
        (PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/synthetic/file")))
      ])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext()) else { throw Failure.setup }
      let before = board.clearContents()
      let outcome = await withCheckedContinuation { done in
        Paster.copy(id, plainText: false, store: store, pasteboard: board,
                    files: FileLinkChecker(status: { _ in .present })) { done.resume(returning: $0) }
        // The file check calls back on main, so the removal always gets here first.
        if staged { _ = store.beginStagingDelete([id]) } else { store.removeSecret(id) }
      }
      guard !outcome.didWrite, board.changeCount == before else { throw Failure.published }
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run(); print("PASS WithdrawnFileAppProbe") }
    catch { print("FAIL WithdrawnFileAppProbe", error as? Failure as Any); exit(1) }
  }
}
