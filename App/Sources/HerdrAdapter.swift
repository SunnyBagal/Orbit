import AppKit
import Darwin

/// Which agents run in Herdr, from the socket of its core (`hc`, protocol generation 1, `events.subscribe`).
/// No timer and no thread: events wait in the socket until Orbit asks, on a wake it already has.
/// Of the agent's own words it takes the newest few, cleaned, in memory only. Arguments and the terminal's title are
/// never decoded into a value or kept.
actor HerdrAdapter: AgentAdapter, AgentJumping, AgentWindowed {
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
  private var replying = false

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
    var parent: String? // the terminal whose agent started this one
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

  /// Shows the session's own terminal. False when Herdr has no window open, no longer has that
  /// session, doesn't show it, or didn't come to the front.
  func open(_ session: AgentSession) async -> Bool { await show(session) == .front }

  func show(_ session: AgentSession) async -> AgentShown {
    guard !closed else { return .missing }
    refresh()
    guard ready, let address = self.address(of: session) else { return .missing }
    let window = window, parents = parents(of: address)
    guard let pid = await Task.detached(operation: { HerdrLink.show(address, under: parents, at: window) }).value, !Task.isCancelled else { return .missing }
    return await front(pid, false) ? .front : .behind
  }

  /// The terminals above this one, its own parent first.
  private func parents(of address: String) -> [String] {
    var above: [String] = []
    while above.count < 32, let next = panes[above.last ?? address]?.parent, HerdrTerminal.local(next), !above.contains(next) { above.append(next) }
    return above
  }

  func bringForward() async -> Bool { await raise(again: false) }
  func nudge() async -> Bool { await raise(again: true) }

  private func raise(again: Bool) async -> Bool {
    let window = window
    guard let pid = await Task.detached(operation: { HerdrLink.listener(window) }).value, !Task.isCancelled else { return false }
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
      ($0.root, $0.parent) = (terminal.pid, terminal.parent)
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
  let parent: String?
  let name: String?
  let status: HerdrStatus?
  let records: [String: HerdrStatus]
  let since, finished: Date?

  private enum Key: String, CodingKey { case address, state, pid, foreground, parent, name, status, records, status_ms, finished_ms }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    address = try c.decode(String.self, forKey: .address)
    live = try c.decode(String.self, forKey: .state) == "live"
    pid = try c.decodeIfPresent(pid_t.self, forKey: .pid)
    front = try c.decodeIfPresent(HerdrFront.self, forKey: .foreground)
    parent = try? c.decodeIfPresent(String.self, forKey: .parent)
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

// MARK: Replies

extension HerdrAdapter: AgentReplying {
  private func address(of session: AgentSession) -> String? {
    guard let process = session.process, processes.find(process.pid)?.id == process else { return nil }
    return panes.first { $0.value.agent?.process == process && $0.value.finished == nil }?.key
  }

  /// What `hc send` does, never with `--force`, on a connection of its own that ends with this call. Hanging up also takes back a send
  /// that Herdr still holds, so nothing goes in later.
  ///
  /// As it starts to type, Herdr types nothing if the agent asks something, or is no longer `idle` when it was. It has no
  /// such condition for `done`: an agent that went back to work since the look gets the text as its next message.
  /// Herdr doesn't check again before the Return that follows its paste 0.2 seconds later: a question that opens in between gets that Return.
  func reply(_ text: String, to session: AgentSession) async -> AgentReply {
    if let no = AgentReply.refusal(text, for: session) { return .refused(no) }
    guard let text = AgentReply.text(text) else { return .refused(.text) }
    guard !closed else { return .refused(.silent) }
    guard !replying else { return .refused(.busy) }
    replying = true
    defer { replying = false }
    refresh()
    guard ready else { return .refused(.silent) }
    guard session.ended == nil, let process = session.process, let address = self.address(of: session) else { return .refused(.gone) }

    // What Herdr says at this moment, which also shows that it answers before it gets any text.
    guard let link = HerdrLink(socket, HerdrCall(id: 2, method: "terminal.get", params: .init(terminal: address))),
          let look = await answer(2, on: link, within: 1), !closed else { return .refused(.silent) }
    if let no = refusal(look, session, process, address) { return .refused(no) }

    // Nothing waits between that check and the first bytes. The space closes Claude Code's menus: behind ":bug" one of
    // emoji is open, and the Return would pick from it and send nothing. Claude Code takes the space off again.
    let call = HerdrCall(id: 3, method: "terminal.send", params: .init(terminal: address, text: text + " ", only: look.terminal?.status?.state == "idle" ? "idle" : nil))
    guard await put(call.line, on: link),
          let said = await answer(3, on: link, within: 10, while: { processes.find(process.pid)?.id == process })
    else { return .unknown }
    switch said.error {
    case nil: return .sent
    case "blocked": return .refused(.asks)
    case "status_mismatch": return .refused(.notYourTurn)
    case "finished", "not_found": return .refused(.gone)
    default: return .unknown // Herdr can also fail after it typed
    }
  }

  /// Why this session can't have a reply now. Nil when it can.
  private func refusal(_ look: HerdrAnswer, _ session: AgentSession, _ process: AgentProcess.ID, _ address: String) -> AgentReply.Refusal? {
    if let error = look.error { return error == "not_found" ? .gone : .silent }
    guard let now = look.terminal else { return .silent }
    var pane = Pane()
    (pane.root, pane.front) = (now.pid, now.front?.pid)
    guard now.address == address, now.live, find(pane)?.id == process else { return .gone }
    guard now.status?.state != "blocked", !look.helpers.contains("blocked") else { return .asks }
    guard HerdrMessage.state(now.status?.state, app: now.status?.app, provider: session.provider) == .yourTurn else { return .notYourTurn }
    // The person answers the turn their row showed, not a later one.
    guard session.state.value == .yourTurn, session.state.source == source, let since = now.since,
          since >= Date(timeIntervalSince1970: Double(process.birth) / 1_000_000), since <= session.state.at else { return .moved }
    // A helper that still works can wake a `done` agent, and Herdr has no "only if done" to notice it.
    return now.status?.state == "idle" || !look.helpers.contains("working") ? nil : .unsure
  }

  /// Herdr's answer to one call. Nil when it stays away, hangs up or makes no sense, or when `wanted` ends.
  private func answer(_ id: Int, on link: HerdrLink, within seconds: Double, while wanted: () -> Bool = { true }) async -> HerdrAnswer? {
    let end = ContinuousClock.now + .seconds(seconds)
    while true {
      var found: HerdrAnswer?
      let open = link.read { line in
        guard let answer = try? JSONDecoder().decode(HerdrAnswer.self, from: line) else { return false }
        if found == nil, answer.id == id || answer.error != nil { found = answer }
        return true
      }
      if let found { return found }
      guard open == true, !closed, wanted(), .now < end,
            (try? await Task.sleep(for: .milliseconds(20))) != nil else { return nil }
    }
  }

  /// Writes one line, which can be more than the socket holds. A line cut short is no request, so it does nothing.
  private func put(_ line: [UInt8], on link: HerdrLink) async -> Bool {
    let end = ContinuousClock.now + .seconds(1)
    var rest = line[...]
    while let count = link.write(rest) {
      rest = rest.dropFirst(count)
      if rest.isEmpty { return true }
      guard !closed, .now < end, (try? await Task.sleep(for: .milliseconds(5))) != nil else { return false }
    }
    return false
  }
}

/// One call with an answer. Only what Orbit asks for or needs from it.
struct HerdrCall: Encodable {
  struct Params: Encodable {
    let terminal: String
    var text, only: String?
    private enum CodingKeys: String, CodingKey { case terminal, text, only = "if" }
  }
  let jsonrpc = "2.0"
  let id: Int
  let method: String
  let params: Params
  var line: [UInt8] { Array((try? JSONEncoder().encode(self)) ?? Data()) + [10] }
}

struct HerdrAnswer: Decodable {
  let id: Int?
  let error: String? // its kind, never its message
  let terminal: HerdrTerminal? // what `terminal.get` found
  let helpers: Set<String> // the states of the agent's helpers

  private enum Key: String, CodingKey { case id, error, data, kind, result, records }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    id = try c.decodeIfPresent(Int.self, forKey: .id)
    if c.contains(.error) {
      let data = try? c.nestedContainer(keyedBy: Key.self, forKey: .error).nestedContainer(keyedBy: Key.self, forKey: .data)
      error = (try? data?.decode(String.self, forKey: .kind)) ?? "?"
      terminal = nil
      helpers = []
      return
    }
    error = nil
    terminal = try? c.decode(HerdrTerminal.self, forKey: .result)
    let records = try c.nestedContainer(keyedBy: Key.self, forKey: .result).decodeIfPresent([String: HerdrStatus].self, forKey: .records)
    helpers = Set((records ?? [:]).values.map { $0.state })
  }
}

// MARK: Socket

/// One connection. Nothing here waits, except `wait` and `ask` with their own limits.
final class HerdrLink {
  static let subscribe = 2
  static let limit = 4 << 20 // one message; 50 terminals took 73 KB
  private let fd: Int32
  private var buffer: [UInt8] = []
  private var searched = 0

  /// Never starts Herdr: with nobody listening, connecting just fails.
  convenience init?(_ path: String) {
    self.init(path, first: #"{"jsonrpc":"2.0","id":\#(Self.subscribe),"method":"events.subscribe","params":{}}"# + "\n")
  }

  convenience init?(_ path: String, _ call: HerdrCall) { self.init(path, first: String(decoding: call.line, as: UTF8.self)) }

  private convenience init?(_ path: String, first: String) {
    guard let fd = Self.connect(path) else { return nil }
    self.init(fd)
    guard Self.write(fd, #"{"jsonrpc":"2.0","id":1,"method":"hello","params":{"generation":1}}"# + "\n" + first) else { return nil }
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

  /// How much went out: 0 when there's no room now, nil when the connection is over.
  func write(_ bytes: ArraySlice<UInt8>) -> Int? {
    let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    return count >= 0 ? count : errno == EAGAIN || errno == EINTR ? 0 : nil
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

  /// Shows one terminal in Herdr's window. The window's process once the window itself says it shows, else nil.
  ///
  /// An agent that another one started has no pane, unless someone gave it one. For it `agent.focus` answers ok and shows
  /// nothing (Herdr 0.1.21), so it is peeked at, over the tab of the nearest of its `parents` that has a pane.
  static func show(_ address: String, under parents: [String], at path: String) -> pid_t? {
    let end = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
    func run(_ command: String, _ key: String, _ value: String) -> Bool {
      ask(#"{"do":"\#(command)","args":{"\#(key)":"\#(value)"}}"#, HerdrDone.self, at: path, until: end) != nil
    }
    func look() -> HerdrWindow? { ask(#"{"status":true}"#, HerdrWindow.self, at: path, until: end)?.reply }

    guard HerdrTerminal.local(address), let (world, pid) = ask(#"{"ls":true}"#, HerdrWorld.self, at: path, until: end) else { return nil }
    if let place = world.place(of: address) {
      guard run("agent.focus", "terminal", address), var now = look() else { return nil }
      if now.hasLayout { // a peek left open would cover the pane
        guard run("overlay.close", "id", "terminal-peek"), let clear = look() else { return nil }
        now = clear
      }
      return now.shows(place) ? pid : nil
    }
    // A parent with a pane lists its helpers. One it no longer lists has ended, so nothing moves.
    if let parent = parents.first, let helpers = world.helpers(of: parent), !helpers.contains(address) { return nil }
    let above = parents.first { world.place(of: $0) != nil }
    if let above, !run("agent.focus", "terminal", above) { return nil }
    guard run("terminal.peek", "terminal", address), let now = look(), now.hasLayout,
          above.flatMap(world.place).map(now.shows) ?? true else { return nil }
    return pid
  }

  /// One line to Herdr's window, which takes one per connection, and its answer with the process that gave it.
  /// Nil for an error, silence or an answer that makes no sense.
  private static func ask<Reply: Decodable>(_ line: String, _: Reply.Type, at path: String, until end: UInt64) -> (reply: Reply, pid: pid_t)? {
    guard let fd = connect(path) else { return nil }
    let link = HerdrLink(fd)
    guard let pid = listener(fd), write(fd, line + "\n") else { return nil }
    var answer: Data?
    while answer == nil {
      let left = Int64(end) - Int64(DispatchTime.now().uptimeNanoseconds)
      guard left > 0, link.wait(Int32(left / 1_000_000) + 1) else { return nil }
      let open = link.read { answer = answer ?? $0; return true }
      if open != true { break }
    }
    return answer.flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }.map { ($0, pid) }
  }
}

// MARK: The window

/// What a command answers when it didn't fail.
private struct HerdrDone: Decodable {
  private enum Key: CodingKey { case error }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    if c.contains(.error) { throw DecodingError.dataCorruptedError(forKey: .error, in: c, debugDescription: "refused") }
  }
}

/// `herdr-app ls`: where each terminal with a pane is. No names or folders.
private struct HerdrWorld: Decodable {
  struct Place { let space, tab, pane: String }
  private struct Space: Decodable { let id: String; let tabs: [Tab] }
  private struct Tab: Decodable { let id: String; let terminals: [Terminal] }
  private struct Terminal: Decodable { let terminal, pane: String; let sub_agents: [String] }
  private let spaces: [Space]

  func place(of address: String) -> Place? {
    for space in spaces {
      for tab in space.tabs {
        if let found = tab.terminals.first(where: { $0.terminal == address }) { return Place(space: space.id, tab: tab.id, pane: found.pane) }
      }
    }
    return nil
  }
  func helpers(of address: String) -> [String]? {
    spaces.lazy.flatMap(\.tabs).flatMap(\.terminals).first { $0.terminal == address }?.sub_agents
  }
}

/// `herdr-app status`: what is on screen. Its `agent` is left out: Herdr sets that for one it doesn't show, too.
private struct HerdrWindow: Decodable {
  private let space, tab, focused_pane: String?
  private let overlays: [String?]
  /// A peek, which has no other name here. A window that a mod made of a layout looks the same.
  var hasLayout: Bool { overlays.contains("layout") }
  func shows(_ place: HerdrWorld.Place) -> Bool { space == place.space && tab == place.tab && focused_pane == place.pane }
}
