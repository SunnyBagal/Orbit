import ClipCore
import Foundation
import Testing

@Suite("B08 PastePosted capture-wait and commit-boundary signposts (issue 133)")
struct PasteActivationSignpostsTests {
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
    var onEvent: ((Event) -> Void)?

    func begin(_ name: PerformanceSignposts.IntervalName) -> Int {
      let id = nextID
      nextID += 1
      openIDs.insert(id)
      let event = Event(id: id, name: name, kind: .begin)
      events.append(event)
      onEvent?(event)
      return id
    }

    func end(_ name: PerformanceSignposts.IntervalName, _ token: Int, message: String?) {
      let removed = openIDs.remove(token) != nil
      #expect(removed, "signpost interval \(token) ended without an open begin or ended more than once")
      let event = Event(id: token, name: name, kind: .end(message))
      events.append(event)
      onEvent?(event)
    }
  }

  @Test("B08 Return waiting on an in-flight capture begins PastePosted before the wait and closes once with posted_after_capture_wait")
  func waitingReturnBeginsBeforeCaptureWaitAndEndsWithWaitTag() {
    let sink = RecordingSink()
    var trace: [String] = []
    sink.onEvent = { event in
      switch event.kind {
      case .begin: trace.append("begin:\(event.id)")
      case .end(let msg): trace.append("end:\(event.id):\(msg ?? "")")
      }
    }
    let coordinator = PerformanceSignpostCoordinator(sink: sink)
    let gate = PasteGate()

    gate.captureStarted()
    var onReadyRan = false
    let decision = coordinator.returnPressed(gate: gate, userHasMoved: false) { activation in
      onReadyRan = true
      #expect(activation.waitedForCapture == true)
      // Simulates paste() calling close() -> cancelWaitingReturn(gate:) while active paste is running:
      // must NOT cancel or end the already-handed-off PastePosted interval.
      #expect(coordinator.cancelWaitingReturn(gate: gate) == false)
      #expect(sink.openIDs == [1])
      trace.append("paste_executed")
      activation.end(.posted)
      // Defensive second end must be a no-op.
      activation.end(.posted)
    }

    // Critical invariant: PastePosted MUST already be open while waiting on the capture.
    // Moving the signpost begin back after the wait (e.g. inside paste()) fails here.
    #expect(decision == .waiting)
    #expect(gate.isWaiting == true)
    #expect(onReadyRan == false)
    #expect(sink.openIDs == [1])
    #expect(sink.events == [
      RecordingSink.Event(id: 1, name: .pastePosted, kind: .begin),
    ])

    trace.append("capture_finishing")
    let finishResult = gate.captureFinished(failed: false)
    #expect(finishResult == .ranWaitingReturn)
    #expect(onReadyRan == true)
    #expect(sink.openIDs.isEmpty)
    #expect(sink.events == [
      RecordingSink.Event(id: 1, name: .pastePosted, kind: .begin),
      RecordingSink.Event(id: 1, name: .pastePosted, kind: .end("outcome=posted_after_capture_wait")),
    ])
    #expect(trace == [
      "begin:1",
      "capture_finishing",
      "paste_executed",
      "end:1:outcome=posted_after_capture_wait",
    ])
  }

  @Test("B08 waiting Return timeout, capture failure, cancel and superseding Return each close PastePosted once with distinct outcomes")
  func waitingReturnNonPasteEndsCloseExactlyOnce() {
    let sink = RecordingSink()
    let coordinator = PerformanceSignpostCoordinator(sink: sink)
    let gate = PasteGate()

    // 1. Timeout: returnWaitLimit expires while waiting on capture.
    gate.captureStarted()
    let d1 = coordinator.returnPressed(gate: gate, userHasMoved: false) { _ in
      Issue.record("timed-out Return must not run")
    }
    #expect(d1 == .waiting)
    #expect(sink.openIDs == [1])
    #expect(coordinator.timeoutWaitingReturn(gate: gate) == true)
    #expect(coordinator.timeoutWaitingReturn(gate: gate) == false)
    #expect(gate.isWaiting == false)
    #expect(sink.openIDs.isEmpty)
    _ = gate.captureFinished(failed: false)

    // 2. Capture failure: onWaitingReturnDropped fires.
    gate.captureStarted()
    let d2 = coordinator.returnPressed(gate: gate, userHasMoved: false) { _ in
      Issue.record("dropped Return must not run")
    }
    #expect(d2 == .waiting)
    #expect(sink.openIDs == [2])
    #expect(gate.captureFinished(failed: true) == .droppedWaitingReturn)
    coordinator.failWaitingReturn()
    coordinator.failWaitingReturn()
    #expect(sink.openIDs.isEmpty)

    // 3. Explicit cancel (Esc / close / search edit / clear).
    gate.captureStarted()
    let d3 = coordinator.returnPressed(gate: gate, userHasMoved: false) { _ in
      Issue.record("cancelled Return must not run")
    }
    #expect(d3 == .waiting)
    #expect(sink.openIDs == [3])
    #expect(coordinator.cancelWaitingReturn(gate: gate) == true)
    #expect(sink.openIDs.isEmpty)
    _ = gate.captureFinished(failed: false)

    // 4. Superseded by a second Return while still waiting.
    gate.captureStarted()
    _ = coordinator.returnPressed(gate: gate, userHasMoved: false) { _ in
      Issue.record("superseded Return must not run")
    }
    #expect(sink.openIDs == [4])
    _ = coordinator.returnPressed(gate: gate, userHasMoved: false) { activation in
      #expect(activation.waitedForCapture == true)
      activation.end(.copiedOnly)
    }
    #expect(sink.openIDs == [5])
    #expect(gate.captureFinished(failed: false) == .ranWaitingReturn)
    #expect(sink.openIDs.isEmpty)

    let endMessages = sink.events.compactMap { event -> String? in
      if case .end(let message) = event.kind { return message }
      return nil
    }
    #expect(endMessages == [
      "outcome=capture_wait_timed_out",
      "outcome=capture_wait_failed",
      "outcome=capture_wait_cancelled",
      "outcome=capture_wait_cancelled",
      "outcome=copied_only_after_capture_wait",
    ])
  }

  @Test("B08 immediate commit begins PastePosted before store lookup and closes cleanly across all activation outcomes")
  func immediateCommitBeginsBeforeLookupAndOutcomesArePrivacySafe() {
    let sink = RecordingSink()
    var trace: [String] = []
    sink.onEvent = { event in
      switch event.kind {
      case .begin: trace.append("begin:\(event.id)")
      case .end(let msg): trace.append("end:\(event.id):\(msg ?? "")")
      }
    }
    let coordinator = PerformanceSignpostCoordinator(sink: sink)
    let gate = PasteGate()

    // Direct commit (click, context menu, quick-slot, or search Return): begins before lookup.
    let direct = coordinator.beginPaste()
    trace.append("store_summary_lookup")
    direct.end(.posted)
    #expect(trace == [
      "begin:1",
      "store_summary_lookup",
      "end:1:outcome=posted",
    ])

    // Immediate Return with no capture in flight: begins before onReady lookup, waitedForCapture == false.
    let immediate = coordinator.returnPressed(gate: gate, userHasMoved: false) { activation in
      #expect(activation.waitedForCapture == false)
      #expect(sink.openIDs == [2])
      activation.end(.posted)
    }
    #expect(immediate == .now)
    #expect(sink.openIDs.isEmpty)

    // Return after user moved selection while capture is in flight does not wait.
    gate.captureStarted()
    let moved = coordinator.returnPressed(gate: gate, userHasMoved: true) { activation in
      #expect(activation.waitedForCapture == false)
      activation.end(.copiedOnlyMissingAccessibility)
    }
    #expect(moved == .now)
    _ = gate.captureFinished(failed: false)

    // Unfinished activation dropped before explicit end closes automatically via deinit.
    var dropped: PerformanceSignpostCoordinator<RecordingSink>.PasteActivation? = coordinator.beginPaste()
    #expect(dropped != nil)
    #expect(sink.openIDs == [4])
    dropped = nil
    #expect(sink.openIDs.isEmpty)

    let endMessages = sink.events.compactMap { event -> String? in
      if case .end(let message) = event.kind { return message }
      return nil
    }
    #expect(endMessages == [
      "outcome=posted",
      "outcome=posted",
      "outcome=copied_only_missing_accessibility",
      "outcome=cancelled",
    ])

    // Gate contract: every PasteActivationOutcome has a unique, static, space-free outcome=<...> tag,
    // and only immediate .posted counts toward the immediate fast-paste budget.
    let allMessages = PerformanceSignposts.PasteActivationOutcome.allCases.map(\.endMessage)
    #expect(Set(allMessages).count == PerformanceSignposts.PasteActivationOutcome.allCases.count)
    for outcome in PerformanceSignposts.PasteActivationOutcome.allCases {
      #expect(outcome.endMessage.hasPrefix("outcome="))
      #expect(!outcome.endMessage.contains(" "))
      #expect(outcome.countsAsFastPaste == (outcome == .posted))
    }
  }
}
