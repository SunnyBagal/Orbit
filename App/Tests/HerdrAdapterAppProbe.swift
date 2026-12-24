import AppKit
import Darwin

/// The Herdr adapter against a stand-in core on a private socket. Synthetic processes, names and dates only.
@main
@MainActor
enum HerdrAdapterAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    // Short relative socket names: a full path can be too long for a socket address.
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    await verifySnapshot()
    await verifyWords()
    await verifyEvents()
    await verifyEnds()
    await verifyIdentity()
    await verifyLoss()
    await verifyHostile()
    await verifyPrivacy()
    await verifyJump()
    verifyKernel()
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS Herdr adapter: snapshot, words, events, ends, identity, loss, hostile input, privacy, jump, kernel")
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
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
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

    func answer(_ text: String) { reply.value = text }
    func send(_ text: String) {
      let bytes = Array(text.utf8)
      var sent = 0
      while sent < bytes.count {
        let count = bytes[sent...].withUnsafeBytes { Darwin.write(peer.value, $0.baseAddress, $0.count) }
        guard count > 0 else { return }
        sent += count
      }
    }
    func hangUp() { shutdown(peer.value, SHUT_RDWR) }
    func quit() { unlink(path); hangUp() } // the listener stays open: its number must not be reused under accept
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

  private static let base = 1_800_000_000.0
  private static func time(_ seconds: Double) -> Date { Date(timeIntervalSince1970: base + seconds) }
  private static func ms(_ seconds: Double) -> Int { Int((base + seconds) * 1000) }

  /// A process born `birth` seconds after the base time, on terminal device `tty`.
  private static func process(_ pid: pid_t, _ name: String, tty: dev_t?, birth: Double = 10) -> AgentProcess {
    AgentProcess(id: .init(pid: pid, birth: UInt64((base + birth) * 1_000_000)), parent: 1, terminal: tty, name: name)
  }

  private struct World {
    let server: Server
    let adapter: HerdrAdapter
    let table: Shared<[pid_t: AgentProcess]>
    let groups: Shared<[pid_t: [pid_t]]>
    let now: Shared<Date>
    let projects: Shared<Bool>
    let raised: Shared<Int>
  }

  private static var made = 0
  private static func world(_ processes: [AgentProcess], _ terminals: [String], reply: String? = nil,
                            projects: Bool = true) -> World {
    made += 1
    let server = Server("core\(made).sock", reply: reply ?? greeting(terminals))
    let table = Shared(Dictionary(uniqueKeysWithValues: processes.map { ($0.id.pid, $0) }))
    let groups = Shared([pid_t: [pid_t]]()), now = Shared(time(100)), names = Shared(projects), raised = Shared(0)
    let adapter = HerdrAdapter(projects: { names.value }, socket: server.path, window: "window\(made).sock",
      processes: HerdrProcesses(find: { table.value[$0] }, group: { groups.value[$0] ?? [] }),
      raise: { raised.value += 1 }, clock: { now.value })
    return World(server: server, adapter: adapter, table: table, groups: groups, now: now, projects: names, raised: raised)
  }

  private static func greeting(_ terminals: [String], seq: Int = 10) -> String {
    #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n" +
      #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":\#(seq),"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n"
  }

  private static func status(_ word: String?, _ app: String = "claude-code") -> String {
    word.map { #"{"app":"\#(app)","state":"\#($0)"}"# } ?? "null"
  }

  private static func terminal(_ address: String, root: pid_t, front: pid_t? = nil, _ word: String?, app: String = "claude-code",
                               at since: Double = 50, folder: String = "/work/alpha", live: Bool = true,
                               finished: Double? = nil) -> String {
    let front = live
      ? #"{"pid":\#(front ?? root),"name":"x","argv":["x","SECRET-ARGV"],"cwd":"\#(folder)"}"# : "null"
    return #"{"address":"\#(address)","state":"\#(live ? "live" : "finished")","pid":\#(root),"argv":["SECRET-ARGV"],"cwd":"/","title":"SECRET-TITLE","labels":{},"foreground":\#(front),"status":\#(status(word, app)),"status_ms":\#(word == nil ? "null" : "\(ms(since))"),"finished_ms":\#(finished.map { "\(ms($0))" } ?? "null")}"#
  }

  private static func event(_ seq: Int, _ type: String, _ address: String, _ data: String) -> String {
    #"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"\#(type)","terminal":"\#(address)","data":\#(data)}}"# + "\n"
  }
  private static func word(_ seq: Int, _ address: String, _ word: String?, at: Double, app: String = "claude-code") -> String {
    event(seq, "status", address, #"{"status":\#(status(word, app)),"records":{},"reported":true,"status_ms":\#(ms(at))}"#)
  }
  private static func front(_ seq: Int, _ address: String, _ pid: pid_t, folder: String = "/work/alpha") -> String {
    event(seq, "foreground", address, #"{"pid":\#(pid),"name":"x","argv":["SECRET-ARGV"],"cwd":"\#(folder)"}"#)
  }

  private static func pid(_ report: AgentReport) -> pid_t { report.process?.pid ?? 0 }
  /// Process ID and state of each report, in order.
  private static func said(_ reports: [AgentReport]) -> [String] {
    reports.map { "\(pid($0)) \($0.state.map { "\($0.value)" } ?? "-")" }
  }
  private static func until(_ ok: () -> Bool) async {
    for _ in 0..<200 where !ok() { try? await Task.sleep(for: .milliseconds(5)) }
  }

  // MARK: Cases

  private static func verifySnapshot() async {
    let w = world([process(20, "claude", tty: 1), process(30, "zsh", tty: 2), process(31, "claude", tty: 2, birth: 12),
                   process(40, "zsh", tty: 3), process(41, "node", tty: 3), process(42, "codex", tty: 3), process(50, "zsh", tty: 4),
                   process(70, "claude", tty: 7)], [ // 70: the same number as a process on the other machine
      terminal("t2", root: 20, "working"), terminal("t3", root: 30, front: 31, "done", at: 60, folder: "/work/beta"),
      terminal("t4", root: 40, front: 41, "idle", app: "codex"), terminal("t5", root: 50, nil),
      terminal("box/t6", root: 70, "working"), terminal("t7", root: 60, nil, live: false, finished: 20),
      #"{"address":"t8","state":7}"#])
    w.groups.value = [41: [41, 42]]
    let all = await w.adapter.snapshot() ?? []
    check("agents only, on this Mac, by process", said(all) == ["20 working", "31 yourTurn", "42 yourTurn"])
    check("providers are the scan's names", all.map(\.provider) == ["Claude", "Claude", "Codex"])
    check("process start and time", all.last?.process == process(42, "codex", tty: 3).id && all[1].started?.value == time(12))
    check("state time and source", all.first?.state == Fact(value: .working, source: .herdr, at: time(50)))
    check("folder name only, estimated", all.map { $0.project?.value } == ["alpha", "beta", "alpha"] && all[0].project?.estimated == true)
    check("no key, end or model claimed", all.allSatisfy { $0.key == nil && $0.ended == nil && $0.model == nil && $0.turnStarted == nil })
    let quiet = await w.adapter.changes()
    check("nothing is said twice", quiet.isEmpty)
    check("asks only to listen", w.server.heard.value.contains("events.subscribe") && !w.server.heard.value.contains("terminal."))
    w.projects.value = false
    let hidden = await w.adapter.changes()
    check("folders off", hidden.count == 3 && hidden.allSatisfy { $0.project == nil })
    w.server.quit()
  }

  private static func verifyWords() async {
    let w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "blocked")])
    let first = await w.adapter.changes()
    check("blocked waits for you", said(first) == ["20 waiting"])
    var seq = 10
    for (name, app, expected) in [("error", "claude-code", ["20 waiting"]), ("working", "claude-code", ["20 working"]),
                                  ("idle", "claude-code", ["20 yourTurn"]), ("dancing", "claude-code", ["20 running"]),
                                  ("working", "claude-code", ["20 working"]), ("done", "other-tool", ["20 running"])] {
      seq += 1
      w.server.send(word(seq, "t2", name, at: Double(50 + (name == "error" ? 0 : seq)), app: app))
      let got = await w.adapter.changes()
      check("word \(name) from \(app)", said(got) == expected)
    }
    w.server.quit()
    let none = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, nil)])
    let silent = await none.adapter.changes()
    check("no word is not available", said(silent) == ["20 -"] && silent.first?.started != nil)
    none.server.quit()
  }

  private static func verifyEvents() async {
    let w = world([process(20, "claude", tty: 1), process(21, "claude", tty: 2)],
                  [terminal("t2", root: 20, "working"), terminal("t3", root: 21, "working")])
    _ = await w.adapter.changes()
    w.server.send(word(11, "t3", "done", at: 61) + word(12, "t2", "blocked", at: 62)
      + #"{"jsonrpc":"2.0","method":"heartbeat","params":{"seq":12}}"# + "\n"
      + event(13, "title", "t2", #"{"title":"SECRET-TITLE"}"#) + event(14, "size", "t2", #"{"cols":1,"rows":1}"#)
      + #"{"jsonrpc":"2.0","method":"event","params":{"seq":15,"type":"doc","data":{"name":"x","version":1}}}"# + "\n")
    let two = await w.adapter.changes()
    check("oldest first", said(two) == ["21 yourTurn", "20 waiting"])
    let line = word(16, "t2", "working", at: 63), cut = line.index(line.startIndex, offsetBy: 70)
    w.server.send(String(line[..<cut]))
    let half = await w.adapter.changes()
    w.server.send(String(line[cut...]))
    let whole = await w.adapter.changes()
    check("half a line waits for the rest", half.isEmpty && said(whole) == ["20 working"])
    w.table.value[22] = process(22, "claude", tty: 5, birth: 64)
    w.server.send(event(17, "created", "t9", terminal("t9", root: 22, "working", at: 65)))
    let new = await w.adapter.changes()
    check("a new pane", said(new) == ["22 working"])
    w.server.send(#"{"jsonrpc":"2.0","method":"missed","params":{"seq":30,"terminals":[\#(terminal("t2", root: 20, "done", at: 70)),\#(terminal("t3", root: 21, "done", at: 61)),\#(terminal("t9", root: 22, "working", at: 65))]}}"#
      + "\n" + word(29, "t2", "working", at: 69))
    let missed = await w.adapter.changes()
    check("a fresh snapshot wins over older events", said(missed) == ["20 yourTurn"])
    w.server.quit()
  }

  private static func verifyEnds() async {
    let w = world([process(20, "claude", tty: 1), process(30, "zsh", tty: 2), process(31, "claude", tty: 2)],
                  [terminal("t2", root: 20, "working"), terminal("t3", root: 30, front: 31, "working")])
    _ = await w.adapter.changes()
    w.server.send(word(11, "t2", nil, at: 80) + event(12, "finished", "t2", #"{"reason":"exited","finished_ms":\#(ms(80))}"#))
    let early = await w.adapter.changes()
    check("not ended while its process runs", !said(early).contains("20 ended"))
    w.table.value[20] = nil
    let done = await w.adapter.changes()
    check("a pane's own program ends exactly", said(done) == ["20 ended"] && done[0].ended == Fact(value: time(80), source: .herdr, at: time(80)))
    // Stopped with control-Z: the shell is in front, the agent lives.
    w.server.send(word(13, "t3", nil, at: 90) + front(14, "t3", 30, folder: "/elsewhere"))
    let stopped = await w.adapter.changes()
    check("stopped is not ended", said(stopped) == ["31 running"] && stopped[0].project?.value == "alpha")
    let still = await w.adapter.changes()
    check("and is said once", still.isEmpty)
    w.table.value[31] = nil // no event follows
    let killed = await w.adapter.changes()
    check("an end in a shell is estimated", said(killed) == ["31 ended"] && killed[0].ended?.estimated == true)
    w.table.value[60] = process(60, "claude", tty: 6)
    w.server.send(event(15, "created", "t6", terminal("t6", root: 60, "working")))
    _ = await w.adapter.changes()
    w.table.value[60] = nil
    w.server.send(event(16, "removed", "t6", "{}"))
    let removed = await w.adapter.changes()
    check("a pane that vanished gives no exact end", said(removed) == ["60 ended"] && removed[0].ended?.estimated == true)
    let after = await w.adapter.snapshot()
    check("none left is empty, not unknown", after?.isEmpty == true)
    w.server.quit()
  }

  private static func verifyIdentity() async {
    let w = world([process(20, "claude", tty: 1), process(30, "zsh", tty: 2), process(31, "claude", tty: 9),
                   process(40, "claude", tty: 4, birth: 90)],
                  [terminal("t2", root: 20, "working"), terminal("t3", root: 30, front: 31, "working"),
                   terminal("t4", root: 40, "done", at: 50), terminal("t5", root: 20, "blocked")])
    let first = await w.adapter.snapshot() ?? []
    check("another terminal's process never joins", !first.contains { pid($0) == 31 })
    check("a word from before the process is dropped", said(first).contains("40 -"))
    check("two panes, one agent: one report", first.filter { pid($0) == 20 }.count == 1)
    w.table.value[20] = process(20, "claude", tty: 1, birth: 95)
    w.server.send(word(11, "t2", "working", at: 96))
    let reused = await w.adapter.changes()
    check("a reused process ID is another session", said(reused).prefix(2) == ["20 ended", "20 working"]
      && reused[0].process != reused[1].process)
    w.server.quit()
  }

  private static func verifyLoss() async {
    let nobody = HerdrAdapter(projects: { true }, socket: "nobody.sock", window: "nobody.sock", raise: {})
    let start = Date(), none = await nobody.snapshot(), changes = await nobody.changes()
    check("Herdr missing: unknown, at once", none == nil && changes.isEmpty && Date().timeIntervalSince(start) < 0.1)

    let w = world([process(20, "claude", tty: 1), process(21, "claude", tty: 2)],
                  [terminal("t2", root: 20, "working"), terminal("t3", root: 21, "done")])
    _ = await w.adapter.changes()
    w.server.send(String(word(11, "t2", "done", at: 70).prefix(80)))
    w.server.quit()
    let lost = await w.adapter.changes()
    check("Herdr quit: only running is left", said(lost.sorted { pid($0) < pid($1) }) == ["20 running", "21 running"])
    let unknown = await w.adapter.snapshot(), quiet = await w.adapter.changes()
    check("and is unknown, said once", unknown == nil && quiet.isEmpty)
    w.table.value[21] = nil
    w.now.value = time(130)
    let again = Server(w.server.path, reply: greeting([terminal("t2", root: 20, "working")], seq: 1))
    let back = await w.adapter.changes()
    check("Herdr back: words return, ends are found", said(back.sorted { pid($0) < pid($1) }) == ["20 working", "21 ended"])
    check("and a returned word is newer than the loss", back.first { pid($0) == 20 }?.state.map { $0.at >= time(100) } == true)
    again.quit()
  }

  private static func verifyHostile() async {
    for (name, text) in [("huge", String(repeating: "x", count: HerdrLink.limit + 100_000)), ("garbage", "{\"id\":2,]\n"),
                         ("refused", #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"unsupported_generation"}}"# + "\n"),
                         ("deep", String(repeating: "[", count: 100_000) + "\n")] {
      let w = world([process(20, "claude", tty: 1)], [], reply: text)
      let got = await w.adapter.snapshot()
      _ = await w.adapter.changes()
      check("\(name) reply: unknown, and no new try for a minute", got == nil && w.server.connections.value == 1)
      w.server.answer(greeting([terminal("t2", root: 20, "working")]))
      w.now.value = time(161)
      let later = await w.adapter.snapshot()
      check("\(name) reply: tries again later", later.map(said) == ["20 working"])
      w.server.quit()
    }
    let slow = world([process(20, "claude", tty: 1)], [], reply: "")
    let start = Date(), waiting = await slow.adapter.snapshot()
    check("a silent core holds a call half a second at most", waiting == nil && Date().timeIntervalSince(start) < 1.5)
    slow.server.send(greeting([terminal("t2", root: 20, "working")]))
    let late = await slow.adapter.changes()
    check("and its late reply still counts", said(late) == ["20 working"] && slow.server.connections.value == 1)
    // More than the socket holds, so the sender needs its own thread.
    let events = (0..<700).map { word(11 + $0, "t2", $0 == 699 ? "done" : "working", at: 50) }.joined()
    let server = slow.server, sent = Shared(false)
    Thread.detachNewThread { server.send(events); sent.value = true }
    var flood: [AgentReport] = []
    for _ in 0..<400 where flood.isEmpty {
      flood += await slow.adapter.changes()
      try? await Task.sleep(for: .milliseconds(5))
    }
    await until { sent.value }
    check("700 events become one report", said(flood) == ["20 yourTurn"] && sent.value)
    // A locked screen: nobody reads, so Herdr hangs up with events still waiting.
    server.answer(greeting([terminal("t2", root: 20, "blocked", at: 70)], seq: 900))
    server.send((0..<20).map { word(711 + $0, "t2", "working", at: 60) }.joined() + "{\"half")
    server.hangUp()
    let resumed = await slow.adapter.changes()
    check("a dropped reader catches up at once", said(resumed) == ["20 waiting"] && server.connections.value == 2)
    slow.server.quit()
    let many = world([process(20, "claude", tty: 1)], (0..<3000).map { terminal("t\($0)", root: 99, nil) })
    let begun = Date(), crowd = await many.adapter.snapshot()
    check("3,000 terminals are cut at 1,000", crowd?.isEmpty == true && Date().timeIntervalSince(begun) < 5)
    many.server.quit()
    check("addresses", ["t7", "t1b"].allSatisfy(HerdrTerminal.local)
      && !["", "t", "x/t7", "t7\"", "t7\n", "T7", "t" + String(repeating: "1", count: 16)].contains(where: HerdrTerminal.local))
  }

  private static func verifyPrivacy() async {
    let w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "working")])
    _ = await w.adapter.snapshot()
    w.server.send(word(11, "t2", "done", at: 70))
    _ = await w.adapter.changes()
    var text = ""
    dump(w.adapter, to: &text)
    check("no argument or window title is kept", text.contains("alpha") && !text.contains("SECRET"))
    w.server.quit()
  }

  private static func verifyJump() async {
    let w = world([process(20, "claude", tty: 1)], [terminal("t2", root: 20, "working")])
    _ = await w.adapter.snapshot()
    let session = AgentSession(id: UUID(), provider: "Claude", process: process(20, "claude", tty: 1).id,
      state: Fact(value: .working, source: .herdr, at: time(50)), started: Fact(value: time(10), source: .scan, at: time(50)))
    let closed = await w.adapter.open(session)
    check("no window: not opened", !closed && w.raised.value == 0)
    let herdr = HerdrWindow(), window = Server("window\(made).sock", lines: 1, answers: herdr.answer)
    let opened = await w.adapter.open(session)
    check("opens the exact pane", opened && w.raised.value == 1
      && herdr.did.value == [#"{"do":"agent.focus","args":{"terminal":"t2"}}"# + "\n"])
    herdr.refuse("no running terminal")
    let refused = await w.adapter.open(session)
    check("a refusal is not opened", !refused && w.raised.value == 1)
    let asked = window.connections.value
    w.table.value[20] = process(20, "claude", tty: 1, birth: 95)
    let gone = await w.adapter.open(session)
    check("never another session's pane", !gone && window.connections.value == asked)
    window.quit()
    w.server.quit()
  }

  private static func verifyKernel() {
    let me = HerdrProcesses.kernel.find(getpid())
    check("the kernel's identity is the scan's", me?.id.isCurrent == true && me?.parent == getppid())
    check("no such process", HerdrProcesses.kernel.find(0) == nil && HerdrProcesses.kernel.find(-5) == nil)
    check("the process group", HerdrProcesses.kernel.group(getpgrp()).contains(getpid()))
  }
}
