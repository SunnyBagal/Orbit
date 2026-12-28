import CryptoKit
import Darwin
import Foundation
import os

/// Private, content-addressed representations and their derived previews.
struct BlobStore: Sendable {
  static let inlineLimit = 4_096

  struct Staged: Sendable {
    let hash: String
    let temporary: URL?
  }

  /// The files' total size, kept as Orbit adds and removes them, so that only the first request
  /// lists the folders. Anything that can't be followed exactly forgets it.
  private final class Total: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int?
    private var changes = 0

    /// `scan` runs unlocked; its answer is kept only if no file came or went meanwhile.
    func value(scan: () -> Int) -> Int {
      let (known, seen) = lock.withLock { (bytes, changes) }
      if let known { return known }
      let total = scan()
      lock.withLock { if changes == seen { bytes = total } }
      return total
    }

    func add(_ size: Int) { lock.withLock { changes += 1; bytes? += size } }
    func forget() { lock.withLock { changes += 1; bytes = nil } }
  }

  private static let log = Logger(subsystem: "com.sunnybagal.orbit", category: "store")
  private let database: URL
  private let payloads: URL
  private let thumbnails: URL
  private let total = Total()
  /// Files of deleted clips that couldn't be removed, with their size. Only in memory: the sweep at launch finds them again.
  private let stuck = OSAllocatedUnfairLock(initialState: [String: Int]())

  init(directory: URL) throws {
    database = directory.appendingPathComponent("orbit.sqlite")
    payloads = directory.appendingPathComponent("blobs", isDirectory: true)
    thumbnails = directory.appendingPathComponent("thumbnails", isDirectory: true)
    for folder in [payloads, thumbnails] {
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
      )
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }
  }

  static func isHash(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  func payloadURL(_ hash: String) -> URL { payloads.appendingPathComponent(hash) }
  func thumbnailURL(_ hash: String) -> URL { thumbnails.appendingPathComponent(hash) }

  func stage(_ data: Data) throws -> Staged {
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    // Read, not only looked for: a damaged file is replaced by this copy.
    let temporary = Self.holds(payloadURL(hash), data) ? nil : try writeTemporary(data, in: payloads)
    return Staged(hash: hash, temporary: temporary)
  }

  /// Whether the file is exactly `data`. The size decides most; the rest is read in pieces, so that a
  /// picture of 50 MB isn't in memory twice.
  static func holds(_ url: URL, _ data: Data) -> Bool {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    var file = stat()
    guard fstat(descriptor, &file) == 0, Int(file.st_size) == data.count else { return false }
    return data.withUnsafeBytes { whole in
      withUnsafeTemporaryAllocation(byteCount: 1 << 18, alignment: 16) { piece in
        var offset = 0
        while offset < whole.count {
          let count = Darwin.read(descriptor, piece.baseAddress!, min(piece.count, whole.count - offset))
          guard count > 0, memcmp(piece.baseAddress!, whole.baseAddress! + offset, count) == 0 else { return false }
          offset += count
        }
        return true
      }
    }
  }

  /// Publish under SQLite's writer lock, before committing any database references.
  func publish(_ staged: Staged, data: Data) throws {
    noticeChange(of: staged.hash)
    _ = stuck.withLock { $0.removeValue(forKey: staged.hash) } // a clip uses it again
    let url = payloadURL(staged.hash)
    var old = stat()
    let isThere = lstat(url.path, &old) == 0
    guard staged.temporary != nil || !isThere else { return }
    // The last reference may have been deleted between staging and acquiring the writer lock.
    let temporary = try staged.temporary ?? writeTemporary(data, in: payloads)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try renameFile(temporary, to: url)
    total.add(data.count - (isThere ? Int(old.st_size) : 0))
  }

  func discard(_ staged: Staged) {
    if let temporary = staged.temporary { try? FileManager.default.removeItem(at: temporary) }
  }

  func read(_ hash: String) throws -> Data {
    guard Self.isHash(hash) else { throw CocoaError(.fileReadCorruptFile) }
    return try Data(contentsOf: payloadURL(hash), options: .mappedIfSafe)
  }

  func storeThumbnail(_ data: Data, for hash: String) throws {
    let url = thumbnailURL(hash)
    guard !exists(url) else { return }
    let temporary = try writeTemporary(data, in: thumbnails)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try renameFile(temporary, to: url)
    total.add(data.count)
  }

  func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  /// The size of these payloads and their thumbnails. A missing file counts as nothing.
  func bytes(of hashes: [String]) -> Int {
    var file = stat()
    return hashes.flatMap { [payloadURL($0), thumbnailURL($0)] }.reduce(0) {
      lstat($1.path, &file) == 0 ? $0 + Int(file.st_size) : $0
    }
  }

  func remove(_ hash: String) throws {
    guard Self.isHash(hash) else { return }
    noticeChange(of: hash)
    for url in [payloadURL(hash), thumbnailURL(hash)] {
      var file = stat()
      guard lstat(url.path, &file) == 0 else { continue }
      // One that is there still counts, so the total stays known. One that is gone all the same comes off it.
      do { try FileManager.default.removeItem(at: url) } catch where exists(url) {
        stuck.withLock { $0[hash] = bytes(of: [hash]) }
        throw error
      } catch {}
      total.add(-Int(file.st_size))
    }
    _ = stuck.withLock { $0.removeValue(forKey: hash) }
  }

  /// Some of the files that couldn't be removed, for another try. All of them have one at launch.
  var stuckToRetry: [String] { stuck.withLock { Array($0.keys.prefix(100)) } }

  /// What they take up. Removing clips doesn't free it, so the budget leaves it out. Forgets those that are gone,
  /// and with them the known total, which still has them.
  func stuckBytes() -> Int {
    for hash in stuck.withLock({ Array($0.keys) }) { noticeChange(of: hash) }
    return stuck.withLock { $0.values.reduce(0, +) }
  }

  /// If a file on the list was removed by someone else, the known total still has it.
  private func noticeChange(of hash: String) {
    let isChanged = stuck.withLock { sizes in
      guard let old = sizes[hash] else { return false }
      let now = bytes(of: [hash])
      sizes[hash] = now > 0 ? now : nil
      return now != old
    }
    if isChanged { total.forget() }
  }

  /// Counts on-disk payloads and thumbnail bytes, holding at most one batch of names.
  /// Meant to run outside the database queue: `areReferenced` gets payload hashes in
  /// batches and returns one flag per hash. A file removed during the scan is skipped.
  func usage(
    batchSize: Int = 256, areReferenced: ([String]) throws -> [Bool]
  ) throws -> (bytes: Int, count: Int, orphans: Int) {
    var bytes = 0
    var count = 0
    var orphans = 0
    var batch: [String] = []
    func checkBatch() throws {
      guard !batch.isEmpty else { return }
      orphans += try areReferenced(batch).lazy.filter { !$0 }.count
      batch.removeAll(keepingCapacity: true)
    }
    try forEachPublishedFile(skippingRemoved: true) { file, isPayload, size in
      bytes += size
      guard isPayload else { return }
      count += 1
      batch.append(file.lastPathComponent)
      if batch.count >= batchSize { try checkBatch() }
    }
    try checkBatch()
    return (bytes, count, orphans)
  }

  /// Fast POSIX total byte count of published payload and thumbnail files without allocating
  /// Foundation `URL` or attribute dictionaries per file. Matches `usage(...).bytes`.
  func totalBytes() -> Int { total.value(scan: scanTotalBytes) }
  /// Makes the next `totalBytes` list the folders again.
  func forgetTotalBytes() { total.forget() }

  private func scanTotalBytes() -> Int {
    var total = 0
    for folder in [payloads, thumbnails] {
      guard let dir = opendir(folder.path) else { continue }
      defer { closedir(dir) }
      let fd = dirfd(dir)
      while let entry = readdir(dir) {
        let nameLen = Int(entry.pointee.d_namlen)
        guard nameLen == 64 else { continue }
        let isHex = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
          ptr.withMemoryRebound(to: UInt8.self, capacity: 64) { bytes in
            for i in 0..<64 {
              let b = bytes[i]
              if !((b >= 48 && b <= 57) || (b >= 97 && b <= 102)) { return false }
            }
            return true
          }
        }
        guard isHex else { continue }
        var st = stat()
        let ok = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
          ptr.withMemoryRebound(to: CChar.self, capacity: 65) { cstr in
            fstatat(fd, cstr, &st, AT_SYMLINK_NOFOLLOW) == 0
          }
        }
        guard ok, (st.st_mode & S_IFMT) == S_IFREG else { continue }
        total += Int(st.st_size)
      }
    }
    return total
  }

  /// Remove published payloads and previews whose hash has no database reference.
  /// Pending files are staged outside the writer lock and belong to their ingest: see `removeLeftovers`.
  /// A file that can't be removed is logged, and makes this throw once the others are gone.
  func sweepOrphans(isReferenced: (String) throws -> Bool) throws -> Int {
    var removed = 0, failed = 0, failure: (any Error)?
    defer { if removed > 0 { total.forget() } }
    try forEachPublishedFile { file, _, _ in
      guard try !isReferenced(file.lastPathComponent) else { return }
      do {
        try FileManager.default.removeItem(at: file)
        removed += 1
      } catch {
        failure = failure ?? error
        failed += 1
        let hash = file.lastPathComponent
        stuck.withLock { $0[hash] = bytes(of: [hash]) }
      }
    }
    if let failure {
      Self.log.error("\(failed) files of deleted clips not removed: \(StorageFailure(failure).rawValue, privacy: .public)")
      throw failure
    }
    return removed
  }

  // MARK: Files of a save that was killed

  /// Removes pending files whose process has ended. One of a running process, this one included, can
  /// still be needed and stays. Reads only the folders' names. A file that can't be removed is logged,
  /// is tried again at the next start, and makes this throw once the others are gone.
  func removeLeftovers(isOpenElsewhere: (URL) -> Bool = BlobStore.isOpenElsewhere) throws {
    var failure: Int32?, failed = 0
    // Every name is read before anything is judged: a process that starts later has no file in here.
    var pending: [URL] = []
    for folder in [payloads, thumbnails] {
      guard let dir = opendir(folder.path) else {
        if errno != ENOENT { failure = errno; failed += 1 }
        continue
      }
      defer { closedir(dir) }
      while let entry = readdir(dir) {
        // ".p" first, so that a hundred thousand published names cost no String each.
        guard entry.pointee.d_name.0 == 46, entry.pointee.d_name.1 == 112,
              entry.pointee.d_type == DT_REG || entry.pointee.d_type == DT_UNKNOWN else { continue }
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
        }
        if name.hasPrefix(Self.pendingPrefix) { pending.append(folder.appendingPathComponent(name)) }
      }
    }
    var openElsewhere: Bool?
    for file in pending {
      let isNeeded: Bool
      if let owner = Self.owner(ofPending: file.lastPathComponent) {
        isNeeded = Self.isRunning(owner.pid, since: owner.start)
      } else {
        // Named by an earlier version, which can only be saving if it has the database open.
        // Asking that takes a tenth of a second or more, so only for such a file, and once.
        isNeeded = openElsewhere ?? isOpenElsewhere(database)
        openElsewhere = isNeeded
      }
      guard !isNeeded, unlink(file.path) != 0, errno != ENOENT else { continue }
      failure = errno
      failed += 1
    }
    guard let failure else { return }
    Self.log.error("\(failed) unfinished files not removed, error \(failure)")
    throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
  }

  private static let pendingPrefix = ".pending-"

  /// `.pending-<process>-<its start>-`. A process number is used again, but not with the same start.
  private static let ownPendingPrefix: String = {
    let start = processStart(getpid()).flatMap { $0 } ?? 0
    return "\(pendingPrefix)\(getpid())-\(start)-"
  }()

  private static func owner(ofPending name: String) -> (pid: pid_t, start: Int)? {
    let parts = name.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 4, let pid = pid_t(parts[1]), pid > 0, let start = Int(parts[2]) else { return nil }
    return (pid, start)
  }

  /// Unknown counts as running: a file that stays until the next start does less harm than a lost copy.
  /// A start of 0 means that the process couldn't tell its own.
  private static func isRunning(_ pid: pid_t, since start: Int) -> Bool {
    if pid == getpid() { return "\(pendingPrefix)\(pid)-\(start)-" == ownPendingPrefix }
    guard let now = processStart(pid) else { return true }
    return now == start || (now != nil && start == 0)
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

  /// Whether another process has this file open. Unknown counts as yes.
  static func isOpenElsewhere(_ file: URL) -> Bool {
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    var pids = [pid_t](repeating: 0, count: 64)
    let size = Int32(pids.count * MemoryLayout<pid_t>.stride)
    let bytes = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, file.path, 0, &pids, size)
    guard bytes >= 0 else { return true }
    return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).contains { $0 > 0 && $0 != getpid() }
  }

  /// `skippingRemoved`: for scans outside the writer lock, where a concurrent delete can
  /// unlink a listed file before its attributes are read.
  private func forEachPublishedFile(skippingRemoved: Bool = false, _ visit: (URL, Bool, Int) throws -> Void) throws {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
    for directory in [payloads, thumbnails] {
      guard let entries = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
      ) else { continue }
      for case let file as URL in entries where Self.isHash(file.lastPathComponent) {
        let values: URLResourceValues
        do {
          values = try file.resourceValues(forKeys: keys)
        } catch where skippingRemoved && !exists(file) {
          continue
        }
        guard values.isRegularFile == true else { continue }
        try visit(file, directory == payloads, values.fileSize ?? 0)
      }
    }
  }

  /// mkstemp opens the destination with mode 0600 before the first byte is written.
  private func writeTemporary(_ data: Data, in directory: URL) throws -> URL {
    var template = Array(directory.appendingPathComponent(Self.ownPendingPrefix + "XXXXXX").path.utf8CString)
    let descriptor = mkstemp(&template)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let temporary = template.withUnsafeBufferPointer {
      URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil)
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
      try file.write(contentsOf: data)
      try file.synchronize()
      try file.close()
      return temporary
    } catch {
      try? file.close()
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }
  }

  private func renameFile(_ temporary: URL, to final: URL) throws {
    guard rename(temporary.path, final.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }
}
