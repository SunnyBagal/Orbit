import Foundation
import GRDB

extension ClipStore {
  /// How many clips each Library category holds, for the sidebar. The first call reads every title,
  /// a few thousand at a time; later ones only the clips that changed (`LibraryTally`).
  public func libraryCategoryCounts() throws -> [LibraryCategory: Int] {
    let pending = pendingDeleteSnapshot().ids
    try countInSteps()
    return try db.read { try tally.count($0, excluding: pending).categories }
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

  /// Which of these clips nothing may show or point to any more: the missing ones, and a secret that
  /// the store couldn't delete yet, because nothing brings it back.
  public func clipsToForget(_ ids: Set<String>) throws -> Set<String> {
    // Before the read: one that is deleted meanwhile is found missing there.
    let secrets = removals.ids
    return try missingClips(ids).union(ids.intersection(secrets))
  }
}

extension LibraryCategory {
  /// The category a text clip's title alone suggests. Good enough for a row's icon; files are known
  /// only from their stored types (`classify`).
  public static func suggested(byTitle title: String) -> LibraryCategory { classifyTextTitle(title) }
}
