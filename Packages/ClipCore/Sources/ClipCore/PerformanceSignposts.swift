import Foundation

/// Signpost interval names, gating rules, and outcome tagging for the B04, B05, B07, and B08 budgets
/// under `OSSignposter(subsystem: "com.sunnybagal.orbit", category: "performance")`.
///
/// Privacy: interval names and end messages carry no query text, item IDs, titles, or clipboard bytes.
public enum PerformanceSignposts {
  public static let subsystem = "com.sunnybagal.orbit"
  public static let category = "performance"

  public enum IntervalName: String, Equatable, Sendable {
    case hotkeyPanelsVisible = "HotkeyPanelsVisible"
    case hoverPanelsVisible = "HoverPanelsVisible"
    case searchResultsShown = "SearchResultsShown"
    case pastePosted = "PastePosted"
  }

  public enum SearchOutcome: String, Sendable {
    case shown, superseded, cancelled, failed
  }

  /// Outcome recorded on the `PastePosted` end event (`outcome=<rawValue>`).
  /// Only `.posted` (⌘V `CGEvent` actually posted) counts toward the B08 fast-paste budget.
  public enum PasteOutcome: String, CaseIterable, Equatable, Sendable {
    case posted = "posted"
    case copiedOnly = "copied_only"
    case copiedOnlyMissingAccessibility = "copied_only_missing_accessibility"
    case failed = "failed"

    public var countsAsFastPaste: Bool {
      self == .posted
    }

    public var endMessage: String {
      "outcome=\(rawValue)"
    }
  }

  /// End outcome for a `PastePosted` interval begun at user commit (Return, click,
  /// context menu, or quick-slot chord), including capture-wait completions and non-paste ends.
  ///
  /// Only `.posted` counts toward the immediate B08 fast-paste budget; `.postedAfterCaptureWait`
  /// is tagged separately so the benchmark gate can report both without dropping the wait.
  public enum PasteActivationOutcome: String, CaseIterable, Equatable, Sendable {
    case posted = "posted"
    case postedAfterCaptureWait = "posted_after_capture_wait"
    case copiedOnly = "copied_only"
    case copiedOnlyAfterCaptureWait = "copied_only_after_capture_wait"
    case copiedOnlyMissingAccessibility = "copied_only_missing_accessibility"
    case copiedOnlyMissingAccessibilityAfterCaptureWait = "copied_only_missing_accessibility_after_capture_wait"
    case failed = "failed"
    case failedAfterCaptureWait = "failed_after_capture_wait"
    case captureWaitTimedOut = "capture_wait_timed_out"
    case captureWaitFailed = "capture_wait_failed"
    case captureWaitCancelled = "capture_wait_cancelled"
    case cancelled = "cancelled"

    public var countsAsFastPaste: Bool {
      self == .posted
    }

    public var endMessage: String {
      "outcome=\(rawValue)"
    }

    public static func from(_ outcome: PasteOutcome, waitedForCapture: Bool) -> Self {
      switch (outcome, waitedForCapture) {
      case (.posted, false): .posted
      case (.posted, true): .postedAfterCaptureWait
      case (.copiedOnly, false): .copiedOnly
      case (.copiedOnly, true): .copiedOnlyAfterCaptureWait
      case (.copiedOnlyMissingAccessibility, false): .copiedOnlyMissingAccessibility
      case (.copiedOnlyMissingAccessibility, true): .copiedOnlyMissingAccessibilityAfterCaptureWait
      case (.failed, false): .failed
      case (.failed, true): .failedAfterCaptureWait
      }
    }
  }

  /// B04 begins only when the global hotkey performs a fresh open from closed state on a screen —
  /// never when promoting already-visible hover panels or moving selection on a repeat hotkey press.
  public static func shouldBeginHotkeyOpen(
    panelIsOpen: Bool,
    isHoverMode: Bool,
    hasScreen: Bool
  ) -> Bool {
    !panelIsOpen && !isHoverMode && hasScreen
  }
}

/// Injectable signpost sink so SwiftPM tests verify exact begin/end pairing and outcome tagging
/// while the app binds directly to `OSSignposter`.
public protocol PerformanceSignpostSink {
  associatedtype Token
  func begin(_ name: PerformanceSignposts.IntervalName) -> Token
  func end(_ name: PerformanceSignposts.IntervalName, _ token: Token, message: String?)
}

/// Coordinates performance intervals at their interaction boundaries, with no background work.
///
/// Not thread-safe: use from one thread (the app's main thread), matching `PasteGate`.
public final class PerformanceSignpostCoordinator<Sink: PerformanceSignpostSink> {
  /// A hover whose dwell has fired. An abandoned open still produces a tagged end event.
  public final class HoverOpen {
    private let sink: Sink
    private var token: Sink.Token?

    fileprivate init(sink: Sink, token: Sink.Token) {
      self.sink = sink
      self.token = token
    }

    deinit { end(panelsVisible: false) }

    public func end(panelsVisible: Bool) {
      guard let token else { return }
      self.token = nil
      let message = panelsVisible ? "outcome=visible" : "outcome=cancelled"
      sink.end(.hoverPanelsVisible, token, message: message)
    }
  }

  /// An in-flight `PastePosted` interval begun when the user commits a paste.
  /// Guarantees the interval ends at most once via `end(_:)`, and at least once on deinit.
  public final class PasteActivation {
    private let sink: Sink
    private var token: Sink.Token?
    public private(set) var waitedForCapture: Bool

