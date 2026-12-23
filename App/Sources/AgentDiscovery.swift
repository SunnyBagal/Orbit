import AppKit
import Darwin
import IOKit.ps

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
    "antigravity": "Antigravity", "rex": "Rex", "grok": "Grok",
    "aider": "Aider", "amp": "Amp", "goose": "Goose"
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
    /// A parent couldn't be looked up, so this may be nested in another agent.
    var unplaced = false
  }
  struct Presence: Equatable, Sendable {
    let agent: String
    let host: AgentHost?
    var label: String { "\(agent) running in \(host?.name ?? "the background")" }
  }
  var sessions: [Session] = []
  var presence: [Presence] = []
  /// When a session known to an earlier sweep ended, if Orbit saw it happen.
  var ended: [AgentProcess.ID: Date] = [:]

  /// `lookup` finds a parent the tree lacks. Terminal's login runs as root, so it is in no
  /// list of this user's processes. Each is asked for once, and an agent crosses at most four.
  static func classify(_ tree: [AgentProcess], hosts: [pid_t: AgentHost],
                       lookup: (pid_t) -> AgentProcess? = AgentSnapshot.process) -> Self {
    let nodes = Dictionary(tree.map { ($0.id.pid, $0) }, uniquingKeysWith: { _, newer in newer })
    var result = Self()
    var others: [pid_t: AgentProcess?] = [:]
    candidate: for node in nodes.values.filter({ $0.agent != nil }).sorted(by: { $0.id.pid < $1.id.pid }) {
      guard let agent = node.agent, hosts[node.id.pid]?.id != node.id else { continue }
      var host: AgentHost?
      var child = node, seen: Set<pid_t> = [node.id.pid], crossed = 0, unplaced = false
      func above(_ pid: pid_t) -> AgentProcess? {
        if let known = nodes[pid] { return known }
        guard pid > 1, crossed < 4 else { return nil }
        crossed += 1
        let found: AgentProcess? = others[pid] ?? lookup(pid)
        others[pid] = .some(found)
        unplaced = found == nil
        return found
      }
      while let parent = above(child.parent), parent.id.birth <= child.id.birth,
            seen.insert(parent.id.pid).inserted {
        if let app = hosts[parent.id.pid], app.id == parent.id {
          host = app
          break
        }
        if let tty = node.terminal, parent.agent != nil {
          if parent.terminal == tty { continue candidate }
          // A headless agent can give spare and detached workers their own PTYs.
          if parent.terminal == nil {
            let background = Presence(agent: agent, host: nil)
            if !result.presence.contains(background) { result.presence.append(background) }
            continue candidate
          }
        }
        child = parent
      }
      if node.terminal != nil {
        result.sessions.append(Session(id: node.id, agent: agent, host: host, unplaced: unplaced))
      } else if let host, !result.presence.contains(where: { $0.agent == agent && $0.host?.bundle == host.bundle }) {
        result.presence.append(Presence(agent: agent, host: host))
      }
    }
    return result
  }
}

extension AgentProcess {
  init?(_ info: kinfo_proc, name: String) {
    let start = info.kp_proc.p_un.__p_starttime, tty = info.kp_eproc.e_tdev
    guard info.kp_proc.p_stat != SZOMB, start.tv_sec > 0, start.tv_usec >= 0 else { return nil }
    id = ID(pid: info.kp_proc.p_pid, birth: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec))
    parent = info.kp_eproc.e_ppid
    terminal = tty == -1 ? nil : tty
    self.name = name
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
  /// A sizing call, then one current-user snapshot. `classify` looks
  /// up what is missing between an agent and its app. On races or failure keep
  /// the previous display until the next sweep. Never infer exits from a partial read.
  static func read(apps: [pid_t: (name: String, bundle: String)], projects: Bool) -> Self? {
    guard !Task.isCancelled else { return nil }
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
      let p = buffer[i].kp_proc
      guard buffer[i].kp_eproc.e_ucred.cr_uid == uid, p.p_pid > 1 else { continue }
      let name = withUnsafeBytes(of: p.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      guard let process = AgentProcess(buffer[i], name: name) else { continue }
      let id = process.id
      if let app = apps[id.pid] { hosts[id.pid] = AgentHost(id: id, name: app.name, bundle: app.bundle) }
      tree.append(process)
    }
    var snapshot = classify(tree, hosts: hosts)
    if projects {
      for i in snapshot.sessions.indices {
        guard !Task.isCancelled else { return nil }
        let id = snapshot.sessions[i].id
        snapshot.sessions[i].project = folder(id)
      }
    }
    CodexClients.shared.look(at: snapshot.sessions, folders: projects)
    return snapshot
  }

  /// One process of any user, only to find what is above it. It gets no name, so another
  /// user's process never counts as an agent.
  static func process(_ pid: pid_t) -> AgentProcess? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc()
    var bytes = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &info, &bytes, nil, 0) == 0, bytes == MemoryLayout<kinfo_proc>.stride,
          info.kp_proc.p_pid == pid else { return nil }
    return AgentProcess(info, name: "")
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

