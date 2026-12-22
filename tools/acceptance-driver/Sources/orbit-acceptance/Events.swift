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
/// Nothing is sent, not even a pointer move, unless `permit` proves the target is the test copy.
@MainActor
enum Input {
  /// Set by `Session`. Until then every event is refused.
  static var permit: () throws -> Void = { throw DriverError("refused: no test copy was confirmed") }

  static func key(_ keyCode: Int, flags: CGEventFlags = [], to pid: pid_t? = nil) throws {
    let source = CGEventSource(stateID: .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
      throw DriverError("could not build a keystroke")
    }
    try permit()
    for event in [down, up] {
      event.flags = flags
      if let pid { event.postToPid(pid) } else { event.post(tap: .cgSessionEventTap) }
    }
  }

  static func chord(_ chord: Chord) throws { try key(chord.keyCode, flags: chord.modifiers.cgFlags) }

  /// Types driver-generated ASCII (a search query) into `pid`, one character per event.
  static func type(_ text: String, to pid: pid_t) throws {
    let source = CGEventSource(stateID: .combinedSessionState)
    for scalar in text.unicodeScalars {
      guard scalar.isASCII, scalar != " " else { throw DriverError("query text must be ASCII without spaces") }
      var unit = [UniChar(scalar.value)]
      guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: false) else {
        throw DriverError("could not build a keystroke")
      }
      try permit()
      for event in [down, up] {
        event.flags = []
        event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
        event.postToPid(pid)
      }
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
      try unicodeKey(scalar, virtualKey: scalar == " " ? kVK_Space : kVK_ANSI_A, tap: nil, pid: pid)
      runLoopPause(0.02)
    }
  }

  /// Types driver-generated lowercase letters through the session: the window server sends
  /// them to the key window. Callers check that a scratch window is frontmost first.
  static func typeThroughSession(_ text: String) throws {
    for scalar in text.unicodeScalars {
      guard scalar.isASCII, scalar.properties.isLowercase else { throw DriverError("system typing takes a-z only") }
      try unicodeKey(scalar, virtualKey: kVK_ANSI_A, tap: .cgSessionEventTap, pid: nil)
      runLoopPause(0.03)
    }
  }

  private static func unicodeKey(_ scalar: Unicode.Scalar, virtualKey: Int, tap: CGEventTapLocation?, pid: pid_t?) throws {
    let source = CGEventSource(stateID: .combinedSessionState)
    var unit = [UniChar(scalar.value)]
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(virtualKey), keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(virtualKey), keyDown: false) else {
      throw DriverError("could not build a keystroke")
    }
    try permit()
    for event in [down, up] {
      event.flags = []
      event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
      if let pid { event.postToPid(pid) } else if let tap { event.post(tap: tap) }
    }
  }

  /// Puts the pointer on `point` and lets Orbit's tracking areas see it, before the last check and the click.
  static func aim(at point: CGPoint, flags: CGEventFlags = []) throws {
    guard let move = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
                             mouseCursorPosition: point, mouseButton: .left) else { throw DriverError("could not move the pointer") }
    move.flags = flags
    try permit()
    move.post(tap: .cghidEventTap)
    runLoopPause(0.08)
  }

  /// One right-click at `point`, where `aim` put the pointer (opens a context menu). Mouse-down comes first, at once.
  static func rightClick(at point: CGPoint) throws {
    let source = CGEventSource(stateID: .hidSystemState)
    guard let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: point,
                             mouseButton: .right),
          let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point,
                           mouseButton: .right) else {
      throw DriverError("could not build a right-click")
    }
    down.setIntegerValueField(.mouseEventClickState, value: 1)
    try permit()
    down.post(tap: .cghidEventTap)
    runLoopPause(0.04)
    up.setIntegerValueField(.mouseEventClickState, value: 1)
    up.post(tap: .cghidEventTap)
  }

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

  /// One click at `point`, where `aim` put the pointer. Mouse-down comes at once; the pointer then
  /// moves by `movement` before mouse-up.
  static func click(at point: CGPoint, movement: CGVector, flags: CGEventFlags) throws {
    let source = CGEventSource(stateID: .hidSystemState)
    let end = CGPoint(x: point.x + movement.dx, y: point.y + movement.dy)
    guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point,
                             mouseButton: .left),
          let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end,
                           mouseButton: .left) else {
      throw DriverError("could not build a click")
    }
    down.flags = flags
    down.setIntegerValueField(.mouseEventClickState, value: 1)
    try permit()
    down.post(tap: .cghidEventTap)
    runLoopPause(0.04)
    if movement.dx != 0 || movement.dy != 0 {
      guard let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: end,
                               mouseButton: .left) else { throw DriverError("could not build a click") }
      drag.flags = flags
      drag.setIntegerValueField(.mouseEventClickState, value: 1)
      drag.post(tap: .cghidEventTap)
      runLoopPause(0.04)
    }
    up.flags = flags
    up.setIntegerValueField(.mouseEventClickState, value: 1)
    up.post(tap: .cghidEventTap)
  }

  /// Resting on the notch opens the panels, so a move needs the proof too; without it the pointer stays.
  static func movePointer(to point: CGPoint) {
    guard (try? permit()) != nil else { return }
    let source = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
      .post(tap: .cghidEventTap)
  }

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
