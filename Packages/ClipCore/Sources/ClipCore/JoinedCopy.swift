import Foundation
import GRDB

/// What the newest copy did to an older clip that it equalled, so that the clip can give it back: the rest
/// of a copy can still show that it is another one, or that it isn't to be saved. In memory only.
struct JoinedCopy: Sendable {
  /// One stored format. The data of those that every equal clip has isn't here: the clip still has it.
  struct Format: Sendable {
    let ord: Int
    let item: Int
    let type: String
    let data: Data?
  }
  let clip: String
  /// The date that the copy gave the clip. If it has another one by now, it was copied again since.
  var at: Double
  let time: Double
  let app: String?
  /// Nil if they weren't kept: see `endLook`.
  var formats: [Format]?
  /// Where the clip stood in `ClipStore.misdated`.
  let place: (index: Int, place: Double)?
  /// Only the first half of the copy equalled the clip. It has all back but its formats, which go back only if
  /// the copy is secret.
  var isHalf = false

  /// `misdated` as it was before the copy, as far as this clip goes.
  func givingBack(_ misdated: [(id: String, place: Double)]) -> [(id: String, place: Double)] {
    var list = misdated.filter { $0.id != clip }
    if let place { list.insert((clip, place.place), at: min(place.index, list.count)) }
    return list
  }
}

/// The newest copy's `JoinedCopy`, and the clips that couldn't give a secret one back yet.
final class JoinedCopies: @unchecked Sendable {
  struct Withdrawal: Sendable {
    /// Nil after a restart.
    var copy: JoinedCopy?
    /// The next launch knows of it.
    var isNoted = false
  }
  private let lock = NSLock()
  private var copy: JoinedCopy?
  private var halves: [JoinedCopy] = []
  private var waiting: [ItemID: Withdrawal] = [:]

  var newest: JoinedCopy? { lock.withLock { copy } }
  func set(_ new: JoinedCopy?) { lock.withLock { copy = new } }
  /// Another copy is the newest one now.
  func clear() { lock.withLock { (copy, halves) = (nil, []) } }
  /// The newest copy is `next` now, or a clip of its own, and only its first half equalled the clip of `half`.
  func pass(_ half: JoinedCopy?, to next: JoinedCopy?) {
    lock.withLock {
      if var half {
        (half.isHalf, half.at) = (true, half.time)
        halves.append(half)
      }
      copy = next
    }
  }
  func takeHalves() -> [JoinedCopy] { lock.withLock { defer { halves = [] }; return halves } }
  func dropFormats(over bytes: Int) {
    func drop(_ copy: inout JoinedCopy) {
      if (copy.formats ?? []).reduce(0, { $0 + ($1.data?.count ?? 0) }) > bytes { copy.formats = nil }
    }
    lock.withLock {
      if copy != nil { drop(&copy!) }
      for index in halves.indices { drop(&halves[index]) }
    }
  }
  var all: [ItemID: Withdrawal] { lock.withLock { waiting } }
  var ids: Set<String> { lock.withLock { Set(waiting.keys.map(\.rawValue)) } }
  func set(_ id: ItemID, _ withdrawal: Withdrawal?) {
    lock.withLock {
      if waiting[id] == nil, withdrawal != nil { count += 1 }
      waiting[id] = withdrawal
    }
  }
  private var count = 0
  var withdrawals: Int { lock.withLock { count } }
}

extension ClipStore {
  /// The start of a note's name for a clip that has to give a copy back; the rest is as for `removalNote`.
  static let withdrawalNote = ".withdraw-"

  /// The clip as it is before a copy joins it. Reads only the data of formats that are private to an app.
  /// One that can't be read keeps no copy from being saved.
  static func joinedCopy(
    _ db: GRDB.Database, _ clip: String, at time: Double, before row: Row, misdated: [(id: String, place: Double)], blobs: BlobStore
  ) -> JoinedCopy {
    let formats = try? Row.fetchAll(db, sql: "SELECT ord, pasteboardItem, type FROM representation WHERE itemId = ? ORDER BY ord", arguments: [clip])
      .map { format in
        let ord: Int = format["ord"], type: String = format["type"]
        var data: Data?
        if RepresentationKind(type) == .unknown,
           let own = try Row.fetchOne(db, sql: "SELECT data, blobHash FROM representation WHERE itemId = ? AND ord = ?", arguments: [clip, ord]) {
          // Copied, not mapped: its file goes with the join.
          data = try (own["blobHash"] as String?).map { try blobs.read($0).withUnsafeBytes { Data($0) } } ?? own["data"]
        }
        return JoinedCopy.Format(ord: ord, item: format["pasteboardItem"], type: type, data: data)
      }
    let index = misdated.firstIndex { $0.id == clip }
    return JoinedCopy(clip: clip, at: time, time: row["lastCopiedAt"], app: row["sourceApp"], formats: formats,
                      place: index.map { ($0, misdated[$0].place) })
  }

  /// How often a clip had to give a secret copy back. Take it before a `writePlan` that isn't written at
  /// once: if it is another one by then, the plan can hold what is gone from the clip.
  public var withdrawals: Int { joins.withdrawals }

  /// The last timed look at the newest copy is over. A late mark can still show before a write by Orbit, so
  /// what the copy did stays known, but not formats that would take up memory until the next copy.
  public func endLook() { joins.dropFormats(over: 65_536) }

