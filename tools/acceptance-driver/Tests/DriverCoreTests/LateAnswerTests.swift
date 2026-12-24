import AcceptanceChecks
import AppKit
import Carbon.HIToolbox
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// macOS takes a moment to say who takes the keys. What happens in that moment, or an answer that takes too long, sends nothing.
@MainActor
@Suite("A late answer about who takes the keys")
struct LateAnswerTests {
  private func run(_ body: (MadeUpRun) throws -> Void) throws {
    let run = try MadeUpRun()
    defer { run.end() }
    try body(run)
  }

  /// Everything that goes to whatever takes the keys.
  private static let ways: [(name: String, send: (Session) throws -> Void)] = [
    ("the hotkey", { try $0.pressHotkey() }),
    ("a letter", { try $0.typeThroughSystem("a", expecting: .textEdit) }),
    ("Control-right", { _ = try $0.switchDesktopSpace(forward: true) }),
  ]

  @Test("What changes in front while macOS is still answering is noticed: nothing is sent")
  func changedMeanwhile() throws {
    let changes: [(String, (MadeUpRun) -> Void)] = [
      ("another app came forward", { $0.front = MadeUpRun.other }),
      ("another TextEdit window came forward", { $0.windows[MadeUpRun.textEdit] = [6, 5] }),
      ("the scratch window went away", { $0.windows[MadeUpRun.textEdit] = [] }),
    ]
    for (why, change) in changes {
      for way in Self.ways {
        try run { run in
          run.whileAnswering = { change(run) }
          #expect(throws: HarnessError.self, "\(way.name): \(why)") { try way.send(run.session) }
          #expect(run.bench.wire.sent.isEmpty && run.session.over == nil, "\(way.name): \(why)")
        }
      }
    }
  }

  @Test("An answer after the limit counts as none, also when it is the right one; one in time will do")
  func late() throws {
    #expect(Desktop.keyTakerLimit == 0.3)
    for way in Self.ways {
      try run { run in
        run.whileAnswering = { run.clock += 0.31 }
        #expect(throws: HarnessError.self, "\(way.name)") { try way.send(run.session) }
        #expect(run.bench.wire.sent.isEmpty, "\(way.name)")
        run.whileAnswering = { run.clock += 0.25 }
        let usual = run.bench.wire.arrived
        run.bench.wire.arrived = { event, destination in
          usual(event, destination)
          if destination == .hid { run.windows[MadeUpRun.textEdit] = event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_RightArrow) ? [] : [5] }
        }
        try? way.send(run.session)
        #expect(!run.bench.wire.sent.isEmpty, "\(way.name)")
      }
    }
  }

  @Test("The copy's own panel: a late answer, or panels that closed meanwhile, and the hotkey stays")
  func ownPanel() throws {
    for late in [true, false] {
      try run { run in
        (run.front, run.taker, run.panelsOpen) = (MadeUpRun.other, getpid(), true)
        run.whileAnswering = { if late { run.clock += 0.31 } else { run.panelsOpen = false } }
        #expect(throws: HarnessError.self) { try run.session.pressHotkey() }
        #expect(run.bench.wire.sent.isEmpty, "late: \(late)")
      }
    }
  }

  @Test("p7: after a relaunch the new process may take the keys, the old one no more")
  func relaunched() throws {
    try run { run in
      let next = try #require(NSWorkspace.shared.runningApplications.first { $0.processIdentifier > 0 && $0 != .current })
      run.taker = getpid()
      #expect(run.session.hotkeyMayGo())
      run.session.orbit = next
      #expect(!run.session.hotkeyMayGo(), "that process is gone, so whoever has its number is a stranger")
      run.taker = next.processIdentifier
      #expect(run.session.hotkeyMayGo())
    }
  }
}
