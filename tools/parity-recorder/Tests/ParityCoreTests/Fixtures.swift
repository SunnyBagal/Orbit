import CryptoKit
import Foundation
import SQLite3

@testable import ParityCore

/// Synthetic Orbit and Maccy stores the tests build themselves in a temporary folder, with the
/// tables and columns the recorder reads. No test opens a real store.
final class Fixtures {
  let folder: URL
  let orbitDirectory: URL
  let maccyFile: URL
  private var orbit: OpaquePointer?
  private var maccy: OpaquePointer?
  private var nextPK: Int64 = 1
  /// Seconds Maccy's dates are stored from: 2001 (Core Data) unless a test says Unix.
  let maccyOffset: Double

  init(maccyUsesUnixTime: Bool = false) throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent("parity-\(UUID().uuidString)", isDirectory: true)
    orbitDirectory = folder.appendingPathComponent("Orbit", isDirectory: true)
    maccyFile = folder.appendingPathComponent("Maccy/Storage.sqlite")
    maccyOffset = maccyUsesUnixTime ? 0 : MaccyTime.referenceToUnix
    try FileManager.default.createDirectory(at: orbitDirectory.appendingPathComponent("blobs"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: maccyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    sqlite3_open(orbitDirectory.appendingPathComponent("orbit.sqlite").path, &orbit)
    sqlite3_open(maccyFile.path, &maccy)
    exec(orbit, """
      CREATE TABLE item (id TEXT PRIMARY KEY NOT NULL, panel TEXT NOT NULL, title TEXT NOT NULL,
        firstCopiedAt DOUBLE NOT NULL, lastCopiedAt DOUBLE NOT NULL, numberOfCopies INTEGER NOT NULL DEFAULT 1,
        sourceApp TEXT, pinOrder INTEGER, contentHash TEXT);
      CREATE TABLE representation (itemId TEXT NOT NULL, ord INTEGER NOT NULL, pasteboardItem INTEGER NOT NULL DEFAULT 0,
        type TEXT NOT NULL, data BLOB NOT NULL, blobHash TEXT, PRIMARY KEY (itemId, ord));
      """)
    exec(maccy, """
      CREATE TABLE ZHISTORYITEM (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZNUMBEROFCOPIES INTEGER,
        ZFIRSTCOPIEDAT TIMESTAMP, ZLASTCOPIEDAT TIMESTAMP, ZAPPLICATION VARCHAR, ZPIN VARCHAR, ZTITLE VARCHAR);
      CREATE TABLE ZHISTORYITEMCONTENT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZITEM INTEGER,
        ZTYPE VARCHAR, ZVALUE BLOB);
      """)
  }

  deinit {
    sqlite3_close(orbit)
    sqlite3_close(maccy)
    try? FileManager.default.removeItem(at: folder)
  }

  private func exec(_ db: OpaquePointer?, _ sql: String) {
    precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
  }

  private func insert(_ db: OpaquePointer?, _ sql: String, _ values: [Any?]) {
    var statement: OpaquePointer?
    precondition(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (offset, value) in values.enumerated() {
      let index = Int32(offset + 1)
      switch value {
      case let text as String: sqlite3_bind_text(statement, index, text, -1, transient)
      case let number as Double: sqlite3_bind_double(statement, index, number)
      case let number as Int: sqlite3_bind_int64(statement, index, Int64(number))
      case let data as Data: _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
      default: sqlite3_bind_null(statement, index)
      }
    }
    precondition(sqlite3_step(statement) == SQLITE_DONE, String(cString: sqlite3_errmsg(db)))
  }

  /// An Orbit item. Representations over 4 KB (or `blob: true`) go to a blob file, as Orbit does.
  func orbitItem(_ id: String, at time: Double, copies: Int = 1, pinned: Bool = false,
                 _ representations: [(String, Data)], blobs forced: Set<String> = []) {
    insert(orbit, "INSERT INTO item VALUES (?, 'text', 'synthetic title', ?, ?, ?, NULL, ?, NULL)",
           [id, time, time, copies, pinned ? 1 : nil])
    for (ord, (uti, bytes)) in representations.enumerated() {
      if bytes.count > 4_096 || forced.contains(uti) {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try? bytes.write(to: orbitDirectory.appendingPathComponent("blobs/\(hash)"))
        insert(orbit, "INSERT INTO representation VALUES (?, ?, 0, ?, ?, ?)", [id, ord, uti, Data(), hash])
      } else {
        insert(orbit, "INSERT INTO representation VALUES (?, ?, 0, ?, ?, NULL)", [id, ord, uti, bytes])
      }
    }
  }

  /// Orbit touches an item (an own write): only `lastCopiedAt` moves.
  func touchOrbit(_ id: String, at time: Double) {
    insert(orbit, "UPDATE item SET lastCopiedAt = ? WHERE id = ?", [time, id])
  }

  /// A Maccy item at Unix `time`.
  @discardableResult
  func maccyItem(at time: Double, copies: Int = 1, pinned: Bool = false, _ representations: [(String, Data)]) -> Int64 {
    let pk = nextPK
    nextPK += 1
    insert(maccy, "INSERT INTO ZHISTORYITEM VALUES (?, 1, 1, ?, ?, ?, 'com.example.synthetic', ?, 'synthetic title')",
           [Int(pk), copies, time - maccyOffset, time - maccyOffset, pinned ? "a" : nil])
    for (uti, bytes) in representations {
      insert(maccy, "INSERT INTO ZHISTORYITEMCONTENT VALUES (?, 2, 1, ?, ?, ?)", [Int(pk) * 100 + Int(nextPK), Int(pk), uti, bytes])
      nextPK += 1
    }
    return pk
  }

  func stores() throws -> (OrbitStore, MaccyStore) {
    (try OrbitStore(directory: orbitDirectory), try MaccyStore(file: maccyFile))
  }

  /// SHA-256 of every fixture file, to prove the recorder changed none.
  func fingerprint() throws -> [String: String] {
    var result: [String: String] = [:]
    let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
    while let url = walker?.nextObject() as? URL {
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
            !url.lastPathComponent.hasSuffix("-shm") else { continue }
      result[url.path] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
    return result
  }
}

/// Collects records in memory.
final class MemorySink: RecordSink {
  var records: [DiffRecord] = []
  func append(_ record: DiffRecord) throws { records.append(record) }
}

extension String {
  var bytes: Data { Data(utf8) }
}
