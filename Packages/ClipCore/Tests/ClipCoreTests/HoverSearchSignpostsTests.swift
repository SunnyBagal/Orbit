import ClipCore
import Testing

@Suite("B05 hover and B07 search signposts")
struct HoverSearchSignpostsTests {
  private final class RecordingSink: PerformanceSignpostSink {
    enum Event: Equatable {
      case begin(PerformanceSignposts.IntervalName, Int)
      case end(PerformanceSignposts.IntervalName, Int, String?)
    }

    private(set) var events: [Event] = []
    private var nextID = 0

    func begin(_ name: PerformanceSignposts.IntervalName) -> Int {
      nextID += 1
      events.append(.begin(name, nextID))
      return nextID
    }

    func end(_ name: PerformanceSignposts.IntervalName, _ token: Int, message: String?) {
      events.append(.end(name, token, message))
    }
  }

  @Test("Hover records visibility once and closes an abandoned open as cancelled")
  func hoverEndsOnce() {
    let sink = RecordingSink()
    let coordinator = PerformanceSignpostCoordinator(sink: sink)
    #expect(sink.events.isEmpty)

    let visible = coordinator.beginHoverOpen()
    visible.end(panelsVisible: true)
    visible.end(panelsVisible: false)
    let prevented = coordinator.beginHoverOpen()
    prevented.end(panelsVisible: false)
    prevented.end(panelsVisible: true)
    do {
      let abandoned = coordinator.beginHoverOpen()
      withExtendedLifetime(abandoned) {}
    }

    #expect(sink.events == [
      .begin(.hoverPanelsVisible, 1), .end(.hoverPanelsVisible, 1, "outcome=visible"),
      .begin(.hoverPanelsVisible, 2), .end(.hoverPanelsVisible, 2, "outcome=cancelled"),
      .begin(.hoverPanelsVisible, 3), .end(.hoverPanelsVisible, 3, "outcome=cancelled"),
    ])
  }

  @Test("A new edit ends the previous search before timing the next one")
  func searchSupersedesPendingEdit() {
    let sink = RecordingSink()
    let coordinator = PerformanceSignpostCoordinator(sink: sink)
    coordinator.endSearch(.shown)
    #expect(!coordinator.hasPendingSearch)
    #expect(sink.events.isEmpty)

    coordinator.beginSearch()
    #expect(coordinator.hasPendingSearch)
    coordinator.beginSearch()
    coordinator.beginSearch()
    coordinator.endSearch(.shown)
    coordinator.endSearch(.cancelled)

    #expect(!coordinator.hasPendingSearch)
    #expect(sink.events == [
      .begin(.searchResultsShown, 1), .end(.searchResultsShown, 1, "outcome=superseded"),
      .begin(.searchResultsShown, 2), .end(.searchResultsShown, 2, "outcome=superseded"),
      .begin(.searchResultsShown, 3), .end(.searchResultsShown, 3, "outcome=shown"),
    ])
  }

  @Test("Failed, closed, and abandoned searches end once with their outcome")
  func searchFailureAndCancellation() {
    let sink = RecordingSink()
    do {
      let coordinator = PerformanceSignpostCoordinator(sink: sink)
      coordinator.beginSearch()
      coordinator.endSearch(.failed)
      coordinator.beginSearch()
      coordinator.endSearch(.cancelled)
      coordinator.endSearch(.shown)
      coordinator.beginSearch()
      withExtendedLifetime(coordinator) {}
    }

    #expect(sink.events == [
      .begin(.searchResultsShown, 1), .end(.searchResultsShown, 1, "outcome=failed"),
      .begin(.searchResultsShown, 2), .end(.searchResultsShown, 2, "outcome=cancelled"),
      .begin(.searchResultsShown, 3), .end(.searchResultsShown, 3, "outcome=cancelled"),
    ])
  }
}
