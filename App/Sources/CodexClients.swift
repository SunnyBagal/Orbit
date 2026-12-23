import Darwin
import Foundation
import os

/// The Codex terminals whose sessions a connected server already lists, so the page doesn't show each of them twice.
/// The kernel says which server a process is connected to. Nobody says which session it shows, and nothing around it
/// proves that: `codex -C` works in another folder than its terminal's, a program that is no terminal can hold a session,
/// and a terminal can stand at a menu with none. So no session's row ever gets a terminal's place here.
final class CodexClients: Sendable {
  static let shared = CodexClients()
  static let stay: TimeInterval = 120 // a session stays on the list for a minute after its terminal closed (61 s with 0.179.0)

  private struct State {
    var ahead: TimeInterval = 0 // only probes move the clock
    var now: Date { Date(timeIntervalSinceNow: ahead) }
    var lists: [ObjectIdentifier: [String: [NativeKey]]] = [:] // the sessions each adapter's servers list, by socket
    var terminals: [AgentProcess.ID: String] = [:] // the server of each
    var live: Set<AgentProcess.ID> = [] // those of the last scan
    var left: [String: [Date]] = [:] // when terminals closed whose sessions may still be on the list
    var isNew = false
    var servers: [String: [NativeKey]] { lists.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: { a, _ in a }) } }
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  private let server: @Sendable (AgentProcess.ID, Set<String>) -> String? // only probes say another one
  init(server: @escaping @Sendable (AgentProcess.ID, Set<String>) -> String? = { CodexClients.server(of: $0, among: $1) }) { self.server = server }

  /// Only for probes.
  func skip(_ seconds: TimeInterval) { state.withLock { $0.ahead += seconds } }

  /// What one adapter's servers list now. Nothing once it's closed.
  func list(_ servers: [String: [NativeKey]], for adapter: ObjectIdentifier) {
    state.withLock { state in
      let old = state.servers
      state.lists[adapter] = servers.isEmpty ? nil : servers
      let new = state.servers
      // Each session that goes was most likely that of a closed terminal.
      for (server, times) in state.left { state.left[server] = Array(times.dropFirst(max(0, (old[server]?.count ?? 0) - (new[server]?.count ?? 0)))) }
    }
  }

  /// At each scan, off the main thread, and only while Orbit is connected to a Codex server.
  func look(at sessions: [AgentSnapshot.Session]) {
    let old = state.withLock { $0.servers.isEmpty ? nil : ($0.terminals, Set($0.servers.keys)) }
    guard let (known, servers) = old else { return }
    var new = known.count > 64 ? [:] : known, live: Set<AgentProcess.ID> = [] // one that has ended keeps its server
    for session in sessions where session.agent == CodexAdapter.name {
      new[session.id] = server(session.id, servers)
      if new[session.id] != nil { live.insert(session.id) }
    }
    let terminals = new, seen = live
    state.withLock { state in
      let before = (state.terminals, state.live, state.left), now = state.now
      for id in state.live.subtracting(seen) { if let server = state.terminals[id] { state.left[server, default: []].append(now) } }
      state.left = state.left.mapValues { $0.filter { now < $0 + Self.stay } }.filter { !$0.value.isEmpty }
      (state.terminals, state.live) = (terminals, seen)
      if before != (state.terminals, state.live, state.left) { state.isNew = true }
    }
  }

  /// Whether the last scans found something else than those before.
  func changed() -> Bool { state.withLock { defer { $0.isNew = false }; return $0.isNew } }

  /// The rows without those that only the scan knows, when their server lists their sessions: every session a terminal
  /// shows is on that list. With fewer sessions than terminals, counting those that just closed, one could be missing
  /// from it, so then they stay. Rows that a host such as Herdr reports always stay, beside the session's own.
  func once(_ rows: [AgentSession]) -> [AgentSession] {
    let (servers, terminals, left) = state.withLock { state in
      let now = state.now
      return (state.servers, state.terminals, state.left.mapValues { $0.count { now < $0 + Self.stay } })
    }
    guard !servers.isEmpty else { return rows }
    func server(_ row: AgentSession) -> String? {
      guard row.provider == CodexAdapter.name, row.key == nil, let found = row.process.flatMap({ terminals[$0] }), servers[found] != nil else { return nil }
      return found
    }
    let open = rows.filter { $0.ended == nil }.compactMap(server)
    return rows.filter { row in
      guard row.reporter == nil, let found = server(row) else { return true }
      return row.ended == nil && open.count(where: { $0 == found }) + left[found, default: 0] > servers[found]!.count
    }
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
}
