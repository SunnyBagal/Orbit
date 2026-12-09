import Foundation

/// A single pasteboard `data(forType:)` read measurement for shadow-week
/// slow-type diagnostics (SPEC capture pipeline 11, Further Notes).
/// Holds the pasteboard type UTI and elapsed time only — never payload bytes or length.
public struct PasteboardReadTiming: Equatable, Sendable {
  public let type: String
  public let durationMilliseconds: Double

  public init(type: String, durationMilliseconds: Double) {
    self.type = type
    self.durationMilliseconds = max(0, durationMilliseconds)
  }
}

/// Decides whether recorded per-type read timings may be logged for an ingest outcome.
/// Returns `true` only when a copy was stored or merged; returns `false` for every
/// skipped copy (including regex matches, ignored apps, paused, concealed/transient),
/// own-write touches, and stale/nil captures (SPEC required tests: Privacy).
public enum PasteboardReadTimingPolicy {
  public static func shouldLog(outcome: IngestOutcome?) -> Bool {
    switch outcome {
    case .stored?, .merged?:
      return true
    case nil, .ownWriteTouched?, .skipped?:
      return false
    }
  }
}
