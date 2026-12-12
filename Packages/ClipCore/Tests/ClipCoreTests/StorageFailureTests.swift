import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Which of the three categories an error becomes. The SQLite and file errors are real ones.
struct StorageFailureTests {
  private func failure(of work: () throws -> Void) -> StorageFailure? {
    do {
      try work()
      return nil
    } catch { return StorageFailure(error) }
  }

  @Test("a database that can't grow is a full disk")
  func fullDatabase() throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let queue = try DatabaseQueue(path: folder.appendingPathComponent("full.sqlite").path)
    try queue.write { db in
      try db.execute(sql: "CREATE TABLE filler (data BLOB)")
      try db.execute(sql: "PRAGMA max_page_count = 4")
    }
    #expect(failure { try queue.write { try $0.execute(sql: "INSERT INTO filler VALUES (zeroblob(1000000))") } } == .diskFull)
  }

  @Test("a read-only database is a permission problem, a damaged one is neither")
  func readOnlyAndDamagedDatabase() throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appendingPathComponent("readonly.sqlite").path
    try DatabaseQueue(path: path).write { try $0.execute(sql: "CREATE TABLE t (n)") }
    var configuration = Configuration()
    configuration.readonly = true
    let readOnly = try DatabaseQueue(path: path, configuration: configuration)
    #expect(failure { try readOnly.writeWithoutTransaction { try $0.execute(sql: "INSERT INTO t VALUES (1)") } } == .noPermission)

    let damaged = folder.appendingPathComponent("orbit.sqlite")
    try Data(repeating: 0x5A, count: 8_192).write(to: damaged)
    #expect(failure { _ = try ClipStore(directory: folder) } == .other)
    #expect(try Data(contentsOf: damaged) == Data(repeating: 0x5A, count: 8_192))
  }

  @Test("a folder Orbit can't write to is a permission problem")
  func unwritableFolder() throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
    #expect(failure { try Data("x".utf8).write(to: folder.appendingPathComponent("file")) } == .noPermission)
    #expect(failure { try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("sub"), withIntermediateDirectories: false) } == .noPermission)
  }

  @Test("POSIX and Cocoa errors are classified, also when wrapped")
  func posixAndCocoa() {
    #expect(StorageFailure(POSIXError(.ENOSPC)) == .diskFull)
    #expect(StorageFailure(POSIXError(.EDQUOT)) == .diskFull)
    #expect(StorageFailure(POSIXError(.EACCES)) == .noPermission)
    #expect(StorageFailure(POSIXError(.EROFS)) == .noPermission)
    #expect(StorageFailure(POSIXError(.EIO)) == .other)
    #expect(StorageFailure(CocoaError(.fileWriteOutOfSpace)) == .diskFull)
    #expect(StorageFailure(CocoaError(.fileWriteVolumeReadOnly)) == .noPermission)
    let wrapped = NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileWriteUnknown.rawValue,
                          userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])
    #expect(StorageFailure(wrapped) == .diskFull)
    #expect(StorageFailure(ClipCoreError.unknownItem(ItemID("synthetic"))) == .other)
  }
}
