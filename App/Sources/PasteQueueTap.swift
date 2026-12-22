import AppKit

/// Tells the person’s own ⌘V from every other key press.
final class PasteQueueTap: @unchecked Sendable {
  enum Key: Equatable, Sendable { case press, repeated }

  /// One ⌘V. Whoever comes first settles it: the queue by claiming it, or the tap by giving up.
  final class Turn: @unchecked Sendable {
    private enum State { case open, claimed, expired }
    private let lock = NSLock()
    private let decided = DispatchSemaphore(value: 0)
    private var state = State.open
    private var takes = true

    /// `false` once the tap has given up and taken the press away: write nothing for it.
    func claim() -> Bool { lock.withLock { if state == .open { state = .claimed }; return state == .claimed } }

    func finish(takesPress: Bool) {
      lock.withLock { takes = takesPress }
      decided.signal()
    }

    /// Whether to take the press away. A press nobody decided in time is taken: letting it through
    /// would paste the previous item again.
    func wait(_ limit: TimeInterval) -> Bool {
      if decided.wait(timeout: .now() + limit) == .success { return lock.withLock { takes } }
      let claimed = lock.withLock { if state == .open { state = .expired }; return state == .claimed }
      guard claimed, decided.wait(timeout: .now() + limit) == .success else { return true }
      return lock.withLock { takes }
    }
  }
  /// Plain ⌘V from the person's keyboard, or nil. A ⌘V that a program posts, Orbit included, pastes
  /// what that program put on the clipboard, so it isn't the queue's.
  static func key(_ event: CGEvent, pasteKey: Int64) -> Key? {
    guard event.getIntegerValueField(.keyboardEventKeycode) == pasteKey,
          event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]) == .maskCommand,
          event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
          event.getIntegerValueField(.eventSourceUserData) != Paster.postedMark else { return nil }
    return event.getIntegerValueField(.keyboardEventAutorepeat) == 0 ? .press : .repeated
  }
}
