import AppKit
import Darwin

/// Which agents run in Herdr, from the socket of its core (`hc`, protocol generation 1, `events.subscribe`).
/// No timer and no thread: events wait in the socket until Orbit asks, on a wake it already has.
/// Of the agent's own words it takes the newest few, cleaned, in memory only. Arguments and the terminal's title are
/// never decoded into a value or kept.
actor HerdrAdapter: AgentAdapter, AgentJumping {
  nonisolated let source = AgentSource.herdr
  private let socket, window: String
  private let projects: @Sendable () -> Bool
  private let processes: HerdrProcesses
  private let front: @MainActor @Sendable (pid_t, Bool) async -> Bool
  private let clock: @Sendable () -> Date

  private var link: HerdrLink?
  private var ready = false // this connection's snapshot has arrived
  private var seq: UInt64 = 0
  private var retry = Date.distantPast
  private var lost: Date? // when Herdr last went away; words from before it can't be older than that
  private var showing = false // folder names are on
  private var panes: [String: Pane] = [:]
  private var order = 0
  private var out: [AgentReport] = []
  private var closed = false

  private struct Agent {
    let process: AgentProcess.ID
    let provider: String
    var said: Said?
  }
  /// What Orbit was last told, so nothing is said twice.
  private struct Said: Equatable {
    var state: AgentSession.State?
    var at: Date?
    var project: String?
    var words = AgentSaid()
  }
  private struct Pane {
    var root, front: pid_t?
    var project: String?
    var name: String?
    var status: HerdrStatus?
    var jobs: [(id: String, title: String?)] = [] // those that work, the newest last
    var since: Date?
    var finished: Date?
    var agent: Agent?
    var changed: Int?
  }

  /// `projects` is Orbit's own switch for folder names. Only probes pass the rest.
  init(projects: @escaping @Sendable () -> Bool,
       socket: String = NSHomeDirectory() + "/.local/state/herdr-core/default/default.sock",
       window: String = NSHomeDirectory() + "/.config/herdr-app/herdr-app.sock",
       processes: HerdrProcesses = .kernel,
       front: @escaping @MainActor @Sendable (_ window: pid_t, _ again: Bool) async -> Bool = { await ($1 ? AppFront.again : AppFront()).bring($0) },
       clock: @escaping @Sendable () -> Date = { Date() }) {
    self.projects = projects
    self.socket = socket
    self.window = window
    self.processes = processes
    self.front = front
    self.clock = clock
  }

  /// For probes that only count how often the window is raised.
  init(projects: @escaping @Sendable () -> Bool, socket: String, window: String, processes: HerdrProcesses = .kernel,
       raise: @escaping @MainActor @Sendable () -> Void, clock: @escaping @Sendable () -> Date = { Date() }) {
    self.init(projects: projects, socket: socket, window: window, processes: processes, front: { _, _ in raise(); return true }, clock: clock)
  }

  func snapshot() -> [AgentReport]? {
    guard !closed else { return nil }
    refresh()
    guard ready else { return nil }
    return panes.keys.sorted().compactMap { panes[$0]?.finished == nil ? report($0, always: true) : nil }
  }

  func changes() -> [AgentReport] {
    guard !closed else { return [] }
    refresh()
    // While Herdr says nothing, Orbit looks itself whether its agents still run.
    let due = panes.filter { _, pane in pane.changed != nil || (!ready && pane.agent.map { !alive($0) } ?? false) }
    for (address, _) in due.sorted(by: { $0.value.changed ?? 0 < $1.value.changed ?? 0 }) {
      if let report = report(address, always: false) { out.append(report) }
    }
    defer { out = [] }
    return out
  }

  /// Hangs up, with whatever still waits in the socket. Nothing is asked or reported after it.
  func close() async {
    closed = true
    drop()
    panes = [:]
    out = []
  }

  /// Shows the session's own pane. False when Herdr has no window open, no longer has that
  /// session, or didn't come to the front.
  func open(_ session: AgentSession) async -> Bool { await show(session) == .front }

  func show(_ session: AgentSession) async -> AgentShown {
    guard !closed else { return .missing }
    refresh()
    guard ready, let process = session.process, processes.find(process.pid)?.id == process,
          let address = panes.first(where: { $0.value.agent?.process == process && $0.value.finished == nil })?.key
    else { return .missing }
    let window = window
    guard let pid = await Task.detached(operation: { HerdrLink.focus(address, at: window) }).value else { return .missing }
    return await front(pid, false) ? .front : .behind
  }

  func bringForward() async -> Bool { await raise(again: false) }
  func nudge() async -> Bool { await raise(again: true) }

  private func raise(again: Bool) async -> Bool {
    let window = window
    guard let pid = await Task.detached(operation: { HerdrLink.listener(window) }).value else { return false }
    return await front(pid, again)
  }

  func hasWindow() async -> Bool {
    let window = window
    return await Task.detached { HerdrLink.listener(window) }.value != nil
  }

  // MARK: The stream

  /// Reads what has arrived. Connects when there's no connection, at most once per call.
  private func refresh() {
    let now = clock()
    if projects() != showing { // folder names come with a fresh snapshot
      showing.toggle()
      link = nil
    }
    if let link, !read(link, now) {
      drop()
      if now < retry { silence(now) }
    }
    guard link == nil, now >= retry else { return }
    ready = false
    guard let fresh = HerdrLink(socket) else { return silence(now) }
    link = fresh
    let deadline = DispatchTime.now().uptimeNanoseconds + 500_000_000
    while !ready { // about 2 ms here; a slower reply is picked up by the next call
      let left = Int64(deadline) - Int64(DispatchTime.now().uptimeNanoseconds)
      guard left > 0, fresh.wait(Int32(left / 1_000_000) + 1) else { break }
      guard read(fresh, now) else { drop(); return silence(now) }
    }
    if !ready { silence(now) } // it took the connection and said nothing, so its old words count for nothing
  }

  private func drop() {
    link = nil
    ready = false
  }

  /// False when the connection is over or made no sense.
  private func read(_ link: HerdrLink, _ now: Date) -> Bool {
    let open = link.read { line in
      guard let message = try? JSONDecoder().decode(HerdrMessage.self, from: line) else { return false }
      return take(message, now)
    }
    if open == nil { retry = now + 60 } // not a protocol Orbit knows: don't ask again on every wake
    return open == true
  }

  private func take(_ message: HerdrMessage, _ now: Date) -> Bool {
    switch message {
    case .failed: return false
    case .other: return true
    case .snapshot(let number, let terminals):
      seq = number
      ready = true
      var gone = Set(panes.keys)
      for terminal in terminals where put(terminal, now) { gone.remove(terminal.address) }
      for address in gone { change(address) { finish(&$0, nil, now) } }
    case .event(let number, let address, let event):
      guard ready, number > seq else { return true }
      seq = number
      switch event {
      case .terminal(let terminal): _ = put(terminal, now)
      case .status(let status, let records, let since):
        change(address) {
          $0.status = status
          Self.take(records, on: &$0)
          if let since { $0.since = since }
        }
      case .front(let front): change(address) { set(front, on: &$0) }
      case .lost: change(address) { ($0.root, $0.front) = (nil, nil) }
      case .finished(let at): change(address) { finish(&$0, at, now) }
      }
    }
    return true
  }

  private func put(_ terminal: HerdrTerminal, _ now: Date) -> Bool {
    let address = terminal.address
    guard HerdrTerminal.local(address), panes[address] != nil || (terminal.live && panes.count < 1000) else { return false }
    if panes[address] == nil { panes[address] = Pane() }
    change(address) {
      $0.root = terminal.pid
      ($0.name, $0.status, $0.since) = (terminal.name, terminal.status, terminal.since)
      Self.take(terminal.records, on: &$0)
      set(terminal.front, on: &$0)
      if terminal.live { $0.finished = nil } else { finish(&$0, terminal.finished, now) }
    }
    return true
  }

  /// Herdr keeps no order, so the job Orbit saw last is the newest.
  private static func take(_ records: [String: HerdrStatus], on pane: inout Pane) {
    let working = records.filter { $0.value.state == "working" }
    let known = pane.jobs.map(\.id).filter { working[$0] != nil }
    pane.jobs = (known + working.keys.filter { !known.contains($0) }.sorted()).map { ($0, working[$0]!.title ?? working[$0]!.msg) }
  }

  private func finish(_ pane: inout Pane, _ at: Date?, _ now: Date) {
    if at == nil, pane.finished == nil { pane.root = nil } // the end's time is a guess, so never exact
    pane.finished = at ?? pane.finished ?? now
  }

  private func set(_ front: HerdrFront?, on pane: inout Pane) {
    pane.front = front?.pid
    guard let cwd = front?.cwd else { return }
    pane.project = showing ? Array(cwd.utf8).withUnsafeBytes { AgentSnapshot.basename($0[...]) } : nil
  }

  private func change(_ address: String, _ edit: (inout Pane) -> Void) {
    guard var pane = panes[address] else { return }
    edit(&pane)
    order += 1
    pane.changed = order
    panes[address] = pane
  }

  // MARK: Agents

  /// Herdr went away, so its last words may be old. What Orbit still knows is that the process runs.
  private func silence(_ now: Date) {
    for (address, pane) in panes {
      guard var agent = pane.agent, let state = agent.said?.state, state != .running else { continue }
      lost = now
      agent.said = Said(state: .running, at: now, project: agent.said?.project, words: Self.place(agent))
      panes[address]?.agent = agent
      if alive(agent) { out.append(running(agent, now)) }
    }
  }

  private func alive(_ agent: Agent) -> Bool { processes.find(agent.process.pid)?.id == agent.process }

  /// Where it is, without what it said there.
  private static func place(_ agent: Agent) -> AgentSaid { AgentSaid(place: agent.said?.words.place, name: agent.said?.words.name) }

  private func running(_ agent: Agent, _ now: Date) -> AgentReport {
    AgentReport(provider: agent.provider, process: agent.process, state: Fact(value: .running, source: source, at: now), said: Self.place(agent))
  }

  /// Settles which agent a pane holds and what there is to say about it. Ends go to `out`.
  private func report(_ address: String, always: Bool) -> AgentReport? {
    guard var pane = panes[address] else { return nil }
    let now = clock()
    pane.changed = nil
    var over = false
    defer { panes[address] = over ? nil : pane }

    if let old = pane.agent, !alive(old) {
      // Exact only when the agent was the pane's own program.
      let exact = pane.finished != nil && pane.root == old.process.pid
      let at = min(pane.finished ?? now, now)
      out.append(AgentReport(provider: old.provider, process: old.process,
                             state: Fact(value: .ended, source: source, at: at, estimated: !exact),
                             ended: Fact(value: at, source: source, at: at, estimated: !exact)))
      pane.agent = nil
    }
    if pane.finished != nil {
      over = pane.agent == nil
      order += 1
      pane.changed = order // its process may still be going; look again next time
      return nil
    }
    let front = find(pane)
    if let front, front.id != pane.agent?.process, let provider = front.agent,
       !panes.contains(where: { $0.key != address && $0.value.agent?.process == front.id }) {
      if let old = pane.agent, old.said?.state != nil { out.append(running(old, now)) }
      pane.agent = Agent(process: front.id, provider: provider)
    }
    guard var agent = pane.agent else { return nil }

    let inFront = front?.id == agent.process
    if !inFront { // stopped, or just ending: no event may follow, so look again next time
      order += 1
      pane.changed = order
    }
    var said = Said(project: inFront ? pane.project : showing ? agent.said?.project : nil)
    let birth = Date(timeIntervalSince1970: Double(agent.process.birth) / 1_000_000)
    if ready, inFront, let state = HerdrMessage.state(pane.status?.state, app: pane.status?.app, provider: agent.provider),
       pane.since.map({ $0 >= birth }) ?? true { // a word from before the process belongs to an earlier one
      said.state = state
      said.words = AgentSaid(title: pane.status?.title, words: pane.status?.msg, ask: state == .waiting ? pane.status?.ask : nil,
                             failed: pane.status?.state == "error", progress: state == .working ? pane.status?.progress : nil,
                             jobs: pane.jobs.count, job: pane.jobs.last?.title, since: pane.since)
      said.at = min(max(pane.since ?? agent.said?.at ?? now, lost ?? .distantPast), now)
    } else if let state = agent.said?.state {
      said.state = .running
      said.at = state == .running ? agent.said?.at : now
    }
    (said.words.place, said.words.name) = (address, pane.name)
    // A word that comes back, after Herdr was away or the agent was stopped, is newer than what was said meanwhile.
    if let last = agent.said, let before = last.at, let at = said.at, said.state != last.state, at <= before {
      said.at = before + 0.001
    }
    guard always || said != agent.said else { return nil }
    agent.said = said
    pane.agent = agent
    return AgentReport(provider: agent.provider, process: agent.process,
      state: said.state.map { Fact(value: $0, source: source, at: said.at ?? now, estimated: pane.since == nil) },
      started: Fact(value: birth, source: source, at: now),
      project: said.project.map { Fact(value: $0, source: source, at: now, estimated: true) }, said: said.words)
  }

  /// The agent in front of a pane: on the pane's own terminal device, so a reused process ID never passes.
  private func find(_ pane: Pane) -> AgentProcess? {
    guard let root = pane.root, let front = pane.front, let device = processes.find(root)?.terminal,
          let leader = processes.find(front), leader.terminal == device else { return nil }
    if leader.agent != nil { return leader }
    // A launcher script in front (npm's Codex): its own job may hold exactly one agent.
    let job = processes.group(front).compactMap(processes.find).filter { $0.agent != nil && $0.terminal == device }
    return job.count == 1 ? job[0] : nil
  }
}

