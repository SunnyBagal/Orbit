import Foundation

/// One stored representation, in memory only: its pasteboard type and bytes.
public struct Representation: Sendable, Equatable {
  public let uti: String
  public let bytes: Data
  public init(uti: String, bytes: Data) {
    self.uti = uti
    self.bytes = bytes
  }
}

/// One history item as a store holds it, by shape: a store key, when it was last copied (Unix
/// seconds), its copy count and pin state.
public struct StoredItem: Sendable, Equatable {
  public let key: String
  public let lastCopied: Double
  public let copies: Int
  public let pinned: Bool
  public init(key: String, lastCopied: Double, copies: Int, pinned: Bool) {
    self.key = key
    self.lastCopied = lastCopied
    self.copies = copies
    self.pinned = pinned
  }
}

/// What the recorder needs from a store. Both implementations are read-only.
public protocol HistoryStore: AnyObject {
  /// Items last copied after `unix` (oldest first, at most 50).
  func items(after unix: Double) throws -> [StoredItem]
  func representations(of item: StoredItem) throws -> [Representation]
  /// Unpinned items last copied after this one: its position in the history, 0 = top.
  func position(of item: StoredItem) throws -> Int
}

/// Orbit's store: `orbit.sqlite` plus content-addressed blob files in `blobs/`.
public final class OrbitStore: HistoryStore {
  private let db: ReadOnlyDatabase
  private let blobs: URL

  /// `directory` holds `orbit.sqlite` and `blobs/`.
  public init(directory: URL) throws {
    db = try ReadOnlyDatabase(file: directory.appendingPathComponent("orbit.sqlite"))
    blobs = directory.appendingPathComponent("blobs", isDirectory: true)
    let missing = try db.missingColumns(ParityQueries.orbitSchema)
    guard missing.isEmpty else { throw ReadOnlyDatabase.Failure(reason: "Orbit's schema lacks " + missing.joined(separator: ", ")) }
  }

  public var isReadOnly: Bool { db.isReadOnly }

  public func items(after unix: Double) throws -> [StoredItem] {
    try db.query(ParityQueries.orbitItemsAfter, [.real(unix)]) { row in
      StoredItem(key: row.text(0) ?? "", lastCopied: row.real(1), copies: Int(row.integer(2)), pinned: row.integer(3) != 0)
    }
  }

  public func representations(of item: StoredItem) throws -> [Representation] {
    try db.query(ParityQueries.orbitRepresentations, [.text(item.key)]) { row in
      let uti = row.text(0) ?? ""
      guard !row.isNull(2), let hash = row.text(2) else { return Representation(uti: uti, bytes: row.bytes(1)) }
      return Representation(uti: uti, bytes: try blob(hash))
    }
  }

  /// A blob file's bytes, in memory only. The name must be a SHA-256 hex digest, so the read
  /// can't leave `blobs/`.
  private func blob(_ hash: String) throws -> Data {
    guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
      throw ReadOnlyDatabase.Failure(reason: "an Orbit blob name is not a SHA-256 digest")
    }
    return try Data(contentsOf: blobs.appendingPathComponent(hash), options: .mappedIfSafe)
  }

  /// Every item's copy count by ID (shape only).
  public func copyCounts() throws -> [String: Int] {
    Dictionary(try db.query(ParityQueries.orbitCopyCounts) { ($0.text(0) ?? "", Int($0.integer(1))) },
               uniquingKeysWith: { first, _ in first })
  }

  public func position(of item: StoredItem) throws -> Int {
    try db.query(ParityQueries.orbitUnpinnedAbove, [.real(item.lastCopied)]) { Int($0.integer(0)) }.first ?? 0
  }
}

/// Maccy's SwiftData store (`Storage.sqlite`). Read-only; Maccy is never written to, quit or
/// reconfigured.
public final class MaccyStore: HistoryStore {
  private let db: ReadOnlyDatabase
  /// Seconds to add to a stored date to get Unix time: Core Data dates count from 2001.
  private let offset: Double

  public init(file: URL) throws {
    db = try ReadOnlyDatabase(file: file)
    let missing = try db.missingColumns(ParityQueries.maccySchema)
    guard missing.isEmpty else { throw ReadOnlyDatabase.Failure(reason: "Maccy's schema lacks " + missing.joined(separator: ", ")) }
    let newest = try db.query(ParityQueries.maccyNewest) { $0.real(0) }.first ?? 0
    offset = MaccyTime.offset(newestStored: newest)
  }

  public var isReadOnly: Bool { db.isReadOnly }

  public func items(after unix: Double) throws -> [StoredItem] {
    try db.query(ParityQueries.maccyItemsAfter, [.real(unix - offset)]) { row in
      StoredItem(key: String(row.integer(0)), lastCopied: row.real(1) + offset, copies: Int(row.integer(2)),
                 pinned: row.integer(3) != 0)
    }
  }

  public func representations(of item: StoredItem) throws -> [Representation] {
    guard let pk = Int64(item.key) else { return [] }
    return try db.query(ParityQueries.maccyRepresentations, [.integer(pk)]) { row in
      Representation(uti: row.text(0) ?? "", bytes: row.bytes(1))
    }
  }

  public func position(of item: StoredItem) throws -> Int {
    try db.query(ParityQueries.maccyUnpinnedAbove, [.real(item.lastCopied - offset)]) { Int($0.integer(0)) }.first ?? 0
  }
}

/// Maccy's dates. SwiftData (Core Data) stores seconds since 2001-01-01 (inference from its
/// Core Data backing; checked against the newest stored value at start): a value below 10⁹ is
/// such a date; a larger one is already Unix time.
public enum MaccyTime {
  public static let referenceToUnix: Double = 978_307_200

  public static func offset(newestStored: Double) -> Double {
    newestStored >= 1_000_000_000 ? 0 : referenceToUnix
  }
}
