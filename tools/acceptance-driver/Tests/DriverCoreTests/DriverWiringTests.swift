import AcceptanceChecks
import AppKit
import ApplicationServices
import Carbon.HIToolbox
@testable import DriverCore
@testable import orbit_acceptance
import SQLite3
import Testing

/// Stands in for Orbit, with this process's number. `NSRunningApplication.current` won't do: in a plain test program it says -1 until
/// something asks for the screens, so the first tests of a run saw no panels ("the hotkey opened nothing").
final class OwnProcess: NSRunningApplication, @unchecked Sendable {
  override var processIdentifier: pid_t { getpid() }
  override var isTerminated: Bool { false }
}

/// The driver program itself, run on a made-up Mac: what `Input` and `Session` really hand to `Outbox`.
@MainActor
@Suite("The driver's own wiring")
struct DriverWiringTests {
  static let copy = TestCopyFactsTests.copy

  /// `Input` as it is while a run goes on.
  private func input(_ body: (Bench) throws -> Void) throws {
    let bench = try Bench()
    Input.outbox = bench.outbox
    defer { Input.outbox = nil }
    try body(bench)
  }

  static func session(_ bench: Bench?, desktop: Desktop = Desktop(), options: [String] = [], store: String? = nil) throws -> Session {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("t352-\(UUID().uuidString)")
    let place = TestCopy.Place(userHome: home.path)
    try FileManager.default.createDirectory(atPath: place.storeFolder, withIntermediateDirectories: true)
    try Data().write(to: URL(fileURLWithPath: place.store))
    if let store {
      var db: OpaquePointer?
      #expect(sqlite3_open(place.store, &db) == SQLITE_OK && sqlite3_exec(db, store, nil, nil, nil) == SQLITE_OK)
      sqlite3_close(db)
    }
    var mac = TestCopyFactsTests.mac(files: [place.store])
    mac.bundle = { $0 == Self.copy ? (TestCopy.bundleID, place.app) : (nil, nil) }
    mac.executable = { $0 == Self.copy ? place.executable : nil }
    let copy = try TestCopy.confirm(Self.copy, place: place, in: mac)
    return Session(options: try Options.parse(["--out", home.path] + options), orbit: OwnProcess(), copy: copy, store: try StoreProbe(copy),
                   targets: Targets(scratch: home, desktop: desktop), tokens: TokenFactory(runTag: "unit"), outbox: bench?.outbox)
  }

  @Test("Keys for the panels go to the process they name; only the hotkey and scratch typing go to the session")
  func keys() throws {
    func both(_ destination: Outbox.Destination) -> [FakeWire.Sent] { [.event(.keyDown, destination), .event(.keyUp, destination)] }
    let ways: [(name: String, send: () throws -> Void, to: Outbox.Destination)] = [
      ("key", { try Input.key(kVK_Return, to: Self.copy) }, .process(Self.copy)),
      ("a digit", { try Input.type("7", to: Self.copy) }, .process(Self.copy)),
      ("a query letter", { try Input.typeQuery("a", to: Self.copy) }, .process(Self.copy)),
      ("a query space", { try Input.typeQuery(" ", to: Self.copy) }, .process(Self.copy)),
      ("the hotkey", { try Input.hotkey(while: { true }) }, .session),
      ("scratch typing", { try Input.typeThroughSession("a", while: { true }) }, .session),
    ]
    for way in ways {
      try input { bench in
        try way.send()
        #expect(bench.wire.sent == both(way.to), "\(way.name)")
      }
    }
    try input { bench in
      #expect(throws: HarnessError.self) { try Input.key(kVK_Return, to: 99) }
      #expect(throws: HarnessError.self) { try Input.typeQuery("a", to: 99) }
      #expect(bench.wire.sent.isEmpty)
    }
  }

  @Test("Without a run nothing is sent at all")
  func noRun() {
    #expect(throws: HarnessError.self) { try Input.key(kVK_Return, to: Self.copy) }
    #expect(throws: HarnessError.self) { try Input.click(at: .zero, movement: .zero, flags: []) }
  }

