import Darwin
import Foundation
import os

/// The Codex terminals whose sessions a connected server already lists, so the page shows each session once.
/// The kernel says which server a process is connected to. Nobody says which session it shows, and folders don't prove
/// it: `codex -C` works in another one than its terminal's. So a row may open a terminal only after this proof:
/// Codex drops a session a minute after its last window closes (61 s with 0.179.0). One that rests for two minutes and is
/// still there is open somewhere. If the server had a single session and a single terminal all that time, it's open there.
/// A setting of Codex can make that minute longer, so a session that was there when any terminal closed never counts.
final class CodexClients: Sendable {
  static let shared = CodexClients()
  static let proof: TimeInterval = 120

  struct Listed: Equatable, Sendable { let key: NativeKey, folder: String?; var rests = false }
  struct Terminal: Equatable, Sendable { let server: String, folder: String? }

  private struct State {
    var ahead: TimeInterval = 0 // only probes move the clock
    var now: Date { Date(timeIntervalSinceNow: ahead) }
    var lists: [ObjectIdentifier: [String: [Listed]]] = [:] // the sessions each adapter's servers list, by socket
    var terminals: [AgentProcess.ID: Terminal] = [:]
    var live: Set<AgentProcess.ID> = [] // those of the last scan
    var rested: [NativeKey: Date] = [:] // since when a session rests
    var alone: [String: (id: AgentProcess.ID, since: Date)] = [:] // a server's only terminal
    var left: [String: [Date]] = [:] // when terminals closed whose sessions may still be on the list
    var doubted: Set<NativeKey> = [] // sessions that a closed terminal may have left behind
    var sure: [AgentProcess.ID: NativeKey] = [:]
    var isNew = false
    var servers: [String: [Listed]] { lists.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: { a, _ in a }) } }

    /// The one session and the one terminal of a server, in the same folder. That alone proves nothing yet.
    var pairs: [AgentProcess.ID: NativeKey] {
      var pairs: [AgentProcess.ID: NativeKey] = [:]
      for (server, sessions) in servers where sessions.count == 1 {
        let here = terminals.filter { live.contains($0.key) && $0.value.server == server }
        guard here.count == 1, let (id, terminal) = here.first, let folder = terminal.folder, folder == sessions[0].folder else { continue }
        pairs[id] = sessions[0].key
      }
      return pairs
    }
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  private let server: @Sendable (AgentProcess.ID, Set<String>) -> String? // only probes say another one
  init(server: @escaping @Sendable (AgentProcess.ID, Set<String>) -> String? = { CodexClients.server(of: $0, among: $1) }) { self.server = server }

  /// Only for probes.
  func skip(_ seconds: TimeInterval) { state.withLock { $0.ahead += seconds } }

  /// What one adapter's servers list now. Nothing once it's closed.
  func list(_ servers: [String: [Listed]], for adapter: ObjectIdentifier) {
    state.withLock { state in
      let old = state.servers
      state.lists[adapter] = servers.isEmpty ? nil : servers
      let new = state.servers
      // Each session that goes was most likely that of a closed terminal.
      for (server, times) in state.left { state.left[server] = Array(times.dropFirst(max(0, (old[server]?.count ?? 0) - (new[server]?.count ?? 0)))) }
      let resting = Set(new.values.joined().filter(\.rests).map(\.key)), now = state.now
      state.doubted.formIntersection(new.values.joined().map(\.key))
      state.rested = state.rested.filter { resting.contains($0.key) }
      for key in resting where state.rested[key] == nil { state.rested[key] = now }
    }
  }

  /// At each scan, off the main thread, and only while Orbit is connected to a Codex server.
  /// `folders` is the switch for folder names. Without it no folder is read and nothing is paired.
  func look(at sessions: [AgentSnapshot.Session], folders: Bool) {
    let old = state.withLock { $0.servers.isEmpty ? nil : ($0.terminals, Set($0.servers.keys)) }
    guard let (known, servers) = old else { return }
    var new = known.count > 64 ? [:] : known, live: Set<AgentProcess.ID> = [] // one that has ended keeps its server
    for session in sessions where session.agent == CodexAdapter.name {
      new[session.id] = server(session.id, servers).map { Terminal(server: $0, folder: folders ? Self.folder(of: session.id) : nil) }
      if new[session.id] != nil { live.insert(session.id) }
    }
    let terminals = new, seen = live
    state.withLock { state in
      let before = (state.terminals, state.live, state.sure, state.left), now = state.now
      for id in state.live.subtracting(seen) { if let server = state.terminals[id]?.server {
        state.left[server, default: []].append(now)
        state.doubted.formUnion(state.servers[server, default: []].map(\.key))
      } }
      state.left = state.left.mapValues { $0.filter { now < $0 + Self.proof } }.filter { !$0.value.isEmpty }
      (state.terminals, state.live) = (terminals, seen)
      for server in servers {
        let here = seen.filter { terminals[$0]?.server == server }
        if here.count != 1 { state.alone[server] = nil } else if state.alone[server]?.id != here.first! { state.alone[server] = (here.first!, now) }
      }
      state.sure = state.pairs.filter { id, key in
        if state.sure[id] == key { return true }
        guard !state.doubted.contains(key), let rested = state.rested[key], let alone = terminals[id].flatMap({ state.alone[$0.server] }), alone.id == id else { return false }
        return now >= max(rested, alone.since) + Self.proof
      }
      if before != (state.terminals, state.live, state.sure, state.left) { state.isNew = true }
    }
  }

  /// Whether the last scans found something else than those before.
  func changed() -> Bool { state.withLock { defer { $0.isNew = false }; return $0.isNew } }

  /// The rows, each session once. A terminal that is surely one session's gives that session's row its place, such as Herdr's pane.
  /// Other rows that only the scan knows go, when their server lists their sessions. With fewer sessions than terminals,
  /// counting those that just closed, one could be missing from the list, so then they stay. Rows that a host such as
  /// Herdr reports always stay.
  func once(_ rows: [AgentSession]) -> [AgentSession] {
    let (servers, terminals, sure, left) = state.withLock { state in
      let pairs = state.pairs, now = state.now
      return (state.servers, state.terminals, state.sure.filter { pairs[$0.key] == $0.value }, state.left.mapValues { $0.count { now < $0 + Self.proof } })
    }
    guard !servers.isEmpty else { return rows }
    var rows = rows, gone: Set<UUID> = []
    func terminal(_ row: AgentSession) -> Terminal? {
      guard row.provider == CodexAdapter.name, row.key == nil, let found = row.process.flatMap({ terminals[$0] }), servers[found.server] != nil else { return nil }
      return found
    }
    let open = rows.filter { $0.ended == nil }.compactMap(terminal)
    for row in rows where row.reporter == nil {
      guard let found = terminal(row) else { continue }
      if row.ended != nil || open.count(where: { $0.server == found.server }) + left[found.server, default: 0] <= servers[found.server]!.count { gone.insert(row.id) }
    }
    for row in rows where row.ended == nil && terminal(row) != nil {
      guard let key = row.process.flatMap({ sure[$0] }), let i = rows.firstIndex(where: { $0.key == key && $0.ended == nil && $0.process == nil }) else { continue }
      (rows[i].process, rows[i].host, rows[i].terminal) = (row.process, row.host, row.terminal)
      rows[i].reporter = row.reporter ?? rows[i].reporter
      gone.insert(row.id)
    }
    return rows.filter { !gone.contains($0.id) }
  }

  // MARK: The kernel's word, about the person's own processes only

  /// The socket at the other end of this process's connection, if it's one of these.
  static func server(of id: AgentProcess.ID, among servers: Set<String>) -> String? {
    let size = Int32(MemoryLayout<proc_fdinfo>.stride), room = proc_pidinfo(id.pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard room > 0 else { return nil }
    var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(room / size) + 16)
    let count = Int(proc_pidinfo(id.pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count) * size) / size)
    for file in files.prefix(max(0, count)) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
      var info = socket_fdinfo()
      let whole = Int32(MemoryLayout<socket_fdinfo>.size)
      guard proc_pidfdinfo(id.pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, whole) == whole, info.psi.soi_kind == Int32(SOCKINFO_UN) else { continue }
      let path = withUnsafeBytes(of: info.psi.soi_proto.pri_un.unsi_caddr.ua_sun.sun_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      if servers.contains(path), id.isCurrent { return path }
    }
    return nil
  }

  private static func folder(of id: AgentProcess.ID) -> String? {
    var paths = proc_vnodepathinfo()
    let size = Int32(MemoryLayout.size(ofValue: paths))
    guard proc_pidinfo(id.pid, PROC_PIDVNODEPATHINFO, 0, &paths, size) == size, id.isCurrent else { return nil }
    let path = withUnsafeBytes(of: paths.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    return path.isEmpty ? nil : path
  }
}
