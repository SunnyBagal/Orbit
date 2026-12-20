import Foundation
import GRDB

extension ClipStore {
  /// How many clips each Library category holds, for the sidebar. One pass over titles and stored
  /// types in a single read; nothing but the counts leaves it.
  public func libraryCategoryCounts() throws -> [LibraryCategory: Int] {
    let pending = Self.pendingExclusionClause(column: "item.id", pending: pendingDeleteSnapshot().ids)
    return try db.read { db in
      var counts: [LibraryCategory: Int] = [:]
      let rows = try Row.fetchCursor(db, sql: """
        SELECT item.panel, item.title,
          item.panel = 'text' AND EXISTS(SELECT 1 FROM representation r WHERE r.itemId = item.id AND r.type = ?)
        FROM item \(pending.map { "WHERE " + $0.sql } ?? "")
        """, arguments: [PasteboardTypes.fileURL] + (pending?.arguments ?? []))
      while let row = try rows.next() {
        let panel: String = row[0], isFile: Bool = row[2]
        let category: LibraryCategory = panel == Panel.images.rawValue ? .images
          : isFile ? .files : LibraryCategory.classifyTextTitle(row[1])
        counts[category, default: 0] += 1
      }
      return counts
    }
  }

  /// Which of these clips are no longer stored. One staged for deletion is still here: Undo can
  /// bring it back, so whatever points to it must keep doing so until the delete is final.
  public func missingClips(_ ids: Set<String>) throws -> Set<String> {
    guard !ids.isEmpty else { return [] }
    return try db.read { db in
      let find = try db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)")
      return try ids.filter { try Bool.fetchOne(find, arguments: [$0]) != true }
    }
  }
}

extension LibraryCategory {
  /// The category a text clip's title alone suggests. Good enough for a row's icon; files are known
  /// only from their stored types (`classify`).
  public static func suggested(byTitle title: String) -> LibraryCategory { classifyTextTitle(title) }
}
