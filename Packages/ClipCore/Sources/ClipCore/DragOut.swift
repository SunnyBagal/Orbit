import Foundation
import GRDB

/// What a clip can be for another app when it is dragged out of Orbit.
public enum DragKind: Sendable, Equatable {
  /// The types it was copied with.
  case text([String])
  /// `type` is what a file of it holds; `stored` are all the picture types it was copied with.
  case picture(type: String, stored: [String], copied: Date)
  /// One file, or rather the link to it.
  case file
  /// Several files, or a copy of several parts: one drag can't carry it yet.
  case severalParts
}

extension ClipStore {
  /// Reads which types the clip has, and nothing that was copied. Throws for a clip that is deleted,
  /// waiting for its delete or known as secret.
  public func dragKind(of id: ItemID) throws -> DragKind {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    let id = current(id)
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    return try db.read { db in
      guard let item = try Row.fetchOne(db, sql: "SELECT panel, lastCopiedAt FROM item WHERE id = ?", arguments: [id.rawValue]) else {
        throw ClipCoreError.unknownItem(id)
      }
      let parts = try Row.fetchAll(db, sql: "SELECT pasteboardItem, type FROM representation WHERE itemId = ? ORDER BY ord",
                                   arguments: [id.rawValue])
      let types: [String] = parts.map { $0["type"] }
      switch types.filter({ $0 == PasteboardTypes.fileURL }).count {
      case 0: break
      case 1: return .file
      default: return .severalParts
      }
      if Set(parts.map { $0["pasteboardItem"] as Int }).count > 1 { return .severalParts }
      if item["panel"] == Panel.images.rawValue, let type = RepresentationKind.imageTypes.first(where: types.contains) {
        return .picture(type: type, stored: types.filter(RepresentationKind.imageTypes.contains),
                        copied: Date(timeIntervalSince1970: item["lastCopiedAt"]))
      }
      guard !types.isEmpty else { throw ClipCoreError.unknownItem(id) }
      return .text(types)
    }
  }

  /// The clip waits for its delete or is known as secret, so nobody may see it. Asks no database.
  public func isHidden(_ id: ItemID) -> Bool { isPendingDelete(currentInMemory(id)) }
}
