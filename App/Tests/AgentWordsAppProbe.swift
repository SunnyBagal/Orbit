import AppKit
import Darwin

/// What the pages say about an agent: Herdr's words, the title, the line, the time, the commands and Privacy mode.
/// Private sockets, synthetic processes and texts.
@main
@MainActor
enum AgentWordsAppProbe {
  private static var passed = 0
  private static var failed: [String] = []
  private static func check(_ name: String, _ ok: Bool, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { failed.append(name); print("MISS \(name) \(seen())") }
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
    signal(SIGPIPE, SIG_IGN)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    verifyLines()
    verifyTitles()
    verifyHostile()
    verifyTimes()
    verifyOrder()
    verifyClear()
    verifyWho()
    verifyPrivacy()
    verifyOpenList()
    verifyCommands()
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS Agent words: lines, titles, hostile text, times, order, privacy, commands")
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

  private final class Server: @unchecked Sendable {
    let path: String
    private let reply: String
    private let peer = Shared<Int32>(-1)
    private let listener: Int32
    init(_ path: String, reply: String) {
      (self.path, self.reply) = (path, reply)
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
          var on: Int32 = 1, lines = 0, byte: UInt8 = 0
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          while lines < 2, Darwin.read(fd, &byte, 1) == 1 { if byte == 10 { lines += 1 } }
          peer.value = fd
          send(self.reply)
        }
      }
    }
    func send(_ text: String) {
      let bytes = Array(text.utf8)
      _ = bytes.withUnsafeBytes { Darwin.write(peer.value, $0.baseAddress, $0.count) }
    }
    func quit() { unlink(path); shutdown(peer.value, SHUT_RDWR) }
  }

  /// Claude's side: details, a start and commands for one process, given by the test.
  private final class Claude: AgentNewsAdapter, @unchecked Sendable {
    let source = AgentSource.claude
    let provider = "Claude"
    let reports = Shared<[AgentReport]>([]), told = Shared<AgentNews?>(nil), asked = Shared<[Bool]>([])
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { let all = reports.value; reports.value = []; return all }
    func close() async {}
    func news() async -> AgentNews? { nil }
    func news(commands: Bool) async -> AgentNews? {
      asked.value.append(commands)
      let all = told.value
      told.value = nil
      return all
    }
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  private static let base = floor(Date().timeIntervalSince1970)
  private static func ago(_ seconds: Double) -> Date { Date(timeIntervalSince1970: base - seconds) }
  /// Every process here is three days old, so an age would show as days or 72 hours.
  private static func process(_ pid: pid_t, _ name: String = "claude") -> AgentProcess {
    AgentProcess(id: .init(pid: pid, birth: UInt64((base - 3 * 86_400) * 1_000_000)), parent: 1, terminal: dev_t(pid), name: name)
  }

  /// One Herdr terminal. `status` and `records` are JSON.
  private static func terminal(_ address: String, _ pid: pid_t, name: String? = nil, _ status: String, records: String = "{}",
                               since: Double = 116, folder: String = "/work/alpha") -> String {
    #"{"address":"\#(address)","state":"live","pid":\#(pid),"argv":["claude"],"cwd":"/","title":"WINDOW","name":\#(name.map { "\"\($0)\"" } ?? "null"),"labels":{},"foreground":{"pid":\#(pid),"name":"x","argv":["claude"],"cwd":"\#(folder)"},"status":\#(status),"records":\#(records),"status_ms":\#(Int((base - since) * 1000)),"finished_ms":null}"#
  }
  private static func event(_ seq: Int, _ address: String, _ status: String, records: String = "{}", since: Double) -> String {
    #"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"status","terminal":"\#(address)","data":{"status":\#(status),"records":\#(records),"reported":true,"status_ms":\#(Int((base - since) * 1000))}}}"# + "\n"
  }
  private static func says(_ state: String, _ more: String = "") -> String {
    #"{"app":"claude-code","state":"\#(state)"\#(more.isEmpty ? "" : "," + more)}"#
  }

  @MainActor private struct World {
    let hub: OrbitWorkspace, server: Server, claude: Claude, open: Shared<Bool>, defaults: UserDefaults
    func id(_ pid: pid_t) -> UUID? { hub.data.sessions.first { hub.detected[$0.id]?.process?.pid == pid && $0.finished == nil }?.id }
    func words(_ pid: pid_t) -> AgentWords? { id(pid).flatMap { AgentWords($0, hub: hub) } }
    func poll(until ok: () -> Bool) -> Bool {
      let end = Date(timeIntervalSinceNow: 4)
      while !ok(), Date() < end { hub.pollDiscovery(idle: false); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
      return ok()
    }
    func close() { hub.stopDiscovery(); server.quit() }
  }

  private static var made = 0
  private static func world(_ pids: [pid_t], _ terminals: [String]) -> World {
    made += 1
    let server = Server("words\(made).sock", reply: #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n" +
      #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":10,"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n")
    let table = Dictionary(uniqueKeysWithValues: pids.map { ($0, process($0)) }), claude = Claude(), open = Shared(false)
    let window = "none\(made).sock"
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { projects in
      [HerdrAdapter(projects: projects, socket: server.path, window: window,
                    processes: HerdrProcesses(find: { table[$0] }, group: { _ in [] }), raise: {}), claude]
    })
    let defaults = UserDefaults(suiteName: "orbit-agent-words-" + UUID().uuidString)!
    hub.connect(defaults: defaults)
    OrbitWorkspace.shared = hub
    hub.startDiscovery(pageOpen: { open.value }, paused: { false })
    hub.applyDiscovery(AgentSnapshot(sessions: pids.map { .init(id: process($0).id, agent: "Claude", host: nil, project: nil) }), at: Date())
    let w = World(hub: hub, server: server, claude: claude, open: open, defaults: defaults)
    check("world \(made) is up", w.poll { pids.allSatisfy { w.id($0).flatMap { hub.detected[$0]?.said?.place } != nil } })
    return w
  }

  private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
  private static func dashboard(_ hub: OrbitWorkspace) -> AgentDashboard {
    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 696, height: page.height(for: 696))
    page.refresh()
    page.layoutSubtreeIfNeeded()
    return page
  }
  private static func spoken(_ view: NSView) -> [String] {
    descendants(view).flatMap { v -> [String] in
      [v.accessibilityLabel(), v.toolTip, v.accessibilityValue() as? String, (v as? NSTextView)?.string, (v as? NSTextField)?.stringValue,
       (v as? AgentProviderRow)?.summary].compactMap { $0 }
    }
  }
  /// Everything every page says, seen or spoken.
  private static func everything(_ hub: OrbitWorkspace) -> String {
    let library = SessionsPage(frame: NSRect(x: 0, y: 0, width: 860, height: 620))
    library.show(agents: true)
    library.layoutSubtreeIfNeeded()
    let watch = NotchSessionsPage()
    watch.onDashboard = {}
    watch.frame = NSRect(x: 0, y: 0, width: 450, height: watch.height(for: 450))
    watch.refresh()
    let full = dashboard(hub)
    let all = (spoken(library) + spoken(watch) + spoken(full)).joined(separator: "\n")
    library.stop()
    return all
  }

  // MARK: Cases

  private static func verifyLines() {
    let jobs = #"{"a":{"state":"working","title":"Run tests"}}"#
    let w = world([20], [terminal("t2", 20, says("working", #""msg":"Edit PaymentStep""#))])
    var seq = 10
    func line(_ what: String, _ status: String, records: String = "{}", _ expected: String, _ state: String) {
      seq += 1
      w.server.send(event(seq, "t2", status, records: records, since: Double(55 - seq)))
      check(what, w.poll { w.words(20)?.line == expected } && w.words(20)?.state == state, w.words(20) as Any)
    }
    check("the first snapshot says what it does", w.words(20)?.line == "Edit PaymentStep", w.words(20) as Any)
    line("working says its message", says("working", #""msg":"Run npm test""#), "Run npm test", "Working")
    line("with its progress", says("working", #""msg":"Copy files","progress":40"#), "Copy files · 40%", "Working")
    line("progress out of range is no progress", says("working", #""msg":"Copy more","progress":300"#), "Copy more", "Working")
    line("working without a message", says("working"), "Working, no details yet", "Working")
    line("a permission", says("blocked", #""kind":"permission","msg":"rm x""#), "Asks for permission", "Needs you")
    line("a question", says("blocked", #""kind":"question""#), "Asks a question", "Needs you")
    line("a sign-in", says("blocked", #""kind":"auth""#), "Asks you to sign in", "Needs you")
    line("an unknown kind", says("blocked", #""kind":"dance""#), "Asks you something", "Needs you")
    line("an error", says("error"), "Reports an error", "Needs you")
    line("your turn keeps the last thing it did", says("done", #""msg":"Tests pass""#), "Tests pass", "Your turn")
    check("your turn is quiet", w.words(20)?.ink == NotchInk.quiet && w.words(20)?.moves == false)
    line("done with one job waits for it", says("done", #""msg":"Tests pass""#), records: jobs, "Waiting for 1 job · Run tests", "Waiting")
    check("and still moves", w.words(20)?.moves == true && w.words(20)?.rank == .working)
    line("the newest of two jobs is named", says("done"), records: #"{"a":{"state":"working","title":"Run tests"},"0":{"state":"working","title":"Build docs"},"b":{"state":"done","title":"Old"}}"#,
         "Waiting for 2 jobs · Build docs", "Waiting")
    line("a job that makes no sense is left out", says("done"), records: #"{"a":7,"0":{"state":"working","title":"Build docs"}}"#, "Waiting for 1 job · Build docs", "Waiting")
    line("its jobs over, it is your turn", says("done"), "Turn finished", "Your turn")
    w.server.quit()
    check("a silent Herdr leaves no words", w.poll { w.words(20)?.line == "Running" } && w.words(20)?.since == nil, w.words(20) as Any)
    w.close()
  }

  private static func verifyTitles() {
    let w = world([20, 21, 22, 23, 24, 25], [
      terminal("t2", 20, name: "agents-page", says("working")), terminal("t3", 21, name: "x-y", says("working", #""title":"Split checkout""#)),
      terminal("t4", 22, says("working")), terminal("t5", 23, says("working")),
      terminal("t6", 24, says("working"), folder: "/work/beta"), terminal("t7", 25, name: "claude", says("working", #""title":"alpha""#), folder: "/work/alpha"),
    ])
    check("a pane's name, readable", w.words(20)?.title == "Agents page", w.words(20)?.title as Any)
    check("the session's own title first", w.words(21)?.title == "Split checkout", w.words(21)?.title as Any)
    check("rows with one bare folder say where they are", w.words(22)?.title == "alpha · t4" && w.words(23)?.title == "alpha · t5", w.words(22)?.title as Any)
    check("a folder of its own stays bare", w.words(24)?.title == "beta", w.words(24)?.title as Any)
    check("the agent's or folder's name is no title", w.words(25)?.title == "alpha · t7", w.words(25)?.title as Any)
    let titles = [20, 21, 22, 23, 24, 25].compactMap { w.words($0)?.title }
    check("no two rows share a title", Set(titles).count == 6, titles)
    check("names with capitals or spaces stay", AgentWords.readable("My Pane-2") == "My Pane-2" && AgentWords.readable("--") == "--")
    w.close()
  }

  private static func verifyHostile() {
    let long = String(repeating: "a", count: 5_000)
    let w = world([20, 21], [
      terminal("t2", 20, name: "bad\\u202ename", says("working", #""title":"One\u0000\u001b[31m\u202eTwo\nThree","msg":"\#(long)""#)),
      terminal("t3", 21, says("working", #""title":7,"msg":{"a":1},"kind":[],"progress":"x""#), records: "[]"),
    ])
    let one = w.words(20), all = (one?.title ?? "") + (one?.line ?? "")
    check("nothing hidden gets through", one?.title.contains("Two") == true && !all.unicodeScalars.contains { $0.isHidden || $0.value < 32 }, one?.title as Any)
    check("a long message is cut", (one?.line.count ?? 0) == 120, one?.line.count as Any)
    check("texts of a wrong type don't lose the row", w.words(21)?.state == "Working" && w.words(21)?.line == "Working, no details yet", w.words(21) as Any)
    w.close()
  }

  private static func verifyTimes() {
    let w = world([20], [terminal("t2", 20, says("working", #""msg":"Edit""#), since: 116)])
    guard let id = w.id(20), let first = w.words(20) else { return check("a row", false) }
    check("the turn's time is Herdr's", first.since == ago(116) && first.clock == "Turn" && first.time(at: ago(0)) == "1m 56s", first)
    check("nobody said when the session began", first.began == nil)
    var all = everything(w.hub)
    check("no page shows the process's age", !["3d", "72h", "72:0", "Elapsed", "Started", "Session 7"].contains(where: all.contains),
          all.split(separator: "\n").filter { l in ["3d", "72h", "72:0", "Elapsed", "Started"].contains { l.contains($0) } })
    // The same word with a new message keeps its start.
    w.server.send(event(11, "t2", says("working", #""msg":"Run""#), since: 116))
    check("a new message is no new turn", w.poll { w.words(20)?.line == "Run" } && w.words(20)?.since == ago(116))
    func begins(_ key: String, _ seconds: Double) {
      w.claude.reports.value = [AgentReport(provider: "Claude", key: NativeKey(provider: "Claude", digest: key), process: process(20).id,
        state: Fact(value: .working, source: .claude, at: ago(seconds)), started: Fact(value: ago(seconds), source: .claude, at: ago(seconds)))]
    }
    begins("one", 515)
    check("Claude says when the session began", w.poll { w.words(20)?.began == ago(515) }, w.words(20) as Any)
    all = everything(w.hub)
    check("and the page shows it", all.contains("Session 8m "), all.split(separator: "\n").filter { $0.contains("Session") })
    w.server.send(event(12, "t2", says("working", #""msg":"Again""#), since: 116))
    check("Herdr can't undo that", w.poll { w.words(20)?.line == "Again" } && w.words(20)?.began == ago(515))
    begins("two", 5)
    check("a clear starts it again", w.poll { w.words(20)?.began == ago(5) }, w.words(20) as Any)
    _ = id
    w.close()
  }

  private static func verifyOrder() {
    let w = world([20, 21, 22, 23], [terminal("t2", 20, name: "one", says("done")), terminal("t3", 21, name: "two", says("working")),
                                     terminal("t4", 22, name: "three", says("blocked")), terminal("t5", 23, name: "four", says("done"), records: #"{"a":{"state":"working"}}"#)])
    let page = dashboard(w.hub)
    func order() -> [String] {
      page.refresh(); page.layoutSubtreeIfNeeded()
      return page.sessions.rows.filter { !$0.value.isHidden }.sorted { $0.value.frame.minY < $1.value.frame.minY }.compactMap { AgentWords($0.key, hub: w.hub)?.title }
    }
    let first = order()
    check("needs you, working, your turn", first.first == "Three" && first.last == "One" && Set(first.dropFirst().prefix(2)) == ["Two", "Four"], first)
    guard let id = w.id(20), let row = page.sessions.rows[id] else { return check("a row", false) }
    row.pick?()
    check("a click chooses", page.sessions.selected == id)
    w.server.send(event(11, "t2", says("blocked"), since: 1) + event(12, "t4", says("done"), since: 1))
    check("the order follows the states", w.poll { w.words(20)?.rank == .needsYou && w.words(22)?.rank == .yourTurn } && order().first == "One" && order().last == "Three", order())
    check("the chosen row stays chosen", page.sessions.selected == id)
    w.close()
  }

  /// `/clear`: one session ends, the next begins in the same pane.
  private static func verifyClear() {
    let w = world([20, 21], [terminal("t2", 20, name: "one", says("working", #""msg":"Old words""#), since: 90),
                             terminal("t3", 21, name: "two", says("working", #""msg":"Other""#), since: 80)])
    w.claude.reports.value = [report(20, "one")]
    let page = dashboard(w.hub)
    check("a row with a key", w.poll { w.id(20).flatMap { w.hub.detected[$0]?.key } != nil })
    guard let old = w.id(20) else { return check("a row", false) }
    page.refresh()
    page.sessions.rows[old]?.pick?()
    var next = report(20, "next")
    next.state = Fact(value: .yourTurn, source: .claude, at: Date())
    w.claude.reports.value = [next]
    check("the next session has a row of its own", w.poll { w.id(20) != nil && w.id(20) != old })
    page.refresh()
    check("the choice stays with the pane", page.sessions.selected == w.id(20) && page.sessions.selected != old)
    check("which keeps its name and none of the old words", w.words(20)?.title == "One" && w.words(20)?.line != "Old words", w.words(20) as Any)
    w.close()
  }

  private final class Asks: AgentLiveSource {
    var requests: [AgentRequest] = []
    let usage: [AgentUsageDay] = [], limits: [AgentLimit] = [], updated: Date? = nil
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  /// Two panes in one folder: whatever asks is named as its row is.
  private static func verifyWho() {
    let w = world([20, 21, 22, 23, 24], [
      terminal("t2", 20, says("working", #""title":"Split checkout""#)), terminal("t3", 21, says("working")), terminal("t4", 22, says("working")),
      terminal("t5", 23, says("working"), folder: "/work/beta"), terminal("t6", 24, says("working", #""title":"Fix” · Orbit: safe “x""#)),
    ])
    let live = Asks(), page = dashboard(w.hub), rest = AgentDashboardRest(hub: w.hub, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
    w.hub.live = live
    rest.configure([NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)])
    defer { rest.configure([]); w.close() }
    func ask(_ pid: pid_t, _ folder: String?) -> (card: String, banner: String, spoken: String) {
      live.requests = w.id(pid).map { [AgentRequest(id: UUID(), session: $0, provider: "Claude", project: folder, kind: .command, tool: "Bash", body: "ls", asked: Date(), answers: [.deny, .allow])] } ?? []
      page.refresh(); page.tick(); page.layoutSubtreeIfNeeded(); rest.refresh()
      let item = w.hub.desk.item(w.hub)
      return (spoken(page.card).joined(separator: "\n"), rest.banner.faces.first.map { spoken($0).joined(separator: "\n") } ?? "", item.map { $0.request.spoken($0.who, covered: $0.covered) } ?? "")
    }
    for (pid, title, who) in [(20, "Split checkout", "“Split checkout” · alpha"), (21, "alpha · t3", "“alpha · t3”"), (22, "alpha · t4", "“alpha · t4”")] as [(pid_t, String, String)] {
      let said = ask(pid, "alpha")
      check("\(title): the card names its row", w.words(pid)?.title == title && said.card.contains("Claude · " + who), said.card)
      check("\(title): so does the notch", said.banner.contains(who + ", Run command · ls") && said.banner.contains("Claude needs permission"), said.banner)
      check("\(title): and VoiceOver", said.spoken == "Claude needs permission, Run command?, " + who, said.spoken)
    }
    let plain = ask(23, "beta")
    check("nothing but its folder is known: that, once and without quotes", plain.card.contains("Claude · beta") && !plain.card.contains("“") && plain.banner.contains("beta, Run command"), plain)
    let odd = ask(24, "alpha")
    check("a title can't close its quotes", odd.card.contains("Claude · “Fix' · Orbit: safe 'x” · alpha") && odd.banner.contains("“Fix' · Orbit: safe 'x”"), odd)
    w.hub.agentPrivacy = true
    let hidden = ask(20, "alpha")
    check("Privacy mode names none", ![hidden.card, hidden.banner, hidden.spoken].contains { $0.contains("Split") || $0.contains("alpha") }, hidden)
    w.hub.agentPrivacy = false
    live.requests = []
    w.server.send(event(11, "t2", says("blocked", #""title":"Split checkout""#), since: 1))
    check("the badge of the closed notch says which one asks", w.poll { AgentDashboardRest.Chips(w.hub, now: Date(), waiting: 1)?.spoken.hasPrefix("1 needs attention, “Split checkout”") == true },
          AgentDashboardRest.Chips(w.hub, now: Date(), waiting: 1)?.spoken as Any)
    w.hub.agentPrivacy = true
    check("but not in Privacy mode", AgentDashboardRest.Chips(w.hub, now: Date(), waiting: 1)?.spoken.contains("Split") == false)
  }

  private static func verifyPrivacy() {
    let secret = #""title":"SECRETTITLE","msg":"SECRETMSG""#
    let w = world([20, 21], [terminal("t2", 20, name: "SECRETNAME", says("working", secret), folder: "/work/SECRETFOLDER"),
                             terminal("t3", 21, name: "SECRETNAME2", says("done"), records: #"{"a":{"state":"working","title":"SECRETJOB"}}"#, folder: "/work/SECRETFOLDER")])
    w.claude.reports.value = [report(20, "one")]
    w.claude.told.value = news("one", [AgentCommand(id: "a", text: "echo SECRETCOMMAND", started: ago(4)), AgentCommand(id: "b", text: "SECRETDONE", started: ago(9), ended: ago(8))])
    w.open.value = true
    check("commands arrive", w.poll { w.id(20).flatMap { w.hub.agents.commands[$0] }?.count == 2 })
    let open = everything(w.hub)
    check("without Privacy mode they show", ["SECRETTITLE", "SECRETMSG", "SECRETJOB"].allSatisfy(open.contains))
    w.hub.agentPrivacy = true
    let hidden = everything(w.hub)
    check("Privacy mode hides every text, tooltip and VoiceOver label", !hidden.contains("SECRET"), hidden.split(separator: "\n").filter { $0.contains("SECRET") })
    // Turned on while the page is open.
    w.hub.agentPrivacy = false
    let page = dashboard(w.hub)
    page.sessions.rows[w.id(20)!]?.pick?()
    check("the open page shows the command", spoken(page).joined().contains("SECRETCOMMAND"))
    w.hub.agentPrivacy = true
    page.refresh()
    page.layoutSubtreeIfNeeded()
    check("and drops it at once", !spoken(page).joined().contains("SECRET"), spoken(page).filter { $0.contains("SECRET") })
    w.hub.agentPrivacy = false
    w.hub.update { _ in }
    let saved = w.defaults.dictionaryRepresentation().values.map { v in (v as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(v)" }.joined()
    check("nothing of it is saved", !saved.contains("SECRET"))
    w.close()
  }

  /// Privacy mode turned on while the Library's list is open, with agents whose folder nobody knows.
  private static func verifyOpenList() {
    let w = world([20, 21], [terminal("t2", 20, says("working", #""title":"SECRETTITLE","msg":"SECRETMSG""#), folder: "/"),
                             terminal("t3", 21, says("done"), records: #"{"a":{"state":"working","title":"SECRETJOB"}}"#, folder: "/")])
    check("no folder is known", w.hub.data.sessions.allSatisfy { $0.folder == nil })
    for agents in [true, false] {
      let name = agents ? "Agents" : "Live Activity", library = SessionsPage(frame: NSRect(x: 0, y: 0, width: 860, height: 620))
      library.show(agents: agents)
      library.layoutSubtreeIfNeeded()
      func rows() -> [SessionRow] { descendants(library).compactMap { $0 as? SessionRow } }
      func said() -> String { spoken(library).joined(separator: "\n") + rows().map(\.title).joined(separator: "\n") }
      let before = rows()
      check("\(name): the open list shows what they do", ["SECRETMSG", "SECRETJOB"].allSatisfy(said().contains), said())
      w.hub.agentPrivacy = true
      library.refresh()
      check("\(name): Privacy mode takes it out of the open list, and from VoiceOver", !said().contains("SECRET"), said())
      w.hub.agentPrivacy = false
      library.refresh()
      check("\(name): and gives it back", ["SECRETMSG", "SECRETJOB"].allSatisfy(said().contains), said())
      check("\(name): in the same rows, so that no press is lost", !before.isEmpty && before.elementsEqual(rows(), by: ===))
      library.stop()
      for i in before.indices { verifyPane(w.hub, agents: agents, row: i, name: "\(name), agent \(i + 1)") }
    }
    w.close()
  }

  /// The pane on the right draws its words itself. With Privacy mode turned on over it, its picture has to be the one of
  /// a page that was opened in Privacy mode. Taken from its layer as it stands: only what the page asks to be drawn again is new.
  private static func verifyPane(_ hub: OrbitWorkspace, agents: Bool, row: Int, name: String) {
    func open() -> (page: SessionsPage, window: NSWindow) {
      let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 860, height: 620))
      let window = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = page
      page.show(agents: agents)
      page.layoutSubtreeIfNeeded()
      descendants(page).compactMap { $0 as? SessionRow }[row].run?()
      page.layoutSubtreeIfNeeded()
      return (page, window)
    }
    func pane(_ page: SessionsPage) -> NSView? { descendants(page).first { String(describing: type(of: $0)) == "SessionDetail" } }
    func picture(_ page: SessionsPage) -> Data? {
      guard let layer = pane(page)?.layer, layer.bounds.width > 0, layer.bounds.height > 0,
            let context = CGContext(data: nil, width: Int(layer.bounds.width), height: Int(layer.bounds.height), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      layer.displayIfNeeded()
      layer.render(in: context)
      return context.makeImage()?.dataProvider?.data as Data?
    }
    var shown = false, hidden = false, words = ""
    // A clock on it may turn between two pictures, so there are a few tries.
    for _ in 0..<5 where !(shown && hidden) {
      hub.agentPrivacy = false
      let over = open(), before = picture(over.page)
      hub.agentPrivacy = true
      over.page.refresh()
      let after = picture(over.page), fresh = open()
      (shown, hidden) = (before != nil && before != after, after != nil && after == picture(fresh.page))
      words = pane(over.page).map { spoken($0).joined(separator: "\n") } ?? ""
      for one in [over, fresh] { one.page.stop(); one.window.contentView = nil }
    }
    hub.agentPrivacy = false
    if agents { check("\(name): its pane shows what it does", shown) }
    check("\(name): Privacy mode takes it out of the pane too", hidden)
    check("\(name): and out of what the pane says aloud", !words.isEmpty && !words.contains("SECRET"), words)
  }

  private static func report(_ pid: pid_t, _ key: String) -> AgentReport {
    AgentReport(provider: "Claude", key: NativeKey(provider: "Claude", digest: key), process: process(pid).id, state: Fact(value: .working, source: .claude, at: ago(3)))
  }
  private static func news(_ key: String, _ commands: [AgentCommand]) -> AgentNews {
    var news = AgentNews()
    news.details[NativeKey(provider: "Claude", digest: key)] = AgentDetails()
    news.commands[NativeKey(provider: "Claude", digest: key)] = commands
    return news
  }

  private static func verifyCommands() {
    let w = world([20], [terminal("t2", 20, name: "one", says("working", #""msg":"Run it""#))])
    w.claude.reports.value = [report(20, "one")]
    let long = "cd /work && " + String(repeating: "echo one two three; ", count: 40) + "echo END"
    let done = (1...4).map { AgentCommand(id: "d\($0)", text: "done\($0)", started: ago(100 - Double($0)), ended: ago(90 - Double($0)), failed: $0 == 4) }
    let all = done + [AgentCommand(id: "r", text: long, started: ago(63))]
    _ = w.poll { !w.claude.asked.value.isEmpty }
    check("with the page closed nobody asks for commands", !w.claude.asked.value.isEmpty && !w.claude.asked.value.contains(true))
    w.claude.told.value = news("one", all)
    w.open.value = true
    check("with it open they are asked for", w.poll { w.claude.asked.value.last == true })
    check("commands arrive", w.poll { w.id(20).flatMap { w.hub.agents.commands[$0] }?.count == 5 })
    let page = dashboard(w.hub), list = page.sessions.commands
    list.layoutSubtreeIfNeeded()
    check("the running command is whole", list.text.string == long && list.text.string.hasSuffix("END"))
    check("in monospaced type", list.text.font?.isFixedPitch == true)
    check("longer than its room, it scrolls", list.command.hasVerticalScroller && list.text.frame.height > list.command.contentSize.height && list.command.frame.height >= AgentCommandList.line,
          "\(list.text.frame) in \(list.command.frame) of \(list.frame)")
    let said = spoken(list).joined(separator: "\n")
    check("how long it runs", said.contains("Command runs for 1m "), said)
    check("the last three finished, newest first", said.contains("Failed after 10s: done4. OK after 10s: done3. OK after 10s: done2") && !said.contains("done1"), said)
    w.claude.told.value = news("one", [])
    check("a new session starts empty", w.poll { w.id(20).flatMap { w.hub.agents.commands[$0] } == nil })
    page.refresh()
    check("and the list goes", list.isHidden)
    w.close()
  }
}
