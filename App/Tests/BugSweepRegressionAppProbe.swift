import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import ServiceManagement

/// Synthetic regression probe for T75/T78 bug sweep.
/// Never presents a window, never reads or writes the general pasteboard, never touches SMAppService.
@main
@MainActor
enum BugSweepRegressionAppProbe {
  struct Failure: Error {}

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var passed = 0
    let checks: [(String, () async throws -> Void)] = [
      ("T75-01-search-trim", searchWhitespace),
    ]
    for (name, check) in checks {
      do {
        try await check()
        passed += 1
        print("BugSweep app check=\(name) status=pass")
      } catch {
        // Outcome categories only: no synthetic payloads, item identifiers, or filesystem paths.
        print("BugSweep app check=\(name) status=fail")
      }
    }
    let visibleWindows = NSApp.windows.filter(\.isVisible).count
    print("BugSweep app regressions: passed=\(passed) total=\(checks.count) visibleWindows=\(visibleWindows)")
    exit(passed == checks.count && visibleWindows == 0 ? 0 : 1)
  }

  static func require(_ condition: Bool) throws {
    guard condition else { throw Failure() }
  }

  static func searchWhitespace() async throws {
    let search = SearchInteraction { _, _, _ in throw Failure() }
    search.setQuery(" \n\t ")
    try require(search.query.isEmpty && !search.isLoading)
    try require(search.returnAction(selected: nil) == .history)

    let trimmedSearch = SearchInteraction { _, _, _ in SearchResultPage() }
    trimmedSearch.setQuery("  alpha  ")
    try require(trimmedSearch.query == "alpha")
    trimmedSearch.setQuery("alpha ")
    try require(trimmedSearch.query == "alpha")
  }
}
