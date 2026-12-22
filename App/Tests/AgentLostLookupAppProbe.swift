import AppKit

/// An agent nested behind another user's process looks like a session while that process can't be
/// looked up. Once it can, the extra row goes without an "Ended" entry. Synthetic trees only.
@main @MainActor
enum AgentLostLookupAppProbe {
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
    func node(_ pid: Int32, _ parent: Int32, _ tty: Int32?, _ name: String) -> AgentProcess {
      AgentProcess(id: .init(pid: pid, birth: UInt64(pid)), parent: parent, terminal: tty, name: name)
    }
    let host = AgentHost(id: .init(pid: 2, birth: 2), name: "Terminal", bundle: "example.terminal")
    func classify(_ tree: [AgentProcess], others: [AgentProcess]) -> AgentSnapshot {
      AgentSnapshot.classify(tree, hosts: [2: host]) { pid in others.first { $0.id.pid == pid } }
    }
    let now = Date(timeIntervalSince1970: 60)
    func fresh() -> OrbitWorkspace { OrbitWorkspace() }
    func rows(_ hub: OrbitWorkspace) -> [String] {
      hub.data.sessions.map { "\($0.agent ?? "") \($0.finished == nil ? "running" : "ended")" }.sorted()
    }

    // Terminal > claude > (another user's process) > codex, on one terminal.
    let app = node(2, 1, nil, "Terminal"), claude = node(3, 2, 20, "claude"), codex = node(5, 4, 20, "codex")
    let between = node(4, 3, 20, "")
    let good = classify([app, claude, codex], others: [between]), bad = classify([app, claude, codex], others: [])
    var hub = fresh()
    hub.applyDiscovery(good, at: now)
    check(rows(hub) == ["Claude running"], "the nested agent has no row")
    let row = hub.data.sessions.first?.id
    hub.applyDiscovery(bad, at: now)
    check(rows(hub) == ["Claude running", "Codex running"], "a failed lookup shows it for one sweep")
    hub.applyDiscovery(good, at: now)
    check(rows(hub) == ["Claude running"], "the next good sweep leaves no Ended row")
    check(hub.data.sessions.first?.id == row && hub.automatic.count == 1, "and the live session's row goes on")

    // Two agents under the same lost parent, and two failed sweeps in a row.
    let grok = node(6, 4, 20, "grok")
    hub = fresh()
    for _ in 0..<2 { hub.applyDiscovery(classify([app, claude, codex, grok], others: []), at: now) }
    check(rows(hub).count == 3, "both show while the lookup fails")
    hub.applyDiscovery(classify([app, claude, codex, grok], others: [between]), at: now)
    check(rows(hub) == ["Claude running"], "both go together")

    // A real session keeps its Ended row, whatever the lookup did.
    let login = node(7, 2, 21, ""), tab = node(8, 7, 21, "claude")
    let placed = classify([app, tab], others: [login]), lost = classify([app, tab], others: []), none = classify([app], others: [])
    hub = fresh()
    hub.applyDiscovery(placed, at: now)
    hub.applyDiscovery(lost, at: now)
    check(rows(hub) == ["Claude running"], "a known session stays through a failed lookup")
    hub.applyDiscovery(none, at: now)
    check(rows(hub) == ["Claude ended"], "and ends as usual after it")
    hub = fresh()
    hub.applyDiscovery(lost, at: now)
    hub.applyDiscovery(placed, at: now)
    hub.applyDiscovery(none, at: now)
    check(rows(hub) == ["Claude ended"], "a session found late ends as usual")
    hub = fresh()
    hub.applyDiscovery(lost, at: now)
    var exited = none
    exited.ended = [tab.id: now]
    hub.applyDiscovery(exited, at: now)
    check(rows(hub) == ["Claude ended"], "one that was never placed still ends if its exit was seen")
    if failures > 0 { exit(1) }
    print("PASS A failed lookup leaves no Ended row")
  }
}
