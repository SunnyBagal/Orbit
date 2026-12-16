import AppKit
import ClipCore
import ClipCoreTestSupport

/// Panel motion (T85b): a search keeps the rows on screen until its answer arrives, and the kept
/// rows dim and are labelled only while that answer is late. Synthetic rows only.
@main
@MainActor
enum PanelMotionAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verifyKeptRows()
      print("Object constancy: rows stay until the new page arrives, nothing acts on them meanwhile, a cleared query drops them.")
      try await verifyDim()
      print("Signifier: kept rows dim to 0.55 with a label, restored with the old label; an empty list never dims.")
    } catch {
      print("PanelMotionAppProbe failed: \(error)")
      exit(1)
    }
  }

  static func verifyKeptRows() async throws {
    let first = SearchMatch(id: ItemID("first"), title: "First", copiedAt: Date(timeIntervalSince1970: 2))
    let second = SearchMatch(id: ItemID("second"), title: "Second", copiedAt: Date(timeIntervalSince1970: 1))
    let gate = DispatchSemaphore(value: 0)
    let session = SearchInteraction { query, panel, _ in
      guard panel == .text else { return SearchResultPage() }
      if query == "ab" { return SearchResultPage(unpinned: [first]) }
      _ = gate.wait(timeout: .now() + 3)
      return SearchResultPage(unpinned: [second])
    }
    var updates = 0
    session.onUpdate = { _ in updates += 1 }

    session.setQuery("ab")
    try await eventually("first search did not answer") { !session.isLoading }
    try require(session.page(in: .text).unpinned.map(\.id) == [first.id], "first answer missing")

    session.setQuery("abc")
    try require(session.isLoading, "second search should be loading")
    try require(session.page(in: .text).unpinned.map(\.id) == [first.id],
                "rows must stay while the next search is loading")
    try require(session.returnAction(selected: first.id) == .ignore, "Return must ignore kept rows while loading")
    try require(!session.canTurnPage(.text, forward: true), "paging must be off while loading")

    gate.signal()
    try await eventually("second search did not answer") { !session.isLoading }
    try require(session.page(in: .text).unpinned.map(\.id) == [second.id], "new answer must replace the kept rows")

    session.setQuery("")
    try require(session.page(in: .text).unpinned.isEmpty, "a cleared query must drop the rows")
    try require(session.returnAction(selected: nil) == .history, "empty query returns to history")
  }

  static func verifyDim() async throws {
    let folder = try makeTemporaryStoreDirectory("panel-motion-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let match = SearchMatch(id: ItemID("row"), title: "Synthetic row", copiedAt: Date(timeIntervalSince1970: 1))
    let bounds = NSRect(x: 0, y: 0, width: 440, height: 360)

    let list = TextListController(store: store)
    list.scrollView.frame = bounds
    let grid = ImageGridController(store: store, thumbnailEvictionDelay: 0.05)
    grid.scrollView.frame = bounds
    list.scrollView.setAccessibilityLabel("History")

    // Empty list: no dim, no label.
    list.setStale(true)
    try require(!list.isStale && list.scrollView.alphaValue == 1, "an empty list must not dim")

    list.showSearch(SearchResultPage(unpinned: [match]))
    list.setStale(true)
    try require(list.isStale && list.scrollView.alphaValue == 0.55, "kept rows must dim to 0.55")
    try require(list.scrollView.accessibilityLabel() == "Search still running", "dimmed list must be labelled")
    list.setStale(true)
    list.setStale(false)
    try require(!list.isStale && list.scrollView.alphaValue == 1, "answer must restore full opacity")
    try require(list.scrollView.accessibilityLabel() == "History", "answer must restore the previous label")

    grid.setStale(true)
    try require(!grid.isStale && grid.scrollView.alphaValue == 1, "an empty grid must not dim")
  }

  static func eventually(_ message: String, timeout: TimeInterval = 3, condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw Failure(description: message)
  }
}
