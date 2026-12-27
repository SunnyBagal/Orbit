import Foundation
import GRDB

/// Clips that turned out to be secret and that the store couldn't delete yet, and the person's own deletes
/// that it refused after their time for Undo.
final class UnfinishedRemovals: @unchecked Sendable {
  struct Removal {
    /// The staged delete that hides the clip.
    var token: Int
    /// The next launch knows of it.
    var isNoted = false
  }
  private let lock = NSLock()
  private var removals: [ItemID: Removal] = [:]
  /// The person's own: the staged delete, and whom to tell once its clips are gone.
  private var refused: [Int: @Sendable () -> Void] = [:]

  var all: [ItemID: Removal] { lock.withLock { removals } }
  var ids: Set<String> { lock.withLock { Set(removals.keys.map(\.rawValue)) } }
  func set(_ id: ItemID, _ removal: Removal?) { lock.withLock { removals[id] = removal } }
  var allRefused: [(token: Int, onDone: @Sendable () -> Void)] { lock.withLock { refused.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } } }
  func setRefused(_ token: Int, _ onDone: (@Sendable () -> Void)?) { lock.withLock { refused[token] = onDone } }
  var isEmpty: Bool { lock.withLock { removals.isEmpty && refused.isEmpty } }
}

/// Names the clips of one delete once they are really gone, each only once: on a full disk they go in parts.
public final class GoneClips: @unchecked Sendable {
  private let lock = NSLock()
  private var left: [ItemID]

  public init(of ids: [ItemID]) { left = ids }

  /// The clips that went since the last call. One that had joined another clip goes as that clip.
  public func next(in store: ClipStore) -> [ItemID] {
    lock.withLock {
      guard let gone = try? store.missingClips(Set(left.map { store.current($0).rawValue })) else { return [] }
      let new = left.filter { gone.contains(store.current($0).rawValue) }
      left.removeAll(where: Set(new).contains)
      return new
    }
  }
}

extension ClipStore {
  /// The start of a note's name; the clip's ID is the rest, and the file is empty. Making one needs the
  /// folder only, so it works while the database is locked.
  static let removalNote = ".remove-"

  public var hasUnfinishedRemovals: Bool { !removals.isEmpty || !joins.ids.isEmpty }

  /// Deletes a clip that turned out to be secret. It is hidden everywhere at once. If the store refuses
  /// the delete, it stays hidden until `finishRemovals`, or the next launch, gets through.
  /// Unlike `delete`, this leaves clips alone that were deleted just before and can still be undone.
  public func removeSecret(_ id: ItemID) {
    removals.set(id, .init(token: beginStagingDelete([id])))
    finishRemovals()
  }

  /// The newest copy was marked as secret, and that is about to be judged. If Orbit ends before it is, the next
  /// launch does it. `isNew`: the clip came with this copy; an older one only gives the copy back.
  /// An empty file, so it can be made on the main thread.
  public func noteMark(on id: ItemID, isNew: Bool) {
    if isNew { _ = noteRemoval(of: id) } else { _ = noteWithdrawal(from: id) }
  }

  /// The mark was judged. A note stays for what the store refused.
  public func endMark(on id: ItemID) {
    if removals.all[id] == nil { try? FileManager.default.removeItem(at: noteURL(id)) }
    if joins.all[id] == nil { try? FileManager.default.removeItem(at: withdrawalURL(id)) }
  }

  /// The store refused this staged delete, and its time for Undo is over. Its clips stay hidden, and
  /// `finishRemovals`, or the next launch, deletes them. `onDone` is called on the deleting thread, also
  /// when a try is cut short after some of them went: see `GoneClips`.
  public func finishLater(token: Int, onDone: @escaping @Sendable () -> Void) { removals.setRefused(token, onDone) }

  /// Tries again what `withdraw` couldn't, to delete what `removeSecret` couldn't, and then what `finishLater`
  /// left. Never on the main thread.
  public func finishRemovals() {
    finishWithdrawals()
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
    for (token, onDone) in removals.allRefused {
      // It works, and does nothing, if another delete took the clips along meanwhile.
      guard let isTold = try? commitStagedDelete(token: token, onCommit: onDone) else { continue }
      removals.setRefused(token, nil)
      if !isTold { onDone() }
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
