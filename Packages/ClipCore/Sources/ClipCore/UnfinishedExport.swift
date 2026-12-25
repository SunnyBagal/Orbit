import Darwin
import Foundation
import os

/// The hidden file that a save into a folder of the person's writes first, and a note in Orbit's own data
/// that says where it is. The note is there before the file and goes once the file was renamed or removed.
/// If Orbit is killed in between, its next start removes the noted file. It never lists the person's
/// folder: macOS can ask for access to that, in the middle of a save.
public struct UnfinishedExport: Sendable {
  public enum Kind: Sendable { case export, partial }

  public let file: URL
  private let note: URL?

  private struct Note: Codable {
    var path: String
    /// Where the disk was mounted: one that isn't there now must not count as a file that is gone.
    var volume: String?
  }

  private static let notes = OSAllocatedUnfairLock<URL?>(initialState: nil)

  /// Notes go into a folder in `directory`, Orbit's own. Until this is called a save makes none.
  public static func keepNotes(in directory: URL) {
    notes.withLock { $0 = directory.appendingPathComponent("unfinished-exports", isDirectory: true) }
  }

  /// A fresh name in `folder`, noted. A note that can't be written doesn't stop the save.
  public init(_ kind: Kind, in folder: URL) {
    let id = UUID().uuidString
    file = folder.absoluteURL.appendingPathComponent(Self.name(kind, id))
    guard let notes = Self.notes.withLock({ $0 }), let start = Self.processStart(getpid()).flatMap({ $0 }) else {
      note = nil
      return
    }
    let url = notes.appendingPathComponent("\(getpid())-\(start)-\(id)")
    let data = try? JSONEncoder().encode(Note(path: file.path, volume: Self.volume(of: folder)))
    try? FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    note = FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) ? url : nil
  }

  /// Call when the file was renamed or removed. One that couldn't be removed keeps its note.
  public func end() {
    var info = stat()
    guard let note, lstat(file.path, &info) != 0 else { return }
    _ = unlink(note.path)
  }

  /// Removes the noted files of ended processes, each only if it is exactly what Orbit made: that name, a
  /// regular file, the person's own. A disk that isn't mounted isn't waited for: its note stays.
  public static func removeLeftovers() {
    guard let folder = notes.withLock({ $0 }),
          let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
    let mounted = mountedVolumes()
    for name in names {
      let parts = name.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count == 3, let pid = pid_t(parts[0]), pid > 0, let start = Int(parts[1]),
            UUID(uuidString: String(parts[2]))?.uuidString == String(parts[2]),
            let now = processStart(pid), now != start else { continue }
      let url = folder.appendingPathComponent(name)
      if let data = try? Data(contentsOf: url), let note = try? JSONDecoder().decode(Note.self, from: data) {
        if let volume = note.volume, !mounted.contains(volume) { continue }
        guard isGone(note.path, id: String(parts[2])) else { continue }
      }
      _ = unlink(url.path)
    }
  }

  /// Whether nothing of Orbit's is left at `path`, after removing it. False: try again at the next start.
  private static func isGone(_ path: String, id: String) -> Bool {
    let last = (path as NSString).lastPathComponent
    guard path.hasPrefix("/"), last == name(.export, id) || last == name(.partial, id) else { return true }
    var info = stat()
    guard lstat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return true }
    return unlink(path) == 0 || errno == ENOENT
  }

  private static func name(_ kind: Kind, _ id: String) -> String {
    switch kind {
    case .export: ".orbit-export-\(id).tmp"
    case .partial: ".\(id).orbit-partial"
    }
  }

  private static func volume(of folder: URL) -> String? {
    var info = statfs()
    return statfs(folder.path, &info) == 0 ? mountPoint(info) : nil
  }

  private static func mountPoint(_ info: statfs) -> String {
    withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }

  /// From what the system knows already, without asking any disk.
  private static func mountedVolumes() -> Set<String> {
    var all = Array(repeating: statfs(), count: Int(max(0, getfsstat(nil, 0, MNT_NOWAIT))) + 8)
    let count = getfsstat(&all, Int32(all.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
    return Set(all.prefix(Int(max(0, count))).map(mountPoint))
  }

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
