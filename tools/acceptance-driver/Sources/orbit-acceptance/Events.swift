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
    return flags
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
enum Input {
  static func key(_ keyCode: Int, flags: CGEventFlags = [], to pid: pid_t? = nil) throws {
    let source = CGEventSource(stateID: .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
      throw DriverError("could not build a keystroke")
    }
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
      for event in [down, up] {
        event.flags = []
        event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
        event.postToPid(pid)
      }
      runLoopPause(0.02)
    }
  }

  static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

  /// One click at `point`, moving by `movement` between mouse-down and mouse-up.
  static func click(at point: CGPoint, movement: CGVector, flags: CGEventFlags) throws {
    let source = CGEventSource(stateID: .hidSystemState)
    let end = CGPoint(x: point.x + movement.dx, y: point.y + movement.dy)
    guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point,
                             mouseButton: .left),
          let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point,
                             mouseButton: .left),
          let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end,
                           mouseButton: .left) else {
      throw DriverError("could not build a click")
    }
    move.flags = flags
    move.post(tap: .cghidEventTap)
    runLoopPause(0.08)
    down.flags = flags
    down.setIntegerValueField(.mouseEventClickState, value: 1)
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

  static func movePointer(to point: CGPoint) {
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
