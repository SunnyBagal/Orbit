import Foundation

/// Joins what the scan and the adapters say into one row per session. It has no timer, reads no
/// files and never saves. Rows join only by key or by process ID with start time, never by folder,
/// title or time: when unsure, two rows.
struct AgentStore: Sendable {
  enum Change: Sendable {
    case none
    case detail // only working, your turn or a value
    case rows // a row, an end or waiting
  }

  /// Live rows in the order they came, then the newest ended ones.
  private(set) var sessions: [AgentSession] = []
  /// Rows a scan has seen. Only these end when a scan lacks them.
  private var scanned: Set<UUID> = []
  /// Rows that no scan could place yet, because a parent couldn't be looked up.
  private var unplaced: Set<UUID> = []
  /// The newest report that named each row's key.
  private var named: [UUID: Date] = [:]
  private static let endedLimit = 100

  mutating func apply(_ snapshot: AgentSnapshot, projects: Bool, at now: Date) -> Change {
    let before = sessions
    for row in before where row.ended == nil && scanned.contains(row.id) {
      guard let process = row.process,
            !snapshot.sessions.contains(where: { $0.id == process && $0.agent == row.provider }) else { continue }
      let exit = snapshot.ended[process]
      // Never placed, not seen to exit and known to nobody else: most likely a nested agent, now found under its parent.
      if exit == nil, unplaced.contains(row.id) {
        // A source that names it says when it ends, so only its own row leaves the scan.
        if row.reporter == nil { remove([row.id]) } else { scanned.remove(row.id); unplaced.remove(row.id) }
        continue
      }
      end(row.id, Fact(value: exit ?? now, source: .scan, at: exit ?? now, estimated: exit == nil))
    }
    for found in snapshot.sessions {
      var rows = sessions.indices.filter { holds($0, found.id, found.agent) }
      if rows.isEmpty {
        // An exit that Orbit saw is final, even for a scan that began before it. So is Herdr's end: its process is gone.
        guard !sessions.contains(where: {
          $0.process == found.id && $0.provider == found.agent && ($0.ended?.source == .herdr || $0.ended?.source == .scan && $0.ended?.estimated == false)
        }) else { continue }
        rows = [start(AgentSession(id: UUID(), provider: found.agent, process: found.id,
                                   state: Fact(value: .running, source: .scan, at: now),
                                   started: Self.birth(found.id, .scan)))]
      }
      for i in rows {
        if !found.unplaced {
          unplaced.remove(sessions[i].id)
        } else if !scanned.contains(sessions[i].id) {
          unplaced.insert(sessions[i].id)
        }
        scanned.insert(sessions[i].id)
        sessions[i].host = found.host
        sessions[i].state = Self.better(sessions[i].state, Fact(value: .running, source: .scan, at: now))
        sessions[i].started = Self.better(sessions[i].started, Self.birth(found.id, .scan))
        if projects, let project = found.project {
          sessions[i].project = Self.either(sessions[i].project, Fact(value: project, source: .scan, at: now, estimated: true))
        }
      }
    }
    if !projects {
      for i in sessions.indices where sessions[i].project?.source == .scan { sessions[i].project = nil }
    }
    return change(from: before)
  }

  mutating func apply(_ reports: [AgentReport], at now: Date) -> Change {
    let before = sessions
    for report in reports { if report.withdrawn { withdraw(report, now) } else { join(report) } }
    return change(from: before)
  }

  /// The person removed these rows.
  mutating func remove(_ ids: Set<UUID>) {
    guard !ids.isEmpty else { return }
    sessions.removeAll { ids.contains($0.id) }
    ids.forEach { forget($0) }
  }

  /// Folder names were switched off, whoever gave them.
  mutating func forgetProjects() {
    for i in sessions.indices { sessions[i].project = nil }
  }

  /// Only what a scan sees for itself stays, as plain Running.
  private mutating func withdraw(_ report: AgentReport, _ now: Date) {
    guard let key = report.key, let i = sessions.firstIndex(where: { $0.ended == nil && $0.key == key }) else { return }
    if scanned.contains(sessions[i].id) {
      sessions[i].state = Fact(value: .running, source: .scan, at: now)
    } else {
      remove([sessions[i].id])
    }
  }

  // MARK: Joining

