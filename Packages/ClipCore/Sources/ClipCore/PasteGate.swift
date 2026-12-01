/// What Return does while a capture may still be running (user story 28: hotkey → Return
/// always pastes the last thing copied).
///
/// Opening the panel captures any pending pasteboard change at once. Until every capture
/// in flight has finished (stored, skipped, dropped or failed), the newest item isn't
/// known, so Return waits and runs when the last one finishes. Nothing blocks: the caller
/// keeps handling events, and Esc or a wait limit drops the waiting Return. With nothing
/// in flight, or when the user has explicitly chosen a row, Return runs at once.
///
/// Not thread-safe: use it from one thread (the app's main thread).
public final class PasteGate {
  public enum Decision: Equatable, Sendable { case now, waiting }

  public private(set) var capturesInFlight = 0
  private var waiting: (() -> Void)?

  public init() {}

  public var isWaiting: Bool { waiting != nil }

  public func captureStarted() { capturesInFlight += 1 }

  /// Call once per `captureStarted`, whatever the outcome. Runs a waiting Return when the
  /// last capture in flight has finished.
  public func captureFinished() {
    capturesInFlight = max(0, capturesInFlight - 1)
    guard capturesInFlight == 0, let run = waiting else { return }
    waiting = nil
    run()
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
