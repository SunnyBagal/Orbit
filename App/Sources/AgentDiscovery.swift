import AppKit
import Darwin

/// A process instance is only a join hint. A future connector can attach a
/// profile and source session to a stable row UUID independently of its PID.
struct AgentProcess: Sendable {
  struct ID: Hashable, Sendable {
    let pid: pid_t
    let birth: UInt64 // kernel start time in microseconds since the epoch
  }
  let id: ID
  let parent: pid_t
  let terminal: dev_t?
  let name: String

  // Exact kernel names only. In particular, never guess from a shell, Node,
  // a GUI app name, an editor's helper or a command line.
  private static let programs = [
    "claude": "Claude", "codex": "Codex", "gemini": "Gemini",
    "cursor-agent": "Cursor", "copilot": "Copilot", "opencode": "OpenCode",
    "antigravity": "Antigravity", "rex": "Rex"
  ]
  var agent: String? { Self.programs[name] }
}

struct AgentHost: Equatable, Sendable {
  let id: AgentProcess.ID
  let name: String
  let bundle: String
}

struct AgentSnapshot: Equatable, Sendable {
  struct Session: Equatable, Sendable {
    let id: AgentProcess.ID
    let agent: String
    let host: AgentHost?
    var project: String?
  }
  struct Presence: Equatable, Sendable {
    let agent: String
    let host: AgentHost
    var label: String { "\(agent) running in \(host.name)" }
  }
  var sessions: [Session] = []
  var presence: [Presence] = []

  static func classify(_ tree: [AgentProcess], hosts: [pid_t: AgentHost]) -> Self {
    let nodes = Dictionary(tree.map { ($0.id.pid, $0) }, uniquingKeysWith: { _, newer in newer })
    var result = Self()
    for node in nodes.values.sorted(by: { $0.id.pid < $1.id.pid }) {
      guard let agent = node.agent, hosts[node.id.pid]?.id != node.id else { continue }
      var host: AgentHost?
      var child = node, seen: Set<pid_t> = [node.id.pid]
      var nested = false
      while let parent = nodes[child.parent], parent.id.birth <= child.id.birth,
            seen.insert(parent.id.pid).inserted {
        if let app = hosts[parent.id.pid], app.id == parent.id {
          host = app
          break
        }
        if let tty = node.terminal, parent.terminal == tty, parent.agent != nil {
          nested = true
          break
        }
        child = parent
      }
      if node.terminal != nil {
        if !nested { result.sessions.append(Session(id: node.id, agent: agent, host: host)) }
      } else if let host, !result.presence.contains(where: { $0.agent == agent && $0.host.bundle == host.bundle }) {
        result.presence.append(Presence(agent: agent, host: host))
      }
    }
    return result
  }
}
