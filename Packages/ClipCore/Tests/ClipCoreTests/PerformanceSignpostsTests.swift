import ClipCore
import Foundation
import Testing

@Suite("B04 and B08 performance signposts (issue 133)")
struct PerformanceSignpostsTests {
  private final class RecordingSink: PerformanceSignpostSink {
    struct Event: Equatable {
      enum Kind: Equatable { case begin, end(String?) }
      let id: Int
      let name: PerformanceSignposts.IntervalName
      let kind: Kind
    }

    private var nextID = 1
    private(set) var openIDs: Set<Int> = []
    private(set) var events: [Event] = []

    func begin(_ name: PerformanceSignposts.IntervalName) -> Int {
      let id = nextID
      nextID += 1
      openIDs.insert(id)
      events.append(Event(id: id, name: name, kind: .begin))
      return id
    }

    func end(_ name: PerformanceSignposts.IntervalName, _ token: Int, message: String?) {
      let removed = openIDs.remove(token) != nil
      #expect(removed, "signpost interval \(token) ended without an open begin or ended more than once")
      events.append(Event(id: token, name: name, kind: .end(message)))
    }
  }

  @Test("B04 HotkeyPanelsVisible starts only on fresh open and never on repeat press or hover promotion")
  func hotkeyOpenSignpostOnlyBeginsOnFreshOpen() {
    let sink = RecordingSink()
    let coordinator = PerformanceSignpostCoordinator(sink: sink)

    // Repeat press while panels are already open must NOT begin B04.
    let repeatToken = coordinator.beginHotkeyOpenIfNeeded(panelIsOpen: true, isHoverMode: false, hasScreen: true)
    #expect(repeatToken == nil)
    coordinator.endHotkeyOpen(repeatToken)

    // Promoting hover-opened panels to keyboard mode must NOT begin B04.
    let hoverToken = coordinator.beginHotkeyOpenIfNeeded(panelIsOpen: true, isHoverMode: true, hasScreen: true)
    #expect(hoverToken == nil)
    coordinator.endHotkeyOpen(hoverToken)

    // No screen available must NOT begin B04.
    let noScreenToken = coordinator.beginHotkeyOpenIfNeeded(panelIsOpen: false, isHoverMode: false, hasScreen: false)
    #expect(noScreenToken == nil)
    coordinator.endHotkeyOpen(noScreenToken)

    #expect(sink.events.isEmpty)
    #expect(sink.openIDs.isEmpty)

    // Fresh open from closed state begins HotkeyPanelsVisible once and ends it once.
    let freshToken = coordinator.beginHotkeyOpenIfNeeded(panelIsOpen: false, isHoverMode: false, hasScreen: true)
    #expect(freshToken != nil)
    #expect(sink.openIDs.count == 1)
    coordinator.endHotkeyOpen(freshToken)

    #expect(sink.openIDs.isEmpty)
    #expect(sink.events == [
      RecordingSink.Event(id: 1, name: .hotkeyPanelsVisible, kind: .begin),
      RecordingSink.Event(id: 1, name: .hotkeyPanelsVisible, kind: .end(nil)),
    ])
  }

  @Test("B08 PastePosted closes exactly once for every paste outcome and tags non-pasted outcomes distinctly")
  func pastePostedClosesOnceForEveryOutcome() {
    let sink = RecordingSink()
    let coordinator = PerformanceSignpostCoordinator(sink: sink)

    for outcome in PerformanceSignposts.PasteOutcome.allCases {
      let returned = coordinator.measurePaste {
        (result: outcome.rawValue, outcome: outcome)
      }
      #expect(returned == outcome.rawValue)
    }

    #expect(sink.openIDs.isEmpty, "every PastePosted interval must close")
    #expect(sink.events.count == PerformanceSignposts.PasteOutcome.allCases.count * 2)

    let endMessages = sink.events.compactMap { event -> String? in
      if case .end(let message) = event.kind { return message }
      return nil
    }
    #expect(endMessages == [
      "outcome=posted",
      "outcome=copied_only",
      "outcome=copied_only_missing_accessibility",
      "outcome=failed",
    ])
    #expect(Set(endMessages).count == PerformanceSignposts.PasteOutcome.allCases.count)

    // Only `.posted` counts toward the B08 fast-paste budget.
    #expect(PerformanceSignposts.PasteOutcome.posted.countsAsFastPaste == true)
    #expect(PerformanceSignposts.PasteOutcome.copiedOnly.countsAsFastPaste == false)
    #expect(PerformanceSignposts.PasteOutcome.copiedOnlyMissingAccessibility.countsAsFastPaste == false)
    #expect(PerformanceSignposts.PasteOutcome.failed.countsAsFastPaste == false)
  }

  @Test("PasteDecision outcomes map cleanly to distinct PastePosted signpost outcomes without item data")
  func pasteDecisionMapsToPrivacySafeSignpostOutcomes() {
    #expect(PerformanceSignposts.subsystem == "com.sunnybagal.orbit")
    #expect(PerformanceSignposts.category == "performance")

    let trusted = PasteDecision { true }
    let untrusted = PasteDecision { false }

    func map(_ decision: PasteDecision.Outcome) -> PerformanceSignposts.PasteOutcome {
      switch decision {
      case .postCommandV: .posted
      case .copyOnly: .copiedOnly
      case .copyOnlyWithHint: .copiedOnlyMissingAccessibility
      }
    }

    #expect(map(trusted.resolve(mode: .normal)) == .posted)
    #expect(map(trusted.resolve(mode: .plainText)) == .posted)
    #expect(map(trusted.resolve(mode: .copyOnly)) == .copiedOnly)
    #expect(map(untrusted.resolve(mode: .normal)) == .copiedOnlyMissingAccessibility)
    #expect(map(untrusted.resolve(mode: .copyOnly)) == .copiedOnly)

    // Privacy: interval names and outcome messages are static identifiers with no item data.
    for outcome in PerformanceSignposts.PasteOutcome.allCases {
      #expect(outcome.endMessage.hasPrefix("outcome="))
      #expect(!outcome.endMessage.contains(" "))
    }
  }
}
