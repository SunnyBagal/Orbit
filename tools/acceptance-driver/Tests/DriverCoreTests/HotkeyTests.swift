import AcceptanceChecks
import AppKit
import Carbon.HIToolbox
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// Only two things go to whatever app takes keys now: the copy's own hotkey and single letters.
@MainActor
@Suite("The hotkey and scratch letters")
struct HotkeyTests {
  private static func saved(_ key: Int, _ modifiers: Int) -> String { "{\"carbonKeyCode\":\(key),\"carbonModifiers\":\(modifiers)}" }

  /// (key code, flags) of the press, or nil when it was refused and nothing went out.
  private func press(_ saved: Any?) throws -> (Int64, CGEventFlags)? {
    let bench = try Bench()
    bench.hotkey = saved
    Input.outbox = bench.outbox
    defer { Input.outbox = nil }
    do { try Input.hotkey(while: { true }) } catch {
      #expect(bench.wire.sent.isEmpty)
      return nil
    }
    #expect(bench.wire.sent == [.event(.keyDown, .session), .event(.keyUp, .session)])
    let event = bench.wire.events[0]
    return (event.getIntegerValueField(.keyboardEventKeycode), event.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift]))
  }

  @Test("The chord pressed is the one the copy has saved, or Orbit's default when it saved none")
  func fromTheCopy() throws {
    let standard = try #require(try press(nil))
    #expect(standard == (Int64(kVK_ANSI_V), [.maskControl, .maskCommand]))
    #expect(try #require(try press(Self.saved(kVK_ANSI_V, controlKey | cmdKey))) == standard)
    #expect(try #require(try press(Self.saved(kVK_ANSI_K, controlKey | optionKey | shiftKey))) == (Int64(kVK_ANSI_K), [.maskControl, .maskAlternate, .maskShift]))
  }

  @Test("It is read again for every press")
  func readEachTime() throws {
    let bench = try Bench()
    try bench.outbox.pressHotkey(while: { true })
    bench.hotkey = Self.saved(kVK_ANSI_Q, cmdKey)
    #expect(throws: HarnessError.self) { try bench.outbox.pressHotkey(while: { true }) }
    #expect(bench.wire.sent.count == 2)
  }

  @Test("A shortcut of macOS or of an app is refused, even if it was saved")
  func systemChords() throws {
    for key in [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M] {
      for modifiers in [cmdKey, cmdKey | shiftKey, cmdKey | optionKey, cmdKey | controlKey, cmdKey | optionKey | shiftKey, cmdKey | controlKey | optionKey] {
        #expect(try press(Self.saved(key, modifiers)) == nil, "\(key) \(modifiers)")
      }
    }
    let others = [(kVK_ANSI_F, cmdKey | controlKey), (kVK_ANSI_D, cmdKey | controlKey), (kVK_ANSI_8, cmdKey | controlKey | optionKey),
                  (kVK_ANSI_V, cmdKey), (kVK_ANSI_C, controlKey), (kVK_ANSI_V, cmdKey | optionKey | shiftKey), (kVK_ANSI_A, 0), (kVK_ANSI_A, shiftKey),
                  (kVK_Delete, cmdKey | controlKey), (kVK_Escape, cmdKey | controlKey | optionKey), (kVK_Return, cmdKey | controlKey),
                  (kVK_RightArrow, cmdKey | controlKey), (kVK_Space, cmdKey | controlKey)]
    for (key, modifiers) in others { #expect(try press(Self.saved(key, modifiers)) == nil, "\(key) \(modifiers)") }
  }

  @Test("A hotkey that is off, unreadable or has an unknown modifier is refused, not replaced by the default")
  func unreadable() throws {
    for saved in [false, 9, "", "ctrl+cmd+v", "{\"carbonKeyCode\":9}", Self.saved(kVK_ANSI_V, controlKey | cmdKey | alphaLock)] as [Any] {
      #expect(try press(saved) == nil, "\(saved)")
    }
  }

  @Test("Of all characters only a to z are typed through the system, without modifiers")
  func letters() throws {
    let bench = try Bench()
    for value in UInt32(0)..<0x250 {
      let scalar = try #require(Unicode.Scalar(value))
      bench.wire.sent = []
      try? bench.outbox.typeLetter(scalar, while: { true })
      #expect(bench.wire.sent.count == (("a"..."z").contains(scalar) ? 2 : 0), "\(value)")
    }
    #expect(bench.wire.events.allSatisfy { $0.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift]) })
  }

  @Test("The scratch window is looked at after the proof, right before each letter")
  func frontAfterProof() throws {
    let bench = try Bench()
    var front = true
    bench.duringProof = { front = false }
    #expect(throws: HarnessError.self) { try bench.outbox.typeLetter("a", while: { front }) }
    #expect(bench.wire.sent.isEmpty)
  }
}
