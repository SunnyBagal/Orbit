import AppKit

/// Tells the person’s own ⌘V from every other key press.
final class PasteQueueTap: @unchecked Sendable {
  enum Key: Equatable, Sendable { case press, repeated }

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
