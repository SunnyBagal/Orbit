import Foundation

/// Signpost interval names, gating rules, and outcome tagging for B04 (`HotkeyPanelsVisible`)
/// and B08 (`PastePosted`) under `OSSignposter(subsystem: "com.sunnybagal.orbit", category: "performance")`
/// (SPEC budgets B4, B8; issue 133).
///
/// Privacy: interval names and end messages carry zero item IDs, titles, or clipboard bytes.
public enum PerformanceSignposts {
  public static let subsystem = "com.sunnybagal.orbit"
  public static let category = "performance"

  public enum IntervalName: String, Equatable, Sendable {
    case hotkeyPanelsVisible = "HotkeyPanelsVisible"
    case hoverPanelsVisible = "HoverPanelsVisible"
    case pastePosted = "PastePosted"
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

/// Coordinates B04 (`HotkeyPanelsVisible`) and B08 (`PastePosted`) intervals with zero idle cost
/// and guarantees every opened interval closes exactly once.
public struct PerformanceSignpostCoordinator<Sink: PerformanceSignpostSink> {
  private let sink: Sink

  public init(sink: Sink) {
    self.sink = sink
  }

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

  /// Measures a paste activation in a `PastePosted` interval that closes exactly once with
  /// an explicit `outcome=<...>` tag so non-pasted outcomes never count as fast pastes.
  @discardableResult
  public func measurePaste<Result>(
    _ perform: () -> (result: Result, outcome: PerformanceSignposts.PasteOutcome)
  ) -> Result {
    let token = sink.begin(.pastePosted)
    let (result, outcome) = perform()
    sink.end(.pastePosted, token, message: outcome.endMessage)
    return result
  }
}
