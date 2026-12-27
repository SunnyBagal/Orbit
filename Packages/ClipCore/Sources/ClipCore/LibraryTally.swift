import Foundation
import GRDB
import SQLite3

/// What the Library sidebar counts: clips per category, clips per app and total copies.
///
/// Counting reads and classifies every title, so it is done once. After that only the clips that
/// changed are read again: SQLite names their rows, and nine bytes per clip remember what each one
/// was counted as. No titles are kept. Use it only inside `db.read` or `db.write`: the store's one
/// connection runs those one at a time, and SQLite reports changes on the same queue.
final class LibraryTally: TransactionObserver, @unchecked Sendable {
  struct Counts {
    var categories: [LibraryCategory: Int] = [:]
    var apps: [String: Int] = [:]
    var copies = 0
  }

  private struct Clip {
    let category: LibraryCategory
    let app: String
    let copies: Int
  }

  /// More changed rows than this and counting everything again is the better deal.
  private static let maximumChanges = 5_000
  /// Rows a count reads before it lets others use the store's one connection: a few milliseconds.
  private static let rowsAtATime = 4_000
  private static let categories = LibraryCategory.allCases
  private static let columns = "rowid, panel, title, sourceApp, numberOfCopies"

  /// By row ID: the category's position plus one (0: no such row), the app's position, the copies.
  private var categoryOf: [UInt8] = []
  private var appOf: [UInt32] = []
  private var copiesOf: [Int32] = []
  private var appNames: [String] = []
  private var appPosition: [String: UInt32] = [:]
  private var categoryCounts = [Int](repeating: 0, count: LibraryTally.categories.count)
  private var appCounts: [Int] = []
  private var copies = 0
  private var changed: Set<Int64> = []
  /// SQLite's `data_version` at the last count: it moves when another connection writes.
  private var dataVersion: Int?
  /// What a full count under way does next: read the clips after a row, or find those with a file.
  /// The totals need only the clips, so they don't wait for the files.
  private enum Step { case clips(after: Int64), files }
  private var next: Step?

  // MARK: Counting

  /// The counts if a full count was made before and still holds, with the changes since read in.
  func current(_ db: Database, excluding ids: [String]) throws -> Counts? {
    guard next == nil, try readChanges(db) else { return nil }
    return try counts(db, excluding: ids)
  }

  /// The copies and the apps, exact as soon as every clip was read; the files may still be missing,
  /// so there are no categories.
  func totals(_ db: Database, excluding ids: [String]) throws -> (copies: Int, apps: [String: Int]) {
    while true {
      while try !advance(db, onlyClips: true) {}
      guard try readChanges(db) else { continue }
      let known = try counts(db, excluding: ids)
      return (known.copies, known.apps)
    }
  }

  /// Reads the changed clips again. False if the count no longer holds and has to start over.
  private func readChanges(_ db: Database) throws -> Bool {
    guard let dataVersion else { return false }
    guard changed.count <= Self.maximumChanges, try Self.dataVersion(db) == dataVersion else {
      reset()
      return false
    }
    if !changed.isEmpty {
      let find = try db.cachedStatement(sql: """
        SELECT \(Self.columns), EXISTS(SELECT 1 FROM representation r WHERE r.itemId = item.id AND r.type = ?)
        FROM item WHERE rowid = ?
        """)
      for row in changed {
        remove(row)
        if let found = try Row.fetchOne(find, arguments: [PasteboardTypes.fileURL, row]) {
          add(row, Self.clip(found, isFile: found[5]))
        }
      }
      changed.removeAll()
    }
    return true
  }

  /// `current`, or a full count when there is none.
  func count(_ db: Database, excluding ids: [String]) throws -> Counts {
    while true {
      if let known = try current(db, excluding: ids) { return known }
      while try !advance(db) {}
    }
  }

  /// Takes a full count one step further and returns true once there is one, or with `onlyClips`
  /// once every clip was read. Rows that change between two steps are read again by `current`,
  /// like any change after the count.
  func advance(_ db: Database, onlyClips: Bool = false) throws -> Bool {
    if dataVersion != nil, isDone(onlyClips) { return true }
    do {
      if let dataVersion, try Self.dataVersion(db) == dataVersion {} else {
        reset()
        dataVersion = try Self.dataVersion(db)
        next = .clips(after: .min)
      }
      switch next {
      case .clips(let row): next = try readRows(db, after: row)
      case .files: try findFiles(db); next = nil
      case nil: break
      }
      return isDone(onlyClips)
    } catch {
      reset()
      throw error
    }
  }

  /// A full count is under way or was made.
  var isCounting: Bool { dataVersion != nil }

  private func isDone(_ onlyClips: Bool) -> Bool {
    switch next {
    case .clips: false
    case .files: onlyClips
    case nil: true
    }
  }

  /// One pass over the stored types finds the files. Asking for each clip's own types would
  /// read that whole table in random order, which is most of the time on a long history.
  private func findFiles(_ db: Database) throws {
    let rows = try Int64.fetchCursor(db, sql: """
      SELECT item.rowid FROM representation r CROSS JOIN item ON item.id = r.itemId WHERE r.type = ?
      """, arguments: [PasteboardTypes.fileURL])
    let images = Self.position(.images), files = Self.position(.files)
    while let rowID = try rows.next() {
      let row = Int(rowID)
      // A clip that was not counted is new, and `readChanges` reads it.
      guard categoryOf.indices.contains(row), categoryOf[row] > 0 else { continue }
      let category = Int(categoryOf[row]) - 1
      guard category != images, category != files else { continue }
      categoryCounts[category] -= 1
      categoryCounts[files] += 1
      categoryOf[row] = UInt8(files + 1)
    }
  }

