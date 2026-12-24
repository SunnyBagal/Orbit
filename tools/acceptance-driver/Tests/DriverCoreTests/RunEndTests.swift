import AcceptanceChecks
import AppKit
import ApplicationServices
import Carbon.HIToolbox
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// Once the run is over, `Outbox` itself lets out only what cleans up, whoever asks.
@MainActor
@Suite("After the run ended")
struct RunEndTests {
  typealias Sent = FakeWire.Sent
  private static let copy = TestCopyFactsTests.copy
  private static let element = AXUIElementCreateApplication(copy), window = AXUIElementCreateApplication(77)
  private static let point = CGPoint(x: 10, y: 20)
  private static func keys(_ destination: Outbox.Destination) -> [Sent] { [.event(.keyDown, destination), .event(.keyUp, destination)] }

  /// The ways a run ends, with what every refusal then says.
  private static let ends: [(name: String, end: (Bench) -> Void, reason: String)] = [
    ("a hotkey that opened nothing", { $0.outbox.noteDeafHotkey() }, Outbox.deafHotkey),
    ("someone else's copy", { $0.outbox.noteOutsideCopy() }, ClipGuard.outsideCopy),
    ("Ctrl-C", { $0.interrupted = true }, ClipGuard.Refusal.interrupted.reason),
  ]

  private static let refused: [(name: String, send: (Bench) throws -> Void)] = [
    ("the hotkey", { try $0.outbox.pressHotkey(while: { true }) }),
    ("a letter", { try $0.outbox.typeLetter("a", while: { true }) }),
    ("Control-right", { try $0.outbox.switchSpace(forward: true, inFront: { true }, onScreen: { true }) }),
    ("a clip", { try $0.outbox.write($0.clip()) }),
    ("a query letter", { try $0.outbox.character("a", virtualKey: 0, to: copy) }),
    ("Return", { try $0.outbox.key(kVK_Return, to: copy) }),
    ("Command-P", { try $0.outbox.key(kVK_ANSI_P, flags: .maskCommand, to: copy) }),
    ("Command-Delete", { try $0.outbox.key(kVK_Delete, flags: .maskCommand, to: copy) }),
    ("w without Command", { try $0.outbox.key(kVK_ANSI_W, to: copy) }),
    ("aiming a click", { try $0.outbox.aim(at: point) }),
    ("a click", { try $0.outbox.click(at: point, movement: .zero, flags: []) }),
    ("a right-click", { try $0.outbox.rightClick(at: point) }),
  ]

  /// Everything that may still go out, with exactly what it sends.
  private static let allowed: [(name: String, send: (Bench) throws -> Void, sent: [Sent])] = [
    ("Esc", { try $0.outbox.key(kVK_Escape, to: copy) }, keys(.process(copy))),
    ("Command-W", { try $0.outbox.key(kVK_ANSI_W, flags: .maskCommand, to: copy) }, keys(.process(copy))),
    ("a press", { _ = $0.outbox.press(element) }, [.action(kAXPressAction)]),
    ("a cancel", { $0.outbox.cancel(element) }, [.action(kAXCancelAction)]),
    ("the status menu", { try $0.outbox.openMenu(of: element) }, [.action(kAXPressAction)]),
    ("the focus", { _ = $0.outbox.set(kAXFocusedAttribute, of: element, to: true) }, [.set(kAXFocusedAttribute, true)]),
    ("the pointer back", { $0.outbox.movePointer(to: point) }, [.event(.mouseMoved, .hid)]),
    ("Control-left", { try $0.outbox.switchSpace(forward: false, inFront: { false }, onScreen: { false }) }, keys(.hid)),
  ]

  /// A run that went to the second Space and copied a clip.
  private func running() throws -> Bench {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    try bench.outbox.write(bench.clip())
    try bench.outbox.switchSpace(forward: true, inFront: { true }, onScreen: { true })
    bench.wire.sent = []
    return bench
  }

