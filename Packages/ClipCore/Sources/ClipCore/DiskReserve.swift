import Darwin
import Foundation
import GRDB
import os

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

  /// Makes or enlarges the file if the disk is tight and nobody needs the room now.
  func keep() {
    loans.withLock { loans in
      guard loans.count == 0, let free, free < Self.tight, kept < min(Self.size, free / 2) else { return }
      refill(giveUp())
    }
  }

  /// The room, for as long as the loan lasts. Several can have one: the file is made again after the last.
  func borrow() -> Loan {
    loans.withLock { loans in
      loans.count += 1
      loans.given = max(loans.given, giveUp())
    }
    return Loan(self)
  }

  final class Loan: Sendable {
    private let reserve: OSAllocatedUnfairLock<DiskReserve?>
    fileprivate init(_ reserve: DiskReserve) { self.reserve = .init(initialState: reserve) }
    /// Also ends if it is dropped, as with a pass over the limits that nobody goes on with.
    deinit { end() }

    func end() {
      let reserve = reserve.withLock { reserve in
        defer { reserve = nil }
        return reserve
      }
      reserve?.loans.withLock { loans in
        loans.count -= 1
        guard loans.count == 0 else { return }
        reserve?.refill(loans.given)
        loans.given = 0
      }
    }
  }

  private let loans = OSAllocatedUnfairLock(initialState: (count: 0, given: 0))

  /// The disk was full a moment ago, and someone removes clips with the room now.
  var isLent: Bool { loans.withLock { $0.count > 0 } }

  /// Frees the room and returns its size.
  private func giveUp() -> Int {
    let size = kept
    return size > 0 && unlink(file) == 0 ? size : 0
  }

  /// As much as fits of what was given up, or up to half of what is free: other programs need room too.
  private func refill(_ given: Int) {
    guard let free, free < Self.tight else { return }
    let most = max(given, min(Self.size, free / 2)), step = 1 << 20
    guard most >= step else { return }
    let descriptor = open(file, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    func grow(by more: Int, to size: Int) -> Bool {
      var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
                          fst_length: off_t(more), fst_bytesalloc: 0)
      return fcntl(descriptor, F_PREALLOCATE, &room) == 0 && ftruncate(descriptor, off_t(size)) == 0
    }
    guard var size = stride(from: most, through: step, by: -step).first(where: { grow(by: $0, to: $0) }) else {
      unlink(file)
      return
    }
    // One large piece needs megabytes free beside it, and small ones don't. Without them the room gets
    // smaller each time it is lent, as other programs take what is left, until it no longer does for a clear.
    for more in [step, step / 4, step / 16] {
      while size + more <= most, grow(by: more, to: size + more) { size += more }
    }
  }

  /// A full disk still reports a few megabytes free that no one can use.
  var isDiskFull: Bool { free.map { $0 < Self.size } ?? false }

  /// Trial only (T570): what the disk says at a refused write. Sizes only, no paths.
  func note(_ place: String, _ error: any Error) {
    var line = "T570 \(place) | free \((free ?? -1) >> 10) K, kept \(kept >> 10) K, lent \(isLent) | in commit \("\(error)".contains("COMMIT"))"
    // What really fits, whatever statfs says. Changes the disk, so only once the answer is decided.
    let test = folder + "/t570"
    for size in [16 << 20, 4 << 20, 1 << 20, 1 << 16] {
      let descriptor = open(test, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
      guard descriptor >= 0 else { line += ", no file"; break }
      var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: off_t(size), fst_bytesalloc: 0)
      let fits = fcntl(descriptor, F_PREALLOCATE, &room) == 0
      close(descriptor); unlink(test)
      if fits { line += ", \(size >> 10) K fits"; break }
    }
    var later: [Int] = []
    for _ in 0..<10 { usleep(100_000); later.append((free ?? -1) >> 10) }
    print(line + " | free later \(later)")
  }

  /// Why the history didn't open: on a full disk SQLite only says that it can't open the file.
  func cause(of error: any Error) -> any Error {
    guard isDiskFull, let code = (error as? DatabaseError)?.resultCode.primaryResultCode,
          code == .SQLITE_CANTOPEN || code == .SQLITE_IOERR else { return error }
    return StorageFailure.diskFull
  }
}

extension ClipStore {
  /// Clips removed in one write on a full disk.
  static let fullDiskBatchSize = 50

  /// A write that removes clips. If the disk is full it is done again with the reserve's room.
  ///
  /// The log of one write can grow as large as the whole history. So `clips`, those it will remove, then
  /// go in small parts first, all but the last few: `write` removes the rest and does what belongs to it.
  /// No other write comes between. Clips that turned out to be secret go before all others, also one
  /// that is found while the parts go.
  ///
  /// `write` runs twice, so it may change nothing but the database and what it sets anew each time.
  /// `onCutShort`: a later part or `write` failed, and the parts before it stay gone.
  func removing<T>(
    _ clips: (GRDB.Database) throws -> [String] = { _ in [] }, onCutShort: () -> Void = {},
    _ write: (GRDB.Database) throws -> T
  ) throws -> T {
    // The log of the refused try stays as large as it got, so a disk that it filled still counts as full.
    // Not while the room is lent: the log of one large write would take all of it, and nothing is left to give.
    if !reserve.isLent {
      do { return try db.write(write) } catch where StorageFailure(error) == .diskFull {
        guard reserve.isDiskFull else { reserve.note("GIVEN UP: not counted as full", error); throw error }
      }
    }
    let loan = reserve.borrow()
    var inParts = false, isDone = false
    defer {
      // `write` never saw the files of clips that went before it.
      if inParts { _ = try? sweepOrphans() }
      // The log is emptied first: it can take as much room as the reserve.
      checkpointAfterRemoval()
      loan.end()
      if inParts {
        if !isDone { onCutShort() }
        tellSingleDelete()
      }
    }
    checkpointAfterRemoval()
    do { return try db.writeWithoutTransaction { db in
      var left = try clips(db), goneSecrets: Set<String> = []
      while true {
        let secrets = removals.ids.subtracting(goneSecrets).prefix(Self.fullDiskBatchSize)
        guard !secrets.isEmpty || left.count > Self.fullDiskBatchSize else { break }
        let part = secrets.isEmpty ? Array(left.suffix(Self.fullDiskBatchSize)) : Array(secrets)
        let marks = Array(repeating: "?", count: part.count).joined(separator: ", ")
        try db.inTransaction {
          try db.execute(sql: "DELETE FROM item WHERE id IN (\(marks))", arguments: StatementArguments(part))
          try SearchIndex.setRebuildPending(db, true)
          return .commit
        }
        inParts = true
        if secrets.isEmpty { left.removeLast(part.count) } else { goneSecrets.formUnion(secrets) }
        _ = try? db.checkpoint(.truncate)
      }
      var result: T?
      try db.inTransaction {
        result = try write(db)
        return .commit
      }
      isDone = true
      return result!
    } } catch { if StorageFailure(error) == .diskFull { reserve.note("REFUSED with the room, in parts \(inParts)", error) }; throw error }
  }
}
