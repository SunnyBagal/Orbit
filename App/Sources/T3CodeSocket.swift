import Darwin

/// Who answers on T3's port. T3's ID is public, so another program on that port could pass for T3 and
/// be handed the token. Nothing is sent unless T3's own process holds the listening socket.
///
/// T3 writes its own process number to its file and listens in that same process, also when the desktop
/// app started it (T3 Code 0.1.17: serverRuntimeState.ts:82, server.ts:433). So neither a parent nor a
/// child of that process is accepted.
enum T3CodeSocket {
  /// The only two addresses Orbit connects to.
  enum Host: String { case four = "127.0.0.1", six = "[::1]" }

  /// False also when it can't tell.
  static func holds(_ process: AgentProcess.ID, _ host: Host, _ port: Int) -> Bool {
    guard let own = listeners(process.pid, host, port), !own.isEmpty else { return false }
    // Exactly this address: macOS gives it to one program. "Any address" isn't enough, because another
    // program of this user may then take the exact one and get every connection. Other users can't.
    if !own.contains(.exact) {
      guard let others = mine() else { return false }
      for pid in others where pid != process.pid {
        guard let found = listeners(pid, host, port) else {
          if T3CodeServer.live(pid) == nil { continue } // it ended meanwhile
          return false
        }
        guard found.isEmpty else { return false }
      }
    }
    return T3CodeServer.live(process.pid) == process // the number wasn't reused while looking
  }

  private enum Reach { case exact, any }

  /// The process's listening sockets that take connections to this address. Nil if it can't be read.
  private static func listeners(_ pid: pid_t, _ host: Host, _ port: Int) -> [Reach]? {
    let step = MemoryLayout<proc_fdinfo>.stride
    let need = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard need > 0 else { return nil }
    var files = [proc_fdinfo](repeating: .init(), count: Int(need) / step + 32)
    let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * step))
    guard got > 0, Int(got) < files.count * step else { return nil } // a full list may be cut off
    return files.prefix(Int(got) / step).compactMap { file in
      guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return nil }
      var info = socket_fdinfo()
      let size = Int32(MemoryLayout.size(ofValue: info))
      guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
            info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
      let tcp = info.psi.soi_proto.pri_tcp, place = tcp.tcpsi_ini
      guard tcp.tcpsi_state == Int32(TSI_S_LISTEN),
            Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: place.insi_lport))) == port else { return nil }
      return reach(place, host)
    }
  }

  /// A "::" socket takes IPv4 as well, but it counts only for ::1: another user may hold the IPv4 half.
  private static func reach(_ place: in_sockinfo, _ host: Host) -> Reach? {
    switch host {
    case .four:
      guard Int32(place.insi_vflag) == INI_IPV4 else { return nil }
      switch UInt32(bigEndian: place.insi_laddr.ina_46.i46a_addr4.s_addr) {
      case INADDR_LOOPBACK: return .exact
      case INADDR_ANY: return .any
      default: return nil
      }
    case .six:
      guard Int32(place.insi_vflag) & INI_IPV6 != 0 else { return nil }
      let bytes = withUnsafeBytes(of: place.insi_laddr.ina_6) { Array($0) }
      guard bytes.dropLast().allSatisfy({ $0 == 0 }) else { return nil }
      return bytes.last == 1 ? .exact : bytes.last == 0 ? .any : nil
    }
  }

  /// This user's processes.
  private static func mine() -> [pid_t]? {
    let step = MemoryLayout<pid_t>.stride, need = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
    guard need > 0 else { return nil }
    var pids = [pid_t](repeating: 0, count: Int(need) / step + 64)
    let got = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * step))
    guard got > 0, Int(got) < pids.count * step else { return nil }
    return pids.prefix(Int(got) / step).filter { $0 > 0 }
  }
}