  private mutating func join(_ report: AgentReport) {
    // A server's process says nothing about one session, so it's never used or kept.
    let process = report.sharedProcess ? nil : report.process
    guard let (time, source) = report.stamp, report.key != nil || process != nil,
          !isLate(report, process, time) else { return }
    if let process, let old = sessions.first(where: {
      $0.ended == nil && $0.process?.pid == process.pid && $0.process!.birth < process.birth
    }) {
      end(old.id, Fact(value: time, source: source, at: time, estimated: true)) // The number was reused.
    }
    let holders = process.map { id in sessions.indices.filter { holds($0, id, report.provider) } } ?? []
    let row: Int
    var place: AgentSaid?
    if let key = report.key, let known = sessions.firstIndex(where: {
      $0.ended == nil && $0.key == key && ($0.process == nil || process == nil || $0.process == process)
    }) {
      // One report can link two rows: one known only by key, one only by process.
      if sessions[known].process == nil, holders.count == 1, sessions[holders[0]].key == nil {
        row = fold(known, into: holders[0])
      } else {
        row = known
      }
    } else if holders.count == 1, report.key == nil || sessions[holders[0]].key == nil {
      row = holders[0]
    } else {
      if holders.count == 1 {
        let old = sessions[holders[0]].id
        guard time > named[old] ?? .distantPast else { return } // About a session before this one.
        // The next session in the same pane has its name, and none of its words.
        place = sessions[holders[0]].said.map { AgentSaid(place: $0.place, name: $0.name) }
        end(old, Fact(value: time, source: source, at: time, estimated: true))
      } else if holders.count > 1, report.key == nil {
        return // Either row could be meant.
      }
      row = start(AgentSession(id: UUID(), provider: report.provider, process: process,
        state: report.state ?? Fact(value: .running, source: source, at: time, estimated: true),
        started: process.map { Self.birth($0, source) } ?? report.started ??
          Fact(value: time, source: source, at: time, estimated: true)))
    }
    if let place { sessions[row].said = place }
    let id = sessions[row].id
    if let key = report.key {
      sessions[row].key = key
      named[id] = max(named[id] ?? time, time)
    }
    if sessions[row].process == nil { sessions[row].process = process }
    // The reporter can also show the session. Claude Code's hooks and Codex's server can't, so they give way.
    if sessions[row].reporter == nil || [.claude, .codex].contains(sessions[row].reporter) { sessions[row].reporter = source }
    merge(report, into: row)
    if let ended = report.end { end(id, ended) }
  }

  /// A report about a session that's over. It never reopens a row or starts a second one.
  private func isLate(_ report: AgentReport, _ process: AgentProcess.ID?, _ time: Date) -> Bool {
    let running = process.map { id in sessions.contains { $0.ended == nil && $0.process == id } } ?? false
    if let process, !running, sessions.contains(where: {
      guard let other = $0.process, other.pid == process.pid else { return false }
      return other.birth > process.birth || (other == process && $0.ended?.source == .scan)
    }) { return true }
    guard let key = report.key else { return false }
    let runs = sessions.filter { $0.ended != nil && $0.key == key }
    guard let last = runs.first?.ended?.value else { return false }
    // Agents keep the session ID when they resume, so a new process is a new run.
    let known = runs.compactMap(\.process)
    if let process, !known.isEmpty, !known.contains(process) { return false }
    if running || sessions.contains(where: { $0.ended == nil && $0.key == key }) { return time <= last }
    return report.started.map { $0.value <= last } ?? true
  }

  private func holds(_ i: Int, _ process: AgentProcess.ID, _ provider: String) -> Bool {
    sessions[i].ended == nil && sessions[i].process == process && sessions[i].provider == provider
  }

  // MARK: Rows

  /// Newcomers go below the live rows, so no row moves under the pointer.
  private mutating func start(_ session: AgentSession) -> Int {
    let place = sessions.firstIndex { $0.ended != nil } ?? sessions.endIndex
    sessions.insert(session, at: place)
    return place
  }

  private mutating func end(_ id: UUID, _ ended: Fact<Date>) {
    guard let i = sessions.firstIndex(where: { $0.id == id && $0.ended == nil }) else { return }
    var row = sessions.remove(at: i)
    row.state = Fact(value: .ended, source: ended.source, at: ended.at, estimated: ended.estimated)
    row.ended = ended
    row.said = row.said.map { AgentSaid(place: $0.place, name: $0.name, title: $0.title) }
    let place = sessions.firstIndex { $0.ended.map { $0.value <= ended.value } ?? false } ?? sessions.endIndex
    sessions.insert(row, at: place)
    let live = sessions.firstIndex { $0.ended != nil } ?? sessions.endIndex
    if sessions.count - live > Self.endedLimit { forget(sessions.removeLast().id) }
  }

  /// The row with the process stays, as in an upgrade in place. Returns where it is now.
  private mutating func fold(_ i: Int, into target: Int) -> Int {
    let id = sessions[target].id, other = sessions[i]
    merge(AgentReport(provider: other.provider, state: other.state, started: other.started, turnStarted: other.turnStarted,
                      project: other.project, model: other.model, version: other.version, children: other.children, said: other.said), into: target)
    if sessions[target].reporter == nil { sessions[target].reporter = other.reporter }
    sessions.remove(at: i)
    named[id] = named[other.id]
    forget(other.id)
    return i < target ? target - 1 : target
  }