/// What the kernel says about a process: no arguments, no environment.
struct HerdrProcesses: Sendable {
  var find: @Sendable (pid_t) -> AgentProcess?
  var group: @Sendable (pid_t) -> [pid_t]

  static let kernel = Self(find: { pid in
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
          info.pbi_uid == getuid(), info.pbi_status != SZOMB else { return nil }
    let name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    return AgentProcess(id: .init(pid: pid, birth: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec),
                        parent: pid_t(bitPattern: info.pbi_ppid),
                        terminal: info.e_tdev == .max ? nil : dev_t(bitPattern: info.e_tdev), name: name)
  }, group: { leader in
    var pids = [pid_t](repeating: 0, count: 64)
    let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(bitPattern: leader), &pids,
                              Int32(pids.count * MemoryLayout<pid_t>.stride))
    return pids.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.stride).filter { $0 > 1 }
  })
}

// MARK: Messages

/// Only the fields Orbit uses. Everything else in a message is skipped.
/// Its texts are cleaned as they are read.
struct HerdrStatus: Decodable {
  let state: String
  let app, title, msg: String?
  let ask: AgentSaid.Ask?
  let progress: Int?

  private enum Key: CodingKey { case state, app, kind, progress, title, msg }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    state = try c.decode(String.self, forKey: .state)
    func text(_ key: Key) -> String? { AgentSaid.clean(try? c.decodeIfPresent(String.self, forKey: key)) }
    app = try c.decodeIfPresent(String.self, forKey: .app)
    (title, msg) = (text(.title), text(.msg))
    ask = (try? c.decodeIfPresent(String.self, forKey: .kind)).flatMap(AgentSaid.Ask.init)
    progress = (try? c.decodeIfPresent(Int.self, forKey: .progress)).flatMap { (0...100).contains($0) ? $0 : nil }
  }

  /// Jobs by their ID. One that makes no sense is left out.
  struct Records: Decodable {
    let all: [String: HerdrStatus]
    private struct Loose: Decodable {
      let status: HerdrStatus?
      init(from decoder: any Decoder) throws { status = try? HerdrStatus(from: decoder) }
    }
    init(from decoder: any Decoder) throws {
      all = try decoder.singleValueContainer().decode([String: Loose].self).compactMapValues(\.status)
    }
  }
}
struct HerdrFront: Decodable { let pid: pid_t; let cwd: String? }

