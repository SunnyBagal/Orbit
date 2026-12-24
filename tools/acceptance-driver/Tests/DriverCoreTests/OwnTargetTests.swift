import AcceptanceChecks
import AppKit
import ApplicationServices
@testable import DriverCore
@testable import orbit_acceptance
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

  @Test("b10, F3: only the TextEdit window that shows the scratch file goes full screen, and only with the proof")
  func fullScreen() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("t364-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let elsewhere = folder.appendingPathComponent("elsewhere")
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    let namesake = elsewhere.appendingPathComponent("TextEdit scratch.rtf")
    let scratch = folder.appendingPathComponent("TextEdit scratch.rtf"), letter = folder.appendingPathComponent("letter.rtf")
    for file in [scratch, letter, namesake] { try Data().write(to: file) }
    let bench = try Bench(), window = { (pid: pid_t) in AXUIElementCreateApplication(pid) }
    bench.bundles = [69: "com.apple.TextEdit", 70: "com.apple.TextEdit", 71: "com.apple.TextEdit", 72: "com.apple.TextEdit", 77: "com.apple.TextEdit", Self.other: "com.apple.Safari"]
    bench.documents = [69: namesake.absoluteString, 70: letter.absoluteString, 72: "file://elsewhere" + scratch.path, 77: scratch.absoluteString,
                       Self.other: scratch.absoluteString, OutboxTests.copy: scratch.absoluteString]
    for wrong in [69, 70, 71, 72, Self.other, OutboxTests.copy] { #expect(!bench.outbox.setFullScreen(window(wrong), showing: scratch.path, to: true), "\(wrong)") }
    try bench.blocked { why in if why != "another Orbit" { #expect(!bench.outbox.setFullScreen(window(77), showing: scratch.path, to: true), "\(why)") } }
    #expect(bench.wire.sent.isEmpty)
    #expect(bench.outbox.setFullScreen(window(77), showing: scratch.path, to: true) && bench.wire.sent == [.set("AXFullScreen", true)])
    // The driver picks it out of all of TextEdit's windows the same way.
    let found = Session.scratchElement([69, 70, 71, 72, 77].map(window), showing: scratch.path, in: bench.outbox)
    #expect(found.map(Bench.owner) == 77)
    #expect(Session.scratchElement([70, 71].map(window), showing: scratch.path, in: bench.outbox) == nil)
  }

  @Test("Control-arrow: there only from the scratch window, back only after the driver went there and the window is gone")
  func spaces() throws {
    let bench = try Bench()
    var front = false, shown = true
    func go(_ forward: Bool) throws { try bench.outbox.switchSpace(forward: forward, inFront: { front }, onScreen: { shown }) }
    #expect(throws: HarnessError.self, "another app is in front") { try go(true) }
    #expect(throws: HarnessError.self, "it never left") { shown = false; try go(false) }
    #expect(bench.wire.sent.isEmpty)
    (front, shown) = (true, true)
    bench.duringProof = { front = false }
    #expect(throws: HarnessError.self, "another app came to the front during the proof") { try go(true) }
    #expect(throws: HarnessError.self, "a refused way there is none") { shown = false; try go(false) }
    (front, shown, bench.duringProof) = (true, true, {})
    bench.blocked { why in #expect(throws: HarnessError.self, "\(why)") { try go(true) } }
    #expect(bench.wire.sent.isEmpty)
    try go(true)
    #expect(bench.wire.sent == [.event(.keyDown, .hid), .event(.keyUp, .hid)])
    #expect(throws: HarnessError.self, "nothing moved, so the shortcut is off") { try go(false) }
    (front, shown) = (false, false)
    try go(false)
    #expect(throws: HarnessError.self, "only once") { try go(false) }
    let keys = bench.wire.events.map { $0.getIntegerValueField(.keyboardEventKeycode) }
    #expect(keys == [124, 124, 123, 123] && bench.wire.events.allSatisfy { $0.flags.contains(.maskControl) && !$0.flags.contains(.maskCommand) })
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
