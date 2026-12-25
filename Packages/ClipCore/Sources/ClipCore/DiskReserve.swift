import Darwin
import Foundation
import GRDB

/// Room that Orbit keeps for itself once the disk gets tight, in an empty file beside the history.
/// SQLite can't remove a clip, or open the history, without writing first. On a full disk this file is
/// given up for that, and made again after.
final class DiskReserve: Sendable {
  static let fileName = "orbit.sqlite-reserve"
  static let size = 16 << 20
  /// The file is made once less than this is free.
  static let tight = 5 << 30

  private let folder: String
  private var file: String { folder + "/" + Self.fileName }

  init(directory: URL) { folder = directory.path }

  /// Nil if the system doesn't say.
  private var free: Int? {
    var disk = statfs()
    return statfs(folder, &disk) == 0 ? Int(disk.f_bavail) * Int(disk.f_bsize) : nil
  }

  private var kept: Int {
    var info = stat()
    return lstat(file, &info) == 0 ? Int(info.st_size) : 0
  }

  /// Makes or enlarges the file if the disk is tight.
  func keep() {
    guard let free, free < Self.tight, kept < min(Self.size, free / 2) else { return }
    refill(giveUp())
  }

  /// Frees the room and returns its size.
  func giveUp() -> Int {
    let size = kept
    return size > 0 && unlink(file) == 0 ? size : 0
  }

  /// As much as fits of what was given up, or up to half of what is free: other programs need room too.
  func refill(_ given: Int) {
    guard let free, free < Self.tight else { return }
    let most = max(given, min(Self.size, free / 2)), step = 1 << 20
    guard most >= step else { return }
    let descriptor = open(file, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    for size in stride(from: most, through: step, by: -step) {
      var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
                          fst_length: off_t(size), fst_bytesalloc: 0)
      if fcntl(descriptor, F_PREALLOCATE, &room) == 0, ftruncate(descriptor, off_t(size)) == 0 { return }
    }
    unlink(file)
  }

  /// A full disk still reports a few megabytes free that no one can use.
  var isDiskFull: Bool { free.map { $0 < Self.size } ?? false }

  /// Why the history didn't open: on a full disk SQLite only says that it can't open the file.
  func cause(of error: any Error) -> any Error {
    guard isDiskFull, let code = (error as? DatabaseError)?.resultCode.primaryResultCode,
          code == .SQLITE_CANTOPEN || code == .SQLITE_IOERR else { return error }
    return StorageFailure.diskFull
  }
}

extension ClipStore {
  /// A write that removes clips. If the disk is full it is done again with the reserve's room.
  func removing<T>(_ write: (GRDB.Database) throws -> T) throws -> T {
    do { return try db.write(write) } catch where StorageFailure(error) == .diskFull {}
    let given = reserve.giveUp()
    defer {
      // The log is emptied first: it can take as much room as the reserve.
      checkpointAfterRemoval()
      reserve.refill(given)
    }
    checkpointAfterRemoval()
    return try db.write(write)
  }
}
