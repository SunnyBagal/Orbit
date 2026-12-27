import Darwin
import Foundation
import GRDB
import SQLite3

extension ClipStore {
  /// One read of the file, and the most that is held for it.
  private static let readAheadBlock = 1 << 20
  /// A larger file is not read ahead. 100,000 clips take about 150 MB.
  private static let readAheadLimit = 256 << 20
  /// Up to this much file per clip, front to back is quicker than clip by clip.
  private static let readAheadBytesPerClip = 8_192

  /// Reads the database file from front to back before the first full count, and returns how much.
  /// For the Library's opening, off the main thread. Stops as soon as nobody `wants` it any more.
  ///
  /// The count reads every clip in turn, and they lie all over the file. When the Mac hasn't read it
  /// since it started, that is thousands of small reads that wait for the disk one after another.
  /// Front to back, the same pages come in a fraction of that time. Nothing is kept here: the system
  /// holds the pages as long as it has room.
  ///
  /// The reads go through SQLite's own open file. A second one would end SQLite's locks when closed.
  @discardableResult
  public func readAheadForFirstCount(while wants: () -> Bool = { true }) throws -> Int {
    let clips = try db.read { db in
      try tally.isCounting ? 0 : Int.fetchOne(db, sql: "SELECT IFNULL(SUM(itemCount), 0) FROM panel_stats") ?? 0
    }
    let most = min(Self.readAheadLimit, clips * Self.readAheadBytesPerClip)
    guard most > 0 else { return 0 }
    // Mapped, not allocated: `free` would keep the block for the app.
    guard let block = mmap(nil, Self.readAheadBlock, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
          block != MAP_FAILED else { return 0 }
    defer { munmap(block, Self.readAheadBlock) }
    var done = 0, size = 0
    repeat {
      guard wants() else { break }
      // One block at a time, so a page of clips gets its turn in between.
      size = db.unsafeRead { db in
        guard let file = Self.openFile(db), let methods = file.pointee.pMethods?.pointee else { return 0 }
        var bytes: sqlite3_int64 = 0
        guard methods.xFileSize(file, &bytes) == SQLITE_OK, bytes <= most else { return 0 }
        let count = min(Self.readAheadBlock, Int(bytes) - done)
        guard count > 0, methods.xRead(file, block, Int32(count), sqlite3_int64(done)) == SQLITE_OK else { return 0 }
        done += count
        return Int(bytes)
      }
    } while done < size
    return done
  }

  private static func openFile(_ db: Database) -> UnsafeMutablePointer<sqlite3_file>? {
    var file: UnsafeMutablePointer<sqlite3_file>?
    let code = withUnsafeMutablePointer(to: &file) {
      sqlite3_file_control(db.sqliteConnection, "main", SQLITE_FCNTL_FILE_POINTER, $0)
    }
    return code == SQLITE_OK ? file : nil
  }
}
