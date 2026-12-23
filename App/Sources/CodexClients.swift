import Darwin
import Foundation
import os

/// The Codex terminals whose sessions a connected server already lists, so the page shows each session once.
/// The kernel says which server a process is connected to. Nobody says which session it shows, so a terminal
/// and a session are one only while nothing else could be meant. That's worked out anew each time and never stored.
final class CodexClients: Sendable {
  static let shared = CodexClients()

  struct Listed: Equatable, Sendable { let key: NativeKey, folder: String? }
  struct Terminal: Equatable, Sendable { let server: String, folder: String? }

  private struct State {
    var lists: [ObjectIdentifier: [String: [Listed]]] = [:] // the sessions each adapter's servers list, by socket
    var terminals: [AgentProcess.ID: Terminal] = [:]
    var live: Set<AgentProcess.ID> = [] // those of the last scan
    var seen: [AgentProcess.ID: NativeKey] = [:], sure: [AgentProcess.ID: NativeKey] = [:]
    var isNew = false
    var servers: [String: [Listed]] { lists.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: { a, _ in a }) } }

    /// A server with as many sessions as terminals, and in this folder one of each.
    var pairs: [AgentProcess.ID: NativeKey] {
      var pairs: [AgentProcess.ID: NativeKey] = [:]
      for (server, sessions) in servers {
        let here = terminals.filter { live.contains($0.key) && $0.value.server == server }
        guard here.count == sessions.count else { continue }
        for (id, terminal) in here {
          guard let folder = terminal.folder, here.values.count(where: { $0.folder == folder }) == 1 else { continue }
          let own = sessions.filter { $0.folder == folder }
          if own.count == 1 { pairs[id] = own[0].key }
        }
      }
      return pairs
    }
  }
  private let state = OSAllocatedUnfairLock(initialState: State())

  /// What one adapter's servers list now. Nothing once it's closed.
  func list(_ servers: [String: [Listed]], for adapter: ObjectIdentifier) {
    state.withLock { $0.lists[adapter] = servers.isEmpty ? nil : servers }
  }

  /// At each scan, off the main thread, and only while Orbit is connected to a Codex server.
  /// `folders` is the switch for folder names. Without it no folder is read and nothing is paired.
  func look(at sessions: [AgentSnapshot.Session], folders: Bool) {
    let old = state.withLock { $0.servers.isEmpty ? nil : ($0.terminals, Set($0.servers.keys)) }
    guard let (known, servers) = old else { return }
    var new = known.count > 64 ? [:] : known, live: Set<AgentProcess.ID> = [] // one that has ended keeps its server
    for session in sessions where session.agent == CodexAdapter.name {
      new[session.id] = Self.server(of: session.id, among: servers).map { Terminal(server: $0, folder: folders ? Self.folder(of: session.id) : nil) }
      if new[session.id] != nil { live.insert(session.id) }
    }
    let terminals = new, now = live
    state.withLock { state in
      let before = (state.terminals, state.live, state.sure)
      (state.terminals, state.live) = (terminals, now)
      // Twice in a row: just after a terminal opens, its session may not be on the list yet, and one that just closed still is.
      let pairs = state.pairs
      state.sure = pairs.filter { state.seen[$0.key] == $0.value }
      state.seen = pairs
      if before != (state.terminals, state.live, state.sure) { state.isNew = true }
    }
  }

  /// Whether the last scans found something else than those before.
  func changed() -> Bool { state.withLock { defer { $0.isNew = false }; return $0.isNew } }

  /// The rows, each session once. A terminal that is surely one session's gives that session's row its place, such as Herdr's pane.
  /// Other rows that only the scan knows go, when their server lists their sessions. With fewer sessions than terminals
  /// one could be missing from the list, so then they stay. Rows that a host such as Herdr reports always stay.
  func once(_ rows: [AgentSession]) -> [AgentSession] {
    let (servers, terminals, sure) = state.withLock { state in (state.servers, state.terminals, state.sure.filter { state.pairs[$0.key] == $0.value }) }
    guard !servers.isEmpty else { return rows }
    var rows = rows, gone: Set<UUID> = []
    func terminal(_ row: AgentSession) -> Terminal? {
      guard row.provider == CodexAdapter.name, row.key == nil, let found = row.process.flatMap({ terminals[$0] }), servers[found.server] != nil else { return nil }
      return found
    }
    let open = rows.filter { $0.ended == nil }.compactMap(terminal)
    for row in rows where row.reporter == nil {
      guard let found = terminal(row) else { continue }
      if row.ended != nil || open.count(where: { $0.server == found.server }) <= servers[found.server]!.count { gone.insert(row.id) }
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