  @Test("Scratch typing stops at the first letter for which the scratch window isn't in front any more")
  func typingStops() throws {
    try input { bench in
      var looks = 0
      #expect(throws: HarnessError.self) { try Input.typeThroughSession("abc", while: { looks += 1; return looks < 2 }) }
      #expect(bench.wire.sent == [.event(.keyDown, .session), .event(.keyUp, .session)])
    }
  }

  @Test("A run's clip goes out through its Outbox: after someone else's copy it is refused and the copy stays")
  func clips() throws {
    let bench = try Bench(), run = try Self.session(bench)
    try bench.outbox.begin(EmptyStore())
    try run.writeToken("made up")
    #expect(bench.board.string(forType: .string) == "made up")
    bench.otherCopy(marker: "real")
    #expect(run.currentMarkerID() == "real" && !run.pasteboardIsOurs())
    #expect(throws: HarnessError(ClipGuard.outsideCopy)) { try run.writeToken("again") }
    #expect(bench.board.string(forType: .string) == "someone else's" && run.outsideCopy)
  }

  @Test("A run asks the test copy's saved settings before each clip")
  func settings() throws {
    let bench = try Bench(), run = try Self.session(bench)
    try bench.outbox.begin(EmptyStore())
    bench.settings?["ignoreAllAppsExceptListed"] = false
    let change = bench.board.changeCount
    #expect(run.decodedOrbitSettings()?["ignoreAllAppsExceptListed"] as? Bool == false)
    #expect(throws: HarnessError.self) { try run.writeToken("made up") }
    #expect(bench.board.changeCount == change)
  }

  @Test("After a relaunch the keys follow the new process, which has to prove itself")
  func relaunch() throws {
    let bench = try Bench(), run = try Self.session(bench)
    let other = try #require(NSWorkspace.shared.runningApplications.first { $0.processIdentifier > 0 && $0 != .current })
    run.orbit = other
    #expect(bench.outbox.target == other.processIdentifier)
    #expect(throws: HarnessError.self) { try bench.outbox.key(kVK_Return, to: Self.copy) }
    #expect(throws: HarnessError.self) { try bench.outbox.key(kVK_Return, to: other.processIdentifier) }
    #expect(bench.wire.sent.isEmpty)
  }

  @Test("A025 looks for a switch by the role that Settings' switches have")
  func switchRole() {
    let toggle = NSSwitch()
    func found(_ setting: PersistedSetting) -> Bool {
      SettingsLabels.hasRole(of: setting, role: toggle.accessibilityRole()?.rawValue ?? "", subrole: toggle.accessibilitySubrole()?.rawValue)
    }
    #expect(found(.plainTextDefault) && found(.openOnHoverNotched) && !found(.hoverDwell))
    #expect(!SettingsLabels.hasRole(of: .plainTextDefault, role: "AXButton", subrole: nil), "an ordinary button is no toggle")
    #expect(SettingsLabels.hasRole(of: .hoverDwell, role: "AXTextField", subrole: nil))
  }

  /// Looks at what a run is made of. Nothing in it is asked for anything.
  @Test("A real run uses the general pasteboard, the live wire and the copy's saved preferences")
  func live() throws {
    let run = try Self.session(nil)
    let parts = Dictionary(uniqueKeysWithValues: Mirror(reflecting: run.outbox).children.compactMap { child in child.label.map { ($0, child.value) } })
    #expect(parts["wire"] is LiveWire && (parts["board"] as? NSPasteboard) === NSPasteboard.general)
    #expect(run.outbox.target == Self.copy)
    let source = try #require(try PrivacyTests.sources("DriverCore").first { $0.name == "Outbox.swift" }?.text)
    #expect(source.contains("self.init(copy, preferences: CopyPreferences(), board: NSPasteboard.general, system: .live, wire: LiveWire(), interrupted: interrupted)"))
    // Ctrl-C is asked before anything else. Were it not, this pointer move would fail the proof: no copy runs from this test's folder.
    orbit_acceptance.stopRequested = true
    defer { orbit_acceptance.stopRequested = false }
    #expect(throws: HarnessError(ClipGuard.Refusal.interrupted.reason)) { try run.outbox.aim(at: .zero) }
  }
}