  /// The newest copy joined `clip` and turned out to be secret: the clip is as it was before. If the store
  /// refuses, the clip stays hidden everywhere until `finishRemovals`, or the next launch, gets through.
  func withdraw(from clip: ItemID, at date: Date) {
    guard var copy = joins.newest, copy.clip == clip.rawValue else { return }
    let time = date.timeIntervalSince1970
    if copy.at == time {
      forgetHalf(of: clip)
      joins.set(nil)
      joins.set(clip, .init(copy: copy))
    } else {
      // The clip was copied again since. It gives back one copy, and what it had before the later one was the secret's.
      copy.formats = nil
      joins.set(copy)
      joins.set(clip, .init(copy: JoinedCopy(clip: copy.clip, at: time, time: copy.time, app: copy.app, formats: nil, place: nil)))
    }
    hiddenChanged()
    finishWithdrawals()
  }

  /// The newest copy turned out to be secret, whatever became of it: a clip that only its first half equalled
  /// has formats of it too.
  func withdrawHalves() {
    let halves = joins.takeHalves()
    guard !halves.isEmpty else { return }
    for half in halves { joins.set(ItemID(half.clip), .init(copy: half)) }
    hiddenChanged()
    finishWithdrawals()
  }

  func finishWithdrawals() {
    for (clip, var withdrawal) in joins.all {
      do {
        try giveBack(withdrawal.copy, from: clip)
        joins.set(clip, nil)
        hiddenChanged()
        try? FileManager.default.removeItem(at: withdrawalURL(clip))
      } catch {
        if !withdrawal.isNoted {
          withdrawal.isNoted = noteWithdrawal(from: clip)
        }
        joins.set(clip, withdrawal)
      }
    }
  }

  /// At launch: what an earlier one couldn't give back. If the store still refuses, the clips are hidden.
  func resumeWithdrawals() {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    let clips = names.filter { $0.hasPrefix(Self.withdrawalNote) }.map { ItemID(String($0.dropFirst(Self.withdrawalNote.count))) }
    guard !clips.isEmpty else { return }
    for clip in clips { joins.set(clip, .init(isNoted: true)) }
    finishWithdrawals()
  }

  func withdrawalURL(_ id: ItemID) -> URL { directory.appendingPathComponent(Self.withdrawalNote + id.rawValue) }

  func noteWithdrawal(from id: ItemID) -> Bool {
    FileManager.default.createFile(atPath: withdrawalURL(id).path, contents: nil, attributes: [.posixPermissions: 0o600])
  }

  /// One write. Without `copy`, or without its formats, every private format goes: which of them the clip had
  /// before isn't known any more.
  private func giveBack(_ copy: JoinedCopy?, from clip: ItemID) throws {
    let id = clip.rawValue
    var staged: [Int: BlobStore.Staged] = [:]
    defer { staged.values.forEach(blobs.discard) }
    for format in copy?.formats ?? [] {
      if let data = format.data, data.count > BlobStore.inlineLimit { staged[format.ord] = try blobs.stage(data) }
    }
    let files: [String] = try db.write { db in
      guard let date = try Double.fetchOne(db, sql: "SELECT lastCopiedAt FROM item WHERE id = ?", arguments: [id]) else { return [] }
      if copy?.isHalf != true {
        try db.execute(sql: "UPDATE item SET numberOfCopies = MAX(1, numberOfCopies - 1) WHERE id = ?", arguments: [id])
      }
      // Copied again since: its time, app and formats are those of the later copy.
      if let copy, date != copy.at { return [] }
      let files = try Self.blobHashes(db, itemID: id)
      for row in try Row.fetchAll(db, sql: "SELECT ord, type FROM representation WHERE itemId = ?", arguments: [id])
      where RepresentationKind(row["type"]) == .unknown {
        try db.execute(sql: "DELETE FROM representation WHERE itemId = ? AND ord = ?", arguments: [id, row["ord"] as Int])
      }
      guard let copy else { return files }
      if !copy.isHalf {
        try db.execute(sql: "UPDATE item SET lastCopiedAt = ?, sourceApp = ? WHERE id = ?", arguments: [copy.time, copy.app, id])
        try keepMisdated(db, misdated, copy.givingBack(misdated))
      }
      guard let formats = copy.formats else { return files }
      // Out of the way first: the copy can have had the same formats in another order.
      try db.execute(sql: "UPDATE representation SET ord = -1 - ord WHERE itemId = ?", arguments: [id])
      for format in formats {
        if let data = format.data {
          let file = staged[format.ord]
          if let file { try blobs.publish(file, data: data) }
          try db.execute(sql: "INSERT INTO representation (itemId, ord, pasteboardItem, type, data, blobHash) VALUES (?, ?, ?, ?, ?, ?)",
                         arguments: [id, format.ord, format.item, format.type, file == nil ? data : Data(), file?.hash])
        } else {
          try db.execute(sql: "UPDATE representation SET ord = ? WHERE itemId = ? AND pasteboardItem = ? AND type = ?",
                         arguments: [format.ord, id, format.item, format.type])
        }
      }
      return files
    }
    removeUnreferenced(files)
    checkpointAfterRemoval()
  }
}