  private mutating func forget(_ id: UUID) {
    scanned.remove(id)
    unplaced.remove(id)
    named[id] = nil
  }

  // MARK: Facts

  private mutating func merge(_ report: AgentReport, into i: Int) {
    if let state = report.state, state.value != .ended { sessions[i].state = Self.better(sessions[i].state, state) }
    if let started = report.started {
      let old = sessions[i].started
      // A session's own start beats its process's, however often the process is looked at.
      sessions[i].started = old.source.isAgent != started.source.isAgent ? (started.source.isAgent ? started : old) : Self.better(old, started)
    }
    if let said = report.said { sessions[i].said = said }
    sessions[i].turnStarted = Self.either(sessions[i].turnStarted, report.turnStarted)
    sessions[i].project = Self.either(sessions[i].project, report.project)
    sessions[i].model = Self.either(sessions[i].model, report.model)
    sessions[i].version = Self.either(sessions[i].version, report.version)
    sessions[i].children = Self.either(sessions[i].children, report.children)
  }

  /// The kernel's start time dates from the start itself, so a source that knows the session's own start wins.
  /// Whoever named the process, this is never the agent's own word.
  private static func birth(_ process: AgentProcess.ID, _ source: AgentSource) -> Fact<Date> {
    let date = Date(timeIntervalSince1970: Double(process.birth) / 1_000_000)
    return Fact(value: date, source: source.isAgent ? .scan : source, at: date)
  }

  /// Between two sources exact beats estimated, then the newer one wins. One source's newer answer always
  /// replaces its older one. On a tie the old one stays.
  private static func better<Value>(_ old: Fact<Value>, _ new: Fact<Value>) -> Fact<Value> {
    if old.estimated != new.estimated, old.estimated || old.source != new.source { return old.estimated ? new : old }
    return new.at > old.at ? new : old
  }

  private static func either<Value>(_ old: Fact<Value>?, _ new: Fact<Value>?) -> Fact<Value>? {
    guard let old, let new else { return old ?? new }
    return better(old, new)
  }

  /// The scan only knows that the agent runs, so any report beats it.
  private static func better(_ old: Fact<AgentSession.State>, _ new: Fact<AgentSession.State>) -> Fact<AgentSession.State> {
    if (old.source == .scan) != (new.source == .scan) { return old.source == .scan ? new : old }
    // One source that lost sight of a session doesn't make another forget it.
    if new.value == .running, old.value != .running, old.source != new.source { return old }
    if old.estimated != new.estimated, old.estimated || old.source != new.source { return old.estimated ? new : old }
    return new.at > old.at ? new : old
  }

  // MARK: Changes

  /// Compares what a row can show. A newer time for the same value isn't a change.
  private func change(from before: [AgentSession]) -> Change {
    guard before.map(\.id) == sessions.map(\.id) else { return .rows }
    var result = Change.none
    for (old, new) in zip(before, sessions) where old != new {
      if (old.ended == nil) != (new.ended == nil) || (old.state.value == .waiting) != (new.state.value == .waiting) { return .rows }
      if !Self.looksSame(old, new) { result = .detail }
    }
    return result
  }

  private static func looksSame(_ a: AgentSession, _ b: AgentSession) -> Bool {
    func same<Value>(_ a: Fact<Value>?, _ b: Fact<Value>?) -> Bool { a?.value == b?.value && a?.estimated == b?.estimated }
    return a.key == b.key && a.process == b.process && a.host == b.host && a.reporter == b.reporter && a.terminal == b.terminal && a.said == b.said &&
      same(a.state, b.state) && same(a.started, b.started) && same(a.turnStarted, b.turnStarted) &&
      same(a.project, b.project) && same(a.model, b.model) && same(a.version, b.version) && same(a.children, b.children)
  }
}

private extension AgentReport {
  /// The time and source of its newest fact.
  var stamp: (at: Date, source: AgentSource)? {
    let all: [(Date, AgentSource)?] = [state.map { ($0.at, $0.source) }, started.map { ($0.at, $0.source) }, turnStarted.map { ($0.at, $0.source) },
               ended.map { ($0.at, $0.source) }, project.map { ($0.at, $0.source) }, model.map { ($0.at, $0.source) },
               version.map { ($0.at, $0.source) }, children.map { ($0.at, $0.source) }]
    return all.compactMap { $0 }.max { $0.0 < $1.0 }.map { (at: $0.0, source: $0.1) }
  }

  /// Its end, given as a time or only as a state.
  var end: Fact<Date>? {
    if let ended { return ended }
    guard let state, state.value == .ended else { return nil }
    return Fact(value: state.at, source: state.source, at: state.at, estimated: state.estimated)
  }
}
