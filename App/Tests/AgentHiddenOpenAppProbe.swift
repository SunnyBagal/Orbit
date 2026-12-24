import AppKit
import Darwin

/// Open pane against a made-up Herdr window that behaves like Herdr 0.1.21 (`src/window.rs` there): an agent without a
/// pane answers `agent.focus` with ok and nothing shows. What counts is which terminal the person ends up seeing.
/// Nothing real is raised or asked. Synthetic processes and private sockets only.
@main
@MainActor
enum AgentHiddenOpenAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ name: String, _ ok: Bool, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(name) \(seen())") }
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    setvbuf(stdout, nil, _IOLBF, 0)
    signal(SIGPIPE, SIG_IGN)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    await verifyPanes()
    await verifyHidden()
    await verifyGone()
    await verifyDoubt()
    await verifyTime()
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS open pane: the agent itself, with a pane or hidden, or a plain no")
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

  /// One answer to each connection. No answer keeps it open and says nothing.
  private final class Server: @unchecked Sendable {
    init(_ path: String, lines: Int, answer: @escaping @Sendable (String) -> String?) {
      let listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread {
        while true {
          let fd = accept(listener, nil, nil)
          guard fd >= 0 else { return }
          var text = [UInt8](), byte: UInt8 = 0
          while text.filter({ $0 == 10 }).count < lines, Darwin.read(fd, &byte, 1) == 1 { text.append(byte) }
          guard !text.isEmpty, let reply = answer(String(decoding: text, as: UTF8.self)) else { continue }
          let bytes = Array((reply + "\n").utf8)
          _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
      }
    }
  }

  /// t1 and t2 share a tab, t3 has the tab behind it, t4 the other space. The rest have no pane: t5 was started by t4,
  /// t6 by t5, t7 by t8, and t8 by nobody. t3 and t5 have the same name.
  private nonisolated static let parents = ["t5": "t4", "t6": "t5", "t7": "t8"]
  private nonisolated static let all = (1...8).map { "t\($0)" }

  private final class Window: @unchecked Sendable {
    struct Pane { let terminal, tab, space: String }
    var panes = [Pane(terminal: "t1", tab: "a", space: "one"), Pane(terminal: "t2", tab: "a", space: "one"),
                 Pane(terminal: "t3", tab: "b", space: "one"), Pane(terminal: "t4", tab: "c", space: "two")]
    var live = Set(AgentHiddenOpenAppProbe.all)
    var space = "one", tabs = ["one": "a", "two": "c"], focused = ["a": "t1", "b": "t3", "c": "t4"]
    var noted: String?
    var overlays: [(id: String, terminal: String?)] = []
    /// Another answer than Herdr's for a line that contains the key, and nothing happens. Nil in it: silence.
    var instead: [String: String?] = [:]
    var did: [String] = [], unknown: [String] = []

    /// What the person looks at and types into.
    var seen: String? { overlays.last { $0.id == "terminal-peek" }?.terminal ?? focused[tabs[space]!] }

    func answer(_ line: String) -> String? {
      guard let call = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return #"{"error":"bad request"}"# }
      let command = call["do"] as? String, args = call["args"] as? [String: String] ?? [:]
      if let command { did.append(([command] + args.values).joined(separator: " ")) }
      if let odd = instead.first(where: { line.contains($0.key) }) { return odd.value }
      if call["ls"] != nil { return json(world) }
      if call["status"] != nil { return json(status) }
      let terminal = args["terminal"] ?? ""
      switch command {
      case "agent.focus":
        guard live.contains(terminal) else { return #"{"error":"no running terminal \"\#(terminal)\""}"# }
        if let pane = panes.first(where: { $0.terminal == terminal }) { (space, tabs[pane.space], focused[pane.tab]) = (pane.space, pane.tab, terminal) }
        noted = terminal
      case "terminal.peek":
        guard live.contains(terminal) else { return #"{"error":"no running terminal \"\#(terminal)\""}"# }
        overlays.removeAll { $0.id == "terminal-peek" }
        overlays.append(("terminal-peek", terminal))
      case "overlay.close": overlays.removeAll { $0.id == args["id"] }
      default: unknown.append(line)
      }
      return #"{"ok":true}"#
    }

    private func json(_ value: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self) }
    private var status: [String: Any] {
      ["zoom": 1.0, "space": space, "tab": tabs[space]!, "focused_pane": "p" + focused[tabs[space]!]!, "layout": "main",
       "agent": noted ?? focused[tabs[space]!]!, "floats": [String: Any](), "overlays": overlays.map { $0.terminal == nil ? $0.id : "layout" }, "errors": [String]()]
    }
    private var world: [String: Any] {
      let spaces = ["one", "two"].map { space -> [String: Any] in
        let tabs = ["a", "b", "c"].filter { tab in panes.contains { $0.tab == tab && $0.space == space } }
        return ["id": space, "name": space, "folder": "/tmp", "machine": NSNull(), "active": space == self.space, "tabs": tabs.map { tab in
          ["id": tab, "name": "1", "active": tab == self.tabs[space], "settled": false, "terminals": panes.filter { $0.tab == tab }.map { pane in
            ["terminal": pane.terminal, "pane": "p" + pane.terminal, "status": "working", "app": "claude-code", "name": NSNull(),
             "sub_agents": live.filter { AgentHiddenOpenAppProbe.parents[$0] == pane.terminal }.sorted()] as [String: Any]
          }] as [String: Any]
        }]
      }
      return ["spaces": spaces, "recent": [Any]()]
    }
  }

  private static var made = 0
  /// Presses Open pane for one agent.
  private static func press(_ address: String, _ prepare: (Window) -> Void = { _ in }) async -> (shown: AgentShown, window: Window, seconds: Double) {
    made += 1
    let window = Window(), lock = NSLock(), path = "window\(made).sock", now = Date(), birth = UInt64(now.timeIntervalSince1970 - 900) * 1_000_000
    prepare(window)
    func process(_ address: String) -> AgentProcess {
      let pid = pid_t(address.dropFirst())! + 20
      return AgentProcess(id: .init(pid: pid, birth: birth), parent: 1, terminal: pid, name: "claude")
    }
    let agents = Dictionary(uniqueKeysWithValues: all.map(process).map { ($0.id.pid, $0) })
    let terminals = all.map { address in
      let pid = process(address).id.pid, parent = parents[address].map { "\"\($0)\"" } ?? "null", name = ["t3", "t5"].contains(address) ? "\"twin\"" : "null"
      return #"{"address":"\#(address)","state":"live","pid":\#(pid),"parent":\#(parent),"name":\#(name),"cwd":"/","labels":{},"foreground":{"pid":\#(pid),"name":"claude","argv":[],"cwd":"/tmp"},"status":{"app":"claude-code","state":"working"},"status_ms":\#(Int(now.timeIntervalSince1970 * 1000)),"finished_ms":null}"#
    }
    _ = Server("core\(made).sock", lines: 2) { _ in
      #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n" + #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":10,"terminals":[\#(terminals.joined(separator: ","))]}}"#
    }
    _ = Server(path, lines: 1) { line in lock.withLock { window.answer(line) } }
    let adapter = HerdrAdapter(projects: { false }, socket: "core\(made).sock", window: path,
                               processes: HerdrProcesses(find: { agents[$0] }, group: { _ in [] }), raise: {})
    _ = await adapter.snapshot()
    let session = AgentSession(id: UUID(), provider: "Claude", process: process(address).id,
                               state: Fact(value: .working, source: .herdr, at: now), started: Fact(value: now, source: .scan, at: now))
    let begun = Date()
    let shown = await adapter.show(session)
    return (shown, window, Date().timeIntervalSince(begun))
  }

  private static func tell(_ press: (shown: AgentShown, window: Window, seconds: Double)) -> String {
    "\(press.shown), sees \(press.window.seen ?? "-") in \(press.window.space)/\(press.window.tabs[press.window.space]!), did \(press.window.did)"
  }

  // MARK: Cases

  private static func verifyPanes() async {
    for (address, place) in [("t2", "the same tab"), ("t3", "another tab"), ("t4", "another space")] {
      let it = await press(address)
      check("a pane in \(place) comes to the front", it.shown == .front && it.window.seen == address && it.window.did == ["agent.focus \(address)"], tell(it))
    }
    let covered = await press("t3") { $0.overlays = [("terminal-peek", "t5")] }
    check("a peek left open doesn't cover it", covered.shown == .front && covered.window.seen == "t3" && covered.window.overlays.isEmpty, tell(covered))
    let note = await press("t3") { $0.overlays = [("toast", nil)] }
    check("a toast stays", note.shown == .front && note.window.overlays.count == 1 && note.window.did == ["agent.focus t3"], tell(note))
  }

  private static func verifyHidden() async {
    let helper = await press("t5")
    check("a hidden agent shows over its parent's tab", helper.shown == .front && helper.window.seen == "t5" && helper.window.space == "two", tell(helper))
    check("and gets no pane", helper.window.panes.count == 4 && helper.window.did == ["agent.focus t4", "terminal.peek t5"], tell(helper))
    let second = await press("t6")
    check("a helper's helper shows over the nearest one with a pane", second.shown == .front && second.window.seen == "t6" && second.window.space == "two", tell(second))
    let orphan = await press("t7")
    check("no pane anywhere above: it shows where the person is", orphan.shown == .front && orphan.window.seen == "t7" && orphan.window.space == "one", tell(orphan))
    let alone = await press("t8")
    check("so does one that nobody started", alone.shown == .front && alone.window.seen == "t8", tell(alone))
    let next = await press("t6") { $0.overlays = [("terminal-peek", "t5")] }
    check("another agent's peek gives way", next.shown == .front && next.window.seen == "t6", tell(next))
    let twin = await press("t3")
    check("of two with one name, the one that was pressed", twin.window.seen == "t3" && helper.window.seen == "t5", tell(twin))
    check("nothing but focus, peek and close is ever sent", [helper, second, orphan, alone, next, twin].allSatisfy { $0.window.unknown.isEmpty })
  }

  private static func verifyGone() async {
    let pane = await press("t3") { $0.live.remove("t3"); $0.panes.removeAll { $0.terminal == "t3" }; $0.focused["b"] = nil }
    check("a pane that went away: a no, and nothing moved", pane.shown == .missing && pane.window.seen == "t1", tell(pane))
    let helper = await press("t5") { $0.live.remove("t5") }
    check("a helper that went away: a no, and never its parent instead", helper.shown == .missing && helper.window.seen == "t1", tell(helper))
    let deep = await press("t6") { $0.live.remove("t6") }
    check("a helper's helper that went away: a no", deep.shown == .missing, tell(deep))
  }

  private static func verifyDoubt() async {
    let odd: [(String, String?)] = [("an error", #"{"error":"unknown command"}"#), ("silence", nil), ("a broken answer", "{"), ("another answer", "[1]")]
    for (name, answer) in odd {
      let focus = await press("t3") { $0.instead = ["agent.focus": answer] }
      check("\(name) to agent.focus is a no", focus.shown == .missing, tell(focus))
      let peek = await press("t5") { $0.instead = ["terminal.peek": answer] }
      check("\(name) to terminal.peek is a no", peek.shown == .missing, tell(peek))
      let list = await press("t3") { $0.instead = [#""ls""#: answer] }
      check("\(name) to ls is a no, and nothing moved", list.shown == .missing && list.window.did.isEmpty, tell(list))
      let look = await press("t5") { $0.instead = [#""status""#: answer] }
      check("\(name) to status is no proof", look.shown == .missing, tell(look))
      check("\(name) never holds a press for long", [focus, peek, list, look].allSatisfy { $0.seconds < 2.3 }, [focus, peek, list, look].map(\.seconds))
    }
    let still = await press("t3") { $0.instead = ["agent.focus": #"{"ok":true}"#] }
    check("ok, and the pane isn't in front: a no", still.shown == .missing, tell(still))
    let nothing = await press("t5") { $0.instead = ["terminal.peek": #"{"ok":true}"#] }
    check("ok, and no peek is open: a no", nothing.shown == .missing, tell(nothing))
    let covered = await press("t3") { $0.overlays = [("terminal-peek", "t5")]; $0.instead = ["agent.focus": #"{"ok":true}"#] }
    check("ok, and a peek covers another pane: a no", covered.shown == .missing, tell(covered))
  }

  private static func verifyTime() async {
    for (address, name) in [("t3", "with a pane"), ("t5", "hidden")] {
      var times: [Double] = []
      for _ in 0..<20 { times.append(await press(address).seconds * 1000) }
      times.sort()
      print(String(format: "TIME %@: median %.1f ms, longest %.1f ms", name, times[10], times[19]))
      check("a press \(name) isn't felt", times[10] < 50, times)
    }
  }
}
