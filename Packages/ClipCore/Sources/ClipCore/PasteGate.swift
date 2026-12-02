/// What Return does while a capture may still be running (user story 28: hotkey → Return
/// always pastes the last thing copied).
///
/// Opening the panel captures any pending pasteboard change at once. Until every capture
/// in flight has finished (stored, skipped or dropped), the newest item isn't known, so
/// Return waits and runs when the last one finishes. A capture that **failed** drops the
/// waiting Return instead: the copy it was capturing is lost, so the newest stored item is
/// older than what the user copied, and pasting it would be wrong. Nothing blocks: the caller
/// keeps handling events, and Esc or a wait limit drops the waiting Return. With nothing
/// in flight, or when the user has explicitly chosen a row, Return runs at once.
///
/// Not thread-safe: use it from one thread (the app's main thread).
public final class PasteGate {
  public enum Decision: Equatable, Sendable { case now, waiting }

  /// What finishing a capture did to a waiting Return.
  public enum FinishResult: Equatable, Sendable {
    /// No Return was waiting, or captures are still in flight.
    case idle
    /// The last capture finished; the waiting Return ran.
    case ranWaitingReturn
    /// The capture failed; the waiting Return was dropped without running (the app beeps
    /// and keeps the panel open).
    case droppedWaitingReturn
  }

  public private(set) var capturesInFlight = 0
  private var waiting: (() -> Void)?

  public init() {}

  public var isWaiting: Bool { waiting != nil }

  public func captureStarted() { capturesInFlight += 1 }

  /// Call once per `captureStarted`, whatever the outcome; `failed` when the capture threw.
  /// Runs a waiting Return when the last capture in flight has finished. A failure drops
  /// the waiting Return at once, even if other captures are still in flight.
  @discardableResult
  public func captureFinished(failed: Bool = false) -> FinishResult {
    capturesInFlight = max(0, capturesInFlight - 1)
    if failed, waiting != nil {
      waiting = nil
      return .droppedWaitingReturn
    }
    guard capturesInFlight == 0, let run = waiting else { return .idle }
    waiting = nil
    run()
    return .ranWaitingReturn
  }

  /// Return was pressed. `activate` runs now, or once the captures in flight finish.
  /// A later Return replaces a waiting one.
  @discardableResult
  public func returnPressed(userHasMoved: Bool, activate: @escaping () -> Void) -> Decision {
    guard !userHasMoved, capturesInFlight > 0 else {
      waiting = nil
      activate()
      return .now
    }
    waiting = activate
    return .waiting
  }

  /// Esc, closing the panel, or the wait limit: drop a waiting Return so it never runs.
  /// Returns whether one was waiting.
  @discardableResult
  public func cancelWaiting() -> Bool {
    defer { waiting = nil }
    return waiting != nil
  }
}