struct HerdrTerminal: Decodable {
  let address: String
  let live: Bool
  let pid: pid_t?
  let front: HerdrFront?
  let name: String?
  let status: HerdrStatus?
  let records: [String: HerdrStatus]
  let since, finished: Date?

  private enum Key: String, CodingKey { case address, state, pid, foreground, name, status, records, status_ms, finished_ms }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    address = try c.decode(String.self, forKey: .address)
    live = try c.decode(String.self, forKey: .state) == "live"
    pid = try c.decodeIfPresent(pid_t.self, forKey: .pid)
    front = try c.decodeIfPresent(HerdrFront.self, forKey: .foreground)
    name = AgentSaid.clean(try? c.decodeIfPresent(String.self, forKey: .name))
    status = try c.decodeIfPresent(HerdrStatus.self, forKey: .status)
    records = (try? c.decodeIfPresent(HerdrStatus.Records.self, forKey: .records))?.all ?? [:]
    since = try c.decodeIfPresent(UInt64.self, forKey: .status_ms).map(HerdrMessage.date)
    finished = try c.decodeIfPresent(UInt64.self, forKey: .finished_ms).map(HerdrMessage.date)
  }

  /// `t7`. A terminal on another machine is `name/t7`, and its process IDs mean nothing here.
  static func local(_ address: String) -> Bool {
    address.utf8.count <= 16 && address.wholeMatch(of: /t[0-9a-z]+/) != nil
  }
}