/// One worker at a time. Launch and activation often arrive together. Collapse
/// bursts into one refresh and retain at most one request during a read.
/// Regular sweeps have no timer: they run on the clipboard poll's own wakes.
@MainActor
final class AgentDiscovery {
  typealias Read = @Sendable () -> AgentSnapshot?
  private let prepare: @MainActor (_ projects: Bool) -> Read
  private let uptime: () -> TimeInterval
  private var burst: Task<Void, Never>?
  private var worker: Task<(AgentSnapshot?, Bool), Never>?
  private var exits: [AgentProcess.ID: DispatchSourceProcess] = [:]
  /// Exits since the last sweep. Behind a locked screen the next one can be hours away.
  private var ended: [AgentProcess.ID: Date] = [:]
  private var pending = false
  private var projects = false
  private var onBattery = false
  /// When the last sweep started. Nil when the next poll should sweep.
  private var swept: TimeInterval?
  private var pageOpen: (() -> Bool)?
  private var paused: (() -> Bool)?
  private var receive: ((AgentSnapshot) -> Void)?

  /// Only probes pass these, to stay off the real process list and clock.
  init(prepare: @escaping @MainActor (_ projects: Bool) -> Read = AgentDiscovery.processes,
       uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.prepare = prepare
    self.uptime = uptime
  }

  /// Seconds between regular sweeps. `idle` is a minute without input.
  static func interval(visible: Bool, onBattery: Bool, idle: Bool) -> Int {
    idle ? 30 : visible ? 5 : onBattery ? 30 : 10
  }

  func start(projects: Bool, pageOpen: @escaping () -> Bool, paused: @escaping () -> Bool,
             receive: @escaping (AgentSnapshot) -> Void) {
    stop()
    self.projects = projects
    self.pageOpen = pageOpen
    self.paused = paused
    self.receive = receive
    for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
                 NSWorkspace.didWakeNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh), name: name, object: nil)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged),
      name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    refresh()
  }

  func stop() {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    NotificationCenter.default.removeObserver(self)
    receive = nil
    pageOpen = nil
    paused = nil
    swept = nil
    burst?.cancel()
    burst = nil
    worker?.cancel()
    worker = nil
    pending = false
    for source in exits.values { source.cancel() }
    exits.removeAll()
    ended.removeAll()
  }

  @objc private func visibilityChanged() {
    if pageOpen?() == true { refresh() }
  }

  @objc func refresh() {
    guard receive != nil else { return }
    if worker != nil { pending = true; return }
    burst?.cancel()
    burst = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(150))
      guard let self, !Task.isCancelled else { return }
      burst = nil
      sweep()
    }
  }

  /// Call at each clipboard poll. Sweeps when the last one is old enough.
  func poll(idle: Bool) {
    guard receive != nil, worker == nil, burst == nil else { return }
    let interval = Self.interval(visible: pageOpen?() == true, onBattery: onBattery, idle: idle)
    if let swept, uptime() - swept < Double(interval) { return }
    sweep()
  }

  static func processes(projects: Bool) -> Read {
    var apps: [pid_t: (name: String, bundle: String)] = [:]
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
      if let found = app.identity { apps[app.processIdentifier] = found }
    }
    return { [apps] in AgentSnapshot.read(apps: apps, projects: projects) }
  }

  private func sweep() {
    guard receive != nil else { return }
    // Behind a locked or sleeping screen, wait for the first poll after it.
    guard paused?() != true else { swept = nil; return }
    swept = uptime()
    let processes = prepare(projects)
    let read = Task.detached(priority: .utility) {
      (processes(), IOPSGetTimeRemainingEstimate() != kIOPSTimeRemainingUnlimited)
    }
    worker = read
    Task { [weak self] in
      let (snapshot, battery) = await read.value
      guard let self, !read.isCancelled else { return }
      worker = nil
      onBattery = battery
      if var snapshot {
        let ids = Set(snapshot.sessions.map(\.id))
        snapshot.ended = ended
        ended = ended.filter { ids.contains($0.key) } // Still in this read, so gone in the next.
        observeExits(ids)
        receive?(snapshot)
      }
      if pending { pending = false; refresh() }
    }
  }

  private func exited(_ id: AgentProcess.ID) {
    if ended[id] == nil { ended[id] = Date() }
    refresh()
  }

  private func observeExits(_ ids: Set<AgentProcess.ID>) {
    for id in exits.keys where !ids.contains(id) { exits.removeValue(forKey: id)?.cancel() }
    for id in ids where exits[id] == nil {
      let source = DispatchSource.makeProcessSource(identifier: id.pid, eventMask: .exit, queue: .main)
      source.setEventHandler { [weak self] in
        MainActor.assumeIsolated { self?.exited(id) }
      }
      // A process can exit or its PID can be reused between the read and registration.
      source.setRegistrationHandler { [weak self] in
        MainActor.assumeIsolated { if !id.isCurrent { self?.exited(id) } }
      }
      exits[id] = source
      source.resume()
    }
  }
}
