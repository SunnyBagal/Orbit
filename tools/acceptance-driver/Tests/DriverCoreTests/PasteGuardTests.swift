import AcceptanceChecks
import AppKit
import Carbon.HIToolbox
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// The guard that keeps Orbit's ⌘V out of every app but the scratch window, as `Session` installs it. The events are made
/// up and handed straight to the guard's own callback; no tap is made and nothing is posted.
@MainActor
@Suite("The paste guard in a run")
struct PasteGuardTests {
  /// One run on a made-up desktop: the scratch window is in front with its field focused.
  @MainActor
  final class Run {
    static let app: pid_t = 77
    let bench: Bench
    var session: Session!
    var front: pid_t? = app
    var windows: [CGWindowID] = [5, 6]
    var focused: AXUIElement? = AXUIElementCreateApplication(app)
    var tap: (at: CGEventTapLocation, place: CGEventTapPlacement, options: CGEventTapOptions, mask: CGEventMask)?
    /// The tap works. macOS can switch it off.
    var isOn = true
    private var callback: CGEventTapCallBack?
    private var data: UnsafeMutableRawPointer?

    /// `port` stands for the tap macOS gives, or nil when it gives none. Either way the start fails right after the guard is in.
    init(options: [String] = [], port: CFMachPort? = nil) throws {
      bench = try Bench()
      var desktop = Desktop()
      desktop.frontApp = { [unowned self] in front }
      desktop.windows = { [unowned self] in $0 == Self.app ? windows.map { ($0, 0, .zero) } : [] }
      desktop.focused = { [unowned self] in Bench.owner(of: $0) == Self.app ? focused : nil }
      session = try DriverWiringTests.session(bench, desktop: desktop, options: options)
      // Without a tap a run doesn't start; with one it stops at the made-up store, which has no tables.
      #expect(throws: (any Error).self) {
        try session.start(tap: Session.TapCalls(create: { [unowned self] at, place, options, mask, callback, data in
          (tap, self.callback, self.data) = ((at, place, options, mask), callback, data)
          return port
        }, isOn: { [unowned self] in $0 === port && isOn }, turnOn: { [unowned self] in if $0 === port { isOn = true } }))
      }
      #expect(Input.outbox == nil && bench.board.board.pasteboardItems?.isEmpty != false)
    }

    /// The trial waits for item "mine", which Orbit has just written.
    func arm() {
      bench.otherCopy(marker: "mine")
      session.armed = Session.Armed(window: ScratchWindow(target: .textEdit, pid: Self.app, id: 31, quartzID: 5, identity: "x"),
                                    changeCount: bench.board.changeCount, app: AXUIElementCreateApplication(Self.app),
                                    field: AXUIElementCreateApplication(Self.app), item: "mine")
    }

    /// macOS tells the guard about itself. Whether that would go on as an event.
    func hears(_ type: CGEventType) throws -> Bool {
      let callback = try #require(callback), event = try #require(CGEvent(source: nil))
      return callback(try #require(OpaquePointer(bitPattern: 1)), type, event, data) != nil
    }

    /// Whether the guard lets a key go on. By default Orbit's own ⌘V for the scratch window's app.
    func passes(from source: pid_t? = nil, to target: pid_t = app, key: Int = kVK_ANSI_V, flags: CGEventFlags = .maskCommand, down: Bool = true) throws -> Bool {
      let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down))
      event.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(source ?? session.orbit.processIdentifier))
      event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target))
      event.flags = flags
      let callback = try #require(callback)
      return callback(try #require(OpaquePointer(bitPattern: 1)), down ? .keyDown : .keyUp, event, data) != nil
    }
  }

  @Test("b4: the guard is a tap that can stop keys, first in line, where the receiving process is known, for press and release")
  func tap() throws {
    let tap = try #require(try Run().tap)
    #expect(tap.options == .defaultTap && tap.place == .headInsertEventTap && tap.at == .cgAnnotatedSessionEventTap)
    for type in [CGEventType.keyDown, .keyUp] { #expect(tap.mask & CGEventMask(1 << type.rawValue) != 0) }
  }

  @Test("m8: a guard that macOS switched off is switched on again at once, whatever the reason")
  func switchedOnAgain() throws {
    let port = try #require(CFMachPortCreate(nil, nil, nil, nil))
    let run = try Run(port: port)
    defer { run.session.stop() }
    for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
      run.isOn = false
      #expect(try !run.hears(type))
      #expect(run.isOn, "\(type)")
    }
  }

  @Test("b3: while no trial waits, every paste of Orbit is stopped, press and release")
  func unarmed() throws {
    let run = try Run()
    #expect(try !run.passes() && !run.passes(down: false))
    #expect(run.session.totalOrbitPasteKeyDowns == 1)
    #expect(try run.passes(from: 99) && run.passes(key: kVK_ANSI_C) && run.passes(flags: []), "other keys and other apps go on")
  }

  @Test("The paste a trial waits for goes on")
  func armed() throws {
    let run = try Run()
    run.arm()
    #expect(try run.passes() && run.passes(down: false))
  }

  @Test("b6 and the rest: any single thing that differs stops it")
  func everyDifference() throws {
    func stopped(_ why: String, to target: pid_t = Run.app, _ change: (Run) -> Void) throws {
      let run = try Run()
      run.arm()
      change(run)
      #expect(try !run.passes(to: target), "\(why)")
    }
    try stopped("the paste is for another app", to: 99) { _ in }
    try stopped("the paste is for nobody", to: 0) { _ in }
    try stopped("another app is in front") { $0.front = 99 }
    try stopped("another window of the app is in front") { $0.windows = [6, 5] }
    try stopped("another field has the focus") { $0.focused = AXUIElementCreateApplication(98) }
    try stopped("the focus is unknown") { $0.focused = nil }
    try stopped("something else was copied") { $0.bench.otherCopy() }
    try stopped("Orbit wrote another item") { $0.bench.otherCopy(marker: "real") }
    try stopped("the trial is over") { $0.session.armed = nil }
    try stopped("Ctrl-C") { _ in orbit_acceptance.stopRequested = true }
    orbit_acceptance.stopRequested = false
  }

  @Test("b5: after a relaunch the new process is the one that is watched")
  func relaunched() throws {
    let run = try Run()
    let other = try #require(NSWorkspace.shared.runningApplications.first { $0.processIdentifier > 0 && $0 != .current })
    run.session.orbit = other
    #expect(try !run.passes(from: other.processIdentifier))
    #expect(try run.passes(from: getpid()), "the old number is nobody's now")
  }

  @Test("k1x: no option of a run, and no run made with it, takes away the proof")
  func optionsKeepTheProof() throws {
    for options in [["--accessibility-denied"], ["--plain-text-default"], ["--only", "A008"], ["--trials-per-app", "1", "--click-trials", "1", "--latency-trials", "1"],
                    ["--revision", "x"]] {
      let run = try Run(options: options)
      run.bench.blocked { why in
        for way in OutboxTests.ways {
          try? way.send(run.session.outbox)
          #expect(run.bench.wire.sent.isEmpty, "\(way.name), \(why), \(options)")
        }
      }
    }
  }
}