enum HerdrMessage: Decodable {
  enum Event {
    case terminal(HerdrTerminal), status(HerdrStatus?, [String: HerdrStatus], Date?), front(HerdrFront?), lost, finished(Date?)
  }
  case snapshot(UInt64, [HerdrTerminal]), event(UInt64, String, Event), failed, other

  private enum Key: String, CodingKey {
    case id, method, error, result, params, seq, terminals, type, terminal, data, status, records, status_ms, finished_ms
  }
  /// One terminal that makes no sense is left out; the others stay.
  private struct Loose: Decodable {
    let terminal: HerdrTerminal?
    init(from decoder: any Decoder) throws { terminal = try? HerdrTerminal(from: decoder) }
  }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    if c.contains(.error) { self = .failed; return }
    let method = try c.decodeIfPresent(String.self, forKey: .method)
    let subscribed = try method == nil && c.decode(Int.self, forKey: .id) == HerdrLink.subscribe
    guard subscribed || method == "missed" || method == "event" else { self = .other; return }
    let body = try c.nestedContainer(keyedBy: Key.self, forKey: subscribed ? .result : .params)
    let seq = try body.decode(UInt64.self, forKey: .seq)
    if method != "event" {
      self = .snapshot(seq, try body.decode([Loose].self, forKey: .terminals).compactMap(\.terminal))
      return
    }
    let type = try body.decode(String.self, forKey: .type)
    guard ["created", "restarted", "status", "foreground", "lost", "finished", "removed"].contains(type) else {
      self = .other
      return
    }
    let event: Event
    switch type {
    case "created", "restarted": event = .terminal(try body.decode(HerdrTerminal.self, forKey: .data))
    case "foreground": event = .front(try body.decodeIfPresent(HerdrFront.self, forKey: .data))
    case "lost": event = .lost
    case "removed": event = .finished(nil)
    default:
      let data = try body.nestedContainer(keyedBy: Key.self, forKey: .data)
      event = type == "finished"
        ? .finished(try data.decodeIfPresent(UInt64.self, forKey: .finished_ms).map(Self.date))
        : .status(try data.decodeIfPresent(HerdrStatus.self, forKey: .status),
                  (try? data.decodeIfPresent(HerdrStatus.Records.self, forKey: .records))?.all ?? [:],
                  try data.decodeIfPresent(UInt64.self, forKey: .status_ms).map(Self.date))
    }
    self = .event(seq, try body.decode(String.self, forKey: .terminal), event)
  }

  static func date(_ ms: UInt64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

  /// The agent's own word. Herdr's window groups them the same way (`docs/labels.md`): blocked and error
  /// need a person; idle and done have finished their turn. Any other word, or another program's, says nothing.
  static func state(_ word: String?, app: String?, provider: String) -> AgentSession.State? {
    let name = app == "claude-code" ? "claude" : app?.lowercased()
    guard name == provider.lowercased() else { return nil }
    switch word {
    case "working": return .working
    case "blocked", "error": return .waiting
    case "done", "idle": return .yourTurn
    default: return nil
    }
  }
}

