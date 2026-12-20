import Darwin
import Foundation

/// Where records go. The only thing it accepts is a `DiffRecord`.
public protocol RecordSink: AnyObject {
  func append(_ record: DiffRecord) throws
}

/// The CLI supplies the ordinary and selected store directories. Reject ancestors
/// redirected into them as well as direct paths, even before creating a directory.
public struct LogDestination {
  let path: URL

  public init(_ path: URL, excluding stores: [URL]) throws {
    let parts = path.pathComponents
    guard path.isFileURL, parts.count > 1, !parts.contains(".."), !parts.contains("."),
          !path.path.utf8.contains(0) else { throw LogDirectory.unsafe }
    for store in stores {
      for folder in [store, store.standardizedFileURL, store.resolvingSymlinksInPath()] {
        guard !Self.isInside(parts, store: folder.pathComponents) else { throw LogDirectory.unsafe }
      }
    }
    self.path = path
  }

  /// Foundation can spell /private/var as /var even after resolving symlinks.
  /// Expand just the fixed macOS root entries before the no-follow walk.
  static func physical(_ parts: [String]) -> [String] {
    guard parts.count >= 2, parts[0] == "/", ["var", "tmp", "etc"].contains(parts[1]) else { return parts }
    return ["/", "private"] + parts.dropFirst()
  }

  static func isInside(_ path: [String], store: [String]) -> Bool {
    func comparable(_ components: [String]) -> [String] {
      let names = components.map { $0.lowercased() }
      let data = ["/", "system", "volumes", "data"]
      let root: [String] = names.starts(with: data) ? ["/"] + names.dropFirst(data.count) : names
      return physical(root)
    }
    return comparable(path).starts(with: comparable(store))
  }
}

/// Pin the directory while inspecting, rotating or reading a log. No operation
/// resolves an ancestor again, and opening a special file cannot block the tool.
final class LogDirectory {
  static let unsafe = ParityLog.Failure(reason: "unsafe or unavailable parity log")
  let fd: Int32
  let base: String

  private let lockWait: Duration

  init(_ destination: LogDestination, create: Bool, lockWait: Duration = .seconds(5)) throws {
    self.lockWait = lockWait
    let parts = LogDestination.physical(destination.path.pathComponents)
    var dir = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard dir >= 0 else { throw Self.unsafe }
    do {
      let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      for part in parts.dropFirst().dropLast() {
        var next = openat(dir, part, flags)
        if next < 0, errno == ENOENT, create {
          guard mkdirat(dir, part, 0o700) == 0 || errno == EEXIST else { throw Self.unsafe }
          next = openat(dir, part, flags)
        }
        guard next >= 0 else { throw Self.unsafe }
        close(dir)
        dir = next
      }
      var info = stat()
      guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw Self.unsafe }
    } catch {
      close(dir)
      throw error
    }
    fd = dir
    base = destination.path.lastPathComponent
  }

  deinit { close(fd) }

  func name(_ index: Int) -> String { index == 0 ? base : "\(base).\(index)" }

  // Serialize the short handoff between old and new live files. The per-file
  // writer lock stays held between appends, leaving unrelated logs independent.
  func locked<T>(_ mode: Int32, startingWriter: Bool = false, _ body: () throws -> T) throws -> T {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: lockWait)
    var checkWriter = startingWriter
    while flock(fd, mode | LOCK_NB) != 0 {
      let code = errno
      guard code == EWOULDBLOCK || code == EINTR else { throw Self.unsafe }
      // If an append holds the directory, still refuse its competing writer promptly.
      // The authoritative writer lock is always acquired again under the directory lock.
      if checkWriter {
        checkWriter = false
        var info = stat()
        if fstatat(fd, base, &info, AT_SYMLINK_NOFOLLOW) == 0 {
          try LogFile(in: fd, name: base).lockWriter()
        } else if errno != ENOENT { throw Self.unsafe }
      }
      guard clock.now < deadline else { throw ParityLog.Failure(reason: "parity log folder busy") }
      usleep(10_000)
    }
    defer { _ = flock(fd, LOCK_UN) }
    return try body()
  }

  func generations() throws -> [LogFile] {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw Self.unsafe }
    let scan = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard scan >= 0 else { throw Self.unsafe }
    guard let stream = fdopendir(scan) else { close(scan); throw Self.unsafe }
    defer { closedir(stream) }
    var files: [LogFile] = []
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        guard errno == 0 else { throw Self.unsafe }
        break
      }
      let length = Int(entry.pointee.d_namlen)
      let raw = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
      guard let item = raw else { throw Self.unsafe }
      let folded = item.lowercased(), prefix = base.lowercased()
      if folded != prefix {
        guard folded.hasPrefix(prefix + ".") else { continue }
        let suffix = folded.dropFirst(prefix.count + 1)
        guard !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
      }
      // Refuse case aliases instead of silently ignoring an existing generation on APFS.
      guard item == base || item.hasPrefix(base + ".") else { throw Self.unsafe }
      files.append(try LogFile(in: fd, name: item))
    }
    return files
  }
}

