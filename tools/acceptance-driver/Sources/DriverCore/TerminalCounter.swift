import Darwin
import Foundation

/// The driver creates an empty, single-use file in its mkdtemp directory. The receiver
/// can only claim that file. It never creates, truncates or replaces a path from argv.
public enum TerminalCounter {
  public enum Failure: Error { case invalidScratch, unavailable }

  public static func url(in scratch: URL, ticket: UUID) -> URL {
    scratch.appendingPathComponent("terminal-count-" + ticket.uuidString)
  }

  /// Foundation may return /var/folders even after resolving the temporary URL.
  /// Keep this a string until open so it cannot be shortened back to the link.
  static func physicalPath(_ path: String) -> String {
    for root in ["/var", "/tmp", "/etc"] where path == root || path.hasPrefix(root + "/") {
      return "/private" + path
    }
    return path
  }

  private static func directory(_ scratch: URL) throws -> Int32 {
    guard scratch.lastPathComponent.hasPrefix("orbit-acceptance.") else { throw Failure.invalidScratch }
    let fd = open(physicalPath(scratch.path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.invalidScratch }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
      close(fd)
      throw Failure.invalidScratch
    }
    return fd
  }

  public static func issue(in scratch: URL) throws -> UUID {
    let dir = try directory(scratch)
    defer { close(dir) }
    let ticket = UUID()
    let fd = openat(dir, url(in: scratch, ticket: ticket).lastPathComponent,
                    O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.unavailable }
    close(fd)
    return ticket
  }

  public static func claim(in scratch: URL, ticket: UUID) throws -> FileHandle {
    let dir = try directory(scratch)
    defer { close(dir) }
    let fd = openat(dir, url(in: scratch, ticket: ticket).lastPathComponent,
                    O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.unavailable }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
          info.st_nlink == 1, info.st_size == 0, info.st_mode & 0o777 == 0o600 else {
      close(fd)
      throw Failure.unavailable
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: Data("0".utf8))
    return handle
  }
}
