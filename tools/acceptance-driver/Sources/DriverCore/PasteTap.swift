import CoreGraphics

/// What the event tap does with each key: only Orbit's own ⌘V can be stopped, and it always is unless
/// the driver is waiting for exactly that paste.
@MainActor
public enum PasteTap {
  /// Whether the event goes on. `pasted` hears of every ⌘V Orbit posts, `blocked` of each one stopped and of
  /// each time macOS switched the tap off, so events may have passed unseen.
  public static func allows(_ type: CGEventType, _ event: CGEvent, orbit: pid_t, pasteKey: Int, pasted: (CGEventType) -> Void,
                            mayPaste: () -> Bool, blocked: () -> Void) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      blocked()
      return false
    }
    guard event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(orbit),
          event.getIntegerValueField(.keyboardEventKeycode) == Int64(pasteKey),
          event.flags.contains(.maskCommand) else { return true }
    pasted(type)
    guard mayPaste() else {
      blocked()
      return false
    }
    return true
  }
}