    fileprivate init(sink: Sink, token: Sink.Token, waitedForCapture: Bool = false) {
      self.sink = sink
      self.token = token
      self.waitedForCapture = waitedForCapture
    }

    deinit {
      if let token {
        let fallback: PerformanceSignposts.PasteActivationOutcome =
          waitedForCapture ? .captureWaitCancelled : .cancelled
        sink.end(.pastePosted, token, message: fallback.endMessage)
      }
    }

    fileprivate func markWaitedForCapture() {
      waitedForCapture = true
    }

    public func end(_ outcome: PerformanceSignposts.PasteOutcome) {
      end(with: PerformanceSignposts.PasteActivationOutcome.from(outcome, waitedForCapture: waitedForCapture))
    }

    public func end(with outcome: PerformanceSignposts.PasteActivationOutcome) {
      guard let token else { return }
      self.token = nil
      sink.end(.pastePosted, token, message: outcome.endMessage)
    }
  }

  private let sink: Sink
  private var waitingReturn: PasteActivation?
  private var searchToken: Sink.Token?

  public var hasPendingSearch: Bool { searchToken != nil }

  public init(sink: Sink) {
    self.sink = sink
  }

  deinit { endSearch(.cancelled) }

  /// Begins `HotkeyPanelsVisible` only for a fresh open from closed state.
  public func beginHotkeyOpenIfNeeded(
    panelIsOpen: Bool,
    isHoverMode: Bool,
    hasScreen: Bool
  ) -> Sink.Token? {
    guard PerformanceSignposts.shouldBeginHotkeyOpen(
      panelIsOpen: panelIsOpen,
      isHoverMode: isHoverMode,
      hasScreen: hasScreen
    ) else {
      return nil
    }
    return sink.begin(.hotkeyPanelsVisible)
  }

  /// Ends a previously opened `HotkeyPanelsVisible` interval once panels are on screen.
  public func endHotkeyOpen(_ token: Sink.Token?) {
    guard let token else { return }
    sink.end(.hotkeyPanelsVisible, token, message: nil)
  }

  public func beginHoverOpen() -> HoverOpen {
    HoverOpen(sink: sink, token: sink.begin(.hoverPanelsVisible))
  }

  /// Call for each committed query change before queuing or applying its results.
  public func beginSearch() {
    endSearch(.superseded)
    searchToken = sink.begin(.searchResultsShown)
  }

  public func endSearch(_ outcome: PerformanceSignposts.SearchOutcome) {
    guard let token = searchToken else { return }
    searchToken = nil
    sink.end(.searchResultsShown, token, message: "outcome=\(outcome.rawValue)")
  }

  /// Begins a `PastePosted` interval at the user-commit boundary (click, context menu,
  /// quick-slot chord, or Return) so lookup and paste work are included in the measurement.
  public func beginPaste() -> PasteActivation {
    PasteActivation(sink: sink, token: sink.begin(.pastePosted))
  }

  /// Begins `PastePosted` immediately when Return is pressed, before any `PasteGate` capture wait.
  /// If a previous Return was waiting, closes that superseded interval before beginning the new one.
  @discardableResult
  public func returnPressed(
    gate: PasteGate,
    userHasMoved: Bool,
    onReady: @escaping (PasteActivation) -> Void
  ) -> PasteGate.Decision {
    if let superseded = waitingReturn {
      waitingReturn = nil
      superseded.end(with: .captureWaitCancelled)
    }

    let activation = beginPaste()
    let decision = gate.returnPressed(userHasMoved: userHasMoved) { [weak self] in
      if let self, self.waitingReturn === activation {
        self.waitingReturn = nil
      }
      onReady(activation)
    }
    if decision == .waiting {
      activation.markWaitedForCapture()
      waitingReturn = activation
    }
    return decision
  }

  /// Cancels any waiting Return because `returnWaitLimit` expired, closing its interval once
  /// with `outcome=capture_wait_timed_out`. Returns whether `gate` had a waiting Return.
  @discardableResult
  public func timeoutWaitingReturn(gate: PasteGate?) -> Bool {
    let cancelled = gate?.cancelWaiting() ?? false
    if let waiting = waitingReturn {
      waitingReturn = nil
      waiting.end(with: .captureWaitTimedOut)
    }
    return cancelled
  }

  /// Ends a waiting Return's interval with `outcome=capture_wait_failed` when an in-flight
  /// capture fails and drops the waiting Return (`PasteGate.FinishResult.droppedWaitingReturn`).
  public func failWaitingReturn() {
    guard let waiting = waitingReturn else { return }
    waitingReturn = nil
    waiting.end(with: .captureWaitFailed)
  }

  /// Cancels any waiting Return (Esc, panel close, search edit, clear history), closing its
  /// interval once with `outcome=capture_wait_cancelled`. Returns whether `gate` had a waiting Return.
  @discardableResult
  public func cancelWaitingReturn(gate: PasteGate?) -> Bool {
    let cancelled = gate?.cancelWaiting() ?? false
    if let waiting = waitingReturn {
      waitingReturn = nil
      waiting.end(with: .captureWaitCancelled)
    }
    return cancelled
  }

  /// Measures a paste activation in a `PastePosted` interval that closes exactly once with
  /// an explicit `outcome=<...>` tag so non-pasted outcomes never count as fast pastes.
  @discardableResult
  public func measurePaste<Result>(
    _ perform: () -> (result: Result, outcome: PerformanceSignposts.PasteOutcome)
  ) -> Result {
    let activation = beginPaste()
    let (result, outcome) = perform()
    activation.end(outcome)
    return result
  }
}
