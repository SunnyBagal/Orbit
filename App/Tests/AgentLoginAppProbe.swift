import AppKit

/// Terminal starts its shells through /usr/bin/login, which runs as root and so is missing
/// from this user's processes. Synthetic trees, plus a lookup of this probe and of launchd.
@main @MainActor
enum AgentLoginAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    func node(_ pid: Int32, _ parent: Int32, _ tty: Int32?, _ name: String, birth: UInt64? = nil) -> AgentProcess {
      AgentProcess(id: .init(pid: pid, birth: birth ?? UInt64(pid)), parent: parent, terminal: tty, name: name)
    }
    let host = AgentHost(id: .init(pid: 2, birth: 2), name: "Terminal", bundle: "example.terminal")
    var asked: [pid_t] = []
    /// `others` stands for processes of another user: only a lookup by ID finds them.
    func classify(_ tree: [AgentProcess], others: [AgentProcess]) -> AgentSnapshot {
      asked = []
      return AgentSnapshot.classify(tree, hosts: [2: host]) { pid in
        asked.append(pid)
        return others.first { $0.id.pid == pid }
      }
    }

    // Terminal > login > zsh > claude, then two tabs, then an agent with no terminal.
    let app = node(2, 1, nil, "Terminal"), login = node(3, 2, 20, "")
    let tab = [app, node(4, 3, 20, "zsh"), node(5, 4, 20, "claude")]
    let found = classify(tab, others: [login])
    check(found.sessions.map { $0.id.pid } == [5] && found.sessions.first?.host == host, "an agent behind login has its app")
    check(asked == [3], "only the missing parent is looked up")
    let two = classify(tab + [node(6, 4, 20, "sh"), node(7, 6, 21, "codex"), node(8, 3, 22, "grok")], others: [login])
    check(two.sessions.count == 3 && two.sessions.allSatisfy { $0.host == host } && asked == [3], "a shared parent is looked up once")
    let headless = classify([app, node(4, 3, nil, "claude")], others: [login])
    check(headless.sessions.isEmpty && headless.presence == [.init(agent: "Claude", host: host)], "background work behind login has its app")
    let nested = classify([app, node(3, 2, 20, "claude"), node(5, 4, 20, "codex")], others: [node(4, 3, 20, "")])
    check(nested.sessions.map { $0.id.pid } == [3], "a nested agent stays nested across another user's process")

    // Nothing is looked up without an agent, above the app or at launchd.
    _ = classify([app, node(4, 3, 20, "zsh")], others: [login])
    check(asked.isEmpty, "no agent, no lookup")
    _ = classify([node(2, 9, nil, "Terminal"), node(3, 2, 20, "claude"), node(4, 1, 21, "codex")], others: [])
    check(asked.isEmpty, "no lookup above the app or of launchd")

    // A reused ID started after its supposed child.
    let reused = classify(tab, others: [node(3, 2, 20, "", birth: 100)])
    check(reused.sessions.count == 1 && reused.sessions.first?.host == nil, "a reused process ID is not a parent")
    // The limit holds for every agent, and a loop ends.
    func chain(_ length: Int32) -> AgentSnapshot {
      classify([app, node(50, 9 + length, 20, "claude"), node(51, 9 + length, 21, "codex")],
               others: (0..<length).map { node(10 + $0, $0 == 0 ? 2 : 9 + $0, 20, "") })
    }
    check(chain(4).sessions.map(\.host) == [host, host] && asked.count == 4, "four such parents in a row are crossed")
    check(chain(5).sessions.map(\.host) == [nil, nil] && asked.count <= 5, "a fifth is not")
    let loop = classify([node(5, 4, 20, "claude")], others: [node(4, 3, 20, "", birth: 1), node(3, 4, 20, "", birth: 1)])
    check(loop.sessions.count == 1 && loop.sessions.first?.host == nil, "a loop of parents ends")

    // A failed lookup costs the app's name, never the session.
    let hub = OrbitWorkspace(), suite = "orbit-agent-login-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.connect(defaults: defaults)
    let now = Date(timeIntervalSince1970: 60)
    hub.applyDiscovery(found, at: now)
    let row = hub.data.sessions.first
    check(hub.data.sessions.count == 1 && row?.app == "Terminal", "the row names the app")
    let lost = classify(tab, others: [])
    check(lost.sessions.map(\.id) == found.sessions.map(\.id) && lost.sessions.first?.host == nil, "a failed lookup keeps the session")
    hub.applyDiscovery(lost, at: now)
    check(hub.data.sessions.count == 1 && hub.data.sessions.first?.id == row?.id && hub.data.sessions.first?.finished == nil,
          "its row goes on")
    hub.applyDiscovery(found, at: now)
    check(hub.data.sessions.count == 1 && hub.data.sessions.first?.id == row?.id && hub.data.sessions.first?.app == "Terminal",
          "and gets its app back")
    hub.stopDiscovery()

    // The real lookup, as `read` uses it. This probe stands in for the missing parent.
    let me = AgentSnapshot.process(getpid()), root = AgentSnapshot.process(1)
    check(me?.id.isCurrent == true && me?.parent == getppid(), "the real lookup finds this process")
    check(root?.id.pid == 1 && root?.parent == 0, "and one that belongs to root")
    check(me?.name == "" && root?.name == "" && me?.agent == nil, "without a name, so it can never count as an agent")
    check(AgentSnapshot.process(-1) == nil && AgentSnapshot.process(pid_t.max) == nil, "no process, no answer")
    if let me {
      let mine = AgentHost(id: me.id, name: "Probe", bundle: "example.probe")
      let child = node(pid_t.max, me.id.pid, 20, "claude", birth: .max)
      check(AgentSnapshot.classify([child], hosts: [me.id.pid: mine]).sessions.first?.host == mine,
            "a sweep uses the real lookup unless told otherwise")
    }
    if failures > 0 { exit(1) }
    print("PASS Agents behind another user's process")
  }
}
