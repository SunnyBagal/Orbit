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
    for node in nodes.values.filter({ $0.agent != nil }).sorted(by: { $0.id.pid < $1.id.pid }) {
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

extension AgentProcess.ID {
  var isCurrent: Bool {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size &&
      info.pbi_uid == getuid() && info.pbi_status != SZOMB &&
      info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec == birth
  }
}

extension AgentSnapshot {
  /// A sizing call, then one current-user snapshot. On races or failure keep
  /// the previous display until the next sweep. Never infer exits from a partial read.
  static func read(apps: [pid_t: (name: String, bundle: String)], projects: Bool) -> Self? {
    let uid = getuid()
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
    let stride = MemoryLayout<kinfo_proc>.stride
    var bytes = 0
    guard sysctl(&mib, 4, nil, &bytes, nil, 0) == 0, bytes > 0 else { return nil }
    let capacity = bytes / stride + 32
    let buffer = UnsafeMutablePointer<kinfo_proc>.allocate(capacity: capacity)
    defer { buffer.deallocate() }
    bytes = capacity * stride
    guard sysctl(&mib, 4, buffer, &bytes, nil, 0) == 0, bytes > 0,
          bytes <= capacity * stride, bytes % stride == 0 else { return nil }
    var tree: [AgentProcess] = []
    var hosts: [pid_t: AgentHost] = [:]
    tree.reserveCapacity(bytes / stride)
    for i in 0..<(bytes / stride) {
      let p = buffer[i].kp_proc, e = buffer[i].kp_eproc, start = p.p_un.__p_starttime
      guard e.e_ucred.cr_uid == uid, p.p_pid > 1, p.p_stat != SZOMB,
            start.tv_sec > 0, start.tv_usec >= 0 else { continue }
      let birth = UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
      let id = AgentProcess.ID(pid: p.p_pid, birth: birth)
      if let app = apps[id.pid] { hosts[id.pid] = AgentHost(id: id, name: app.name, bundle: app.bundle) }
      let name = withUnsafeBytes(of: p.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      tree.append(AgentProcess(id: id, parent: e.e_ppid, terminal: e.e_tdev == -1 ? nil : e.e_tdev, name: name))
    }
    var snapshot = classify(tree, hosts: hosts)
    if projects {
      for i in snapshot.sessions.indices {
        let id = snapshot.sessions[i].id
        snapshot.sessions[i].project = folder(id)
      }
    }
    return snapshot
  }

  private static func folder(_ id: AgentProcess.ID) -> String? {
    var paths = proc_vnodepathinfo()
    let size = Int32(MemoryLayout.size(ofValue: paths))
    guard proc_pidinfo(id.pid, PROC_PIDVNODEPATHINFO, 0, &paths, size) == size, id.isCurrent else { return nil }
    return withUnsafeBytes(of: paths.pvi_cdir.vip_path) { bytes in
      guard let end = bytes.firstIndex(of: 0) else { return nil }
      return basename(bytes[..<end])
    }
  }

  static func basename(_ path: UnsafeRawBufferPointer.SubSequence) -> String? {
    guard path.first == 47, let slash = path.lastIndex(of: 47),
          let name = String(bytes: path[(slash + 1)...], encoding: .utf8),
          name != ".", name != "..", AgentDetails(project: name).valid else { return nil }
    return name
  }
}
