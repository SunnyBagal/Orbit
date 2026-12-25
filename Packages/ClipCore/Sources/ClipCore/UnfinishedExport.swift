import CryptoKit
import Darwin
import Foundation

/// The hidden file that a save into a folder of the person's writes first. Its name says which process on
/// which Mac writes it, so a later save into the same folder can remove what a killed Orbit left there.
public enum UnfinishedExport: CaseIterable, Sendable {
  case export, partial

  private var ends: (prefix: String, suffix: String) {
    switch self {
    case .export: (".orbit-export-", ".tmp")
    case .partial: (".", ".orbit-partial")
    }
  }

  /// A name of this process in `folder`, after the files of ended processes there were removed. Reads
  /// only the names in that one folder. What can't be read or removed stays, and never stops the save.
  public func fresh(in folder: URL) -> URL {
    Self.removeLeftovers(in: folder)
    let start = Self.processStart(getpid()).flatMap { $0 } ?? 0
    return folder.appendingPathComponent(name("\(Self.mac ?? "0")-\(getpid())-\(start)-\(UUID().uuidString)"))
  }

  private func name(_ owner: String) -> String { ends.prefix + owner + ends.suffix }

  private static func removeLeftovers(in folder: URL) {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
    for name in names where name.hasPrefix(".") && allCases.contains(where: { $0.isLeftover(name) }) {
      let path = folder.appendingPathComponent(name).path
      var info = stat()
      guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { continue }
      _ = unlink(path)
    }
  }

  /// Exactly a name that `fresh` makes, of a process on this Mac that has ended. Unknown counts as running,
  /// and so does a start of 0: that process couldn't tell its own.
  private func isLeftover(_ name: String) -> Bool {
    guard let mac = Self.mac, name.hasPrefix(ends.prefix), name.hasSuffix(ends.suffix) else { return false }
    let parts = name.dropFirst(ends.prefix.count).dropLast(ends.suffix.count)
      .split(separator: "-", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count == 4, parts[0] == mac, let pid = pid_t(parts[1]), pid > 0, let start = Int(parts[2]), start > 0,
          let id = UUID(uuidString: String(parts[3])),
          name == self.name("\(mac)-\(pid)-\(start)-\(id.uuidString)"),
          let now = Self.processStart(pid) else { return false }
    return now != start
  }

  /// Tells this Mac from another one that saves into the same shared folder, without naming it.
  private static let mac: String? = {
    var id = [UInt8](repeating: 0, count: 16), wait = timespec(tv_sec: 1, tv_nsec: 0)
    guard gethostuuid(&id, &wait) == 0 else { return nil }
    return SHA256.hash(data: Data(id)).prefix(4).map { String(format: "%02x", $0) }.joined()
  }()

  /// When a process began, in microseconds. `.some(nil)`: it has ended. `nil`: the system didn't say.
  /// The system notes it once, so a changed clock doesn't change it.
  private static func processStart(_ pid: pid_t) -> Int?? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
    guard size > 0, info.kp_proc.p_pid == pid, Int32(info.kp_proc.p_stat) != SZOMB else { return .some(nil) }
    let start = info.kp_proc.p_starttime
    return .some(Int(start.tv_sec) * 1_000_000 + Int(start.tv_usec))
  }
}
