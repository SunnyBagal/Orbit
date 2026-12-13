import AppKit
import ClipCore
import ClipCoreTestSupport

/// Standalone synchronous probe using synthetic text and an isolated named pasteboard.
@main
@MainActor
enum CaptureWaitDestinationAppProbe {
  private struct FixtureError: Error {}

  static func main() throws {
    let folder = try makeTemporaryStoreDirectory("capture-wait-destination")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let text = "Synthetic capture wait fixture"
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text(text))]),
      context: CaptureContext()) else { throw FixtureError() }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let a: pid_t = ownPID == 41 ? 43 : 41
    let b: pid_t = ownPID == 42 ? 44 : 42
    let targets: [(pid_t?, pid_t?)] = [
      (a, a), (a, b), (nil, b), (a, nil), (a, ownPID),
      (ownPID, ownPID), (0, b), (-1, b),
    ]
    let flags: [NSEvent.ModifierFlags] = [[], .shift, .command, [.command, .shift]]
    for (captured, current) in targets {
      for trusted in [true, false] {
        for modifiers in flags {
          let board = NSPasteboard(name: NSPasteboard.Name("org.example.orbit.test." + UUID().uuidString))
          defer { board.releaseGlobally() }
          let before = board.changeCount
          let mode = Paster.writeMode(flags: modifiers, plainTextByDefault: false)
          precondition(!modifiers.contains(.command) || mode == .copyOnly)
          var frontmost = captured
          let destination = Paster.Destination(pid: frontmost)
          // Focus changes after Return's snapshot, before the delayed capture completes.
          frontmost = current
          var reads = 0
          var trustReads = 0
          var posts = 0
          var completions = 0
          var outcome: Paster.Outcome?
          Paster.paste(id, mode: mode, store: store, destination: destination,
                       decision: PasteDecision { trustReads += 1; return trusted },
                       pasteboard: board, frontmostApp: {
            reads += 1
            return frontmost
          }, postCommandV: { posts += 1 }) {
            completions += 1
            outcome = $0
          }
          let valid = captured.map { $0 > 0 && $0 != ownPID } ?? false
          let automatic = mode != .copyOnly && trusted
          let postsExpected = automatic && valid && captured == current
          let expected: Paster.Outcome
          if mode == .copyOnly {
            expected = .init(result: .copiedOnly)
          } else if !trusted {
            expected = .init(result: .copiedOnlyWithHint(PasteDecision.missingAccessibilityHint))
          } else if postsExpected {
            expected = .init(result: .pasted)
          } else {
            expected = .init(result: .copiedOnly,
                             notice: .init(title: "Copied.", detail: "Press ⌘V to paste."))
          }
          precondition(completions == 1 && outcome == expected && outcome?.didWrite == true)
          precondition(posts == (postsExpected ? 1 : 0))
          // Explicit snapshots never trigger an initial read, even when their PID is nil.
          precondition(reads == (automatic && valid ? 1 : 0))
          precondition(trustReads == (mode == .copyOnly ? 0 : 1))
          precondition(board.changeCount > before && board.string(forType: .string) == text)
        }
      }
    }
  }
}
