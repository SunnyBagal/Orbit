import AppKit

/// Orbit shows only what somebody vouches for: a Herdr that comes back silent, an answer without a time,
/// and an agent that Herdr lists while the scan finds it nested. A made-up Herdr and made-up processes only.
@main @MainActor
enum AgentHerdrTruthAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ what: String, _ ok: Bool) {
    if ok { passed += 1 } else { missed += 1 }
    print((ok ? "ok   " : "MISS ") + what)
  }

  /// Greets each reader with `reply`, whatever it asked.
  private final class Server: @unchecked Sendable {
    let path: String
    private let lock = NSLock()
    private var peer: Int32 = -1, text: String
    private let listener: Int32

    init(_ path: String, _ reply: String) {
      (self.path, text) = (path, reply)
      unlink(path)
      listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread { [self] in
        while true {
          let fd = accept(listener, nil, nil)
          guard fd >= 0 else { return }
          var on: Int32 = 1
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          let reply = lock.withLock { peer = fd; return text }
          send(reply)
        }
      }
    }
    func send(_ text: String) {
      let bytes = Array(text.utf8), fd = lock.withLock { peer }
      _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
    /// The next Herdr answers this. An empty one takes the connection and says nothing.
    func restart(_ reply: String) { shutdown(lock.withLock { text = reply; return peer }, SHUT_RDWR) }
    func quit() { unlink(path); shutdown(lock.withLock { peer }, SHUT_RDWR) }
  }

  private final class Table: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [pid_t: AgentProcess]
    init(_ all: [AgentProcess]) { self.all = Dictionary(uniqueKeysWithValues: all.map { ($0.id.pid, $0) }) }
    func find(_ pid: pid_t) -> AgentProcess? { lock.withLock { all[pid] } }
    func end(_ pid: pid_t) { lock.withLock { all[pid] = nil } }
  }

  private static let base = floor(Date().timeIntervalSince1970) - 1000
  private static func process(_ pid: pid_t, _ name: String, tty: dev_t) -> AgentProcess {
    AgentProcess(id: .init(pid: pid, birth: UInt64((base + 10) * 1_000_000)), parent: 1, terminal: tty, name: name)
  }
  private static func terminal(_ address: String, _ pid: pid_t, _ word: String, app: String = "claude-code", at: Double? = 50) -> String {
    #"{"address":"\#(address)","state":"live","pid":\#(pid),"foreground":{"pid":\#(pid),"cwd":"/work/alpha"},"status":{"app":"\#(app)","state":"\#(word)"},"status_ms":\#(time(at)),"finished_ms":null}"#
  }
  private static func time(_ at: Double?) -> String { at.map { "\(Int((base + $0) * 1000))" } ?? "null" }
  private static func list(_ terminals: [String], seq: Int = 10) -> String {
    #"{"jsonrpc":"2.0","id":2,"result":{"seq":\#(seq),"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n"
  }
  /// The fresh list Herdr sends a reader that fell behind.
  private static func missedList(_ terminals: [String], seq: Int) -> String {
    #"{"jsonrpc":"2.0","method":"missed","params":{"seq":\#(seq),"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n"
  }
  private static func word(_ seq: Int, _ address: String, _ word: String, at: Double, app: String = "claude-code") -> String {
    #"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"status","terminal":"\#(address)","data":{"status":{"app":"\#(app)","state":"\#(word)"},"status_ms":\#(time(at))}}}"# + "\n"
  }

  private static var made = 0
  @MainActor private struct World {
    let hub: OrbitWorkspace, server: Server, table: Table
    func word(_ pid: pid_t) -> String? {
      hub.data.sessions.first { hub.detected[$0.id]?.process?.pid == pid }.flatMap(hub.word)
    }
    func poll(until ok: () -> Bool) -> Bool {
      let end = Date(timeIntervalSinceNow: 4)
      while !ok(), Date() < end { settle(1) }
      return ok()
    }
    func settle(_ times: Int = 5) {
      for _ in 0..<times { hub.pollDiscovery(idle: false); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    }
    func scan(_ found: [AgentProcess], unplaced: Set<pid_t> = []) {
      hub.applyDiscovery(AgentSnapshot(sessions: found.map {
        .init(id: $0.id, agent: $0.agent!, host: nil, unplaced: unplaced.contains($0.id.pid))
      }), at: Date())
    }
    var waiting: Int { AgentDashboardRest.Chips.waiting(hub.data) }
    func close() { hub.stopDiscovery(); server.quit() }
  }
  private static func world(_ processes: [AgentProcess], _ reply: String) -> World {
    made += 1
    let server = Server("truth\(made).sock", reply), table = Table(processes)
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } })) { projects in
      [HerdrAdapter(projects: projects, socket: server.path, window: "none.sock",
                    processes: HerdrProcesses(find: { table.find($0) }, group: { _ in [] }), raise: {})]
    }
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-truth-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    return World(hub: hub, server: server, table: table)
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    signal(SIGPIPE, SIG_IGN)
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    verifySilentReturn()
    verifyNoTime()
    verifyNested()
    verifyLateSweep()
    print("CHECKS \(passed) passed, \(missed) missed")
    if missed > 0 { exit(1) }
    print("PASS Herdr's words are shown only while it vouches for them")
  }

  private static func verifySilentReturn() {
    let agents = [process(20, "claude", tty: 1), process(21, "claude", tty: 2)]
    let terminals = [terminal("t2", 20, "working"), terminal("t3", 21, "blocked")]
    let w = world(agents, list(terminals))
    w.scan(agents)
    check("Herdr speaks: Working and Needs you", w.poll { w.word(20) == "Working" && w.word(21) == "Needs you" })
    w.server.restart("")
    check("Herdr comes back and says nothing: only Running is left", w.poll { w.word(20) == "Running" && w.word(21) == "Running" })
    check("and the request leaves the closed notch", w.waiting == 0)
    w.settle()
    check("the old words stay away", w.word(20) == "Running" && w.word(21) == "Running" && w.hub.data.sessions.count == 2)
    w.server.send(list(terminals, seq: 1))
    check("once it speaks, its words are back", w.poll { w.word(20) == "Working" && w.word(21) == "Needs you" })
    w.close()

    // Nobody but Herdr knew this one, and it ends while Herdr is silent.
    let alone = world([process(20, "claude", tty: 1)], list([terminal("t2", 20, "working")]))
    _ = alone.poll { alone.word(20) == "Working" }
    alone.server.restart("")
    _ = alone.poll { alone.word(20) == "Running" }
    alone.table.end(20)
    check("an agent that ends while Herdr is silent doesn't run on", alone.poll { alone.word(20) == "Ended" })
    alone.close()
  }

  private static func verifyNoTime() {
    let w = world([process(20, "claude", tty: 1)], list([terminal("t2", 20, "working")]))
    _ = w.poll { w.word(20) == "Working" }
    w.server.send(missedList([terminal("t2", 20, "blocked", at: nil)], seq: 11))
    check("a later answer without a time wins", w.poll { w.word(20) == "Likely needs you" } && w.waiting == 1)
    w.server.send(word(12, "t2", "done", at: 60))
    check("the next one with a time does too", w.poll { w.word(20) == "Your turn" } && w.waiting == 0)
    w.close()
    let first = world([process(20, "claude", tty: 1)], list([terminal("t2", 20, "working", at: nil)]))
    check("no time at first: a likely state", first.poll { first.word(20) == "Likely working" })
    first.server.send(missedList([terminal("t2", 20, "working")], seq: 11))
    check("the same word with its time is exact, however old", first.poll { first.word(20) == "Working" })
    first.close()
  }

  /// A sweep that began before Herdr's end still lists the agent. Its process is gone, so it can't be back.
  private static func verifyLateSweep() {
    let id = AgentProcess.ID(pid: 30, birth: 1_700_000_000_000_000), next = AgentProcess.ID(pid: 30, birth: 1_700_000_500_000_000)
    let time = { Date(timeIntervalSince1970: 1_700_000_100 + $0) }
    func scan(_ ids: [AgentProcess.ID]) -> AgentSnapshot {
      var scan = AgentSnapshot()
      scan.sessions = ids.map { .init(id: $0, agent: "Claude", host: nil) }
      return scan
    }
    for exact in [true, false] {
      let name = exact ? "an exact end" : "an estimated end"
      var store = AgentStore()
      _ = store.apply(scan([id]), projects: true, at: time(0))
      let end = Fact(value: time(10), source: .herdr, at: time(10), estimated: !exact)
      _ = store.apply([AgentReport(provider: "Claude", process: id,
                                   state: Fact(value: .ended, source: .herdr, at: time(10), estimated: !exact), ended: end)], at: time(10))
      _ = store.apply(scan([id]), projects: true, at: time(11))
      check("\(name): a late sweep adds no row", store.sessions.map(\.ended) == [end])
      _ = store.apply(scan([]), projects: true, at: time(15))
      check("\(name): and no second Ended one", store.sessions.map(\.ended) == [end])
      _ = store.apply(scan([next]), projects: true, at: time(500))
      check("\(name): the next agent with that number is new", store.sessions.count == 2 && store.sessions.first?.ended == nil)
    }
  }

  private static func verifyNested() {
    let claude = process(20, "claude", tty: 1), codex = process(21, "codex", tty: 1)
    let pane = terminal("t2", 21, "working", app: "codex")
    for herdrFirst in [false, true] {
      let order = herdrFirst ? "Herdr first" : "the scan first"
      let w = world([claude, codex], list(herdrFirst ? [pane] : []))
      if herdrFirst { _ = w.poll { w.word(21) == "Working" } }
      w.scan([claude, codex], unplaced: [21])
      if !herdrFirst {
        w.settle()
        w.server.send(missedList([pane], seq: 11))
      }
      check("\(order): Herdr names an agent the scan can't place", w.poll { w.word(21) == "Working" })
      w.scan([claude])
      check("\(order): found nested, it goes on while Herdr lists it", w.word(21) == "Working")
      w.scan([claude, codex], unplaced: [21])
      w.scan([claude])
      check("\(order): and after a second lost lookup", w.word(21) == "Working")
      w.server.send(word(12, "t2", "blocked", at: 60, app: "codex"))
      check("\(order): its next word counts", w.poll { w.word(21) == "Needs you" } && w.waiting == 1)
      w.table.end(21)
      w.server.send(missedList([], seq: 13))
      check("\(order): it ends when it's gone", w.poll { w.word(21) == "Ended" } && w.waiting == 0 && w.hub.data.sessions.count == 2)
      w.close()
    }
  }
}
