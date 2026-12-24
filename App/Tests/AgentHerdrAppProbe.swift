import AppKit
import Darwin

/// Agents from the scan and from a made-up Herdr, through the workspace to every page and the closed notch.
/// Private sockets, synthetic processes and folders. Pictures go to the probe's own temporary folder.
@main
@MainActor
enum AgentHerdrAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    setvbuf(stdout, nil, _IOLBF, 0)
    signal(SIGPIPE, SIG_IGN) // a stand-in may answer someone who has hung up
    // Short relative socket names: a full path can be too long for a socket address.
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    verifyOneRow()
    verifyStates()
    verifyClosedNotch()
    verifyLoss()
    verifySwitch()
    verifySilence()
    verifyJump()
    try verifyStatusFile()
    verifyPrivacy()
    verifyEnds()
    verifyRows()
    try takePictures()
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS Herdr agents: one row, states, closed notch, loss, switch, silence, jump, status file, privacy, ends")
  }

  // MARK: Stand-ins

  private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
      get { lock.withLock { stored } }
      set { lock.withLock { stored = newValue } }
    }
  }

  /// Answers each connection with `reply`, or what `answers` makes of it, once it has read `lines` lines.
  private final class Server: @unchecked Sendable {
    let path: String
    private let lines: Int
    private let reply: Shared<String>
    private let answers: (@Sendable (String) -> String)?
    private let peer = Shared<Int32>(-1)
    private let listener: Int32
    let connections = Shared(0)
    let heard = Shared("")

    init(_ path: String, lines: Int = 2, reply: String = "", answers: (@Sendable (String) -> String)? = nil) {
      self.path = path
      self.lines = lines
      self.reply = Shared(reply)
      self.answers = answers
      unlink(path)
      listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread { [self] in serve() }
    }

    private func serve() {
      while true {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        var text = [UInt8](), byte: UInt8 = 0
        while text.filter({ $0 == 10 }).count < lines, Darwin.read(fd, &byte, 1) == 1 { text.append(byte) }
        heard.value = String(decoding: text, as: UTF8.self)
        peer.value = fd
        connections.value += 1
        send(answers?(heard.value) ?? reply.value)
      }
    }
    func send(_ text: String) {
      let bytes = Array(text.utf8)
      _ = bytes.withUnsafeBytes { Darwin.write(peer.value, $0.baseAddress, $0.count) }
    }
    func quit() { unlink(path); shutdown(peer.value, SHUT_RDWR) } // the listener's number must not be reused under accept
  }

  /// Herdr 0.1.21's window with made-up panes: t9 in front, t2 in the tab behind it. `ls` and `status` only tell. Every
  /// other line is kept in `did`, and only an `agent.focus` it takes moves anything.
  private final class HerdrWindow: @unchecked Sendable {
    private let front = Shared("t9"), refusal = Shared<String?>(nil)
    let did = Shared<[String]>([])
    func refuse(_ error: String) { refusal.value = error }
    func answer(_ line: String) -> String {
      let shown = front.value
      switch line {
      case "": return "" // a look at who listens
      case #"{"ls":true}"# + "\n":
        let tabs = ["t9", "t2"].map { #"{"id":"tab-\#($0)","name":"1","active":\#($0 == shown),"settled":false,"terminals":[{"terminal":"\#($0)","pane":"pane-\#($0)","status":"working","app":"claude-code","name":null,"sub_agents":[]}]}"# }
        return #"{"spaces":[{"id":"space-1","name":"Alpha","folder":"/tmp","machine":null,"active":true,"tabs":[\#(tabs.joined(separator: ","))]}],"recent":[]}"# + "\n"
      case #"{"status":true}"# + "\n":
        return #"{"zoom":1.0,"font_size":14.0,"ui_font_size":13.0,"space":"space-1","tab":"tab-\#(shown)","focused_pane":"pane-\#(shown)","layout":"main","agent":"\#(shown)","floats":{},"overlays":[],"errors":[]}"# + "\n"
      default:
        did.value.append(line)
        if let error = refusal.value { return #"{"error":"\#(error)"}"# + "\n" }
        for address in ["t2", "t9"] where line == #"{"do":"agent.focus","args":{"terminal":"\#(address)"}}"# + "\n" { front.value = address }
        return #"{"ok":true}"# + "\n"
      }
    }
  }

  /// Answers only when told to.
  private final class Gate: AgentAdapter, @unchecked Sendable {
    let source = AgentSource.herdr
    let calls = Shared(0), closed = Shared(false)
    private let answers = Shared<[CheckedContinuation<[AgentReport], Never>]>([])
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] {
      calls.value += 1
      return await withCheckedContinuation { answers.value.append($0) }
    }
    func close() async { closed.value = true }
    func answer(_ reports: [AgentReport]) {
      let waiting = answers.value
      answers.value = []
      waiting.forEach { $0.resume(returning: reports) }
    }
  }

  private static let base = floor(Date().timeIntervalSince1970) - 1000
  private static func time(_ seconds: Double) -> Date { Date(timeIntervalSince1970: base + seconds) }
  private static func ms(_ seconds: Double) -> Int { Int((base + seconds) * 1000) }

  private static func process(_ pid: pid_t, _ name: String, tty: dev_t?, birth: Double = 10) -> AgentProcess {
    AgentProcess(id: .init(pid: pid, birth: UInt64((base + birth) * 1_000_000)), parent: 1, terminal: tty, name: name)
  }

  @MainActor private struct World {
    let hub: OrbitWorkspace
    let server: Server
    let window: String
    let table: Shared<[pid_t: AgentProcess]>
    let raised: Shared<Int>
    let defaults: UserDefaults

    func session(_ pid: pid_t) -> WatchSession? {
      hub.data.sessions.first { hub.detected[$0.id]?.process?.pid == pid }
    }
    func word(_ pid: pid_t) -> String? { session(pid).flatMap(hub.word) }
    /// One wake of the clipboard check after another, as in the app, until `ok`.
    func poll(until ok: () -> Bool) -> Bool {
      let end = Date(timeIntervalSinceNow: 4)
      while !ok(), Date() < end { hub.pollDiscovery(idle: false); AgentHerdrAppProbe.run(0.02) }
      return ok()
    }
    /// Long enough for an answer, when none should show.
    func settle() { for _ in 0..<5 { hub.pollDiscovery(idle: false); AgentHerdrAppProbe.run(0.02) } }
    func scan(_ pids: [pid_t], host: AgentHost? = nil, project: String? = nil) {
      hub.applyDiscovery(AgentSnapshot(sessions: pids.compactMap { table.value[$0] }.map {
        .init(id: $0.id, agent: $0.agent!, host: host, project: project)
      }), at: Date())
    }
    func close() { hub.stopDiscovery(); hub.onChange = nil; hub.onTelemetry = nil; hub.onLibraryChange = nil; server.quit() }
  }

  private static func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  private static var made = 0
  /// A workspace whose sweeps never read this Mac. A sweep's result is given by `scan`.
  private static func world(_ processes: [AgentProcess], _ terminals: [String], reply: String? = nil) -> World {
    made += 1
    let server = Server("core\(made).sock", reply: reply ?? greeting(terminals)), window = "window\(made).sock"
    let table = Shared(Dictionary(uniqueKeysWithValues: processes.map { ($0.id.pid, $0) })), raised = Shared(0)
    let hub = workspace { projects in
      [HerdrAdapter(projects: projects, socket: server.path, window: window,
                    processes: HerdrProcesses(find: { table.value[$0] }, group: { _ in [] }), raise: { raised.value += 1 })]
    }
    return World(hub: hub.0, server: server, window: window, table: table, raised: raised, defaults: hub.1)
  }

  private static func workspace(_ adapters: @escaping @MainActor (@escaping @Sendable () -> Bool) -> [any AgentAdapter])
    -> (OrbitWorkspace, UserDefaults) {
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: adapters)
    let defaults = UserDefaults(suiteName: "orbit-agent-herdr-" + UUID().uuidString)!
    hub.connect(defaults: defaults)
    OrbitWorkspace.shared = hub // the pages use this one
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    return (hub, defaults)
  }

  private static func greeting(_ terminals: [String], seq: Int = 10) -> String {
    #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n" +
      #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":\#(seq),"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n"
  }
  private static func status(_ word: String?, _ app: String) -> String {
    word.map { #"{"app":"\#(app)","state":"\#($0)"}"# } ?? "null"
  }
  private static func terminal(_ address: String, root: pid_t, front: pid_t? = nil, _ word: String?, app: String = "claude-code",
                               at since: Double = 50, folder: String = "/work/alpha") -> String {
    #"{"address":"\#(address)","state":"live","pid":\#(root),"argv":["SECRET-ARGV"],"cwd":"/","title":"SECRET-TITLE","labels":{},"foreground":{"pid":\#(front ?? root),"name":"x","argv":["SECRET-ARGV"],"cwd":"\#(folder)"},"status":\#(status(word, app)),"status_ms":\#(word == nil ? "null" : "\(ms(since))"),"finished_ms":null}"#
  }
  private static func word(_ seq: Int, _ address: String, _ word: String?, at: Double, app: String = "claude-code") -> String {
    #"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"status","terminal":"\#(address)","data":{"status":\#(status(word, app)),"records":{},"reported":true,"status_ms":\#(ms(at))}}}"# + "\n"
  }

  private static func front(_ seq: Int, _ address: String, _ pid: pid_t) -> String {
    #"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"foreground","terminal":"\#(address)","data":{"pid":\#(pid),"cwd":"/work/alpha"}}}"# + "\n"
  }

  private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
  private static func library() -> SessionsPage {
    let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 800, height: 620))
    page.show(agents: true)
    page.layoutSubtreeIfNeeded()
    return page
  }
  private static func rows(_ page: SessionsPage) -> [String] {
    descendants(page).compactMap { ($0 as? SessionRow)?.accessibilityLabel() }
  }
  private static func watch(_ hub: OrbitWorkspace) -> NotchSessionsPage {
    let page = NotchSessionsPage()
    page.onDashboard = {}
    page.frame = NSRect(x: 0, y: 0, width: 450, height: page.height(for: 450))
    page.refresh()
    return page
  }
  private static func full(_ hub: OrbitWorkspace) -> AgentDashboard {
    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 696, height: page.height(for: 696))
    page.refresh()
    page.layoutSubtreeIfNeeded()
    return page
  }
  private static func titles(_ view: NSView) -> [String] {
    descendants(view).compactMap { $0 as? StudyButton }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.title)
  }

  // MARK: Cases

  private static func verifyOneRow() {
    var w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "working")])
    w.scan([20])
    let id = w.session(20)?.id
    check("a scanned agent runs, with no app known", w.word(20) == "Running" && w.session(20)?.app == "Host unknown")
    check("the scan first: Herdr's word joins the row", w.poll { w.word(20) == "Working" })
    check("the scan first: one row, the same one", w.hub.data.sessions.count == 1 && w.session(20)?.id == id)
    check("the row names Herdr", w.session(20)?.app == "Herdr" && w.session(20)?.bundle == "dev.herdr.app")
    w.scan([20])
    check("a later sweep changes nothing", w.hub.data.sessions.count == 1 && w.word(20) == "Working")
    w.close()

    w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "done")])
    check("Herdr first: a row by itself", w.poll { w.word(20) == "Your turn" })
    let first = w.session(20)?.id
    w.scan([20])
    check("Herdr first: the scan joins it", w.hub.data.sessions.count == 1 && w.session(20)?.id == first && w.word(20) == "Your turn")
    // An app around Herdr's core doesn't hide that the pane is Herdr's.
    w.scan([20], host: AgentHost(id: .init(pid: 2, birth: 2), name: "Terminal", bundle: "example.terminal"))
    check("Herdr stays the app", w.session(20)?.app == "Herdr")
    w.close()
  }

  private static func verifyStates() {
    let w = world([process(20, "claude", tty: 1), process(30, "codex", tty: 2)], [terminal("t2", root: 20, nil)])
    w.scan([20, 30])
    check("no word is Running", w.poll { w.session(20)?.app == "Herdr" } && w.word(20) == "Running")
    var seq = 10
    for (name, expected, state) in [("working", "Working", WatchSession.State.running), ("blocked", "Needs you", .attention),
                                    ("idle", "Your turn", .running), ("error", "Needs you", .attention),
                                    ("done", "Your turn", .running), ("dancing", "Running", .running)] {
      seq += 1
      w.server.send(word(seq, "t2", name, at: Double(50 + seq)))
      check("\(name) is \(expected)", w.poll { w.word(20) == expected } && w.session(20)?.state == state)
      // The same word on every page.
      let page = library()
      check("Library says \(expected)", rows(page).contains { $0.contains("alpha, \(name == "error" ? "Reports an error" : "Claude · Herdr"), \(expected)") })
      page.stop()
      check("notch says \(expected)", descendants(watch(w.hub)).contains {
        ($0 as? NotchHit)?.accessibilityLabel()?.contains("alpha, Claude · Herdr, \(expected)") == true })
      check("full page says \(expected)", w.session(20).flatMap { full(w.hub).sessions.rows[$0.id]?.summary }?
        .contains("alpha, Claude · Herdr, \(expected)") == true)
    }
    // Stopped with control-Z and back again, with no new word from the agent.
    let shell = world([process(40, "zsh", tty: 3), process(41, "claude", tty: 3)], [terminal("t4", root: 40, front: 41, "working")])
    _ = shell.poll { shell.word(41) == "Working" }
    shell.server.send(front(11, "t4", 40))
    check("a stopped agent is only Running", shell.poll { shell.word(41) == "Running" })
    shell.server.send(front(12, "t4", 41))
    check("its word comes back with it", shell.poll { shell.word(41) == "Working" })
    shell.close()
    OrbitWorkspace.shared = w.hub
    check("an agent nobody reports on is Running", w.word(30) == "Running" && w.session(30)?.app == "Host unknown")
    w.scan([20])
    check("Ended", w.word(30) == "Ended")
    let fact = Fact(value: AgentSession.State.working, source: .herdr, at: time(1), estimated: true)
    let guess = AgentSession(id: UUID(), provider: "Claude", state: fact, started: Fact(value: time(0), source: .herdr, at: time(1)))
    check("an estimated state doesn't look exact", guess.word == "Likely working")
    w.close()
  }

  private static func verifyClosedNotch() {
    let w = world([process(20, "claude", tty: 1), process(21, "claude", tty: 2)],
                  [terminal("t2", root: 20, "working"), terminal("t3", root: 21, "done")])
    let rest = AgentDashboardRest(hub: w.hub, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
    var changes = 0
    w.hub.onChange = { _ in changes += 1; rest.refresh() }
    w.hub.onTelemetry = { rest.refresh() }
    rest.configure([NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900),
                                  menuBarHeight: 32, notchWidth: 200, panelSize: NSSize(width: 440, height: 473))])
    w.scan([20, 21])
    _ = w.poll { w.word(20) == "Working" && w.word(21) == "Your turn" }
    let calm = rest.current
    changes = 0
    check("two agents run, none asks", calm?.count == 2 && calm?.waiting == 0)
    w.server.send(word(11, "t2", "done", at: 61) + word(12, "t3", "working", at: 62))
    check("Working and Your turn don't reach the closed notch",
          w.poll { w.word(20) == "Your turn" && w.word(21) == "Working" } && changes == 0 && rest.current == calm)
    w.server.send(word(13, "t2", "blocked", at: 63))
    check("Needs you is counted", w.poll { w.word(20) == "Needs you" } && rest.current?.waiting == 1 && changes == 1)
    check("and spoken", rest.current?.spoken.hasPrefix("1 needs attention") == true)
    w.server.send(word(14, "t3", "error", at: 64))
    check("so is an error", w.poll { w.word(21) == "Needs you" } && rest.current?.waiting == 2 && rest.current?.alone == true)
    w.server.send(word(15, "t2", "working", at: 65) + word(16, "t3", "idle", at: 66))
    check("both clear with the state", w.poll { w.word(20) == "Working" && w.word(21) == "Your turn" } && rest.current == calm)
    rest.configure([])
    w.close()
  }

  private static func verifyLoss() {
    let w = world([process(20, "claude", tty: 1), process(21, "claude", tty: 2)],
                  [terminal("t2", root: 20, "blocked"), terminal("t3", root: 21, "working")])
    w.scan([20, 21])
    _ = w.poll { w.word(20) == "Needs you" && w.word(21) == "Working" }
    let ids = w.hub.data.sessions.map(\.id)
    w.server.quit()
    check("Herdr quits: only Running is left", w.poll { w.word(20) == "Running" && w.word(21) == "Running" })
    check("the request leaves the closed notch", AgentDashboardRest.Chips.waiting(w.hub.data) == 0)
    check("the rows stay", w.hub.data.sessions.map(\.id) == ids && w.session(20)?.finished == nil)
    let again = Server(w.server.path, reply: greeting([terminal("t2", root: 20, "blocked"), terminal("t3", root: 21, "done")], seq: 1))
    check("Herdr returns: its words do too", w.poll { w.word(20) == "Needs you" && w.word(21) == "Your turn" }
      && w.hub.data.sessions.map(\.id) == ids)
    w.close()
    again.quit()
  }

  private static func report(_ pid: pid_t, _ state: AgentSession.State, at seconds: Double) -> AgentReport {
    AgentReport(provider: "Claude", process: process(pid, "claude", tty: 1).id, state: Fact(value: state, source: .herdr, at: time(seconds)),
                project: Fact(value: "alpha", source: .herdr, at: time(seconds), estimated: true))
  }

  private static func verifySwitch() {
    var gates: [Gate] = []
    let hub = workspace { _ in gates.append(Gate()); return [gates.last!] }.0
    func wait(_ ok: () -> Bool) -> Bool {
      let end = Date(timeIntervalSinceNow: 3)
      while !ok(), Date() < end { run(0.01) }
      return ok()
    }
    for _ in 0..<5 { hub.pollDiscovery(idle: false); run(0.01) }
    check("one call at a time, a slow one is skipped", gates.count == 1 && gates[0].calls.value == 1)
    hub.showsRunningAgents = false
    check("switched off: the adapter is closed", wait { gates[0].closed.value })
    gates[0].answer([report(20, .waiting, at: 50)])
    run(0.1)
    check("an answer after that is dropped", hub.data.sessions.isEmpty && hub.detected.isEmpty)
    hub.pollDiscovery(idle: false)
    run(0.05)
    check("nothing is asked while off", gates.count == 1 && gates[0].calls.value == 1)

    // Off and on again while a call is out: its answer belongs to the store that's gone.
    hub.showsRunningAgents = true
    hub.pollDiscovery(idle: false)
    check("switched on: a fresh adapter", wait { gates.count == 2 && gates[1].calls.value == 1 })
    hub.showsRunningAgents = false
    hub.showsRunningAgents = true
    hub.pollDiscovery(idle: false)
    _ = wait { gates.count == 3 && gates[2].calls.value == 1 }
    gates[1].answer([report(20, .working, at: 50)])
    run(0.1)
    check("an answer for an earlier store is dropped", hub.data.sessions.isEmpty)
    gates[2].answer([report(20, .working, at: 51)])
    check("the new one's counts", wait { hub.data.sessions.count == 1 })

    // The folder switch covers a name on its way.
    run(0.05)
    hub.pollDiscovery(idle: false)
    _ = wait { gates[2].calls.value == 2 }
    check("a reported folder shows", hub.detected.values.first?.project?.value == "alpha")
    hub.showsAgentProjects = false
    check("and goes with its switch", hub.detected.values.allSatisfy { $0.project == nil })
    gates[2].answer([report(20, .yourTurn, at: 52)])
    check("a late name stays out", wait { hub.detected.values.first?.word == "Your turn" }
      && hub.detected.values.allSatisfy { $0.project == nil })
    hub.stopDiscovery()
  }

  private static func verifySilence() {
    let w = world([process(20, "claude", tty: 1)], [], reply: "")
    var longest = 0.0, last = Date(), asked = 0.0
    let begun = Date()
    while Date().timeIntervalSince(begun) < 0.45 {
      let start = Date()
      w.hub.pollDiscovery(idle: false)
      asked = max(asked, Date().timeIntervalSince(start))
      run(0.005)
      longest = max(longest, Date().timeIntervalSince(last))
      last = Date()
    }
    print(String(format: "SILENT longest call %.1f ms, longest gap on the main thread %.1f ms", asked * 1000, longest * 1000))
    check("a silent core never holds the main thread", asked < 0.05 && longest < 0.2 && w.server.connections.value == 1)
    w.server.send(greeting([terminal("t2", root: 20, "working")]))
    check("its late answer still counts", w.poll { w.word(20) == "Working" })
    w.close()
  }

  private static func verifyJump() {
    let w = world([process(20, "claude", tty: 1), process(30, "codex", tty: 2)], [terminal("t2", root: 20, "blocked")])
    let editor = AgentHost(id: .init(pid: 2, birth: 2), name: "Editor", bundle: "example.editor")
    w.hub.applyDiscovery(AgentSnapshot(sessions: [
      .init(id: process(20, "claude", tty: 1).id, agent: "Claude", host: nil, project: nil),
      .init(id: process(30, "codex", tty: 2).id, agent: "Codex", host: editor, project: nil),
    ]), at: Date())
    _ = w.poll { w.word(20) == "Needs you" }
    guard let id = w.session(20)?.id, let other = w.session(30)?.id else { return check("two rows to open", false) }
    check("a pane is opened, another app as before", w.hub.openTitle(id) == "Open pane" && w.hub.openTitle(other) == "Open app")
    let page = library()
    check("Library offers it", titles(page).contains("Open pane"))
    page.stop()
    check("the notch offers both", titles(watch(w.hub)).filter { $0.hasPrefix("Open ") }.sorted() == ["Open app", "Open pane"])
    var said: [PasteNotice] = []
    w.hub.onOpenFailed = { said.append($0) }
    func wait(_ ok: () -> Bool) -> Bool {
      let end = Date(timeIntervalSinceNow: 4)
      while !ok(), Date() < end { run(0.01) }
      return ok()
    }
    w.hub.returnToSource(id)
    check("no window: said so", wait { said.count == 1 } && said.first?.title == "Herdr has no window." && w.raised.value == 0)
    let herdr = HerdrWindow(), window = Server(w.window, lines: 1, answers: herdr.answer)
    w.hub.returnToSource(id)
    check("Open lands in the pane", wait { w.raised.value == 1 } && said.count == 1
      && herdr.did.value == [#"{"do":"agent.focus","args":{"terminal":"t2"}}"# + "\n"])
    herdr.refuse("no running terminal")
    w.hub.returnToSource(id)
    check("a refusal brings Herdr to the front and says so", wait { said.count == 2 } && w.raised.value == 2
      && said.last?.title == "Couldn’t open that pane.")
    window.quit()
    w.close()
    check("no pane once agents are off", w.hub.openTitle(id) == nil)
  }

  private static func verifyStatusFile() throws {
    // Any running app can stand in for the host. It is only named, never touched.
    guard let host = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.localizedName != nil && $0.bundleIdentifier != nil
    }) else { throw CocoaError(.fileNoSuchFile) }
    let w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "working")]), hub = w.hub
    let file = URL(fileURLWithPath: "status.json")
    func write(_ state: String, started: Double? = 10) throws {
      let name = started.map { #","details":{"process":20,"processStarted":\#(Int(base + $0))}"# } ?? ""
      try Data(#"{"state":"\#(state)"\#(name)}"#.utf8).write(to: file, options: .atomic)
    }
    func waiting() -> Int { AgentDashboardRest.Chips.waiting(hub.data) }
    w.scan([20])
    _ = w.poll { w.word(20) == "Working" }
    try write("Watching")
    hub.start(host, agent: "Claude", status: file)
    let id = hub.data.sessions[0].id
    func watch() -> WatchSession? { hub.data.sessions.first { $0.id == id } }
    check("a file that names the process: one row", w.poll { hub.data.sessions.map(\.id) == [id] })
    check("with Herdr's word and pane", watch().flatMap(hub.word) == "Working" && hub.openTitle(id) == "Open pane")
    // The app that wrote the file quits and can't be found. Only an in-process notification says so.
    hub.findApp = { _ in nil }
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared,
                                               userInfo: [NSWorkspace.applicationUserInfoKey: host])
    check("without the watch's own app, the pane can still be opened", hub.openTitle(id) == "Open pane" && hub.sourceTrouble(id) == nil)
    w.server.send(word(11, "t2", "blocked", at: 61))
    check("Herdr's request shows on it", w.poll { waiting() == 1 } && watch()?.shown == "Needs you" && hub.data.sessions.count == 1)
    hub.update { _ in } // saves
    let saved = w.defaults.data(forKey: "OrbitWorkspace.v1").flatMap { try? JSONDecoder().decode(WorkspaceRecord.self, from: $0) }
    check("but is never saved", saved?.sessions.count == 1 && saved?.sessions.first?.state == .running)
    w.server.send(word(12, "t2", "idle", at: 62))
    check("and clears", w.poll { waiting() == 0 } && watch()?.state == .running && watch()?.shown == "Your turn")
    try write("Needs attention")
    check("the file's own request stays the file's", w.poll { watch()?.state == .attention } && watch()?.shown == "Needs review")
    w.server.send(word(13, "t2", "working", at: 63))
    w.settle()
    check("Herdr's word doesn't clear it", watch()?.state == .attention)
    try write("Watching", started: 11)
    check("another start time: two rows", w.poll { hub.data.sessions.count == 2 } && w.word(20) == "Working")
    try write("Watching")
    check("named again: one", w.poll { hub.data.sessions.count == 1 })
    try write("Watching", started: nil)
    check("a file that names nothing: two rows, as documented", w.poll { hub.data.sessions.count == 2 })
    check("then the missing app is said", hub.sourceTrouble(id) != nil)
    try write("Succeeded")
    check("the watch ends and the agent runs on", w.poll { watch()?.state == .success } && w.word(20) == "Working")
    w.close()
    hub.stopAll()
  }

  private static func verifyPrivacy() {
    let w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "working")]), hub = w.hub
    hub.insertManual(WatchSession(app: "Timer", bundle: "example.timer", agent: nil, started: time(0), resumed: time(0)))
    let before = w.defaults.data(forKey: "OrbitWorkspace.v1")
    var seq = 10
    w.scan([20], project: "alpha")
    for (name, expected) in [("working", "Working"), ("blocked", "Needs you"), ("done", "Your turn")] {
      seq += 1
      _ = w.poll { w.server.connections.value > 0 }
      w.server.send(word(seq, "t2", name, at: Double(50 + seq)))
      check("\(name) arrives", w.poll { w.word(20) == expected })
    }
    check("the saved record is unchanged, byte for byte", before != nil && w.defaults.data(forKey: "OrbitWorkspace.v1") == before)
    hub.update { _ in }
    let now = w.defaults.data(forKey: "OrbitWorkspace.v1").map { String(decoding: $0, as: UTF8.self) } ?? "alpha"
    check("a later save has no agent in it", !now.contains("alpha") && !now.contains("Claude") && !now.contains("Herdr"))
    var text = ""
    dump(hub, to: &text)
    check("no argument or window title is kept", text.contains("alpha") && !text.contains("SECRET"))
    hub.showsAgentProjects = false
    w.scan([20], project: "alpha")
    w.settle()
    check("the folder switch covers Herdr's names", hub.detected.values.allSatisfy { $0.project == nil } && !rows(library()).contains { $0.contains("alpha") })
    hub.showsAgentProjects = true
    check("and brings them back", w.poll { hub.detected.values.first?.project?.value == "alpha" })
    w.close()
  }

  private static func verifyEnds() {
    let w = world([process(30, "zsh", tty: 2), process(31, "claude", tty: 2)], [terminal("t3", root: 30, front: 31, "blocked")])
    w.hub.applyDiscovery(AgentSnapshot(sessions: [.init(id: process(31, "claude", tty: 2).id, agent: "Claude", host: nil, project: nil)]), at: Date())
    _ = w.poll { w.word(31) == "Needs you" }
    w.table.value[31] = nil
    w.server.send(word(11, "t3", nil, at: 61))
    check("its end clears the request", w.poll { w.word(31) == "Ended" } && AgentDashboardRest.Chips.waiting(w.hub.data) == 0)
    let page = library()
    check("an end nobody saw is about a time", rows(page).contains { $0.contains(", Ended, about ") })
    check("and can't be opened", !titles(page).contains("Open pane"))
    page.stop()
    let ended = w.hub.data.sessions.map(\.id)
    w.hub.update(activity: true) { $0.sessions.removeAll { $0.finished != nil } }
    w.settle()
    check("Clear ended removes it for good", ended.count == 1 && w.hub.data.sessions.isEmpty)
    w.close()

    let two = world([process(20, "claude", tty: 1), process(21, "codex", tty: 2)], [terminal("t2", root: 20, "working")])
    two.scan([20, 21])
    _ = two.poll { two.word(20) == "Working" }
    two.scan([20])
    let live = two.session(20)?.id
    two.hub.update(activity: true) { $0.sessions.removeAll { $0.finished != nil } }
    check("Clear ended leaves the running agent alone", live != nil && two.hub.data.sessions.map(\.id) == [live] && two.word(20) == "Working")
    two.close()

    let exact = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "working")])
    exact.scan([20])
    var snapshot = AgentSnapshot()
    snapshot.ended = [process(20, "claude", tty: 1).id: time(70)]
    exact.hub.applyDiscovery(snapshot, at: Date())
    let done = library()
    check("an end that was seen is exact", rows(done).contains { $0.hasSuffix(", Ended, 15m") })
    done.stop()
    exact.close()
  }

  private static func verifyRows() {
    let processes: [AgentProcess] = (0..<100).map { (i: Int) -> AgentProcess in
      process(pid_t(1000 + i), i % 2 == 0 ? "claude" : "codex", tty: dev_t(i + 1))
    }
    let words = ["working", "blocked", "done"]
    let terminals: [String] = processes.enumerated().map { (i: Int, one: AgentProcess) -> String in
      terminal("t\(i)", root: one.id.pid, words[i % 3], app: i % 2 == 0 ? "claude-code" : "codex")
    }
    let w = world(processes, terminals)
    w.scan(processes.map { $0.id.pid })
    check("100 agents, 100 rows", w.poll { AgentDashboardRest.Chips.waiting(w.hub.data) == 33 } && w.hub.data.sessions.count == 100)
    let start = footprint(), page = library()
    page.displayIfNeeded()
    let open = footprint()
    page.stop()
    print(String(format: "ROWS100 footprint before %.2f MB, Library page open %.2f MB, closed %.2f MB",
                 Double(start) / 1_048_576, Double(open) / 1_048_576, Double(footprint()) / 1_048_576))
    w.close()
  }

  private static func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
  }

  // MARK: Pictures

  private static func takePictures() throws {
    let w = world([process(20, "claude", tty: 1), process(21, "codex", tty: 2), process(22, "claude", tty: 3),
                   process(30, "gemini", tty: 4, birth: 400), process(31, "claude", tty: 5, birth: 300)],
                  [terminal("t2", root: 20, "working", folder: "/work/alpha"), terminal("t3", root: 21, "blocked", app: "codex", folder: "/work/beta"),
                   terminal("t4", root: 22, "done", folder: "/work/gamma")])
    w.scan([20, 21, 22, 30, 31])
    _ = w.poll { w.word(20) == "Working" && w.word(21) == "Needs you" && w.word(22) == "Your turn" }
    w.scan([20, 21, 22, 30])
    try FileManager.default.createDirectory(atPath: "pictures", withIntermediateDirectories: true)
    func save(_ view: NSView, _ name: String, _ appearance: NSAppearance.Name, on color: NSColor) throws {
      view.appearance = NSAppearance(named: appearance)
      view.layoutSubtreeIfNeeded()
      let size = view.bounds.size, scale = 2
      guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
      rep.size = size // before the context, which takes its scale from it
      guard let context = NSGraphicsContext(bitmapImageRep: rep) else { throw CocoaError(.fileWriteUnknown) }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      color.setFill()
      NSRect(origin: .zero, size: size).fill()
      NSGraphicsContext.restoreGraphicsState()
      view.cacheDisplay(in: view.bounds, to: rep)
      guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
      try png.write(to: URL(fileURLWithPath: "pictures/\(name).png"))
    }
    for (name, palette, look) in [("library-light", StudyPalette.light, NSAppearance.Name.aqua), ("library-dark", .night, .darkAqua)] {
      let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 860, height: 620))
      page.palette = palette
      page.show(agents: true)
      try save(page, name, look, on: palette.panel)
      page.stop()
    }
    // The notch is always black.
    try save(watch(w.hub), "notch-list", .darkAqua, on: .black)
    let page = full(w.hub)
    try save(page, "notch-full", .darkAqua, on: .black)
    if let id = w.session(20)?.id, let row = page.sessions.rows[id] {
      _ = row.sendAction(row.action, to: row.target)
      try save(page, "notch-full-working", .darkAqua, on: .black)
    }
    if let chips = AgentDashboardRest.Chips(w.hub, now: Date(), waiting: 1) {
      let rect = AgentDashboardRest.region(NSRect(x: 0, y: 0, width: 200, height: 32), chips: chips)
      try save(NotchDrawing { chips.draw($0) }.sized(rect.size), "closed-notch", .darkAqua, on: .gray)
    }
    print("PICTURES " + FileManager.default.currentDirectoryPath.split(separator: "/").suffix(3).joined(separator: "/") + "/pictures")
    w.close()
  }
}

private extension NSView {
  func sized(_ size: NSSize) -> Self { frame.size = size; return self }
}
