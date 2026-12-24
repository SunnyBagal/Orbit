import AcceptanceChecks
import DriverCore
import AppKit
import Carbon.HIToolbox

/// A step the driver couldn't take; the checks report its fixed-phrase reason.
typealias DriverError = HarnessError

extension KeyModifiers {
  var cgFlags: CGEventFlags {
    var flags: CGEventFlags = []
    if contains(.shift) { flags.insert(.maskShift) }
    if contains(.command) { flags.insert(.maskCommand) }
    if contains(.option) { flags.insert(.maskAlternate) }
    return flags
  }
}

extension PanelKey {
  var keyCode: Int {
    switch self {
    case .escape: kVK_Escape
    case .space: kVK_Space
    case .returnKey: kVK_Return
    case .left: kVK_LeftArrow
    case .right: kVK_RightArrow
    case .up: kVK_UpArrow
    case .down: kVK_DownArrow
    case .delete: kVK_Delete
    case .y: kVK_ANSI_Y
    case .p: kVK_ANSI_P
    }
  }

  /// Flags a real keyboard adds: arrow keys carry the function and keypad bits.
  var extraFlags: CGEventFlags {
    switch self {
    case .left, .right, .up, .down: [.maskSecondaryFn, .maskNumericPad]
    default: []
    }
  }
}

extension Trigger.Key {
  var keyCode: Int {
    get throws {
      switch self {
      case .returnKey: return kVK_Return
      case .digit(let digit):
        guard (1...9).contains(digit), let code = Chord.ansiKeyCodes[String(digit)] else {
          throw DriverError("quick-slot digit out of range")
        }
        return code
      }
    }
  }
}

extension Chord.Modifiers {
  var cgFlags: CGEventFlags {
    var flags: CGEventFlags = []
    if contains(.control) { flags.insert(.maskControl) }
    if contains(.option) { flags.insert(.maskAlternate) }
    if contains(.shift) { flags.insert(.maskShift) }
    if contains(.command) { flags.insert(.maskCommand) }
    return flags
  }
}

/// Synthetic input. Keys for Orbit's panels go straight to Orbit's process, so a focus
/// change can never send them into another app; the hotkey goes through the session.
/// Nothing is sent from here: `Outbox` proves the target first, then sends.
@MainActor
enum Input {
  /// Set while `Session` runs. Without it every event is refused.
  static var outbox: Outbox?

  private static func out() throws -> Outbox {
    guard let outbox else { throw DriverError("refused: no test copy was confirmed") }
    return outbox
  }

  static func key(_ keyCode: Int, flags: CGEventFlags = [], to pid: pid_t? = nil) throws {
    try out().key(keyCode, flags: flags, to: .keys(to: pid))
  }

  static func chord(_ chord: Chord) throws { try key(chord.keyCode, flags: chord.modifiers.cgFlags) }

  /// Types driver-generated ASCII (a search query) into `pid`, one character per event.
  static func type(_ text: String, to pid: pid_t) throws {
    for scalar in text.unicodeScalars {
      guard scalar.isASCII, scalar != " " else { throw DriverError("query text must be ASCII without spaces") }
      try out().character(scalar, virtualKey: kVK_ANSI_A, to: .process(pid))
      runLoopPause(0.02)
    }
  }

  /// Types driver-generated ASCII into Orbit's search query; a space is the Space key.
  static func typeQuery(_ text: String, to pid: pid_t) throws {
    for scalar in text.unicodeScalars {
      guard scalar.isASCII, scalar.properties.isAlphabetic || scalar.properties.numericType != nil
              || scalar == "-" || scalar == " " else {
        throw DriverError("query text must be ASCII letters, digits, - or spaces")
      }
      try out().character(scalar, virtualKey: scalar == " " ? kVK_Space : kVK_ANSI_A, to: .process(pid))
      runLoopPause(0.02)
    }
  }

  /// Types driver-generated lowercase letters through the session: the window server sends
  /// them to the key window. `front` is asked before each letter, and a no ends the typing.
  static func typeThroughSession(_ text: String, while front: () -> Bool) throws {
    for scalar in text.unicodeScalars {
      guard scalar.isASCII, scalar.properties.isLowercase else { throw DriverError("system typing takes a-z only") }
      guard front() else { throw DriverError("the scratch window was not frontmost, so the driver stopped typing") }
      try out().character(scalar, virtualKey: kVK_ANSI_A, to: .session)
      runLoopPause(0.03)
    }
  }

  /// One of the system's own shortcuts, such as the switch to another Space.
  static func systemShortcut(_ keyCode: Int, flags: CGEventFlags) throws { try out().key(keyCode, flags: flags, to: .hid) }

  static func aim(at point: CGPoint, flags: CGEventFlags = []) throws { try out().aim(at: point, flags: flags) }
  static func rightClick(at point: CGPoint) throws { try out().rightClick(at: point) }
  static func click(at point: CGPoint, movement: CGVector, flags: CGEventFlags) throws {
    try out().click(at: point, movement: movement, flags: flags)
  }
  static func movePointer(to point: CGPoint) { outbox?.movePointer(to: point) }

  /// Moves the pointer from `start` to `end` over `seconds` in steps of about 8 ms.
  static func sweepPointer(from start: CGPoint, to end: CGPoint, seconds: Double) {
    let steps = max(2, Int((seconds / 0.008).rounded()))
    for step in 1...steps {
      let fraction = CGFloat(step) / CGFloat(steps)
      movePointer(to: CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction))
      runLoopPause(seconds / Double(steps))
    }
  }

  static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

  /// Seconds since the last input of any kind (B9 is defined while the user is active).
  static var idleSeconds: Double {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: UInt32.max) ?? .null)
  }
}

nonisolated(unsafe) var stopRequested = false

func runLoopPause(_ seconds: TimeInterval) {
  RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// Polls `condition` on the main run loop until it holds or `timeout` passes.
@discardableResult
func wait(_ timeout: TimeInterval, every step: TimeInterval = 0.02, until condition: () throws -> Bool) rethrows -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  repeat {
    if try condition() { return true }
    runLoopPause(step)
  } while Date() < deadline && !stopRequested
  return try condition()
}
