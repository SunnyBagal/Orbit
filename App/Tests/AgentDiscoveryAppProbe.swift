import AppKit

/// No real process enumeration, app activation or provider files.
@main
@MainActor
enum AgentDiscoveryAppProbe {
  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    typealias Node = AgentProcess
    func node(_ pid: Int32, _ parent: Int32, _ tty: Int32?, _ name: String, birth: UInt64? = nil) -> Node {
      Node(id: .init(pid: pid, birth: birth ?? UInt64(pid)), parent: parent, terminal: tty, name: name)
    }
    let host = AgentHost(id: .init(pid: 2, birth: 2), name: "Editor", bundle: "example.editor")
    let tree = [
      node(2, 1, nil, "Editor"), node(3, 2, 20, "zsh"), node(4, 3, 20, "claude"),
      node(5, 4, 20, "sh"), node(6, 5, 20, "codex"), node(7, 4, 20, "claude"),
      node(8, 4, 21, "tmux"), node(9, 8, 21, "codex"), node(10, 3, 20, "codex"),
      node(11, 1, 45, "gemini"), node(12, 404, nil, "claude"),
      node(13, 2, nil, "claude"), node(14, 13, nil, "claude"), node(15, 2, nil, "codex"),
      node(16, 2, 30, "node"), node(17, 2, 31, "ssh"), node(18, 2, 32, "codex-helper"),
      node(19, 2, nil, "tmux"), node(20, 19, 33, "opencode"), node(21, 1, nil, "Claude"),
      node(22, 23, 44, "codex"), node(23, 2, 44, "claude"), node(24, 24, 40, "copilot")
    ]
    let result = AgentSnapshot.classify(tree, hosts: [2: host])
    precondition(result.sessions.map { $0.id.pid }.sorted() == [4, 9, 10, 11, 20, 22, 23, 24])
    precondition(result.sessions.first { $0.id.pid == 9 }?.host == host)
    precondition(result.sessions.filter { $0.host == nil }.map { $0.id.pid }.sorted() == [11, 22, 24])
    precondition(result.presence.map(\.agent) == ["Claude", "Codex"])
    precondition(result.presence.allSatisfy { $0.host == host })
    precondition(result == AgentSnapshot.classify(tree.reversed(), hosts: [2: host]))
    let stale = AgentSnapshot.classify([node(2, 1, nil, "Editor", birth: 1), node(3, 2, nil, "claude")], hosts: [2: host])
    precondition(stale.presence.isEmpty)
    func folder(_ name: String) -> String? {
      Array(name.utf8).withUnsafeBytes { AgentSnapshot.basename($0[...]) }
    }
    precondition(folder("/private/parent/Leaf") == "Leaf")
    precondition(folder("/") == nil && folder("relative") == nil && folder("/bad\nline") == nil)
    precondition(folder("/bad\u{202E}name") == nil && folder("/" + String(repeating: "x", count: 161)) == nil)
    precondition(AgentDiscovery.interval(visible: true, onBattery: true) == 5)
    precondition(AgentDiscovery.interval(visible: true, onBattery: false) == 5)
    precondition(AgentDiscovery.interval(visible: false, onBattery: true) == 30)
    precondition(AgentDiscovery.interval(visible: false, onBattery: false) == 10)
    print("PASS Agent discovery synthetic tree")
    #else
    throw CocoaError(.userCancelled)
    #endif
  }
}
