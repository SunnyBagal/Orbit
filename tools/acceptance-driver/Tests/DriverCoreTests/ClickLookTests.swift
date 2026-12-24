import AcceptanceChecks
import AppKit
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// Clicks go to the whole screen, so what is under the point has to be the copy's own window, whoever else has one there.
@MainActor
@Suite("Nothing is clicked but the test copy's windows")
struct ClickLookTests {
  static let point = CGPoint(x: 700, y: 90), pointer = CGPoint(x: 12, y: 800)

  /// Each click as the driver sends it.
  static let clicks: [(name: String, send: () throws -> Void, down: CGEventType)] = [
    ("click", { try Input.click(at: point, movement: .zero, flags: []) }, .leftMouseDown),
    ("click that moves", { try Input.click(at: point, movement: CGVector(dx: 3, dy: 0), flags: .maskShift) }, .leftMouseDown),
    ("right-click", { try Input.rightClick(at: point) }, .rightMouseDown),
  ]

  private func each(_ body: (Bench, String, () throws -> Void, CGEventType) throws -> Void) throws {
    for click in Self.clicks {
      let bench = try Bench()
      Input.outbox = bench.outbox
      defer { Input.outbox = nil }
      try body(bench, click.name, click.send, click.down)
    }
  }

  @Test("Another app's window on top, or none that can be named: no click, and the reason says so")
  func covered() throws {
    let reason = HarnessError("refused: what is under the pointer is not the test copy's window, so nothing was clicked")
    try each { bench, name, send, _ in
      for owner in [99, 1, 0, nil] as [pid_t?] {
        bench.windowOwner = { _ in owner }
        #expect(throws: reason, "\(name), \(owner ?? -1)") { try send() }
      }
      #expect(bench.wire.sent.isEmpty, "\(name)")
    }
  }

  @Test("The point looked at is the point clicked, not where the pointer happens to be")
  func samePoint() throws {
    try each { bench, name, send, down in
      var looked: [CGPoint] = []
      bench.windowOwner = { looked.append($0); return TestCopyFactsTests.copy }
      try send()
      #expect(looked == [Self.point], "\(name)")
      #expect(bench.wire.events.first?.type == down && bench.wire.events.first?.location == Self.point, "\(name)")
    }
  }

  @Test("The look comes after the proof, so a window that appears during the proof is seen")
  func lookIsLast() throws {
    try each { bench, name, send, _ in
      var covered = false
      bench.duringProof = { covered = true }
      bench.windowOwner = { _ in covered ? 99 : TestCopyFactsTests.copy }
      #expect(throws: HarnessError.self, "\(name)") { try send() }
      #expect(bench.wire.sent.isEmpty, "\(name)")
    }
  }

  @Test("Every click is looked at anew")
  func everyClick() throws {
    let bench = try Bench()
    try bench.outbox.rightClick(at: Self.point)
    bench.windowOwner = { _ in 99 }
    #expect(throws: HarnessError.self) { try bench.outbox.rightClick(at: Self.point) }
    #expect(bench.wire.events.count == 2)
  }

  @Test("The live look: a point on no screen has no owner, and a system without a look refuses")
  func live() {
    #expect(TestCopy.windowOwner(at: CGPoint(x: -900_000, y: -900_000)) == nil)
    #expect(TestCopyFactsTests.mac().windowOwner(Self.point) == nil)
    #expect(TestCopy.flipped(CGPoint(x: 5, y: 90), primaryHeight: 900) == CGPoint(x: 5, y: 810))
  }

  @Test("m12: the live look asks about the very point, measured from the whole first screen")
  func livePoint() {
    var asked: [CGPoint] = [], named: [CGWindowID] = []
    var look = TestCopy.ScreenLook()
    // Core Graphics says how high the screen is too, without AppKit. A Mac without a screen has no height in either.
    let height = CGDisplayBounds(CGMainDisplayID()).height
    #expect(look.primaryHeight() ?? 0 == height)
    look.primaryHeight = { 900 }
    look.frontWindow = { asked.append($0); return 31 }
    look.info = { named.append($0); return [[kCGWindowOwnerPID as String: pid_t(77)]] }
    #expect(TestCopy.windowOwner(at: Self.point, by: look) == 77)
    #expect(asked == [CGPoint(x: 700, y: 810)] && named == [31])
    look.info = { _ in [[:], [:]] }
    #expect(TestCopy.windowOwner(at: Self.point, by: look) == nil)
    look.primaryHeight = { nil }
    #expect(TestCopy.windowOwner(at: Self.point, by: look) == nil && asked.count == 2)
  }
}
