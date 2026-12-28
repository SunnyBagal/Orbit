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

  /// Orbit with Claude Code connected, and one session in this probe's parent process.
  @MainActor final class App {
    let folder: String, hub: OrbitWorkspace
    private let pid = getppid(), birth = ClaudeHelper.birth(getppid())!

    init(_ name: String) {
      mkdir(name, 0o700)
      folder = name
      let own = Hub()
      let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { projects in
        [ClaudeAdapter(projects: projects, wake: { Task { @MainActor in own.hub?.ask(only: .claude) } }, folder: name,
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

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    for (name, part) in [("a subagent asks", subagent)] as [(String, () -> Void)] {
      let before = (passed, missed)
      part()
      print("PART \(name): \(passed - before.0) passed, \(missed - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS an agent that waits says so")
  }
}
