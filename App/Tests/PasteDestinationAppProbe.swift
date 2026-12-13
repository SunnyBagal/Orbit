import AppKit
import ClipCore
import ClipCoreTestSupport

/// Standalone, offscreen destination regression. All data and dependencies are synthetic.
@main
@MainActor
enum PasteDestinationAppProbe {
  private struct FixtureError: Error {}
  private static var cases = 0
  private static var failures = 0
  private static var stage = "fixtures"
  nonisolated private static let checkerDeadline: TimeInterval = 5
  private static var delayedChecks: [() -> Void] = []

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      let folder = try makeTemporaryStoreDirectory("paste-destination")
      defer { try? FileManager.default.removeItem(at: folder) }
      let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
      let text = "Synthetic destination fixture"
      let file = folder.appendingPathComponent("synthetic.txt")
      try Data("synthetic".utf8).write(to: file)
      func ingest(_ count: Int, _ entries: [(String, Provider)]) throws -> ItemID {
        guard case .stored(let id) = try store.ingest(
          RecordingSnapshot(changeCount: count, entries), context: CaptureContext())
        else { throw FixtureError() }
        return id
      }
      let textID = try ingest(1, [(PasteboardTypes.plainText, .text(text))])
      // No text alongside the link: plainText must retain the file fallback and await its check.
      let fileID = try ingest(2, [(PasteboardTypes.fileURL, .bytes(file.dataRepresentation))])
      let selfPID = ProcessInfo.processInfo.processIdentifier
      let target: pid_t = selfPID == 41 ? 43 : 41
      let other: pid_t = selfPID == 42 ? 44 : 42
      let targets: [[pid_t?]] = [
        [nil, nil], [0, 0], [nil, target], [0, target],
        [target, nil], [target, 0], [target, other], [target, target],
        [selfPID, selfPID],
      ]
      for isFile in [false, true] {
        stage = isFile ? "file destinations" : "immediate destinations"
        print("Paste destination stage: \(stage)")
        for mode in [WriteMode.normal, .plainText] {
          for sequence in targets {
            await check(id: isFile ? fileID : textID, mode: mode, trusted: true,
                        sequence: sequence, isFile: isFile, store: store,
                        text: text, file: file)
          }
        }
        stage = isFile ? "file copy fallbacks" : "immediate copy fallbacks"
        print("Paste destination stage: \(stage)")
        for mode in [WriteMode.normal, .plainText, .copyOnly] {
          for trusted in [false, true] where mode == .copyOnly || !trusted {
            await check(id: isFile ? fileID : textID, mode: mode, trusted: trusted,
                        sequence: [target, other], isFile: isFile, store: store,
                        text: text, file: file)
          }
        }
      }
      // All file checks share one observation window, with a separate board per case.
      try await Task.sleep(for: .seconds(checkerDeadline + 0.25))
      for check in delayedChecks { check() }
      delayedChecks.removeAll()
    } catch {
      failures += 1
      print("Paste destination failed stage: \(stage)")
      for check in delayedChecks { check() }
      delayedChecks.removeAll()
    }
    print("Paste destination totals: \(cases) cases, \(failures) failures")
    if failures != 0 { exit(1) }
  }

  private static func check(
    id: ItemID, mode: WriteMode, trusted: Bool, sequence: [pid_t?], isFile: Bool,
    store: ClipStore, text: String, file: URL
  ) async {
    cases += 1
    let caseNumber = cases
    let caseStage = stage
    let board = NSPasteboard(name: NSPasteboard.Name("org.example.orbit.test." + UUID().uuidString))
    let failuresBefore = failures
    func require(_ condition: Bool) { if !condition { failures += 1 } }
    board.clearContents()
    board.setString("Synthetic prior value", forType: .string)
    let before = board.changeCount
    let automatic = mode != .copyOnly && trusted
    var destination = sequence[0]
    var reads = 0
    var posts = 0
    var completions = 0
    var outcome: Paster.Outcome?
    // Hold file preparation until after paste returns; no scheduling race or disk lookup.
    let release = DispatchSemaphore(value: 0)
    let checker = FileLinkChecker(status: { _ in
      guard release.wait(timeout: .now() + checkerDeadline + 1) == .success else { return .unavailable }
      return .present
    }, deadline: checkerDeadline)
    Paster.paste(id, mode: mode, store: store, decision: PasteDecision { trusted },
                 pasteboard: board, files: checker, frontmostApp: {
      reads += 1
      return isFile ? destination : sequence[min(reads - 1, sequence.count - 1)]
    }, postCommandV: { posts += 1 }) {
      completions += 1
      outcome = $0
    }
    require(isFile ? completions == 0 : completions == 1)
    if isFile {
      require(reads == (automatic ? 1 : 0))
      destination = sequence[1]
    }
    release.signal()
    let deadline = ContinuousClock.now + .seconds(checkerDeadline + 1)
    while completions == 0 && ContinuousClock.now < deadline {
      do { try await Task.sleep(for: .milliseconds(5)) } catch { failures += 1; break }
    }
    let stable = sequence[0].map {
      $0 > 0 && $0 != ProcessInfo.processInfo.processIdentifier && sequence[1] == $0
    } ?? false
    let expected: Paster.Outcome
    if mode == .copyOnly {
      expected = .init(result: .copiedOnly)
    } else if !trusted {
      expected = .init(result: .copiedOnlyWithHint(PasteDecision.missingAccessibilityHint))
    } else if stable {
      expected = .init(result: .pasted)
    } else {
      expected = .init(result: .copiedOnly,
                       notice: .init(title: "Copied.", detail: "Press ⌘V to paste."))
    }
    require(outcome == expected && outcome?.didWrite == true)
    require(posts == (automatic && stable ? 1 : 0))
    require(automatic ? reads >= 1 : reads == 0)
    if automatic && stable { require(reads == 2) }
    require(board.changeCount > before)
    if isFile {
      require(board.pasteboardItems?.count == 1)
      require(board.data(forType: .fileURL) == file.dataRepresentation)
    } else {
      require(board.string(forType: .string) == text)
    }
    let written = board.changeCount
    let posted = posts
    // Retain each board until every injected deadline has passed.
    delayedChecks.append {
      let beforeLateCheck = failures
      require(completions == 1 && board.changeCount == written && posts == posted)
      if failures != beforeLateCheck {
        print("Paste destination failed stage: \(caseStage), case \(caseNumber)")
      }
      board.releaseGlobally()
    }
    if failures != failuresBefore { print("Paste destination failed stage: \(stage), case \(cases)") }
  }
}
