import CoreGraphics
@testable import DriverCore
import Testing

/// The event tap's decision, on events that are built and never posted.
@MainActor
@Suite("Orbit's ⌘V is blocked unless the driver waits for it")
struct PasteTapTests {
  private func event(from pid: pid_t = 42, key: Int64 = 9, command: Bool = true) throws -> CGEvent {
    let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: true))
    event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(pid))
    event.flags = command ? .maskCommand : []
    return event
  }

  /// (goes on, ⌘V counted, blocked)
  private func ask(_ event: CGEvent, _ type: CGEventType = .keyDown, mayPaste: Bool) -> [Bool] {
    var counted = false, blocked = false
    let allowed = PasteTap.allows(type, event, orbit: 42, pasteKey: 9, pasted: { counted = $0 == type }, mayPaste: { mayPaste },
                                  blocked: { blocked = true })
    return [allowed, counted, blocked]
  }

  @Test("w10: a paste nobody waits for is counted and stopped, press and release; one that is waited for goes on")
  func pastes() throws {
    for type in [CGEventType.keyDown, .keyUp] {
      #expect(ask(try event(), type, mayPaste: false) == [false, true, true])
      #expect(ask(try event(), type, mayPaste: true) == [true, true, false])
    }
  }

  @Test("Other keys, and ⌘V from another app, are never held up")
  func others() throws {
    for other in [try event(from: 7), try event(key: 8), try event(command: false)] {
      #expect(ask(other, mayPaste: false) == [true, false, false])
    }
  }

  @Test("When macOS switches the tap off, the trial counts as blocked")
  func switchedOff() throws {
    for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] { #expect(ask(try event(), type, mayPaste: true)[2]) }
  }
}
