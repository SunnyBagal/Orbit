import AppKit

/// An agent's title, or how many wait behind it, changes while its request stands: the buttons, their guard time and the
/// keyboard stay, only that is drawn anew. Anything that changes what is allowed still makes new buttons. Made-up agents, real mouse events, no window
/// on the screen.
@main @MainActor
enum AgentTitlePressAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  actor Source: AgentAdapter, AgentJumping {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport] = []
    func open(_ session: AgentSession) async -> Bool { true }
    func bringForward() async -> Bool { true }
    func close() async {}
    func say(_ reports: [AgentReport]) { waiting += reports }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
  }
  final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], limits: [AgentLimit] = [], updated: Date? = Date(), works = true
    var got: [(UUID, AgentRequest.Answer)] = []
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { got.append((id, answer)); return works }
  }

  /// When the agents of a desk began to ask. The notch shows no hint that waited for a minute.
  static var now = Date()
  static func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  static func report(_ i: Int, _ name: String) -> AgentReport {
    let asked = now.addingTimeInterval(-Double(3 + i))
    return AgentReport(provider: "Claude", key: NativeKey(provider: "Claude", digest: "\(i)"),
      process: .init(pid: pid_t(70_000 + i), birth: UInt64((now.timeIntervalSince1970 - 3600) * 1_000_000)),
      state: Fact(value: .waiting, source: .herdr, at: asked), started: Fact(value: now.addingTimeInterval(-3600 - Double(i)), source: .herdr, at: now),
      project: Fact(value: "Orbit", source: .herdr, at: now),
      said: AgentSaid(place: "p\(i)", name: name, words: "Runs a thing", ask: .permission, since: asked))
  }

  // MARK: Real presses, in a window that is never on the screen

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

  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  static func words(_ view: NSView) -> String {
    all(view).filter { !$0.isHiddenOrHasHiddenAncestor }.flatMap { [$0.accessibilityLabel(), $0.accessibilityValue() as? String].compactMap { $0 } }.joined(separator: "|")
  }
  static func picture(_ view: NSView, _ part: NSRect) -> Data {
    guard let rep = view.bitmapImageRepForCachingDisplay(in: part) else { return Data() }
    view.cacheDisplay(in: part, to: rep)
    return rep.representation(using: .png, properties: [:]) ?? Data()
  }

  static let notch = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200,
                                   panelSize: NSSize(width: 440, height: 473))

  /// The page and the grown notch on one desk, as in the app.
  @MainActor final class Desk {
    let hub: OrbitWorkspace, source = Source(), live = Live(), page: AgentDashboard, window: NSPanel, rest: AgentDashboardRest
    private var count = 0, ahead: TimeInterval = 0
    init(connected: Bool = true) {
      now = Date()
      let source = source
      hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
      hub.connect(defaults: UserDefaults(suiteName: "title-press-" + UUID().uuidString)!)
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
      say([report(0, "one"), report(1, "two")]) { self.hub.data.sessions.count == 2 }
      rest.configure([notch])
      if connected { rename(0); rename(1) }
    }
    func say(_ reports: [AgentReport], _ done: () -> Bool) {
      Task { await source.say(reports) }
      let end = Date(timeIntervalSinceNow: 5)
      while !done(), Date() < end { hub.pollDiscovery(idle: false); pump(0.01) }
      check(done(), "the agents are there")
      look()
    }
    func look() { page.tick(); page.layoutSubtreeIfNeeded(); rest.refresh(); face?.layoutSubtreeIfNeeded() }
    func set(_ requests: [AgentRequest]) { live.requests = requests; look() }
    /// Nothing asks, and the last answer is forgotten.
    func clear() { set([]); later(1.3); look(); live.got = [] }
    /// Moves the desk's clock, so nobody has to wait.
    func later(_ seconds: TimeInterval) { ahead += seconds }
    func session(_ i: Int) -> UUID { hub.data.sessions.first { hub.detected[$0.id]?.said?.place == "p\(i)" }!.id }
    /// A title nobody had before.
    func rename(_ i: Int, _ title: String? = nil, project: String = "Orbit") {
      count += 1
      let id = session(i)
      hub.agents.record(hub.data.sessions.first { $0.id == id }!, AgentDetails(title: title ?? "Title \(count)", project: project, model: "Opus 5.6"), at: Date())
      look()
    }
    func title(_ i: Int) -> String { AgentWords(session(i), hub: hub)!.title }
    func ask(_ i: Int, _ body: String) -> AgentRequest {
      AgentRequest(id: UUID(), session: session(i), provider: "Claude", project: "Orbit", kind: .command, tool: "Bash", body: body,
                   asked: Date(timeIntervalSinceNow: -4), answers: [.deny, .always, .allow], always: "“Bash(\(body))”, in this project, for you")
    }
    var card: AgentRequestButtons { page.card.buttons! }
    var face: AgentRequestBanner.Face? { rest.banner.faces.first }
    func end() { rest.configure([]); window.contentView = nil; window.orderOut(nil); hub.stopDiscovery() }
  }
  typealias Spot = (name: String, answer: AgentRequest.Answer, button: @MainActor () -> StudyButton)
  static func spots(_ d: Desk) -> [Spot] {
    [("page Allow", .allow, { d.card.allow }), ("page Deny", .deny, { d.card.deny }), ("page Always", .always, { d.card.always }),
     ("notch Allow", .allow, { d.face!.buttons!.allow }), ("notch Deny", .deny, { d.face!.buttons!.deny })]
  }

  // MARK: The title changes

  static func presses() {
    let d = Desk()
    for (name, answer, button) in spots(d) {
      let a = d.ask(0, "touch a"), b = d.ask(1, "rm -r shop")
      func once(_ what: String) {
        check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(name): \(what): answers that request, once", d.live.got.map { ($0.0 == a.id, $0.1) })
        d.clear()
      }
      d.clear()
      d.set([a]); d.later(0.55); click(button()) { d.look() }; once("nothing changes")
      d.set([a]); d.later(0.55); click(button()) { d.rename(0) }; once("a new title while held")
      d.set([a]); d.later(0.55); click(button()) { d.rename(0, project: "elsewhere") }; once("a new title and folder while held")
      d.set([a]); d.later(0.55); click(button()) { d.rename(1, d.title(0)) }; once("another row takes the same title while held")
      d.set([a, b]); d.later(0.55); click(button()) { d.rename(0); d.rename(1) }; once("two wait and both titles change")
      d.set([a]); d.later(0.8); d.rename(0); d.later(0.1); click(button()); once("a new title 0.1 s before")
      d.set([a]); d.later(0.1)
      for _ in 0..<3 { d.rename(0); d.later(0.4) }
      click(button()); once("a new title every 0.4 s")
      // The guard counts from when the request came, no longer and no shorter.
      d.set([a]); d.later(0.3); d.rename(0); click(button())
      check(d.live.got.isEmpty, "\(name): a new title doesn't end the first moment", d.live.got.count)
      d.later(0.3); click(button()); once("the first moment isn't counted again")
    }
    d.end()
  }

  /// Others come and go behind the first request, then the first one goes.
  static func counts() {
    let d = Desk()
    for (name, answer, button) in spots(d) {
      let a = d.ask(0, "touch a"), b = d.ask(1, "rm -r shop")
      let cases: [(String, [AgentRequest], @MainActor () -> Void)] = [
        ("a second comes while held", [a], { d.set([a, b]) }), ("the second leaves while held", [a, b], { d.set([a]) }),
        ("a second comes and leaves while held", [a], { d.set([a, b]); d.set([a]) }),
        ("a second comes with a new title while held", [a], { d.live.requests = [a, b]; d.rename(0) }),
      ]
      for (what, before, change) in cases {
        d.set(before); d.later(0.55)
        let old = button()
        click(old, held: change)
        check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(name): \(what): answers that request, once", d.live.got.map { ($0.0 == a.id, $0.1) })
        d.clear()
      }
      d.set([a]); d.later(0.3); d.set([a, b]); click(button())
      check(d.live.got.isEmpty, "\(name): a second one doesn't end the first moment", d.live.got.count)
      d.later(0.3); click(button())
      check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(name): nor starts it again", d.live.got.count)
      d.clear()
      // The second takes the place of the first.
      d.set([a, b]); d.later(0.55)
      let old = button()
      click(old) { d.set([b]) }
      check(d.live.got.isEmpty && button() !== old, "\(name): the first goes while held: new buttons, no answer", d.live.got.map { $0.0 == b.id })
      d.set([a, b]); d.set([b]); click(button())
      check(d.live.got.isEmpty, "\(name): the second in its place: the first moment is guarded", d.live.got.count)
      d.later(0.55); click(button())
      check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (b.id, answer) }, "\(name): then it is answered", d.live.got.count)
      d.clear()
    }
    // Drawn and said as if both had been there from the start. Two hours on, so the time in the corner stands still.
    let a = d.ask(0, "touch a"), b = d.ask(1, "rm -r shop")
    d.later(7200); d.set([a])
    let (card, face) = (d.page.card, d.face!), held = d.card, notchHeld = face.buttons!
    let one = (picture(card, card.bounds), picture(face, face.bounds))
    d.set([a, b])
    check(d.card === held && d.face === face && face.buttons === notchHeld, "the same buttons with a second behind")
    check(card.clock.stringValue.hasPrefix("1 of 2 · ") && card.clock.accessibilityLabel()?.hasPrefix("Request 1 of 2, asked") == true && words(face).contains("1 of 2"), "card and notch say 1 of 2")
    let two = (picture(card, card.bounds), picture(face, face.bounds))
    d.set([a])
    check(card.clock.accessibilityLabel()?.hasPrefix("Asked") == true && !words(face).contains("1 of"), "and no longer when it left")
    check(picture(card, card.bounds) == one.0 && picture(face, face.bounds) == one.1 && two.0 != one.0 && two.1 != one.1, "drawn as before again")
    d.set([]); d.set([a, b])
    check(d.card !== held && picture(card, card.bounds) == two.0 && picture(d.face!, d.face!.bounds) == two.1, "drawn like one made anew")
    d.end()
  }

  static func keyboard() {
    let d = Desk()
    /// What Space does to the button that has the keyboard. The event itself needs a key window, and this one can't be that.
    func space() { (d.window.firstResponder as? NSButton)?.performClick(nil) }
    for (name, answer, button) in spots(d).prefix(3) {
      for renames in [false, true] {
        let a = d.ask(0, "touch a")
        d.set([a]); d.later(0.55)
        check(d.window.makeFirstResponder(button()), "\(name) takes the keyboard")
        if renames { d.rename(0) }
        check(d.window.firstResponder === button(), "\(name) keeps the keyboard, new title \(renames)")
        space()
        check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(name): Space answers that request, once, new title \(renames)", d.live.got.count)
        d.clear()
      }
    }
    d.end()
  }

  /// The buttons stay the same ones, and what is drawn is the new title with everything else as it was.
  static func drawing() {
    let d = Desk(), long = (1...60).map { "echo line \($0)" }.joined(separator: "\n")
    d.set([d.ask(0, long)])
    let card = d.page.card, clip = card.command.contentView
    clip.scroll(to: NSPoint(x: 0, y: 120))
    let held = d.card, notchHeld = d.face!.buttons!, look = d.face!.view, who = NSRect(x: 55, y: 32, width: 400, height: 15)
    // The time in the corner goes on, so it is left out.
    let foot = NSRect(x: 0, y: 50, width: card.bounds.width, height: card.bounds.height - 50)
    let (line, rest, above) = (picture(card, who), picture(card, foot), picture(d.face!, NSRect(x: 72, y: 16, width: 380, height: 15)))
    let below = NSRect(x: 0, y: 32, width: d.face!.bounds.width, height: d.face!.bounds.height - 32), under = picture(d.face!, below)
    d.rename(0, "Quite another name")
    check(d.card === held && d.face!.buttons === notchHeld && d.face!.view === look && look != nil, "the same buttons, on the card and in the notch")
    check(clip.bounds.minY == 120, "the command stays where it was scrolled to", clip.bounds.minY)
    for (what, view) in [("card", card), ("notch", d.face!)] as [(String, NSView)] {
      check(words(view).contains("“Quite another name” · Orbit"), "\(what): the new title is said", words(view).count)
    }
    check(picture(card, who) != line && picture(d.face!, NSRect(x: 72, y: 16, width: 380, height: 15)) != above, "the new title is drawn")
    check(picture(card, foot) == rest && picture(d.face!, below) == under, "and nothing else is")
    check(d.page.card.item?.title == "Quite another name" && d.rest.banner.item?.title == "Quite another name", "both hold the new title")
    // It has no title any more, then has one again.
    d.rename(0, "Claude"); d.rename(0, "Back again")
    check(d.card === held && words(card).contains("“Back again”") && words(d.face!).contains("“Back again”"), "from a title to none and back")
    d.end()
  }

  // MARK: What is allowed changes

  static func changes() {
    let d = Desk()
    func same(_ r: AgentRequest, id: UUID? = nil, kind: AgentRequest.Kind? = nil, tool: String? = nil, body: String? = nil) -> AgentRequest {
      AgentRequest(id: id ?? r.id, session: r.session, provider: r.provider, project: r.project, kind: kind ?? r.kind, tool: tool ?? r.tool, body: body ?? r.body,
                   place: r.place, note: r.note, asked: r.asked, answers: r.answers, always: r.always)
    }
    func with(_ r: AgentRequest, _ change: (inout AgentRequest) -> Void) -> AgentRequest { var r = r; change(&r); return r }
    let cases: [(String, (AgentRequest) -> AgentRequest)] = [
      ("another request", { same($0, id: UUID()) }), ("the command", { same($0, body: "touch b") }), ("the kind", { same($0, kind: .edit) }),
      ("the tool", { same($0, tool: "Shell") }), ("the note", { with($0) { $0.note = "Claude says: “Tidy up”" } }),
      ("the place", { with($0) { ($0.place, $0.note) = ("Runs in “old”.", "Runs in “old”.") } }), ("the place alone", { with($0) { $0.place = "Runs in “old”." } }),
      ("the rule", { with($0) { $0.always = "“Bash(touch *)”, in every project, for you" } }), ("the answers", { with($0) { $0.answers = [.deny, .allow] } }),
    ]
    var guarded = 0
    for (name, change) in cases {
      for (where_, answer, button) in spots(d) {
        // Together with a new title, so the one can't hide the other.
        for renames in [false, true] {
          let a = d.ask(0, "touch a"), next = change(a), what = "\(where_): \(name), new title \(renames)"
          d.set([a]); d.later(0.55)
          let old = button()
          click(old) { d.live.requests = [next]; if renames { d.rename(0) } else { d.look() } }
          let new = button()
          check(new !== old, "\(what): new buttons")
          // With another height the notch is a new window, and a press in the old one ends there: it can only answer what stood in it.
          if where_.hasPrefix("notch"), next.note != a.note {
            check(d.live.got.allSatisfy { $0 == (a.id, answer) }, "\(what): a held press answers nothing else", d.live.got.map { $0.1 })
            d.clear(); d.set([next])
          } else {
            check(d.live.got.isEmpty && old.window == nil, "\(what): a held press is dropped", d.live.got.map { $0.1 })
          }
          let stands = button()
          if !stands.isHidden, stands.window != nil {
            d.live.requests = [a]; d.look(); d.live.requests = [next]; d.look() // just come
            click(button())
            guarded += 1
            check(d.live.got.isEmpty, "\(what): the first moment is guarded", d.live.got.map { $0.1 })
            d.later(0.55); click(button())
            check(d.live.got.count == 1 && d.live.got.allSatisfy { $0 == (next.id, answer) }, "\(what): then it answers", d.live.got.count)
          }
          d.clear()
        }
      }
    }
    // Not the notch without the place in the note: Allow isn't there. Nor Always, where the rule has no answer.
    check(guarded == 2 * (cases.count * 5 - 2), "every other button was pressed in its first moment", guarded)
    // Privacy mode, and an answer that didn't go out.
    let a = d.ask(0, "touch a")
    d.set([a]); d.later(0.55)
    var old = (d.card, d.face!.buttons!)
    d.hub.agentPrivacy = true; d.rename(0)
    check(d.card !== old.0 && d.face!.buttons! !== old.1 && !d.card.allow.isEnabled && !words(d.page.card).contains("Title"), "Privacy mode: new buttons, no Allow and no title")
    d.hub.agentPrivacy = false; d.rename(0)
    click(d.card.allow); click(d.face!.buttons!.allow)
    check(d.live.got.isEmpty, "Privacy mode is off: the first moment is guarded", d.live.got.count)
    d.live.works = false
    d.later(0.55); old = (d.card, d.face!.buttons!)
    click(d.card.allow)
    check(d.live.got.count == 1 && d.card !== old.0 && d.face!.buttons! !== old.1 && d.card.allow.isHidden && words(d.page.card).contains("Not sent"), "Not sent: new buttons")
    d.end()
  }

  // MARK: Orbit doesn't see what it asks

  final class Connection: AgentConnection {
    let words = ClaudeConnect.explanation, usualFolder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    var chosen: [URL] = [], connected: [URL] = []
    func proposal(_ folder: URL, connects: Bool) throws(AgentConnectTrouble) -> AgentConnectProposal {
      AgentConnectProposal(folder: folder, connects: connects, text: "") { () throws(AgentConnectTrouble) in }
    }
  }

  static func hints() {
    AgentConnectSheet.home = .init(claude: Connection(), codex: nil, folder: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                                   defaults: UserDefaults(suiteName: "title-press-" + UUID().uuidString)!)
    defer { AgentConnectSheet.home = .init() }
    let d = Desk(connected: false)
    d.look()
    guard d.page.card.item?.hint?.connects == true, d.face != nil else { return check(false, "a request Orbit can't see") }
    var opened: [UUID] = [], turned: [String] = []
    d.page.review = { opened.append($0) }
    d.page.card.connect = { turned.append($0) }
    let asks = d.page.card.item!.request.session, i = asks == d.session(0) ? 0 : 1
    let buttons: [() -> StudyButton] = [{ d.card.open }, { d.card.connect }]
    for (n, button) in buttons.enumerated() {
      d.later(0.55)
      let before = d.page.card.item!.hint!.about, held = d.card, inNotch = d.face?.buttons
      click(button()) { d.say([report(i, "fresh name \(n)")]) { d.title(i) != before } }
      check(d.page.card.item?.hint?.about != before && words(d.page.card).contains(d.title(i)), "the hint says the new title \(n)")
      check(d.card === held && d.face?.buttons === inNotch && inNotch != nil, "the hint keeps its buttons \(n)")
    }
    check(opened == [asks] && turned == ["Claude"], "a new title while Open pane and Turn on Allow are held: each works once", (opened.count, turned.count))
    d.end()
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
    for (name, part) in [("presses", presses), ("counts", counts), ("keyboard", keyboard), ("drawing", drawing), ("changes", changes), ("hints", hints)] as [(String, () -> Void)] {
      let was = (passed, missed)
      part()
      print("PART \(name): \(passed - was.0) passed, \(missed - was.1) missed")
    }
    print("CHECKS \(passed) passed, \(missed) missed")
    if missed > 0 { exit(1) }
  }
}
