import Darwin
import Foundation

/// Where records go. The only thing it accepts is a `DiffRecord`.
public protocol RecordSink: AnyObject {
  func append(_ record: DiffRecord) throws
}

/// The parity log: one JSON line per record, file mode 0600 in a 0700 folder, rotated by size
/// (`parity.jsonl` → `parity.jsonl.1` → … → `parity.jsonl.<keep>`, the oldest dropped). It
/// writes nothing but `DiffRecord.jsonLine`.
public final class ParityLog: RecordSink {
  public struct Failure: Error, CustomStringConvertible {
    public let reason: String
    public var description: String { reason }
  }

  public let path: URL
  public let maxBytes: Int
  public let keep: Int

  public init(path: URL, maxBytes: Int = 5_000_000, keep: Int = 5) throws {
    precondition(maxBytes > 0 && keep >= 1)
    self.path = path
    self.maxBytes = maxBytes
    self.keep = keep
    let folder = path.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if FileManager.default.fileExists(atPath: path.path) {
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
  }

  public func append(_ record: DiffRecord) throws {
    let record = record.forLog
    let line = Array((record.jsonLine + "\n").utf8)
    try rotateIfNeeded(adding: line.count)
    let fd = open(path.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure(reason: "the parity log could not be opened") }
    defer { close(fd) }
    guard fchmod(fd, 0o600) == 0 else { throw Failure(reason: "the parity log's mode could not be set to 0600") }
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

  private func rotateIfNeeded(adding bytes: Int) throws {
    let size = (try? FileManager.default.attributesOfItem(atPath: path.path)[.size] as? Int) ?? 0
    guard size > 0, size + bytes > maxBytes else { return }
    let manager = FileManager.default
    try? manager.removeItem(at: file(keep))
    for index in stride(from: keep - 1, through: 0, by: -1) where manager.fileExists(atPath: file(index).path) {
      try manager.moveItem(at: file(index), to: file(index + 1))
    }
  }
}
