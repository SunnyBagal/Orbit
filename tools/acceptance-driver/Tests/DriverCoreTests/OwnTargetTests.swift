import AcceptanceChecks
import AppKit
import ApplicationServices
@testable import DriverCore
import Testing

/// A key names a process and an element belongs to one. Only the proven target's are sent.
@MainActor
@Suite("Only to the proven target")
struct OwnTargetTests {
  static let other: pid_t = 99

  @Test("A key or character for any other process is refused, though the test copy itself is proven")
  func otherProcess() throws {
    let bench = try Bench()
    #expect(throws: HarnessError.self) { try bench.outbox.key(36, to: Self.other) }
    #expect(throws: HarnessError.self) { try bench.outbox.character("a", virtualKey: 0, to: Self.other) }
    #expect(bench.wire.sent.isEmpty)
  }

  @Test("An element of any other process is not pressed, cancelled or given the focus")
  func otherElement() throws {
    let bench = try Bench(), element = AXUIElementCreateApplication(Self.other)
    #expect(!bench.outbox.press(element) && !bench.outbox.set(kAXFocusedAttribute, of: element, to: true))
    bench.outbox.cancel(element)
    #expect(bench.wire.sent.isEmpty)
  }

  @Test("The status menu opens by a press on the copy's own item, never by a click, and also when the app doesn't answer in time")
  func statusMenu() throws {
    let bench = try Bench()
    #expect(throws: HarnessError.self) { try bench.outbox.openMenu(of: AXUIElementCreateApplication(Self.other)) }
    bench.blocked { why in #expect(throws: HarnessError.self, "\(why)") { try bench.outbox.openMenu(of: OutboxTests.element) } }
    #expect(bench.wire.sent.isEmpty)
    bench.wire.answers = false
    try bench.outbox.openMenu(of: OutboxTests.element)
    #expect(bench.wire.sent == [.action(kAXPressAction)])
  }

  @Test("Full screen is for TextEdit's window only, and also needs the proof")
  func fullScreen() throws {
    let bench = try Bench(), textEdit = AXUIElementCreateApplication(77), other = AXUIElementCreateApplication(Self.other)
    bench.bundles = [77: "com.apple.TextEdit", Self.other: "com.apple.Safari"]
    #expect(!bench.outbox.setFullScreen(other, to: true) && !bench.outbox.setFullScreen(OutboxTests.element, to: true))
    try bench.blocked { why in if why != "another Orbit" { #expect(!bench.outbox.setFullScreen(textEdit, to: true), "\(why)") } }
    #expect(bench.wire.sent.isEmpty)
    #expect(bench.outbox.setFullScreen(textEdit, to: true) && bench.wire.sent == [.set("AXFullScreen", true)])
  }

  @Test("The live wire: each destination has its own way into macOS, and the copy is opened in the background with its own home")
  func liveWire() throws {
    var calls: [String] = [], launched: NSWorkspace.OpenConfiguration?
    let wire = LiveWire(postToProcess: { _, pid in calls.append("process \(pid)") },
                        postToTap: { _, tap in calls.append(tap == .cghidEventTap ? "hid" : tap == .cgSessionEventTap ? "session" : "other") },
                        launch: { url, configuration in calls.append(url.path); launched = configuration })
    let event = try #require(CGEvent(source: nil))
    for destination in [.process(7), .session, .hid] as [Outbox.Destination] { wire.post(event, to: destination) }
    wire.open("/made/up.app", environment: ["CFFIXED_USER_HOME": "/made/home"])
    #expect(calls == ["process 7", "session", "hid", "/made/up.app"])
    #expect(launched?.activates == false && launched?.environment == ["CFFIXED_USER_HOME": "/made/home"])
  }
}
