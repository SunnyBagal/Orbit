import AppKit
import os

/// An agent that waits says so: in its row, in the right words, in the notch, and when an answer didn't go out.
/// Claude Code's notes and requests come over this run's own sockets. Made-up sessions, no Claude Code, nothing on the screen.
@main @MainActor
enum AgentWaitsAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }
  static func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  @MainActor final class Hub { weak var hub: OrbitWorkspace? }

  /// A host such as Herdr, which knows the same process.
  actor Host: AgentAdapter {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport] = []
    func say(_ report: AgentReport) { waiting.append(report) }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
    func close() async {}
  }

  /// Orbit with Claude Code connected, and one session in this probe's parent process.
  @MainActor final class App {
    let folder: String, hub: OrbitWorkspace
    private let pid = getppid(), birth = ClaudeHelper.birth(getppid())!

    init(_ name: String, host: Host? = nil) {
      mkdir(name, 0o700)
      folder = name
      let own = Hub()
      let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { projects in
        [host].compactMap { $0 } + [ClaudeAdapter(projects: projects, wake: { Task { @MainActor in own.hub?.ask(only: .claude) } }, folder: name,
                       isHelper: { _ in true }, version: { _ in "2.1.355" })]
      }, usage: nil)
      self.hub = hub
      own.hub = hub
      hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-waits-" + UUID().uuidString)!)
      hub.startDiscovery(pageOpen: { false }, paused: { false })
      // As the notch does: it looks again whenever the requests change.
      hub.onLive = { [weak hub] in if let hub { _ = hub.desk.item(hub) } }
      poll()
    }

    func poll() { for _ in 0..<3 { hub.pollDiscovery(idle: false); pump(0.05) } } // more than once, as one can meet a look that's under way
    func message(_ event: ClaudeEvent, ago: TimeInterval = 0) -> ClaudeMessage {
      ClaudeMessage(event: event, session: "one", at: UInt64((Date().timeIntervalSince1970 - ago) * 1_000_000), pid: pid, birth: birth)
    }
    /// Leaves a note, as Claude Code's hook does, and doesn't look.
    func leave(_ event: ClaudeEvent, ago: TimeInterval = 0, _ edit: (inout ClaudeMessage) -> Void = { _ in }) {
      var note = message(event, ago: ago)
      edit(&note)
      let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
      send(fd, note.bytes, note.bytes.count, 0)
      close(fd)
    }
    func note(_ event: ClaudeEvent, ago: TimeInterval = 0, _ edit: (inout ClaudeMessage) -> Void = { _ in }) {
      leave(event, ago: ago, edit)
      poll()
    }
    /// A request of the session itself, on its own connection.
    func ask(_ command: String) -> (line: Int32, card: AgentRequest?) {
      var ask = message(.asks)
      (ask.tool, ask.body, ask.folder, ask.root) = ("Bash", command, "/Users/x/storefront", "/Users/x/storefront")
      let fd = ChatChannel.open(ClaudeChannel.requests(in: folder), with: { connect($0, $1, $2) })!
      let frame = withUnsafeBytes(of: UInt32(ask.bytes.count).littleEndian, Array.init) + ask.bytes
      send(fd, frame, frame.count, 0)
      pump(0.2)
      return (fd, hub.live?.requests.first)
    }
    /// The scan finds the app around the session, so there is something to open.
    func scan() {
      let process = AgentProcess.ID(pid: pid, birth: birth)
      hub.applyDiscovery(AgentSnapshot(sessions: [.init(id: process, agent: "Claude", host: AgentHost(id: process, name: "Terminal", bundle: "com.example.terminal"))]), at: Date())
    }
    func report(_ state: AgentSession.State, _ said: AgentSaid, ago: TimeInterval) -> AgentReport {
      AgentReport(provider: "Claude", process: .init(pid: pid, birth: birth), state: Fact(value: state, source: .herdr, at: Date(timeIntervalSinceNow: -ago)), said: said)
    }
    /// What the closed notch would grow for.
    var hint: AgentHint? { hub.desk.item(hub, fresh: true)?.hint }
    var row: AgentSession? { hub.detected.values.first { $0.ended == nil } }
    var words: AgentWords? { row.flatMap { AgentWords($0.id, hub: hub) } }
    /// Whether the notch's dot and the lists see that somebody has to come.
    var needsYou: Bool { row?.state.value == .waiting && hub.data.sessions.contains { $0.id == row?.id && $0.state == .attention } }
    func stop() { hub.stopDiscovery() }
  }

  /// A subagent's permission question reaches the row of its session, with its own time.
  static func subagent() {
    let app = App("sub")
    defer { app.stop() }
    app.note(.prompt, ago: 60)
    app.note(.tool, ago: 50) { ($0.use, $0.action) = ("t", "Task") }
    check(app.row?.state.value == .working, "the session works", app.row?.state.value as Any)
    app.note(.waits) { $0.agent = "a1" }
    check(app.needsYou, "its subagent asks: the row needs you", app.row?.state.value as Any)
    check(app.words?.since.map { abs($0.timeIntervalSinceNow) < 5 } == true, "asked now, not when the session last did something", app.words?.since as Any)
    app.note(.toolDone) { $0.agent = "a1" }
    check(app.row?.state.value == .working && !app.needsYou, "answered in the terminal: it works again", app.row?.state.value as Any)
    app.note(.turnDone)
    check(app.row?.state.value == .yourTurn, "its turn ends", app.row?.state.value as Any)
    app.note(.waits) { $0.agent = "a2" }
    check(app.needsYou, "a subagent in the background asks after it", app.row?.state.value as Any)
    app.note(.agentDone) { $0.agent = "a2" }
    check(app.row?.state.value == .yourTurn, "and once that one is done it's your turn", app.row?.state.value as Any)
  }

  /// An answer that comes too late, or can't go out, says so after its request has gone.
  static func unsent() {
    let app = App("unsent"), desk = app.hub.desk
    defer { app.stop() }
    var ahead: TimeInterval = 0
    desk.now = { Date(timeIntervalSinceNow: ahead) }
    app.note(.prompt, ago: 5)
    let (line, card) = app.ask("npm run build")
    defer { close(line) }
    guard let card, card.answers == [.deny, .allow] else { return check(false, "a card with Deny and Allow") }
    app.leave(.toolDone) { $0.use = "t" } // Yes in the terminal, and Orbit hasn't looked yet
    desk.answer(card, .deny, app.hub.live)
    check(app.hub.live?.requests.isEmpty == true, "the request is over")
    let item = desk.item(app.hub)
    check(item?.phase == .failed && item?.request.id == card.id, "Deny that came too late: Not sent", item?.phase as Any)
    let banner = AgentRequestBanner(hub: app.hub)
    let notch = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200, panelSize: NSSize(width: 440, height: 473))
    check(banner.update([notch], animated: false) && banner.faces.first?.buttons?.deny.isHidden == true, "in the notch too, with nothing left to press twice")
    banner.hide()
    app.poll()
    check(desk.item(app.hub)?.phase == .failed, "the next look doesn't take it away")
    let (other, new) = app.ask("npm run lint")
    check(new != nil && desk.item(app.hub)?.phase == .asks && desk.item(app.hub)?.request.id == new?.id, "a new request comes before it", desk.item(app.hub)?.phase as Any)
    close(other)
    app.leave(.toolDone) { $0.use = "t" }
    app.poll()
    check(desk.item(app.hub) == nil, "and it doesn't come back after that one", desk.item(app.hub)?.phase as Any)
    // Left alone, it goes by itself.
    app.note(.prompt)
    let (late, third) = app.ask("npm run dev")
    defer { close(late) }
    app.leave(.toolDone) { $0.use = "t" }
    if let third { desk.answer(third, .allow, app.hub.live) }
    check(desk.item(app.hub)?.phase == .failed, "Allow that came too late: Not sent", desk.item(app.hub)?.phase as Any)
    ahead = 6
    check(desk.item(app.hub) == nil, "after a moment it goes", desk.item(app.hub)?.phase as Any)
    // The next request is asked as ever.
    app.note(.prompt)
    let (next, second) = app.ask("npm test")
    defer { close(next) }
    check(second != nil && desk.item(app.hub)?.phase == .asks && desk.item(app.hub)?.request.id == second?.id, "the next one asks")
    if let second { desk.answer(second, .allow, app.hub.live) }
    check(desk.item(app.hub)?.phase == .sent, "and an answer that goes out says Sent", desk.item(app.hub)?.phase as Any)
  }

  /// A turn that ended with an error asks nothing, and says so with every page closed.
  static func failure() {
    let app = App("failure")
    defer { app.stop() }
    app.note(.prompt, ago: 9)
    app.note(.turnFailed)
    check(app.needsYou, "a failed turn needs you", app.row?.state.value as Any)
    check(app.words?.line == "Reports an error", "it reports an error", app.words?.line as Any)
    check(app.words?.detail.contains("what went wrong") == true, "and its pane shows what went wrong", app.words?.detail as Any)
    app.note(.compacted)
    check(app.words?.line == "Reports an error", "making room in the context doesn't change that", app.words?.line as Any)
    app.note(.prompt)
    check(app.words?.rank == .working && app.words?.line.contains("error") == false, "the next prompt ends that", app.words?.line as Any)
    app.note(.waits)
    check(app.needsYou && app.words?.line == "Asks you something", "a question after it is a question", app.words?.line as Any)
  }

  /// What a connected Claude Code asks without a request: the notch says so and offers the app, and never a switch that is on.
  static func hints() {
    let app = App("hints")
    defer { app.stop() }
    app.note(.prompt, ago: 90)
    app.scan()
    check(app.hint == nil, "it works: no hint", app.hint as Any)
    app.note(.waits) { $0.agent = "a1" }
    check(app.hint?.asks == "asks you something" && app.hint?.connects == false && app.hint?.open == "Open app", "a subagent asks: the notch says so, with Open", app.hint as Any)
    app.note(.toolDone) { $0.agent = "a1" }
    check(app.hint == nil, "answered: the hint goes", app.hint as Any)
    app.note(.waits)
    check(app.hint != nil, "a question of its own that is no request, too")
    app.note(.toolDone)

    let (line, card) = app.ask("npm run build")
    check(card != nil && app.hint == nil && app.hub.desk.item(app.hub)?.request.id == card?.id, "a request has its card and no hint", app.hint as Any)
    app.note(.waits)
    close(line)
    app.poll()
    check(app.hub.live?.requests.isEmpty == true && app.hint == nil, "a request that went, as with a Yes in the terminal, leaves no hint", app.hint as Any)
    app.note(.turnFailed)
    check(app.needsYou && app.hint == nil, "an error is no question", app.hint as Any)
  }

  /// The same in Herdr, whether or not Herdr has seen the question.
  static func hosted() {
    let host = Host(), app = App("hosted", host: host)
    defer { app.stop() }
    func say(_ report: AgentReport) {
      let done = OSAllocatedUnfairLock(initialState: false)
      Task { await host.say(report); done.withLock { $0 = true } }
      while !done.withLock({ $0 }) { pump(0.005) }
      app.poll()
    }
    app.note(.prompt, ago: 300)
    app.scan()
    say(app.report(.working, AgentSaid(place: "t1", words: "Runs the tests", since: Date(timeIntervalSinceNow: -300)), ago: 300))
    check(app.words?.rank == .working && app.hint == nil, "it works", app.hint as Any)
    app.note(.waits) { $0.agent = "a1" }
    check(app.hint != nil && app.hint?.said == nil, "its subagent asks: a hint, without the words about the work before", app.hint as Any)
    check(app.words?.since.map { abs($0.timeIntervalSinceNow) < 5 } == true, "and the time of the question", app.words?.since as Any)
    say(app.report(.waiting, AgentSaid(place: "t1", words: "May I run it?", ask: .permission, since: Date()), ago: 0))
    check(app.hint?.asks == "asks for permission" && app.hint?.connects == false, "Herdr knows more: its words", app.hint as Any)
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    for (name, part) in [("a subagent asks", subagent), ("an answer that wasn't sent", unsent), ("a turn that failed", failure),
                         ("the notch's hint", hints), ("the hint in Herdr", hosted)] as [(String, () -> Void)] {
      let before = (passed, missed)
      part()
      print("PART \(name): \(passed - before.0) passed, \(missed - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS an agent that waits says so")
  }
}