final class LogFile {
  let fd: Int32
  let name: String
  let info: stat

  init(in directory: Int32, name: String, create: Bool = false, writable: Bool = false) throws {
    var before = stat()
    if !create {
      guard fstatat(directory, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
            before.st_mode & S_IFMT == S_IFREG, before.st_uid == geteuid(), before.st_nlink == 1 else { throw LogDirectory.unsafe }
    }
    let flags = (writable ? O_WRONLY | O_APPEND : O_RDONLY) | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
    let handle = create ? openat(directory, name, flags | O_CREAT | O_EXCL, 0o600) : openat(directory, name, flags)
    guard handle >= 0 else { throw LogDirectory.unsafe }
    var actual = stat()
    guard fstat(handle, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG,
          actual.st_uid == geteuid(), actual.st_nlink == 1,
          create || (before.st_dev == actual.st_dev && before.st_ino == actual.st_ino) else {
      close(handle)
      throw LogDirectory.unsafe
    }
    self.name = name
    self.fd = handle
    self.info = actual
  }

  func contents() throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { throw LogDirectory.unsafe }
      if count == 0 { return data }
      data.append(contentsOf: buffer.prefix(count))
    }
  }

  func lockWriter() throws {
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ParityLog.Failure(reason: "parity log already in use") }
  }

  func matches(_ other: LogFile) -> Bool {
    info.st_dev == other.info.st_dev && info.st_ino == other.info.st_ino
  }

  deinit { close(fd) }
}

/// Size-limited JSON lines. Validate the entire family before tightening any file mode.
public final class ParityLog: RecordSink {
  public struct Failure: Error, CustomStringConvertible {
    public let reason: String
    public var description: String { reason }
  }

  public let path: URL
  public let maxBytes: Int
  public let keep: Int

  private let directory: LogDirectory
  private var writer: LogFile

  public convenience init(path: URL, maxBytes: Int = 5_000_000, keep: Int = 5, lockWait: Duration = .seconds(5)) throws {
    try self.init(destination: LogDestination(path, excluding: []), maxBytes: maxBytes, keep: keep, lockWait: lockWait)
  }

  public init(destination: LogDestination, maxBytes: Int = 5_000_000, keep: Int = 5, lockWait: Duration = .seconds(5)) throws {
    guard (1...1_000_000_000).contains(maxBytes), (1...100).contains(keep) else { throw LogDirectory.unsafe }
    path = destination.path
    self.maxBytes = maxBytes
    self.keep = keep
    let dir = try LogDirectory(destination, create: true, lockWait: lockWait)
    directory = dir
    writer = try dir.locked(LOCK_EX, startingWriter: true) {
      let files = try dir.generations()
      let existing = files.first { $0.name == dir.base }
      for file in files where file.name != dir.base { try file.lockWriter() }
      let live = try LogFile(in: dir.fd, name: dir.base, create: existing == nil, writable: true)
      try live.lockWriter()
      if let existing, !live.matches(existing) { throw LogDirectory.unsafe }
      for file in files {
        guard fchmod(file.fd, 0o600) == 0 else { throw LogDirectory.unsafe }
      }
      return live
    }
  }

  public func append(_ record: DiffRecord) throws {
    let record = record.forLog
    let line = Array((record.jsonLine + "\n").utf8)
    try directory.locked(LOCK_EX) {
      let files = try directory.generations()
      guard let live = files.first(where: { $0.name == directory.base }), writer.matches(live) else {
        throw LogDirectory.unsafe
      }
      let size = live.info.st_size
      if size > 0 && size > maxBytes - line.count {
        for file in files where file.name != directory.base { try file.lockWriter() }
        try rotateFiles(Set(files.map(\.name)))
        let next = try LogFile(in: directory.fd, name: directory.base, create: true, writable: true)
        try next.lockWriter()
        writer = next
      }
      try appendLine(line)
    }
  }

  private func appendLine(_ line: [UInt8]) throws {
    let fd = writer.fd
    guard fchmod(fd, 0o600) == 0 else { throw LogDirectory.unsafe }
    var written = 0
    while written < line.count {
      let result = line.withUnsafeBytes { buffer in Darwin.write(fd, buffer.baseAddress! + written, line.count - written) }
      guard result > 0 else { throw Failure(reason: "the parity log could not be written") }
      written += result
    }
  }

  /// The file a rotation index names: 0 is the live log.
  public func file(_ index: Int) -> URL {
    index == 0 ? path : path.deletingLastPathComponent().appendingPathComponent("\(path.lastPathComponent).\(index)")
  }

  private func rotateFiles(_ names: Set<String>) throws {
    let dir = directory.fd
    if names.contains(directory.name(keep)) {
      guard unlinkat(dir, directory.name(keep), 0) == 0 else { throw LogDirectory.unsafe }
    }
    for index in stride(from: keep - 1, through: 0, by: -1) where names.contains(directory.name(index)) {
      guard renameatx_np(dir, directory.name(index), dir, directory.name(index + 1), UInt32(RENAME_EXCL)) == 0 else {
        throw LogDirectory.unsafe
      }
    }
  }
}