  private static func position(_ category: LibraryCategory) -> Int { categories.firstIndex(of: category)! }

  /// Reads titles where SQLite has them, without a `String` for each. All of a text counts,
  /// NULs too, as in GRDB's own: a changed clip read by `current` must get the same category.
  private func readRows(_ db: Database, after start: Int64) throws -> Step {
    let statement = try db.cachedStatement(
      sql: "SELECT \(Self.columns) FROM item WHERE item.rowid > ? ORDER BY item.rowid LIMIT ?")
    try statement.setArguments([start, Self.rowsAtATime])
    let row = statement.sqliteStatement
    defer { sqlite3_reset(row) }
    func text(_ column: Int32) -> UnsafeBufferPointer<UInt8> {
      let bytes = sqlite3_column_text(row, column)
      return UnsafeBufferPointer(start: bytes, count: bytes == nil ? 0 : Int(sqlite3_column_bytes(row, column)))
    }
    var read = 0, last = start
    while true {
      let code = sqlite3_step(row)
      if code == SQLITE_DONE { break }
      guard code == SQLITE_ROW else { throw DatabaseError(resultCode: ResultCode(rawValue: code), message: db.lastErrorMessage) }
      read += 1
      last = sqlite3_column_int64(row, 0)
      let category: LibraryCategory
      if text(1).elementsEqual(Panel.images.rawValue.utf8) { category = .images }
      else {
        let title = text(2)
        category = LibraryCategory.classifyPlainTitle(title) ?? .classifyAnyTitle(String(decoding: title, as: UTF8.self))
      }
      add(last, Clip(category: category, app: String(decoding: text(3), as: UTF8.self), copies: Int(sqlite3_column_int64(row, 4))))
    }
    return read < Self.rowsAtATime ? .files : .clips(after: last)
  }

  private func counts(_ db: Database, excluding ids: [String]) throws -> Counts {
    var result = Counts(copies: copies)
    for (category, count) in zip(Self.categories, categoryCounts) where count > 0 { result.categories[category] = count }
    for (name, count) in zip(appNames, appCounts) where count > 0 && !name.isEmpty { result.apps[name] = count }
    guard !ids.isEmpty else { return result }
    func less<Key>(_ counts: inout [Key: Int], _ key: Key) {
      guard let count = counts[key] else { return }
      counts[key] = count > 1 ? count - 1 : nil
    }
    let find = try db.cachedStatement(sql: "SELECT rowid FROM item WHERE id = ?")
    for id in Set(ids) {
      guard let row = try Int.fetchOne(find, arguments: [id]), categoryOf.indices.contains(row), categoryOf[row] > 0 else { continue }
      less(&result.categories, Self.categories[Int(categoryOf[row]) - 1])
      less(&result.apps, appNames[Int(appOf[row])])
      result.copies -= Int(copiesOf[row])
    }
    return result
  }

  private static func clip(_ row: Row, isFile: Bool) -> Clip {
    let panel: String = row[1]
    let category: LibraryCategory = panel == Panel.images.rawValue ? .images
      : isFile ? .files : LibraryCategory.classifyTextTitle(row[2])
    return Clip(category: category, app: row[3] ?? "", copies: row[4])
  }

  private static func dataVersion(_ db: Database) throws -> Int {
    try Int.fetchOne(db, sql: "PRAGMA data_version") ?? 0
  }

  private func add(_ rowID: Int64, _ clip: Clip) {
    let row = Int(rowID)
    if row >= categoryOf.count {
      let more = row + 1 - categoryOf.count
      categoryOf.append(contentsOf: repeatElement(0, count: more))
      appOf.append(contentsOf: repeatElement(0, count: more))
      copiesOf.append(contentsOf: repeatElement(0, count: more))
    }
    let app = appPosition[clip.app] ?? {
      let next = UInt32(appNames.count)
      appPosition[clip.app] = next
      appNames.append(clip.app)
      appCounts.append(0)
      return next
    }()
    let category = Self.position(clip.category)
    categoryOf[row] = UInt8(category + 1)
    appOf[row] = app
    copiesOf[row] = Int32(clamping: clip.copies)
    categoryCounts[category] += 1
    appCounts[Int(app)] += 1
    copies += Int(copiesOf[row])
  }

  private func remove(_ rowID: Int64) {
    let row = Int(rowID)
    guard categoryOf.indices.contains(row), categoryOf[row] > 0 else { return }
    categoryCounts[Int(categoryOf[row]) - 1] -= 1
    appCounts[Int(appOf[row])] -= 1
    copies -= Int(copiesOf[row])
    categoryOf[row] = 0
  }

  private func reset() {
    categoryOf = []; appOf = []; copiesOf = []
    appNames = []; appPosition = [:]; appCounts = []
    categoryCounts = [Int](repeating: 0, count: Self.categories.count)
    copies = 0
    changed = []
    dataVersion = nil
    next = nil
  }

  // MARK: Changes

  func observes(eventsOfKind kind: DatabaseEventKind) -> Bool { kind.tableName == "item" }
  /// A change that is rolled back is only read again for nothing.
  func databaseDidChange(with event: DatabaseEvent) {
    if dataVersion != nil, changed.count <= Self.maximumChanges { changed.insert(event.rowID) }
  }
  func databaseDidCommit(_ db: Database) {}
  func databaseDidRollback(_ db: Database) {}
}