// MARK: Socket

/// One connection. Nothing here waits, except `wait` and `focus` with their own limits.
final class HerdrLink {
  static let subscribe = 2
  static let limit = 4 << 20 // one message; 50 terminals took 73 KB
  private let fd: Int32
  private var buffer: [UInt8] = []
  private var searched = 0

  /// Never starts Herdr: with nobody listening, connecting just fails.
  convenience init?(_ path: String) {
    guard let fd = Self.connect(path) else { return nil }
    self.init(fd)
    let hello = #"{"jsonrpc":"2.0","id":1,"method":"hello","params":{"generation":1}}"#
    let events = #"{"jsonrpc":"2.0","id":\#(Self.subscribe),"method":"events.subscribe","params":{}}"#
    guard Self.write(fd, hello + "\n" + events + "\n") else { return nil }
  }

  private init(_ fd: Int32) { self.fd = fd }
  deinit { Darwin.close(fd) }

  private static func connect(_ path: String) -> Int32? {
    var addr = sockaddr_un()
    let chars = path.utf8CString
    guard chars.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: chars.map { UInt8(bitPattern: $0) }) }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    // About 8 KB of events wait here, set by Herdr's end. When nobody reads for longer, Herdr hangs up
    // after 30 seconds and the next call connects again for a fresh snapshot.
    var on: Int32 = 1
    let size = socklen_t(MemoryLayout<Int32>.size)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
    var user = uid_t.max, group = gid_t.max
    let ok = fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
      && withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      } == 0 && getpeereid(fd, &user, &group) == 0 && user == getuid()
    guard ok else { Darwin.close(fd); return nil }
    return fd
  }

  private static func write(_ fd: Int32, _ text: String) -> Bool {
    let bytes = Array(text.utf8)
    return Darwin.write(fd, bytes, bytes.count) == bytes.count
  }

  func wait(_ milliseconds: Int32) -> Bool {
    var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    return poll(&item, 1, milliseconds) > 0
  }

  /// Hands over each whole line. True: still open. False: closed, and half a line is dropped with it.
  /// Nil: a line too long, or one `line` refused.
  func read(_ line: (Data) -> Bool) -> Bool? {
    var chunk = [UInt8](repeating: 0, count: 16 << 10)
    var total = 0
    while total < 2 * Self.limit { // a flood waits for the next call
      let count = Darwin.read(fd, &chunk, chunk.count)
      if count < 0, errno == EINTR { continue }
      if count < 0, errno == EAGAIN { return true }
      guard count > 0 else { return false }
      total += count
      buffer += chunk[..<count]
      var start = 0
      while let end = buffer[max(start, searched)...].firstIndex(of: 10) {
        guard line(Data(buffer[start..<end])) else { return nil }
        start = end + 1
      }
      if start == buffer.count { buffer = [] } else if start > 0 { buffer.removeFirst(start) }
      searched = buffer.count
      if buffer.count > Self.limit { return nil }
    }
    return true
  }

  /// The process of the Herdr window that listens there. The socket names it whatever way it was started: through a link
  /// macOS gives it no bundle ID to look for.
  static func listener(_ path: String) -> pid_t? {
    guard let fd = connect(path) else { return nil }
    defer { Darwin.close(fd) }
    return listener(fd)
  }

  private static func listener(_ fd: Int32) -> pid_t? {
    var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0 ? pid : nil
  }

  /// `herdr-app do agent.focus --terminal <address>`, without starting a program.
  /// The window's process once the pane shows, else nil.
  static func focus(_ address: String, at path: String) -> pid_t? {
    guard HerdrTerminal.local(address), let fd = connect(path) else { return nil }
    let link = HerdrLink(fd)
    guard let pid = listener(fd), write(fd, #"{"do":"agent.focus","args":{"terminal":"\#(address)"}}"# + "\n") else { return nil }
    let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
    var shown: Bool?
    while shown == nil {
      let left = Int64(deadline) - Int64(DispatchTime.now().uptimeNanoseconds)
      guard left > 0, link.wait(Int32(left / 1_000_000) + 1) else { return nil }
      let open = link.read { line in
        let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        shown = reply.map { $0["error"] == nil } ?? false
        return true
      }
      if open != true { break }
    }
    return shown == true ? pid : nil
  }
}
