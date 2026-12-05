import Foundation
import SQLite3

/// A SQLite file opened read-only: `file:<path>?mode=ro` (`mode=ro` first, CLAUDE.md) with
/// `SQLITE_OPEN_READONLY`. It runs only `ParityQueries`. Values it returns stay in memory.
public final class ReadOnlyDatabase {
  public struct Failure: Error, Equatable, CustomStringConvertible {
    public let reason: String
    public var description: String { reason }
  }

  public enum Bind { case text(String), real(Double), integer(Int64) }

  /// One result row. Columns are read by index; nothing is kept after the row is used.
  public struct Row {
    fileprivate let statement: OpaquePointer
    public func text(_ column: Int32) -> String? {
      sqlite3_column_text(statement, column).map { String(cString: $0) }
    }
    public func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
    public func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    public func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
    /// The column's bytes, in memory only.
    public func bytes(_ column: Int32) -> Data {
      let count = Int(sqlite3_column_bytes(statement, column))
      guard count > 0, let pointer = sqlite3_column_blob(statement, column) else { return Data() }
      return Data(bytes: pointer, count: count)
    }
  }

  private var db: OpaquePointer?

  /// The URI the file is opened with: `mode=ro` is the first query parameter.
  public static func uri(for file: URL) -> String { file.absoluteString + "?mode=ro" }

  public init(file: URL) throws {
    guard FileManager.default.fileExists(atPath: file.path) else { throw Failure(reason: "store not found") }
    guard sqlite3_open_v2(Self.uri(for: file), &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
      sqlite3_close(db)
      db = nil
      throw Failure(reason: "store could not be opened read-only")
    }
    sqlite3_busy_timeout(db, 1_000)
  }

  deinit { sqlite3_close(db) }

  /// SQLite's own answer: the main database is read-only.
  public var isReadOnly: Bool { sqlite3_db_readonly(db, "main") == 1 }

  public func query<T>(_ sql: String, _ binds: [Bind] = [], row: (Row) throws -> T) throws -> [T] {
    precondition(ParityQueries.all.contains(sql), "the recorder runs only ParityQueries")
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Failure(reason: "a store query failed to prepare")
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (offset, bind) in binds.enumerated() {
      let index = Int32(offset + 1)
      switch bind {
      case .text(let value): sqlite3_bind_text(statement, index, value, -1, transient)
      case .real(let value): sqlite3_bind_double(statement, index, value)
      case .integer(let value): sqlite3_bind_int64(statement, index, value)
      }
    }
    var rows: [T] = []
    while true {
      let step = sqlite3_step(statement)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else { throw Failure(reason: "a store query failed") }
      rows.append(try row(Row(statement: statement)))
    }
    return rows
  }

  /// Missing columns of each table, from `ParityQueries.columns` (structure only).
  public func missingColumns(_ schema: [String: Set<String>]) throws -> [String] {
    try schema.keys.sorted().flatMap { table -> [String] in
      let present = Set(try query(ParityQueries.columns, [.text(table)]) { $0.text(0) ?? "" })
      return schema[table, default: []].subtracting(present).sorted().map { "\(table).\($0)" }
    }
  }
}