  @Test("The hotkey, letters, Control-right, clips, clicks and every other key are refused by Outbox itself, with the reason")
  func refusedAtOnce() throws {
    for end in Self.ends {
      for way in Self.refused {
        let bench = try running(), change = bench.board.changeCount
        end.end(bench)
        #expect(throws: HarnessError(end.reason), "\(way.name) after \(end.name)") { try way.send(bench) }
        #expect(bench.wire.sent.isEmpty && bench.board.changeCount == change, "\(way.name) after \(end.name)")
      }
    }
  }

  @Test("Also when the run ends while the target is being proven or the front window is looked at")
  func endsMeanwhile() throws {
    for way in Self.refused {
      let bench = try running(), change = bench.board.changeCount
      bench.duringProof = { bench.interrupted = true }
      #expect(throws: HarnessError(ClipGuard.Refusal.interrupted.reason), "\(way.name)") { try way.send(bench) }
      #expect(bench.wire.sent.isEmpty && bench.board.changeCount == change, "\(way.name)")
    }
    let bench = try running()
    #expect(throws: HarnessError.self) { try bench.outbox.pressHotkey(while: { bench.interrupted = true; return true }) }
    #expect(throws: HarnessError.self) { bench.interrupted = false; try bench.outbox.typeLetter("a", while: { bench.interrupted = true; return true }) }
    #expect(bench.wire.sent.isEmpty)
  }

  @Test("What cleans up still goes out, and it still needs the proof")
  func cleaningUp() throws {
    for end in Self.ends {
      for way in Self.allowed {
        let bench = try running()
        end.end(bench)
        try way.send(bench)
        #expect(bench.wire.sent == way.sent, "\(way.name) after \(end.name)")
        let blocked = try running()
        end.end(blocked)
        blocked.running = ["org.p0deje.Maccy"]
        try? way.send(blocked)
        #expect(blocked.wire.sent.isEmpty, "\(way.name), not proven")
      }
      let bench = try running()
      end.end(bench)
      bench.outbox.clearOwnClip()
      #expect(bench.board.pasteboardItems?.isEmpty == true, "the run's own clip is taken off after \(end.name)")
      bench.copyRuns = false
      try bench.outbox.putBack([("x", nil)])
      #expect(bench.putBack.count == 1, "the copy's settings go back after \(end.name)")
    }
  }

  @Test("The scratch window leaves full screen after the end, but doesn't enter it")
  func fullScreen() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("t372-\(UUID().uuidString)")
    try Data().write(to: file)
    for end in Self.ends {
      let bench = try running()
      (bench.bundles[77], bench.documents[77]) = ("com.apple.TextEdit", file.absoluteString)
      #expect(bench.outbox.setFullScreen(Self.window, showing: file.path, to: true))
      end.end(bench)
      #expect(!bench.outbox.setFullScreen(Self.window, showing: file.path, to: true) && bench.outbox.setFullScreen(Self.window, showing: file.path, to: false))
      #expect(bench.wire.sent == [.set("AXFullScreen", true), .set("AXFullScreen", false)], "\(end.name)")
    }
  }

  @Test("p6: a copy that is opened again doesn't make the run go on")
  func relaunch() throws {
    for end in Self.ends {
      let bench = try running()
      end.end(bench)
      bench.outbox.follow(99)
      bench.outbox.follow(Self.copy)
      #expect(throws: HarnessError(end.reason)) { try bench.outbox.pressHotkey(while: { true }) }
      #expect(bench.wire.sent.isEmpty)
    }
  }

  @Test("p5: after the end nothing brings TextEdit to the front any more")
  func staysBehind() throws {
    let run = try MadeUpRun()
    defer { run.end() }
    (run.front, run.taker) = (MadeUpRun.other, MadeUpRun.other)
    run.bench.outbox.noteDeafHotkey()
    #expect(throws: HarnessError.self) { try run.session.openPanels() }
    #expect(run.scripts.isEmpty && run.bench.wire.sent.isEmpty)
  }
}
