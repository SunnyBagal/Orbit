import Foundation
import GRDB

/// Clips that turned out to be secret and that the store couldn't delete yet.
final class UnfinishedRemovals: @unchecked Sendable {
  struct Removal {
    /// The staged delete that hides the clip.
    var token: Int
    /// The next launch knows of it.
    var isNoted = false
  }
  private let lock = NSLock()
  private var removals: [ItemID: Removal] = [:]

  var all: [ItemID: Removal] { lock.withLock { removals } }
  var ids: Set<String> { lock.withLock { Set(removals.keys.map(\.rawValue)) } }
  func set(_ id: ItemID, _ removal: Removal?) { lock.withLock { removals[id] = removal } }
}

extension ClipStore {
  /// The start of a note's name; the clip's ID is the rest, and the file is empty. Making one needs the
  /// folder only, so it works while the database is locked.
  static let removalNote = ".remove-"

  public var hasUnfinishedRemovals: Bool { !removals.all.isEmpty }

  /// Deletes a clip that turned out to be secret. It is hidden everywhere at once. If the store refuses
  /// the delete, it stays hidden until `finishRemovals`, or the next launch, gets through.
  /// Unlike `delete`, this leaves clips alone that were deleted just before and can still be undone.
  public func removeSecret(_ id: ItemID) {
    removals.set(id, .init(token: beginStagingDelete([id])))
    finishRemovals()
  }

  /// Tries again to delete what `removeSecret` couldn't. Never on the main thread.
  public func finishRemovals() {
    for (id, var removal) in removals.all {
      do {
        try finish(&removal, of: id)
        // Another write can have ended the staging, and its note, without the clip being gone.
        if try isStored(id) {
          removal = .init(token: beginStagingDelete([id]))
          try finish(&removal, of: id)
        }
        removals.set(id, nil)
        try? FileManager.default.removeItem(at: noteURL(id))
      } catch {
        removals.set(id, removal)
      }
    }
  }

  private func finish(_ removal: inout UnfinishedRemovals.Removal, of id: ItemID) throws {
    if !removal.isNoted {
      removal.isNoted = (try? persistStagedDelete(token: removal.token)) != nil || noteRemoval(of: id)
    }
    try commitStagedDelete(token: removal.token)
  }

  /// At launch: what an earlier one couldn't delete. If the store still refuses, the clips are hidden.
  func resumeRemovals() {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    let ids = names.filter { $0.hasPrefix(Self.removalNote) }.map { ItemID(String($0.dropFirst(Self.removalNote.count))) }
    guard !ids.isEmpty else { return }
    for id in ids { removals.set(id, .init(token: beginStagingDelete([id]), isNoted: true)) }
    finishRemovals()
    // As after a staged delete that a crash cut short: its words leave the search index now.
    _ = try? rebuildSearchIndexIfPending()
  }

  private func noteURL(_ id: ItemID) -> URL { directory.appendingPathComponent(Self.removalNote + id.rawValue) }

  private func noteRemoval(of id: ItemID) -> Bool {
    FileManager.default.createFile(atPath: noteURL(id).path, contents: nil, attributes: [.posixPermissions: 0o600])
  }

  private func isStored(_ id: ItemID) throws -> Bool {
    try db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [id.rawValue]) ?? false }
  }
}
