import AppKit

/// What a request says changes while a button of it is held: that press answers nothing, wherever the buttons went meanwhile,
/// and the new ones start their guard time. A new title or count alone still loses no press. Made-up agents, real mouse
/// events, no window on the screen.
@main @MainActor
enum AgentHeldPressAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  actor Source: AgentAdapter {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport] = []
    func close() async {}
    func say(_ reports: [AgentReport]) { waiting += reports }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
  }
  final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], limits: [AgentLimit] = [], updated: Date? = Date()
    var got: [(UUID, AgentRequest.Answer)] = []
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { got.append((id, answer)); return true }
  }

  static func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  static func event(_ type: NSEvent.EventType, _ p: NSPoint, _ w: NSWindow) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
  }
  /// Down, `held` runs while the button is held, up at the same point. The view under the pointer gets it, as from the window.
  static func click(_ view: NSView, held: (@MainActor () -> Void)? = nil) {
    guard let w = view.window, let top = w.contentView else { return check(false, "a button in a window") }
    let p = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    nonisolated(unsafe) let up = event(.leftMouseUp, p, w)
    if let held {
      for (delay, first) in [(0.05, true), (0.3, false)] { // A button that is gone must not hang the probe.
        RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in
          MainActor.assumeIsolated { if first { held() }; NSApp.postEvent(up, atStart: false) }
        }, forMode: .common)
      }
    } else { NSApp.postEvent(up, atStart: false) }
    guard let hit = top.hitTest(top.superview?.convert(p, from: nil) ?? p) else { return check(false, "something under the pointer") }
    hit.mouseDown(with: event(.leftMouseDown, p, w))
    if held != nil { pump(0.32) }
    while NSApp.nextEvent(matching: .leftMouseUp, until: nil, inMode: .default, dequeue: true) != nil {}
  }

  static let notch = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200,
                                   panelSize: NSSize(width: 440, height: 473))
  static let short = "Claude says: “Tidy up”", other = "Claude says: “Clean it”"
  static let long = "Claude says: “Tidy up the folder of the shop, then put back the two files that the last step of the build has taken away”"

  /// The page and the grown notch on one desk, as in the app.
  @MainActor final class Desk {
    let hub: OrbitWorkspace, source = Source(), live = Live(), page: AgentDashboard, window: NSPanel, rest: AgentDashboardRest, provider: String
    private var count = 0, ahead: TimeInterval = 0
    init(_ provider: String) {
      self.provider = provider
      let source = source, now = Date()
      hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
      hub.connect(defaults: UserDefaults(suiteName: "held-press-" + UUID().uuidString)!)
      hub.live = live
      OrbitWorkspace.shared = hub
      hub.startDiscovery(pageOpen: { true }, paused: { false })
      page = AgentDashboard(hub: hub)
      page.frame = NSRect(x: 0, y: 0, width: 760, height: 373)
      window = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 760, height: 373))
      window.contentView = page
      window.orderFrontRegardless()
      rest = AgentDashboardRest(hub: hub, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
      hub.desk.now = { [weak self] in Date(timeIntervalSinceNow: self?.ahead ?? 0) }
      hub.desk.changed = { [weak self] in self?.look() }
      let reports = (0..<2).map { i in
        AgentReport(provider: provider, key: NativeKey(provider: provider, digest: "\(i)"),
          process: .init(pid: pid_t(70_000 + i), birth: UInt64((now.timeIntervalSince1970 - 3600) * 1_000_000)),
          state: Fact(value: .waiting, source: .herdr, at: now), started: Fact(value: now.addingTimeInterval(-3600 - Double(i)), source: .herdr, at: now),
          project: Fact(value: "Orbit", source: .herdr, at: now))
      }
      Task { await source.say(reports) }
      let end = Date(timeIntervalSinceNow: 5)
      while hub.data.sessions.count < 2, Date() < end { hub.pollDiscovery(idle: false); AgentHeldPressAppProbe.pump(0.01) }
      check(hub.data.sessions.count == 2, "the agents are there")
      rest.configure([AgentHeldPressAppProbe.notch])
      rename()
    }
    func look() { page.tick(); page.layoutSubtreeIfNeeded(); rest.refresh(); rest.banner.faces.first?.layoutSubtreeIfNeeded() }
    func set(_ requests: [AgentRequest]) { live.requests = requests; look() }
    /// Nothing asks, and the last answer is forgotten.
    func clear() { set([]); later(1.3); look(); live.got = [] }
    /// Moves the desk's clock, so nobody has to wait.
    func later(_ seconds: TimeInterval) { ahead += seconds }
    func rename() {
      count += 1
      hub.agents.record(hub.data.sessions[0], AgentDetails(title: "Title \(count)", project: "Orbit", model: "Made up"), at: Date())
      look()
    }
    func ask(_ i: Int = 0, note: String?) -> AgentRequest {
      AgentRequest(id: UUID(), session: hub.data.sessions[i].id, provider: provider, project: "Orbit", kind: .command, tool: "Bash", body: "touch a",
                   note: note, asked: Date(timeIntervalSinceNow: -4), answers: [.deny, .always, .allow], always: "“Bash(touch a)”, in this project, for you")
    }
    var card: AgentRequestButtons { page.card.buttons! }
    var face: AgentRequestBanner.Face { rest.banner.faces.first! }
    func end() { rest.configure([]); window.contentView = nil; window.orderOut(nil); hub.stopDiscovery() }
  }
  typealias Spot = (name: String, answer: AgentRequest.Answer, button: @MainActor () -> StudyButton)
  static func spots(_ d: Desk) -> [Spot] {
    let who = d.provider + ", "
    return [(who + "page Allow", .allow, { d.card.allow }), (who + "page Deny", .deny, { d.card.deny }), (who + "page Always", .always, { d.card.always }),
            (who + "notch Allow", .allow, { d.face.buttons!.allow }), (who + "notch Deny", .deny, { d.face.buttons!.deny })]
  }
  static func with(_ r: AgentRequest, note: String?) -> AgentRequest { var r = r; r.note = note; return r }

  /// From one note to another, and whether the notch gets another height for it.
  static let notes: [(String, String?, String?, Bool)] = [
    ("a note comes", nil, short, true), ("one line becomes two", short, long, true), ("two lines become one", long, short, true),
    ("the note goes", short, nil, true), ("another note of the same height", short, other, false),
  ]

  // MARK: The note changes

  static func changes(_ d: Desk) {
    for (name, answer, button) in spots(d) {
      for (what, before, after, refits) in notes {
        let a = d.ask(note: before), b = with(a, note: after), what = "\(name): \(what)"
        d.set([a]); d.later(0.55)
        let old = button(), height = d.face.frame.height
        click(old) { d.set([b]) }
        check(d.live.got.isEmpty, "\(what): the held press answers nothing", d.live.got.count)
        d.live.got = []; d.set([]); d.later(1.3); d.set([a]); d.later(0.55); d.set([b])
        check((d.face.frame.height != height) == refits, "\(what): the notch's height", (height, d.face.frame.height))
        check(button() !== old && !button().isHidden, "\(what): new buttons")
        click(button())
        check(d.live.got.isEmpty, "\(what): their first moment is guarded", d.live.got.count)
        d.later(0.55); click(button())
        check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(what): then they answer, once", d.live.got.count)
        d.clear()
      }
    }
  }

  /// The change isn't drawn yet, or the first note is back before the button is let go.
  static func between(_ d: Desk) {
    for (name, _, button) in spots(d) {
      let a = d.ask(note: short), b = with(a, note: long)
      let ways: [(String, @MainActor () -> Void)] = [
        ("not drawn yet", { d.live.requests = [b] }),
        ("there and back", { d.set([b]); d.set([a]) }),
        ("there and back at one height", { d.set([with(a, note: other)]); d.set([a]) }),
        ("the request leaves and comes back changed", { d.set([]); d.set([b]) }),
        ("it leaves, comes back changed, then as it was", { d.set([]); d.set([b]); d.set([a]) }),
        ("the notch is covered, and the note is another after it", { d.rest.configure([]); d.set([b]); d.rest.configure([notch]) }),
      ]
      for (what, change) in ways {
        d.set([a]); d.later(0.55)
        click(button(), held: change)
        check(d.live.got.isEmpty, "\(name): \(what): the held press answers nothing", d.live.got.count)
        d.clear()
      }
    }
  }

  /// Presses that need no pointer. The notch never has the keyboard, and VoiceOver can still hold a button that is gone.
  static func withoutPointer(_ d: Desk) {
    for (name, answer, button) in spots(d) {
      for (back, note) in [(false, long), (true, long), (false, other), (true, other)] { // `other` keeps the notch's window
        let a = d.ask(note: short), what = "\(name): note of \(note.count), back again \(back)"
        d.set([a]); d.later(0.55)
        let old = button(), page = old.window === d.window
        if page { check(d.window.makeFirstResponder(old), "\(what): takes the keyboard") }
        d.set([with(a, note: note)])
        if back { d.set([a]) }
        d.later(0.55)
        if page {
          let next = d.window.firstResponder
          check(next !== old && next !== button() && !(next is StudyButton), "\(what): the keyboard is on no button of the new ones")
        }
        old.performClick(nil)
        _ = old.accessibilityPerformPress()
        check(d.live.got.isEmpty, "\(what): the old button answers nothing", d.live.got.count)
        _ = button().accessibilityPerformPress()
        check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(what): the new one does", d.live.got.count)
        d.clear()
      }
    }
  }

  /// Nothing new to agree to: the press counts, with any note.
  static func stays(_ d: Desk) {
    for (name, answer, button) in spots(d) {
      for note in [nil, short, long] {
        let a = d.ask(note: note), b = d.ask(1, note: long)
        let ways: [(String, @MainActor () -> Void)] = [("a new title", { d.rename() }), ("a second comes", { d.set([a, b]) }), ("both", { d.set([a, b]); d.rename() })]
        for (what, change) in ways {
          d.set([a]); d.later(0.55)
          let old = button()
          click(old, held: change)
          check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(name): \(what), note of \(note?.count ?? 0): answers once", d.live.got.count)
          d.clear()
        }
      }
    }
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    setvbuf(stdout, nil, _IOLBF, 0)
    AgentConnectSheet.home = .init()
    for provider in ["Claude", "Codex"] {
      let d = Desk(provider)
      for (name, part) in [("changes", changes), ("between", between), ("without a pointer", withoutPointer), ("stays", stays)] as [(String, (Desk) -> Void)] {
        let was = (passed, missed)
        part(d)
        print("PART \(provider) \(name): \(passed - was.0) passed, \(missed - was.1) missed")
      }
      d.end()
    }
    print("CHECKS \(passed) passed, \(missed) missed")
    if missed > 0 { exit(1) }
  }
}
