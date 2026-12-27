import AppKit
import ClipCore

/// An older poll's app can't authorize a read of a newer copy on the sealing queue.
@main @MainActor
enum StaleSealAppProbe {
  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let old = board.clearContents()
    board.clearContents()
    board.setString("synthetic", forType: .string)
    let current = board.changeCount
    func reads(_ count: Int) -> Int? {
      let snapshot = SealedPasteboardSnapshot.take(
        board, polledChangeCount: count, settings: Settings(), frontmostApp: "com.example.allowed",
        budget: SealedSnapshotBudget())
      return (snapshot as? any TimedPasteboardSnapshot)?.drainReadTimings().count
    }
    guard old != current, let live = reads(current), live > 0 else { print("FAIL control"); exit(1) }
    guard reads(old) == 0 else { print("FAIL stale poll read a newer copy"); exit(1) }
    print("PASS StaleSealAppProbe")
  }
}
