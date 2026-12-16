import Foundation
import GRDB

extension Settings {
  /// The app rule for one source; nil means the app is unknown.
  func permitsCapture(from app: String?) -> Bool {
    guard let app else { return !ignoreAllAppsExceptListed }
    let listed = ignoredApps.contains(app)
    return ignoreAllAppsExceptListed ? listed : !listed
  }
}

/// ClipCore's single public entry point (test seam 1 in SPEC.md).
///
/// Walking-skeleton scope: capture policy (marker, ignored-type, pause, app checks),
/// capped representations, content-addressed blobs, own-write detection, paged
/// reads, thumbnails and pasteboard write plans. Later slices still throw
/// `ClipCoreError.notImplemented` naming its features.json entry. Never replace a
/// throw with a fake return value to turn a test green.
///
/// Thread-safety: the database queue serializes all access; settings and own-write
/// state are guarded by a lock. Safe to call from any thread.
public final class ClipStore: @unchecked Sendable {
  public let directory: URL
  internal let db: DatabaseQueue
  internal let blobs: BlobStore
  private let thumbnailQueue = DispatchQueue(label: "com.sunnybagal.orbit.thumbnails", qos: .utility)
  private let thumbnailGenerator: @Sendable (URL) -> Data?
  private let lock = NSLock()
  private var _settings: Settings
  private let regexFilter: RegexFilter
  private var lastOwnWrite: (itemID: ItemID, changeCount: Int)?
  private var _lastDropped: [DroppedRepresentation] = []
  private var erasureCheckpointPending = false
  /// The item Orbit most recently planned or recorded a pasteboard write for. With the
  /// item-id marker on the type list, this identifies the own write without reading it.
  private var lastWrittenItemID: ItemID?
  private var queuedThumbnails: [String] = []
  private var inFlightThumbnail: String?
  private var failedThumbnails: Set<String> = []
  private var singleDeleteHandler: (@Sendable () -> Void)?
  private var thumbnailWaiters: [String: [ThumbnailWaiter]] = [:]
  /// Bit 2 of `PRAGMA user_version` (bit 0 = SearchIndex rebuild, bit 1 = reserved).
  private static let pendingDeleteVersionBit = 4
  /// Staged Library deletes awaiting the undo window, keyed by staging token.
  private var pendingDeleteTokens: [Int: Set<String>] = [:]
  private var nextPendingDeleteToken = 0
  private var pendingDeleteVersion = 0

  public var settings: Settings { lock.withLock { _settings } }
  public var hasPendingDeletes: Bool { lock.withLock { !pendingDeleteTokens.isEmpty } }
  public var pendingDeleteIDs: Set<ItemID> {
    lock.withLock {
      var all = Set<ItemID>()
      for ids in pendingDeleteTokens.values {
        for raw in ids { all.insert(ItemID(raw)) }
      }
      return all
    }
  }

  internal func pendingDeleteSnapshot() -> (ids: [String], version: Int) {
    lock.withLock {
      guard !pendingDeleteTokens.isEmpty else { return ([], pendingDeleteVersion) }
      var all = Set<String>()
      for ids in pendingDeleteTokens.values { all.formUnion(ids) }
      return (all.sorted(), pendingDeleteVersion)
    }
  }

  internal func isPendingDelete(_ id: ItemID) -> Bool {
    lock.withLock {
      guard !pendingDeleteTokens.isEmpty else { return false }
      return pendingDeleteTokens.values.contains { $0.contains(id.rawValue) }
    }
  }

  internal static func pendingExclusionClause(
    column: String = "id", pending: [String]
  ) -> (sql: String, arguments: StatementArguments)? {
    guard !pending.isEmpty else { return nil }
    let placeholders = Array(repeating: "?", count: pending.count).joined(separator: ", ")
    return ("\(column) NOT IN (\(placeholders))", StatementArguments(pending))
  }

  /// Opens (or creates) the store in `directory`.
  public convenience init(directory: URL, settings: Settings = Settings()) throws {
    try self.init(directory: directory, settings: settings, thumbnailGenerator: ImageProcessor.thumbnail(from:))
  }

  init(
    directory: URL,
    settings: Settings = Settings(),
    thumbnailGenerator: @escaping @Sendable (URL) -> Data?
  ) throws {
    self.directory = directory
    self._settings = settings
    self.thumbnailGenerator = thumbnailGenerator
    self.regexFilter = RegexFilter(rules: settings.regexRules)
    try Self.prepareDataFolder(directory, excludeFromBackup: settings.excludeFromBackup)
    blobs = try BlobStore(directory: directory)
    let dbURL = directory.appendingPathComponent("orbit.sqlite")
    db = try Schema.makeQueue(at: dbURL, blobs: blobs)
    try recoverStagedDeletesOnLaunch()
    _ = try sweepOrphans()
  }

  /// At-rest privacy for the data folder (SPEC: F027): owner-only, never indexed by
  /// Spotlight, excluded from Time Machine unless the user opts back in.
  static func prepareDataFolder(_ directory: URL, excludeFromBackup: Bool) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let neverIndex = directory.appendingPathComponent(".metadata_never_index")
    if !fm.fileExists(atPath: neverIndex.path) {
      fm.createFile(atPath: neverIndex.path, contents: Data(), attributes: [.posixPermissions: 0o600])
    }
    try setBackupExclusion(excludeFromBackup, at: directory)
  }

  private static func setBackupExclusion(_ excluded: Bool, at directory: URL) throws {
    var directory = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = excluded
    try directory.setResourceValues(values)
  }

  public func update(settings: Settings) {
    try? update(settings: { $0 = settings })
  }

  /// Apply a partial settings edit without replacing capture state changed by another caller.
  public func update(settings edit: (inout Settings) -> Void) throws {
    try lock.withLock {
      var updated = _settings
      edit(&updated)
      if updated.excludeFromBackup != _settings.excludeFromBackup {
        try Self.setBackupExclusion(updated.excludeFromBackup, at: directory)
      }
      if updated.regexRules != _settings.regexRules {
        regexFilter.update(rules: updated.regexRules)
      }
      _settings = updated
    }
  }

  // MARK: Capture

  /// Capture one pasteboard change. Never needs the main thread.
  ///
  /// Order matters: every decision that can be made from the type list is made
  /// before any `data(forType:)` call (SPEC capture pipeline 2–3).
  public func ingest(_ snapshot: any PasteboardSnapshot, context: CaptureContext) throws -> IngestOutcome {
    try ingest(snapshot, context: context, skipExistingHash: false) ?? .skipped(.noUsableRepresentation)
  }

  /// Captures the current pasteboard once at app launch without duplicating or bumping
  /// timestamps/counts when the same allow-listed content is already stored.
  /// Returns `nil` when the content is already present, unhashed, or an own write.
  public func ingestInitial(_ snapshot: any PasteboardSnapshot, context: CaptureContext) throws -> IngestOutcome? {
    try ingest(snapshot, context: context, skipExistingHash: true)
  }

  private func ingest(
    _ snapshot: any PasteboardSnapshot,
    context: CaptureContext,
    skipExistingHash: Bool
  ) throws -> IngestOutcome? {
    let types = snapshot.allTypes
    lock.withLock { _lastDropped = [] }

    // 2. Own write: marker on the type list, or the recorded changeCount. Nothing is read.
    switch ownWrite(snapshot: snapshot, types: types) {
    case .item(let ownID):
      if skipExistingHash { return nil }
      guard try exists(ownID) else { return .skipped(.ownWriteUnknownItem) }
      try touch(ownID, at: context.now)
      return .ownWriteTouched(ownID)
    case .unknownItem:
      return skipExistingHash ? nil : .skipped(.ownWriteUnknownItem)
    case .notOwnWrite:
      break
    }

    // 3. Skip checks on the type list only.
    if types.contains(PasteboardTypes.concealed) { return .skipped(.concealed) }
    if types.contains(PasteboardTypes.transient) { return .skipped(.transient) }
    if types.contains(PasteboardTypes.autoGenerated) { return .skipped(.autoGenerated) }
    let current = settings
    if !types.isDisjoint(with: current.ignoredTypes) { return .skipped(.ignoredType) }
    if current.paused { return .skipped(.paused) }
    if current.ignoreNextCopy {
      if !skipExistingHash {
        // A drop may have spent it since `current` was read; then this copy is captured.
        let consumed = lock.withLock {
          guard _settings.ignoreNextCopy else { return false }
          _settings.ignoreNextCopy = false
          return true
        }
        if consumed { return .skipped(.ignoreNext) }
      } else {
        return .skipped(.ignoreNext)
      }
    }
    // App check: source markers (app bundle IDs, not content) win over the frontmost app. One
    // denied source anywhere rejects the whole batch; the first usable one names the item.
    var sourceApp: String?
    for item in snapshot.items where item.types.contains(PasteboardTypes.source) {
      guard let bytes = item.data(forType: PasteboardTypes.source),
            let app = String(data: bytes, encoding: .utf8), !app.isEmpty else { continue }
      guard current.permitsCapture(from: app) else { return .skipped(.ignoredApp) }
      if sourceApp == nil { sourceApp = app }
    }
    if sourceApp == nil {
      sourceApp = context.frontmostAppBundleID
      guard current.permitsCapture(from: sourceApp) else { return .skipped(.ignoredApp) }
    }

    // 4–5. Choose representations, capping each as it is read. Multiple pasteboard items
    // merge into one history item, keyed by (pasteboardItem, type). Deny-listed types,
    // markers, and unchosen images are never read.
    let chosenImage = RepresentationKind.imageTypes.first(where: types.contains)
    var readImage = false
    var representations: [(item: Int, type: String, data: Data)] = []
    var dropped: [DroppedRepresentation] = []
    var unknownBytes = 0
    for (index, item) in snapshot.items.enumerated() {
      var seenTypes: Set<String> = []
      for type in item.types where seenTypes.insert(type).inserted {
        let kind = RepresentationKind(type, allTypes: types)
        switch kind {
        case .marker:
          continue
        case .denyListed:
          dropped.append(DroppedRepresentation(type: type, byteCount: nil, reason: .denyListed))
          continue
        case .allowListed, .unknown:
          break
        }
        if RepresentationKind.imageTypes.contains(type) {
          guard type == chosenImage, !readImage else { continue }
          readImage = true
        }
        guard let data = item.data(forType: type), !data.isEmpty else { continue }
        let typeCap = kind == .unknown ? RepresentationKind.unknownTypeCap : RepresentationKind.allowListedCap
        if data.count > typeCap {
          dropped.append(DroppedRepresentation(type: type, byteCount: data.count, reason: .overTypeCap))
          continue
        }
        if kind == .unknown {
          guard unknownBytes + data.count <= RepresentationKind.unknownItemCap else {
            dropped.append(DroppedRepresentation(type: type, byteCount: data.count, reason: .overItemCap))
            continue
          }
          unknownBytes += data.count
        }
        representations.append((index, type, data))
      }
    }
    // Source, text, files, the chosen image and unknown data have all been read.
    // A changed pasteboard must not publish a blob or enter the dedup lookup.
    lock.withLock { _lastDropped = dropped }
    guard snapshot.currentChangeCount == snapshot.changeCount else { return .skipped(.changedDuringCapture) }

    var image: ImageProcessor.Image?
    if let chosenImage, let index = representations.firstIndex(where: { $0.type == chosenImage }) {
      let original = representations.remove(at: index)
      if let preparedImage = ImageProcessor.prepare(type: chosenImage, data: original.data) {
        if preparedImage.data.count <= RepresentationKind.allowListedCap {
          image = preparedImage
          representations.insert((original.item, preparedImage.type, preparedImage.data), at: index)
        } else {
          dropped.append(DroppedRepresentation(type: chosenImage, byteCount: preparedImage.data.count, reason: .overTypeCap))
          lock.withLock { _lastDropped = dropped }
        }
      } else {
        dropped.append(DroppedRepresentation(type: chosenImage, byteCount: original.data.count, reason: .conversionFailed))
        lock.withLock { _lastDropped = dropped }
      }
    }
    guard !representations.isEmpty else { return .skipped(.noUsableRepresentation) }

    // 6. Keep images and file references even if the offered text is only whitespace.
    let files = representations.filter { $0.type == PasteboardTypes.fileURL }
    let plainReps = representations.filter { $0.type == PasteboardTypes.plainText }
    let decodedPlainTexts = plainReps.compactMap { String(data: $0.data, encoding: .utf8) }
    let hasRich = representations.contains { $0.type == PasteboardTypes.rtf || $0.type == PasteboardTypes.html }
    if image == nil, files.isEmpty, !hasRich, !plainReps.isEmpty, decodedPlainTexts.count == plainReps.count,
       decodedPlainTexts.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
      return .skipped(.whitespaceOnly)
    }
    if let reason = regexFilter.evaluate(plainTexts: decodedPlainTexts) {
      return .skipped(reason)
    }

    // Unknown-only items have no allow-listed identity and do not share an empty hash.
    let hash = representations.contains { RepresentationKind($0.type) == .allowListed }
      ? ContentHash.of(representations) : nil
    let pending = pendingDeleteSnapshot().ids
    if skipExistingHash {
      guard let hash else { return nil }
      let alreadyStored = try db.read { db in
        var sql = "SELECT EXISTS(SELECT 1 FROM item WHERE contentHash = ?"
        var args: StatementArguments = [hash]
        if let excl = Self.pendingExclusionClause(pending: pending) {
          sql += " AND \(excl.sql)"
          args += excl.arguments
        }
        sql += ")"
        return try Bool.fetchOne(db, sql: sql, arguments: args) ?? false
      }
      if alreadyStored { return nil }
    }
    let titlePlain = decodedPlainTexts.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      ?? decodedPlainTexts.first
    let title = image?.title ?? Self.fileTitle(files.map(\.data)) ?? Self.title(plain: titlePlain, hasRich: hasRich)
    let panel: Panel = image == nil ? .text : .images
    let searchText = SearchIndex.text(panel: panel, title: title, representations: representations.map { ($0.type, $0.data) })

    // Stage large writes ahead of the database transaction so list reads keep moving.
    var prepared: [PreparedRepresentation] = []
    defer { prepared.compactMap(\.blob).forEach(blobs.discard) }
    for rep in representations {
      let external = RepresentationKind.imageTypes.contains(rep.type) || rep.data.count > BlobStore.inlineLimit
      let blob = external ? try blobs.stage(rep.data) : nil
      prepared.append(PreparedRepresentation(item: rep.item, type: rep.type, data: rep.data, blob: blob))
    }

    let now = context.now.timeIntervalSince1970
    let outcome: IngestOutcome?
    let replaced: [String]
    let discardedRepresentation: Bool
    do {
      (outcome, replaced, discardedRepresentation) = try db.write { db in
        let writePending = pendingDeleteSnapshot().ids
        var lookupSQL = "SELECT id FROM item WHERE contentHash = ?"
        var lookupArgs: StatementArguments = hash.map { [$0] } ?? []
        if let excl = Self.pendingExclusionClause(pending: writePending) {
          lookupSQL += " AND \(excl.sql)"
          lookupArgs += excl.arguments
        }
        lookupSQL += " LIMIT 1"
        if hash != nil, let existing = try String.fetchOne(
          db, sql: lookupSQL, arguments: lookupArgs
        ) {
          if skipExistingHash {
            return (nil, [], false)
          }
          // The newest set replaces the stored one, keeping firstCopiedAt and the pin.
          let old = try Self.blobHashes(db, itemID: existing)
          let discarded = try Self.discardsUnhashedRepresentation(db, itemID: existing, replacingWith: prepared)
          try db.execute(sql: """
            UPDATE item SET panel = ?, title = ?, lastCopiedAt = ?, numberOfCopies = numberOfCopies + 1, sourceApp = ?
            WHERE id = ?
            """, arguments: [panel.rawValue, title, now, sourceApp, existing])
          try db.execute(sql: "DELETE FROM representation WHERE itemId = ?", arguments: [existing])
          try insertRepresentations(db, itemID: existing, prepared)
          try SearchIndex.write(db, itemID: existing, text: searchText)
          return (.merged(ItemID(existing)), old, discarded)
        }
        let id = ItemID(UUID().uuidString)
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies, sourceApp, contentHash)
          VALUES (?, ?, ?, ?, ?, 1, ?, ?)
          """, arguments: [id.rawValue, panel.rawValue, title, now, now, sourceApp, hash])
        try insertRepresentations(db, itemID: id.rawValue, prepared)
        try SearchIndex.write(db, itemID: id.rawValue, text: searchText)
        return (.stored(id), [], false)
      }
    } catch {
      // A failed transaction may have published a complete file before rolling back.
      removeUnreferenced(prepared.compactMap { $0.blob?.hash })
      throw error
    }
    guard let outcome else { return nil }
    removeUnreferenced(replaced)
    if let image, let hash = prepared.first(where: { $0.type == image.type })?.blob?.hash {
      enqueueThumbnail(hash)
    }
    checkpointAfterRemoval(required: discardedRepresentation)
    return outcome
  }

  private struct PreparedRepresentation {
    let item: Int
    let type: String
    let data: Data
    let blob: BlobStore.Staged?
  }

  private struct RepresentationSlot: Hashable {
    let item: Int
    let type: String
  }

  /// The dedup hash accounts for allow-listed payloads. Unknown representations can
  /// change or disappear on a re-copy, and may contain text regardless of their type.
  private static func discardsUnhashedRepresentation(
    _ db: GRDB.Database, itemID: String, replacingWith prepared: [PreparedRepresentation]
  ) throws -> Bool {
    let replacements = Dictionary(uniqueKeysWithValues: prepared.map {
      (RepresentationSlot(item: $0.item, type: $0.type), $0)
    })
    let previous = try Row.fetchCursor(db, sql: """
      SELECT pasteboardItem, type, data, blobHash FROM representation WHERE itemId = ?
      """, arguments: [itemID])
    while let row = try previous.next() {
      let type: String = row["type"]
      guard RepresentationKind(type) == .unknown else { continue }
      guard let replacement = replacements[RepresentationSlot(item: row["pasteboardItem"], type: type)]
      else { return true }
      let oldHash: String? = row["blobHash"]
      if oldHash != replacement.blob?.hash { return true }
      if oldHash == nil, (row["data"] as Data) != replacement.data { return true }
    }
    return false
  }

  private func insertRepresentations(
    _ db: GRDB.Database, itemID: String, _ representations: [PreparedRepresentation]
  ) throws {
    for (ord, rep) in representations.enumerated() {
      if let blob = rep.blob { try blobs.publish(blob, data: rep.data) }
      try db.execute(sql: """
        INSERT INTO representation (itemId, ord, pasteboardItem, type, data, blobHash) VALUES (?, ?, ?, ?, ?, ?)
        """, arguments: [itemID, ord, rep.item, rep.type, rep.blob == nil ? rep.data : Data(), rep.blob?.hash])
    }
  }

  private static func blobHashes(_ db: GRDB.Database, itemID: String) throws -> [String] {
    try String.fetchAll(db, sql: "SELECT DISTINCT blobHash FROM representation WHERE itemId = ? AND blobHash IS NOT NULL",
                        arguments: [itemID])
  }

  /// Called once per file by scans; the prepared statement is reused rather than recompiled.
  private static func blobIsReferenced(_ db: GRDB.Database, hash: String) throws -> Bool {
    let statement = try db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM representation WHERE blobHash = ?)")
    return try Bool.fetchOne(statement, arguments: [hash]) ?? false
  }

  /// Unlink after commit, rechecking references under the writer lock in case a newer
  /// capture reused the hash. A failed unlink leaves an orphan, never a dangling reference.
  private func removeUnreferenced(_ hashes: [String]) {
    guard !hashes.isEmpty else { return }
    try? db.write { db in
      for hash in Set(hashes) where try !Self.blobIsReferenced(db, hash: hash) {
        try? blobs.remove(hash)
      }
    }
  }

  /// Plain-text prefix for the row. Content: shown in the UI, never logged.
  static func title(plain: String?, hasRich: Bool) -> String {
    if let plain, !plain.isEmpty { return String(plain.prefix(1_000)) }
    return hasRich ? "Rich text" : "Clipboard item"
  }

  private static func fileTitle(_ files: [Data]) -> String? {
    guard !files.isEmpty else { return nil }
    let names = files.prefix(8).compactMap { data -> String? in
      guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL,
            !url.lastPathComponent.isEmpty else { return nil }
      return url.lastPathComponent
    }
    if names.isEmpty { return files.count == 1 ? "File" : "\(files.count) files" }
    return String(names.joined(separator: ", ").prefix(1_000))
  }

  private enum OwnWrite { case item(ItemID), unknownItem, notOwnWrite }

  /// Decided from the type list and Orbit's memory only; no `data(forType:)` call.
  private func ownWrite(snapshot: any PasteboardSnapshot, types: Set<String>) -> OwnWrite {
    lock.withLock {
      if types.contains(PasteboardTypes.orbitItemID) {
        // Orbit wrote this. Which item is the one it remembers writing; with nothing
        // remembered (e.g. after a relaunch) the ID is unknown and the write is ignored.
        return lastWrittenItemID.map(OwnWrite.item) ?? .unknownItem
      }
      // Marker stripped by another app: the recorded changeCount still identifies it.
      if let last = lastOwnWrite, last.changeCount == snapshot.changeCount { return .item(last.itemID) }
      return .notOwnWrite
    }
  }

  private func exists(_ id: ItemID) throws -> Bool {
    if isPendingDelete(id) { return false }
    return try db.read { db in
      try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [id.rawValue]) ?? false
    }
  }

  private func touch(_ id: ItemID, at date: Date) throws {
    try db.write { db in
      try db.execute(sql: "UPDATE item SET lastCopiedAt = ? WHERE id = ?",
                     arguments: [date.timeIntervalSince1970, id.rawValue])
    }
  }

  /// Representations dropped by the most recent `ingest` (type and size only).
  public func lastDroppedRepresentations() throws -> [DroppedRepresentation] {
    lock.withLock { _lastDropped }
  }

  /// Tell capture that Orbit just wrote the pasteboard for `itemID`, producing `changeCount`.
  public func recordOwnWrite(itemID: ItemID, changeCount: Int) throws {
    lock.withLock {
      lastOwnWrite = (itemID, changeCount)
      lastWrittenItemID = itemID
    }
  }

  /// Waits for background work started by capture (thumbnails, eviction) to finish.
  public func drainBackgroundWork() async throws {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      thumbnailQueue.async { continuation.resume() }
    }
  }

  public func regexRuleStatus() throws -> [String: RegexRuleStatus] {
    regexFilter.statuses()
  }

  // MARK: Reading

  /// One page of a panel, newest first, keyset-paged on (lastCopiedAt, id). Includes pins.
  public func page(_ panel: Panel, after cursor: PageCursor? = nil, limit: Int = 50) throws -> Page {
    let pending = pendingDeleteSnapshot().ids
    return try db.read { db in
      var sql = "SELECT * FROM item WHERE panel = ?"
      var arguments: StatementArguments = [panel.rawValue]
      if let excl = Self.pendingExclusionClause(pending: pending) {
        sql += " AND \(excl.sql)"
        arguments += excl.arguments
      }
      if let cursor {
        sql += " AND (lastCopiedAt < ? OR (lastCopiedAt = ? AND id < ?))"
        let t = cursor.lastCopiedAt.timeIntervalSince1970
        arguments += [t, t, cursor.id.rawValue]
      }
      sql += " ORDER BY lastCopiedAt DESC, id DESC LIMIT ?"
      arguments += [limit + 1]
      let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
      let pageRows = Array(rows.prefix(limit))
      let items = try pageRows.map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
      let next = rows.count > limit ? items.last.map { PageCursor(lastCopiedAt: $0.lastCopiedAt, id: $0.id) } : nil
      return Page(items: items, next: next)
    }
  }

  /// Fetch a fixed-size display window without loading representations or full titles.
  public func panelDisplayRows(
    _ panel: Panel, startingAt index: Int, neighboring window: PanelDisplayWindow? = nil
  ) throws -> PanelDisplayWindow {
    precondition(index >= 0)
    let pending = pendingDeleteSnapshot()
    return try db.read { db in
      let version = try Self.displayStats(db, panel, excluding: pending.ids, pendingVersion: pending.version).version
      return try Self.displayWindow(db, panel, startingAt: index, version: version, neighboring: window, excluding: pending.ids)
    }
  }

  /// The ID at an absolute index when keyboard navigation jumps outside the window.
  public func panelDisplayID(_ panel: Panel, at index: Int) throws -> ItemID? {
    precondition(index >= 0)
    let pending = pendingDeleteSnapshot().ids
    return try db.read { db in try Self.displayCursor(db, panel, at: index, excluding: pending)?.id }
  }

  public func panelDisplaySnapshot(
    _ panel: Panel, firstVisibleRow: Int, restoring state: PanelReloadState, selectedRowHint: Int? = nil
  ) throws -> PanelDisplaySnapshot {
    let pending = pendingDeleteSnapshot()
    return try db.read { db in
      let stats = try Self.displayStats(db, panel, excluding: pending.ids, pendingVersion: pending.version)
      let selection = try state.selection.flatMap {
        try Self.locateDisplayItem(db, panel, id: $0, near: selectedRowHint ?? firstVisibleRow, count: stats.count, excluding: pending.ids)
      }
      let anchor = try state.firstVisible.flatMap {
        try Self.locateDisplayItem(db, panel, id: $0, near: firstVisibleRow, count: stats.count, excluding: pending.ids)
      }
      let visible = min(max(0, anchor?.index ?? firstVisibleRow), max(0, stats.count - 1))
      let window: PanelDisplayWindow
      if let anchor {
        let before = try Self.newerPreviews(db, panel, than: anchor.cursor, limit: PanelDisplayWindow.leadingBuffer, excluding: pending.ids)
        let after = try Self.olderPreviews(db, panel, from: anchor.cursor, includingCursor: true,
                                           limit: PanelDisplayWindow.capacity - before.count, excluding: pending.ids)
        window = PanelDisplayWindow(panel: panel, version: stats.version, start: visible - before.count,
                                    rows: before + after)
      } else {
        window = try Self.displayWindow(db, panel, startingAt: PanelDisplayWindow.start(near: visible),
                                         version: stats.version, neighboring: nil, excluding: pending.ids)
      }
      let chosen = try selection?.cursor.id ?? window[0]?.id ?? Self.displayCursor(db, panel, at: 0, excluding: pending.ids)?.id
      return PanelDisplaySnapshot(window: window, totalRows: stats.count, selectedID: chosen,
                                  selectedRow: chosen == nil ? nil : selection?.index ?? 0, firstVisibleRow: visible)
    }
  }

  private static func displayStats(
    _ db: GRDB.Database, _ panel: Panel, excluding pending: [String], pendingVersion: Int
  ) throws -> (count: Int, version: Int) {
    let row = try Row.fetchOne(db, sql: "SELECT itemCount, version FROM panel_stats WHERE panel = ?",
                               arguments: [panel.rawValue])
    var count: Int = row?["itemCount"] ?? 0
    let version: Int = (row?["version"] ?? 0) &+ pendingVersion
    if !pending.isEmpty {
      let placeholders = Array(repeating: "?", count: pending.count).joined(separator: ", ")
      let hidden = try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM item WHERE panel = ? AND id IN (\(placeholders))",
        arguments: StatementArguments([panel.rawValue] + pending)
      ) ?? 0
      count = max(0, count - hidden)
    }
    return (count, version)
  }

  private static func displayWindow(
    _ db: GRDB.Database, _ panel: Panel, startingAt index: Int, version: Int,
    neighboring window: PanelDisplayWindow?, excluding pending: [String]
  ) throws -> PanelDisplayWindow {
    let capacity = PanelDisplayWindow.capacity
    let rows: [PanelDisplayRow]
    if index == 0 {
      rows = try olderPreviews(db, panel, from: nil, limit: capacity, excluding: pending)
    } else if let window, window.panel == panel, window.version == version,
              let previous = window[index - 1] {
      rows = try olderPreviews(db, panel, from: previous.cursor, limit: capacity, excluding: pending)
    } else if let window, window.panel == panel, window.version == version,
              let first = window.rows.first, (0..<capacity).contains(window.start - index) {
      let before = try newerPreviews(db, panel, than: first.cursor, limit: window.start - index, excluding: pending)
      rows = before + window.rows.prefix(capacity - before.count)
    } else if let cursor = try displayCursor(db, panel, at: index - 1, excluding: pending) {
      rows = try olderPreviews(db, panel, from: cursor, limit: capacity, excluding: pending)
    } else {
      rows = []
    }
    return PanelDisplayWindow(panel: panel, version: version, start: index, rows: rows)
  }

  private static func olderPreviews(
    _ db: GRDB.Database, _ panel: Panel, from cursor: PageCursor?, includingCursor: Bool = false,
    limit: Int, excluding pending: [String]
  ) throws -> [PanelDisplayRow] {
    var sql = "SELECT id, lastCopiedAt, substr(title, 1, 120) AS preview FROM item WHERE panel = ?"
    var arguments: StatementArguments = [panel.rawValue]
    if let excl = pendingExclusionClause(pending: pending) {
      sql += " AND \(excl.sql)"
      arguments += excl.arguments
    }
    if let cursor {
      sql += includingCursor ? " AND (lastCopiedAt, id) <= (?, ?)" : " AND (lastCopiedAt, id) < (?, ?)"
      arguments += [cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
    }
    sql += " ORDER BY lastCopiedAt DESC, id DESC LIMIT ?"
    arguments += [limit]
    return try Row.fetchAll(db, sql: sql, arguments: arguments).map(displayRow)
  }

  private static func newerPreviews(
    _ db: GRDB.Database, _ panel: Panel, than cursor: PageCursor, limit: Int, excluding pending: [String]
  ) throws -> [PanelDisplayRow] {
    var sql = "SELECT id, lastCopiedAt, substr(title, 1, 120) AS preview FROM item WHERE panel = ? AND (lastCopiedAt, id) > (?, ?)"
    var arguments: StatementArguments = [panel.rawValue, cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
    if let excl = pendingExclusionClause(pending: pending) {
      sql += " AND \(excl.sql)"
      arguments += excl.arguments
    }
    sql += " ORDER BY lastCopiedAt ASC, id ASC LIMIT ?"
    arguments += [limit]
    return try Row.fetchAll(db, sql: sql, arguments: arguments)
      .reversed().map(displayRow)
  }

  private static func displayRow(_ row: Row) -> PanelDisplayRow {
    PanelDisplayRow(cursor: pageCursor(row), title: row["preview"])
  }

  private static func pageCursor(_ row: Row) -> PageCursor {
    PageCursor(lastCopiedAt: Date(timeIntervalSince1970: row["lastCopiedAt"]), id: ItemID(row["id"]))
  }

  /// Absolute jumps seek one key using the covering page index.
  private static func displayCursor(
    _ db: GRDB.Database, _ panel: Panel, at index: Int, excluding pending: [String]
  ) throws -> PageCursor? {
    var sql = "SELECT lastCopiedAt, id FROM item WHERE panel = ?"
    var arguments: StatementArguments = [panel.rawValue]
    if let excl = pendingExclusionClause(pending: pending) {
      sql += " AND \(excl.sql)"
      arguments += excl.arguments
    }
    sql += " ORDER BY lastCopiedAt DESC, id DESC LIMIT 1 OFFSET ?"
    arguments += [index]
    return try Row.fetchOne(db, sql: sql, arguments: arguments).map(pageCursor)
  }

  private static func locateDisplayItem(
    _ db: GRDB.Database, _ panel: Panel, id: ItemID, near index: Int, count: Int, excluding pending: [String]
  ) throws -> (cursor: PageCursor, index: Int)? {
    if pending.contains(id.rawValue) { return nil }
    guard let row = try Row.fetchOne(db, sql: "SELECT id, lastCopiedAt FROM item WHERE panel = ? AND id = ?",
                                     arguments: [panel.rawValue, id.rawValue]) else { return nil }
    let cursor = pageCursor(row)
    // Either direction gives the exact rank. The previous index chooses which
    // end of the covering index to count from.
    let fromOldest = index >= count / 2
    let comparison = fromOldest ? "<" : ">"
    var sql = "SELECT COUNT(*) FROM item WHERE panel = ? AND (lastCopiedAt, id) \(comparison) (?, ?)"
    var arguments: StatementArguments = [panel.rawValue, cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
    if let excl = pendingExclusionClause(pending: pending) {
      sql += " AND \(excl.sql)"
      arguments += excl.arguments
    }
    let distance = try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0
    return (cursor, fromOldest ? count - 1 - distance : distance)
  }

  internal static func types(_ db: GRDB.Database, _ id: String) throws -> [String] {
    try String.fetchAll(db, sql: "SELECT type FROM representation WHERE itemId = ? ORDER BY ord", arguments: [id])
  }

  /// A panel's pins in pin order (oldest pin first unless reordered). Capped, like every
  /// list read; the cap is far above any real pin count.
  public func pins(_ panel: Panel) throws -> [ItemSummary] {
    let pending = pendingDeleteSnapshot().ids
    return try db.read { db in
      var sql = "SELECT * FROM item WHERE panel = ? AND pinOrder IS NOT NULL"
      var args: StatementArguments = [panel.rawValue]
      if let excl = Self.pendingExclusionClause(pending: pending) {
        sql += " AND \(excl.sql)"
        args += excl.arguments
      }
      sql += " ORDER BY pinOrder LIMIT ?"
      args += [SearchIndex.pinLimit]
      return try Row.fetchAll(db, sql: sql, arguments: args)
        .map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
    }
  }

  /// Newest first, keyset-paged; matching pins in their own section (first page only, in
  /// pin order). An empty query matches everything. See `SearchIndex` for the paths.
  public func search(_ query: String, in panel: Panel, after cursor: PageCursor? = nil, limit: Int = 50) throws -> SearchPage {
    let (from, condition, filterArguments) = SearchIndex.Filter(query).clauses
    let pending = pendingDeleteSnapshot().ids
    let pendingClause = Self.pendingExclusionClause(column: "item.id", pending: pending)
    return try db.read { db in
      var pins: [ItemSummary] = []
      if cursor == nil {
        var pinSQL = "SELECT item.* FROM \(from) WHERE \(condition) AND item.panel = ? AND item.pinOrder IS NOT NULL"
        var pinArgs = filterArguments + [panel.rawValue]
        if let pendingClause {
          pinSQL += " AND \(pendingClause.sql)"
          pinArgs += pendingClause.arguments
        }
        pinSQL += " ORDER BY item.pinOrder LIMIT ?"
        pinArgs += [SearchIndex.pinLimit]
        let rows = try Row.fetchAll(db, sql: pinSQL, arguments: pinArgs)
        pins = try rows.map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
      }
      var sql = "SELECT item.* FROM \(from) WHERE \(condition) AND item.panel = ? AND item.pinOrder IS NULL"
      var arguments = filterArguments + [panel.rawValue]
      if let pendingClause {
        sql += " AND \(pendingClause.sql)"
        arguments += pendingClause.arguments
      }
      if let cursor {
        sql += " AND (item.lastCopiedAt < ? OR (item.lastCopiedAt = ? AND item.id < ?))"
        let t = cursor.lastCopiedAt.timeIntervalSince1970
        arguments += [t, t, cursor.id.rawValue]
      }
      sql += " ORDER BY item.lastCopiedAt DESC, item.id DESC LIMIT ?"
      arguments += [limit + 1]
      let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
      let items = try rows.prefix(limit).map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
      let next = rows.count > limit ? items.last.map { PageCursor(lastCopiedAt: $0.lastCopiedAt, id: $0.id) } : nil
      return SearchPage(pins: pins, unpinned: Page(items: items, next: next))
    }
  }

  /// The nine newest unpinned items across both panels (⌘1–9), newest first.
  /// ⌘1–9: the nine newest unpinned items across both panels (SPEC Selection).
  public func quickSlots() throws -> [ItemSummary] {
    try newestUnpinned(limit: 9)
  }

  /// Initial selection when the panels open: newest unpinned item overall, never a pin.
  /// The newest unpinned item overall, never a pin (story 28); nil if there is none.
  public func initialSelection() throws -> ItemSummary? {
    try newestUnpinned(limit: 1).first
  }

  private func newestUnpinned(limit: Int) throws -> [ItemSummary] {
    let pending = pendingDeleteSnapshot().ids
    return try db.read { db in
      var sql = "SELECT * FROM item WHERE pinOrder IS NULL"
      var args: StatementArguments = []
      if let excl = Self.pendingExclusionClause(pending: pending) {
        sql += " AND \(excl.sql)"
        args += excl.arguments
      }
      sql += " ORDER BY lastCopiedAt DESC, id DESC LIMIT ?"
      args += [limit]
      return try Row.fetchAll(db, sql: sql, arguments: args)
        .map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
    }
  }

  public func summary(_ id: ItemID) throws -> ItemSummary {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    return try db.read { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT * FROM item WHERE id = ?", arguments: [id.rawValue]) else {
        throw ClipCoreError.unknownItem(id)
      }
      return ItemSummary(row: row, representationTypes: try Self.types(db, id.rawValue))
    }
  }

  public func representations(_ id: ItemID) throws -> [Representation] {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    return try db.read { db in
      try storedRepresentations(db, itemID: id).map { Representation(type: $0.type, data: $0.data) }
    }
  }

  public enum ThumbnailLookup: Sendable, Equatable {
    case ready(URL)
    case pending
    case unavailable
  }

  private final class ThumbnailWaiter: @unchecked Sendable {
    var continuation: CheckedContinuation<URL?, Never>?
    var settled = false
  }

  /// Current state of an image item's on-disk thumbnail. Enqueues recovery at most once
  /// if missing and not previously failed; never blocks on thumbnail generation.
  public func thumbnailLookup(_ id: ItemID) throws -> ThumbnailLookup {
    if isPendingDelete(id) { return .unavailable }
    guard let hash = try imageBlobHash(for: id), BlobStore.isHash(hash) else { return .unavailable }
    let url = blobs.thumbnailURL(hash)
    if blobs.exists(url) { return .ready(url) }
    // Recover a preview if an earlier process exited before it could publish it,
    // unless generation already failed for this blob in the current session.
    let (status, shouldDispatch): (ThumbnailLookup, Bool) = lock.withLock {
      if blobs.exists(url) { return (.ready(url), false) }
      if failedThumbnails.contains(hash) { return (.unavailable, false) }
      let dispatch = enqueueThumbnailLocked(hash, prioritize: false)
      return (.pending, dispatch)
    }
    if shouldDispatch {
      thumbnailQueue.async { [self] in self.processNextThumbnail() }
    }
    return status
  }

  /// On-disk thumbnail for an image item, once generated.
  public func thumbnailURL(_ id: ItemID) throws -> URL? {
    if case .ready(let url) = try thumbnailLookup(id) { return url }
    return nil
  }

  /// Waits for a single item's thumbnail to finish generating, prioritizing it ahead of
  /// queued burst work. Returns immediately if already on disk, previously failed, or not an image.
  public func waitForThumbnail(_ id: ItemID) async throws -> URL? {
    if isPendingDelete(id) { return nil }
    guard let hash = try imageBlobHash(for: id), BlobStore.isHash(hash) else { return nil }
    let url = blobs.thumbnailURL(hash)
    if blobs.exists(url) { return url }

    let waiter = ThumbnailWaiter()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
        let action: (resume: Bool, url: URL?, dispatch: Bool) = lock.withLock {
          if waiter.settled {
            return (true, nil, false)
          }
          if blobs.exists(url) {
            waiter.settled = true
            return (true, url, false)
          }
          if failedThumbnails.contains(hash) {
            waiter.settled = true
            return (true, nil, false)
          }
          let dispatch = enqueueThumbnailLocked(hash, prioritize: true)
          waiter.continuation = continuation
          thumbnailWaiters[hash, default: []].append(waiter)
          return (false, nil, dispatch)
        }
        if action.dispatch {
          thumbnailQueue.async { [self] in self.processNextThumbnail() }
        }
        if action.resume {
          continuation.resume(returning: action.url)
        }
      }
    } onCancel: {
      let continuation: CheckedContinuation<URL?, Never>? = lock.withLock {
        guard !waiter.settled else { return nil }
        waiter.settled = true
        let cont = waiter.continuation
        waiter.continuation = nil
        if var list = thumbnailWaiters[hash] {
          list.removeAll { $0 === waiter }
          if list.isEmpty {
            thumbnailWaiters.removeValue(forKey: hash)
          } else {
            thumbnailWaiters[hash] = list
          }
        }
        return cont
      }
      continuation?.resume(returning: nil)
    }
  }

  private func imageBlobHash(for id: ItemID) throws -> String? {
    try db.read { db in
      try String.fetchOne(db, sql: """
        SELECT blobHash FROM representation
        WHERE itemId = ? AND blobHash IS NOT NULL AND type IN (\(Self.imageTypePlaceholders))
        LIMIT 1
        """, arguments: StatementArguments([id.rawValue] + RepresentationKind.imageTypes))
    }
  }

  private static func isImageBlobReferenced(_ db: GRDB.Database, hash: String) throws -> Bool {
    try Bool.fetchOne(db, sql: """
      SELECT EXISTS(SELECT 1 FROM representation WHERE blobHash = ? AND type IN (\(Self.imageTypePlaceholders)))
      """, arguments: StatementArguments([hash] + RepresentationKind.imageTypes)) ?? false
  }

  private static var imageTypePlaceholders: String {
    Array(repeating: "?", count: RepresentationKind.imageTypes.count).joined(separator: ", ")
  }

  private func enqueueThumbnail(_ hash: String, prioritize: Bool = false) {
    let shouldDispatch = lock.withLock {
      enqueueThumbnailLocked(hash, prioritize: prioritize)
    }
    if shouldDispatch {
      thumbnailQueue.async { [self] in self.processNextThumbnail() }
    }
  }

  private func enqueueThumbnailLocked(_ hash: String, prioritize: Bool) -> Bool {
    guard !failedThumbnails.contains(hash), inFlightThumbnail != hash else { return false }
    if let existing = queuedThumbnails.firstIndex(of: hash) {
      if prioritize, existing != 0 {
        queuedThumbnails.remove(at: existing)
        queuedThumbnails.insert(hash, at: 0)
      }
      return false
    }
    if prioritize {
      queuedThumbnails.insert(hash, at: 0)
    } else {
      queuedThumbnails.append(hash)
    }
    return true
  }

  private func processNextThumbnail() {
    guard let hash = lock.withLock({ () -> String? in
      guard !queuedThumbnails.isEmpty else { return nil }
      let next = queuedThumbnails.removeFirst()
      inFlightThumbnail = next
      return next
    }) else { return }

    let (result, failed) = autoreleasepool { () -> (URL?, Bool) in
      let url = blobs.thumbnailURL(hash)
      if blobs.exists(url) { return (url, false) }
      let payload = blobs.payloadURL(hash)
      if let thumbnail = thumbnailGenerator(payload) {
        let stored = (try? db.write { db in
          guard try Self.isImageBlobReferenced(db, hash: hash) else { return false }
          try blobs.storeThumbnail(thumbnail, for: hash)
          return true
        }) ?? false
        return (stored && blobs.exists(url) ? url : nil, false)
      }
      // Mark failed if the payload or an image reference still exists so repeated panel opens
      // don't re-decode an unreadable image. A concurrently deleted item doesn't poison its hash.
      let stillNeeded = blobs.exists(payload) || ((try? db.read { db in
        try Self.isImageBlobReferenced(db, hash: hash)
      }) ?? false)
      return (nil, stillNeeded)
    }

    let waiters: [CheckedContinuation<URL?, Never>] = lock.withLock {
      inFlightThumbnail = nil
      if failed { failedThumbnails.insert(hash) }
      let pending = thumbnailWaiters.removeValue(forKey: hash) ?? []
      return pending.compactMap { waiter in
        guard !waiter.settled else { return nil }
        waiter.settled = true
        let cont = waiter.continuation
        waiter.continuation = nil
        return cont
      }
    }
    for continuation in waiters {
      continuation.resume(returning: result)
    }
  }

  // MARK: Mutations

  /// Pin storage only (issue 19). Reordering, the pin list and quick slots come with F038.
  public func pin(_ id: ItemID) throws {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    try db.write { db in
      guard try Self.itemExists(db, id) else { throw ClipCoreError.unknownItem(id) }
      try db.execute(
        sql: "UPDATE item SET pinOrder = (SELECT COALESCE(MAX(pinOrder), 0) + 1 FROM item) WHERE id = ? AND pinOrder IS NULL",
        arguments: [id.rawValue])
    }
  }

  public func unpin(_ id: ItemID) throws {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    try db.write { db in
      guard try Self.itemExists(db, id) else { throw ClipCoreError.unknownItem(id) }
      try db.execute(sql: "UPDATE item SET pinOrder = NULL WHERE id = ?", arguments: [id.rawValue])
    }
  }

  private static func itemExists(_ db: GRDB.Database, _ id: ItemID) throws -> Bool {
    try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [id.rawValue]) ?? false
  }
  /// Moves a pin `offset` places within its panel's list (negative = up), clamped at the
  /// ends. The panel's existing pin orders are reassigned in the new sequence, so the
  /// other panel's pins don't move. An unpinned item is left alone.
  public func movePin(_ id: ItemID, by offset: Int) throws {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    let pending = pendingDeleteSnapshot().ids
    try db.write { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT panel, pinOrder FROM item WHERE id = ?", arguments: [id.rawValue])
      else { throw ClipCoreError.unknownItem(id) }
      guard (row["pinOrder"] as Int?) != nil else { return }
      var sql = "SELECT id, pinOrder FROM item WHERE panel = ? AND pinOrder IS NOT NULL"
      var args: StatementArguments = [row["panel"] as String]
      if let excl = Self.pendingExclusionClause(pending: pending) {
        sql += " AND \(excl.sql)"
        args += excl.arguments
      }
      sql += " ORDER BY pinOrder LIMIT ?"
      args += [SearchIndex.pinLimit]
      let pinned = try Row.fetchAll(db, sql: sql, arguments: args)
      var ids: [String] = pinned.map { $0["id"] }
      let orders: [Int] = pinned.map { $0["pinOrder"] }
      guard let from = ids.firstIndex(of: id.rawValue) else { return }
      let to = min(max(from + offset, 0), ids.count - 1)
      guard to != from else { return }
      ids.insert(ids.remove(at: from), at: to)
      for (itemID, order) in zip(ids, orders) {
        try db.execute(sql: "UPDATE item SET pinOrder = ? WHERE id = ?", arguments: [order, itemID])
      }
    }
  }

  // MARK: Crash-safe pending delete (Library undo window)

  /// Immediately hides `ids` from every read, search, panel, Library, and paste surface in
  /// memory without blocking the caller on SQLite. Follow with `persistStagedDelete(token:)`
  /// so a crash during the undo window still commits the delete on relaunch.
  public func beginStagingDelete(_ ids: [ItemID]) -> Int {
    let rawIDs = Set(ids.map(\.rawValue))
    return lock.withLock {
      nextPendingDeleteToken += 1
      let token = nextPendingDeleteToken
      if !rawIDs.isEmpty {
        pendingDeleteTokens[token] = rawIDs
        pendingDeleteVersion &+= 1
      }
      return token
    }
  }

  /// Persists a staged delete batch in SQLite (`pending_delete` + `user_version` bit 2) so a
  /// crash mid-window deletes the item(s) on next launch instead of resurrecting them.
  public func persistStagedDelete(token: Int) throws {
    let ids: [String]? = lock.withLock {
      pendingDeleteTokens[token].map { Array($0) }
    }
    guard let ids, !ids.isEmpty else { return }
    try db.write { db in
      // Re-check inside serialized writer in case undo or commit raced before db.write acquired.
      let active: [String]? = lock.withLock { pendingDeleteTokens[token].map { Array($0) } }
      guard let active, !active.isEmpty else { return }
      try Self.ensurePendingDeleteTable(db)
      var stagedAny = false
      for raw in active {
        let present = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [raw]) ?? false
        if present {
          try db.execute(sql: "INSERT OR IGNORE INTO pending_delete (itemID) VALUES (?)", arguments: [raw])
          stagedAny = true
        }
      }
      if stagedAny {
        try Self.setPendingDeleteBit(db, true)
      } else {
        try Self.cleanupPendingDeleteTableIfEmpty(db)
      }
    }
  }

  /// Convenience for staging and persisting in one call (used by ClipCore tests and sync callers).
  @discardableResult
  public func stageDelete(_ ids: [ItemID]) throws -> Int {
    let token = beginStagingDelete(ids)
    do {
      try persistStagedDelete(token: token)
      return token
    } catch {
      lock.withLock {
        if pendingDeleteTokens.removeValue(forKey: token) != nil {
          pendingDeleteVersion &+= 1
        }
      }
      throw error
    }
  }

  /// Cancels a staged delete batch during its undo window, restoring exact original rows
  /// (position, pinOrder, panel, representations, FTS) with zero content copying.
  /// Returns the item IDs that were still present and restored (empty if already committed).
  @discardableResult
  public func undoStagedDelete(token: Int) throws -> [ItemID] {
    let removedIDs: [String] = lock.withLock {
      guard let ids = pendingDeleteTokens.removeValue(forKey: token) else { return [] }
      pendingDeleteVersion &+= 1
      return Array(ids)
    }
    guard !removedIDs.isEmpty else { return [] }
    return try db.write { db in
      let stillStagedElsewhere = lock.withLock { () -> Set<String> in
        var other = Set<String>()
        for ids in pendingDeleteTokens.values { other.formUnion(ids) }
        return other
      }
      let toClear = removedIDs.filter { !stillStagedElsewhere.contains($0) }
      if !toClear.isEmpty, try Self.hasPendingDeleteBit(db) {
        let placeholders = Array(repeating: "?", count: toClear.count).joined(separator: ", ")
        try db.execute(sql: "DELETE FROM pending_delete WHERE itemID IN (\(placeholders))",
                       arguments: StatementArguments(toClear))
        try Self.cleanupPendingDeleteTableIfEmpty(db)
      }
      guard !toClear.isEmpty else { return [] }
      let placeholders = Array(repeating: "?", count: toClear.count).joined(separator: ", ")
      let present = try String.fetchAll(
        db, sql: "SELECT id FROM item WHERE id IN (\(placeholders))",
        arguments: StatementArguments(toClear)
      )
      return present.map(ItemID.init)
    }
  }

  /// Commits a staged delete batch permanently (secure_delete, blob cleanup, FTS rebuild flag,
  /// checkpoint, and `singleDeleteHandler`). Safe no-op if Undo already cancelled `token`.
  @discardableResult
  public func commitStagedDelete(token: Int, onCommit: @Sendable () -> Void = {}) throws -> Bool {
    let (removed, deleted): ([String], Bool) = try db.write { db in
      let ids: [String]? = lock.withLock { pendingDeleteTokens[token].map { Array($0) } }
      guard let ids, !ids.isEmpty else { return ([], false) }
      var hashes: [String] = []
      var deletedAny = false
      for raw in ids {
        hashes.append(contentsOf: try Self.blobHashes(db, itemID: raw))
        try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [raw])
        if db.changesCount > 0 { deletedAny = true }
      }
      if try Self.hasPendingDeleteBit(db) {
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        try db.execute(sql: "DELETE FROM pending_delete WHERE itemID IN (\(placeholders))",
                       arguments: StatementArguments(ids))
        try Self.cleanupPendingDeleteTableIfEmpty(db)
      }
      if deletedAny { try SearchIndex.setRebuildPending(db, true) }
      return (hashes, deletedAny)
    }
    lock.withLock {
      if pendingDeleteTokens.removeValue(forKey: token) != nil {
        pendingDeleteVersion &+= 1
      }
    }
    if deleted { onCommit() }
    if !removed.isEmpty { removeUnreferenced(removed) }
    if deleted {
      checkpointAfterRemoval()
      lock.withLock { singleDeleteHandler }?()
    }
    return deleted
  }

  /// Crash recovery on launch: if the previous process died mid-undo-window (`user_version` bit 2
  /// set), permanently delete every staged item and scrub FTS before returning from `init`.
  private func recoverStagedDeletesOnLaunch() throws {
    let needsRecovery = try db.read(Self.hasPendingDeleteBit)
    guard needsRecovery else { return }
    let (removed, deleted): ([String], Bool) = try db.write { db in
      let tableExists = try Bool.fetchOne(
        db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete')"
      ) ?? false
      var hashes: [String] = []
      var deletedAny = false
      if tableExists {
        let ids = try String.fetchAll(db, sql: "SELECT itemID FROM pending_delete")
        for raw in ids {
          hashes.append(contentsOf: try Self.blobHashes(db, itemID: raw))
          try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [raw])
          if db.changesCount > 0 { deletedAny = true }
        }
        try db.execute(sql: "DROP TABLE IF EXISTS pending_delete")
      }
      try Self.setPendingDeleteBit(db, false)
      if deletedAny { try SearchIndex.setRebuildPending(db, true) }
      return (hashes, deletedAny)
    }
    if !removed.isEmpty { removeUnreferenced(removed) }
    if deleted {
      _ = try rebuildSearchIndexIfPending()
      checkpointAfterRemoval()
    }
  }

  private static func hasPendingDeleteBit(_ db: GRDB.Database) throws -> Bool {
    (try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0) & pendingDeleteVersionBit != 0
  }

  private static func setPendingDeleteBit(_ db: GRDB.Database, _ pending: Bool) throws {
    let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    let updated = pending ? (version | pendingDeleteVersionBit) : (version & ~pendingDeleteVersionBit)
    if updated != version { try db.execute(sql: "PRAGMA user_version = \(updated)") }
  }

  private static func ensurePendingDeleteTable(_ db: GRDB.Database) throws {
    try db.execute(sql: "CREATE TABLE IF NOT EXISTS pending_delete (itemID TEXT NOT NULL PRIMARY KEY)")
  }

  private static func cleanupPendingDeleteTableIfEmpty(_ db: GRDB.Database) throws {
    let tableExists = try Bool.fetchOne(
      db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete')"
    ) ?? false
    if tableExists {
      let remaining = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_delete") ?? 0
      guard remaining == 0 else { return }
      try db.execute(sql: "DROP TABLE IF EXISTS pending_delete")
    }
    try setPendingDeleteBit(db, false)
  }

  /// Deletes any staged items inside an already-open `db.write` transaction (used by direct
  /// `delete(_:)` and clear/delete-last-hour commands so staged items are never resurrected).
  private func deleteAllStagedLockedInWrite(_ db: GRDB.Database) throws -> (hashes: [String], deleted: Bool) {
    let memoryIDs = pendingDeleteSnapshot().ids
    var allIDs = Set(memoryIDs)
    if try Self.hasPendingDeleteBit(db) {
      let tableExists = try Bool.fetchOne(
        db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete')"
      ) ?? false
      if tableExists {
        let diskIDs = try String.fetchAll(db, sql: "SELECT itemID FROM pending_delete")
        allIDs.formUnion(diskIDs)
        try db.execute(sql: "DROP TABLE IF EXISTS pending_delete")
      }
      try Self.setPendingDeleteBit(db, false)
    }
    guard !allIDs.isEmpty else { return ([], false) }
    var hashes: [String] = []
    var deletedAny = false
    for raw in allIDs {
      hashes.append(contentsOf: try Self.blobHashes(db, itemID: raw))
      try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [raw])
      if db.changesCount > 0 { deletedAny = true }
    }
    return (hashes, deletedAny)
  }

  /// The search index keeps the item's terms until a batched rewrite (owner decision
  /// 2026-12-15): the delete persists a "rebuild pending" flag in its own transaction, then
  /// tells the handler set with `setSingleDeleteHandler`, which schedules the rewrite.
  /// `onCommit` runs on the deleting thread after the transaction, before blob cleanup.
  public func delete(_ id: ItemID, onCommit: @Sendable () -> Void = {}) throws {
    let (removed, deleted) = try db.write { db in
      var hashes = try Self.blobHashes(db, itemID: id.rawValue)
      try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [id.rawValue])
      var deleted = db.changesCount > 0
      let staged = try deleteAllStagedLockedInWrite(db)
      hashes.append(contentsOf: staged.hashes)
      if staged.deleted { deleted = true }
      if deleted { try SearchIndex.setRebuildPending(db, true) }
      return (hashes, deleted)
    }
    lock.withLock {
      if !pendingDeleteTokens.isEmpty {
        pendingDeleteTokens.removeAll()
        pendingDeleteVersion &+= 1
      }
    }
    if deleted { onCommit() }
    removeUnreferenced(removed)
    checkpointAfterRemoval()
    if deleted { lock.withLock { singleDeleteHandler }?() }
  }

  /// Called after each committed single delete, on the deleting thread.
  public func setSingleDeleteHandler(_ handler: (@Sendable () -> Void)?) {
    lock.withLock { singleDeleteHandler = handler }
  }

  /// Whether a single delete is still waiting for its index rewrite (persisted).
  public func isSearchRebuildPending() throws -> Bool {
    try db.read(SearchIndex.isRebuildPending)
  }

  /// Rewrites the search index if a single delete left the flag set, and clears the flag in
  /// the same transaction. A failure leaves both as they were. Returns whether it rewrote.
  @discardableResult
  public func rebuildSearchIndexIfPending() throws -> Bool {
    guard try isSearchRebuildPending() else { return false }
    let rewrote = try db.write { db in
      guard try SearchIndex.isRebuildPending(db) else { return false }
      try SearchIndex.optimize(db)
      try SearchIndex.setRebuildPending(db, false)
      return true
    }
    if rewrote { checkpointAfterRemoval() }
    return rewrote
  }

  /// Run after a committed Delete Last Hour or clear, on the caller's queue: the app calls
  /// these off the main thread. The trigger only marks the index rows deleted; the rewrite
  /// takes their terms out of the index segments, at about the cost of one copy of the
  /// index, and also settles a pending single-delete rewrite. Capture and retention never
  /// run it.
  private func removeDeletedSearchTerms(deleted: Bool) throws {
    try db.write { db in
      guard try deleted || SearchIndex.isRebuildPending(db) else { return }
      try SearchIndex.optimize(db)
      try SearchIndex.setRebuildPending(db, false)
    }
  }

  /// Run after a committed removal so secure-deleted pages replace older WAL frames.
  /// The queue serializes one connection, so contention comes from a separate connection.
  /// Keep an unsuccessful checkpoint pending for the next write after the committed result.
  @discardableResult
  private func checkpointAfterRemoval(required: Bool = true) -> Bool {
    let pending = lock.withLock {
      if required { erasureCheckpointPending = true }
      return erasureCheckpointPending
    }
    guard pending else { return true }
    return db.writeWithoutTransaction { db in
      // Another writer may have already checkpointed while this call was queued.
      guard lock.withLock({ erasureCheckpointPending }) else { return true }
      guard (try? db.checkpoint(.truncate)) != nil else { return false }
      lock.withLock { erasureCheckpointPending = false }
      return true
    }
  }

  public func clearHistory() throws { try clear(preservingPins: true) }
  public func clearAll() throws { try clear(preservingPins: false) }

  /// Same clear and cleanup ordering as `clearAll`, but distinguishes a rewrite-only failure
  /// so quit can check whether its existing final drain repaired that failure before replying.
  public func clearAllForQuit() throws {
    try clear(preservingPins: false, reportRewriteFailure: true)
  }

  /// Removes every unpinned item last copied in the hour ending at `instant`, both ends
  /// included. An older item copied again in that hour goes as a whole. Pins and items dated
  /// after `instant` stay. The caller fixes `instant` once; pins and copy times are read in
  /// the serialized write, so anything committed before it counts.
  ///
  /// This is not a capture barrier: a copy still being captured can be stored afterwards.
  /// Like the clears above, it can throw after the items are gone if a file can't be removed.
  public func deleteLastHour(endingAt instant: Date) throws {
    try clear(preservingPins: true, hourEnding: instant.timeIntervalSince1970)
  }

  private func clear(preservingPins: Bool, hourEnding end: TimeInterval? = nil,
                     reportRewriteFailure: Bool = false) throws {
    let deleted = try db.write { db in
      if let end {
        // Compared as stored (seconds since 1970), so the bounds round like the copy times.
        try db.execute(sql: "DELETE FROM item WHERE pinOrder IS NULL AND lastCopiedAt BETWEEN ? AND ?",
                       arguments: [end - 3_600, end])
      } else {
        try db.execute(sql: preservingPins ? "DELETE FROM item WHERE pinOrder IS NULL" : "DELETE FROM item")
      }
      var deleted = db.changesCount > 0
      // Any staged Library delete (even pinned or older than 1 h) commits permanently here.
      let staged = try deleteAllStagedLockedInWrite(db)
      if staged.deleted { deleted = true }
      // Persisted with the deletion, so a rewrite below that fails is retried at the next launch.
      if deleted { try SearchIndex.setRebuildPending(db, true) }
      return deleted
    }
    lock.withLock {
      if !pendingDeleteTokens.isEmpty {
        pendingDeleteTokens.removeAll()
        pendingDeleteVersion &+= 1
      }
      if !preservingPins {
        failedThumbnails.removeAll()
      }
    }
    defer { checkpointAfterRemoval() }
    // Both cleanups run even if one fails; either error is reported after the commit.
    let rewritten = Result { try removeDeletedSearchTerms(deleted: deleted) }
    _ = try sweepOrphans()
    do { try rewritten.get() }
    catch {
      // Reached only after the sweep succeeded. A transaction or sweep error stays unchanged.
      guard reportRewriteFailure else { throw error }
      throw ClearSearchRewriteFailure(failure: StorageFailure(error))
    }
  }

  // MARK: Retention and storage

  public func evict(now: Date = Date()) throws -> EvictionReport {
    let limits = settings
    let historyLimit = max(0, limits.historyLimit)
    let diskBudget = max(0, limits.diskBudgetBytes)
    let ageCutoff = limits.ageLimit.map { now.timeIntervalSince1970 - max(0, $0) }
    // No orphan sweep here: this runs after every capture, and a sweep holds the writer
    // for a scan of every file. Orphans are swept at launch and on Clear (SPEC pipeline 10).

    var evicted: [ItemID] = []
    let maximumBatch = 128
    while true {
      let batch = try evictOldestUnpinned { db in
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE pinOrder IS NULL") ?? 0
        let excess = max(0, count - historyLimit)
        guard excess < maximumBatch, let ageCutoff else { return min(excess, maximumBatch) }
        let expired = try Int.fetchOne(db, sql: """
          SELECT COUNT(*) FROM (
            SELECT 1 FROM item WHERE pinOrder IS NULL AND lastCopiedAt < ? LIMIT ?
          )
          """, arguments: [ageCutoff, maximumBatch]) ?? 0
        // The count and age rules remove prefixes of the same oldest-first order.
        return max(excess, expired)
      }
      guard !batch.ids.isEmpty else { break }
      evicted.append(contentsOf: batch.ids)
      removeUnreferenced(batch.hashes)
      _ = reclaimStorageAfterEviction()
    }

    var usage = try diskUsage()
    if usage.totalBytes > diskBudget {
      // Free stale WAL frames and unused pages before spending any more history.
      guard reclaimStorageAfterEviction() else {
        return EvictionReport(evictedItems: evicted, usageAfter: try diskUsage())
      }
      usage = try diskUsage()
      while usage.totalBytes > diskBudget {
        // A single large blob can meet the budget. Stop as soon as enough was freed.
        let batch = try evictOldestUnpinned { _ in 1 }
        guard !batch.ids.isEmpty else { break }
        evicted.append(contentsOf: batch.ids)
        removeUnreferenced(batch.hashes)
        let reclaimed = reclaimStorageAfterEviction()
        usage = try diskUsage()
        // A blocked checkpoint still counts in usage; keep the remaining history.
        if !reclaimed { break }
      }
    }
    return EvictionReport(evictedItems: evicted, usageAfter: usage)
  }

  public func sweepOrphans() throws -> Int {
    try db.write { db in
      try blobs.sweepOrphans { hash in try Self.blobIsReferenced(db, hash: hash) }
    }
  }

  private func evictOldestUnpinned(
    limit: (GRDB.Database) throws -> Int
  ) throws -> (ids: [ItemID], hashes: [String]) {
    try db.write { db in
      let limit = try limit(db)
      guard limit > 0 else { return ([], []) }
      let ids = try String.fetchAll(db, sql: """
        SELECT id FROM item WHERE pinOrder IS NULL ORDER BY lastCopiedAt, id LIMIT ?
        """, arguments: [limit])
      guard !ids.isEmpty else { return ([], []) }
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
      let arguments = StatementArguments(ids)
      let hashes = try String.fetchAll(db, sql: """
        SELECT DISTINCT blobHash FROM representation
        WHERE itemId IN (\(placeholders)) AND blobHash IS NOT NULL
        """, arguments: arguments)
      try db.execute(sql: "DELETE FROM item WHERE id IN (\(placeholders))", arguments: arguments)
      return (ids.map(ItemID.init), hashes)
    }
  }

  private func reclaimStorageAfterEviction() -> Bool {
    let vacuumed = db.writeWithoutTransaction { db in
      (try? db.execute(sql: "PRAGMA incremental_vacuum")) != nil
    }
    let checkpointed = checkpointAfterRemoval()
    return vacuumed && checkpointed
  }

  /// Lists the blob folders outside the database queue and checks references in short
  /// batched reads, so panel reads wait for one batch at most, never for the whole scan.
  public func diskUsage() throws -> DiskUsage {
    func bytes(_ file: String) throws -> Int {
      let url = directory.appendingPathComponent(file)
      guard blobs.exists(url) else { return 0 }
      return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    }
    let usage = try blobs.usage { hashes in
      try db.read { db in try hashes.map { try Self.blobIsReferenced(db, hash: $0) } }
    }
    return try DiskUsage(databaseBytes: bytes("orbit.sqlite"), walBytes: bytes("orbit.sqlite-wal"),
                         blobBytes: usage.bytes, blobFileCount: usage.count, orphanBlobCount: usage.orphans)
  }

  /// `PRAGMA` values as the store's connection reports them (e.g. "auto_vacuum", "secure_delete").
  public func pragma(_ name: String) throws -> String {
    let sql: String
    switch name {
    case "auto_vacuum": sql = "PRAGMA auto_vacuum"
    case "secure_delete": sql = "PRAGMA secure_delete"
    default: throw PragmaError.unsupportedName
    }
    return try db.read { db in
      guard let value = try Int.fetchOne(db, sql: sql) else { throw PragmaError.missingValue }
      return String(value)
    }
  }

  private enum PragmaError: Error { case unsupportedName, missingValue }

  // MARK: Writing (own writes)

  private struct StoredRepresentation {
    let pasteboardItem: Int
    let type: String
    let data: Data
  }

  private func storedRepresentations(_ db: GRDB.Database, itemID: ItemID) throws -> [StoredRepresentation] {
    try Row.fetchAll(db, sql: """
      SELECT pasteboardItem, type, data, blobHash FROM representation WHERE itemId = ? ORDER BY pasteboardItem, ord
      """, arguments: [itemID.rawValue]).map { row in
      let hash: String? = row["blobHash"]
      let data: Data = try hash.map(blobs.read) ?? row["data"]
      return StoredRepresentation(pasteboardItem: row["pasteboardItem"], type: row["type"], data: data)
    }
  }

  /// What to put on the pasteboard for `id`. Every plan carries the item-id marker and
  /// the original source app.
  public func writePlan(for id: ItemID, mode: WriteMode) throws -> WritePlan {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    let (sourceApp, reps): (String?, [StoredRepresentation]) = try db.read { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT sourceApp FROM item WHERE id = ?", arguments: [id.rawValue])
      else { throw ClipCoreError.unknownItem(id) }
      return try (row["sourceApp"], storedRepresentations(db, itemID: id))
    }
    guard !reps.isEmpty else { throw ClipCoreError.unknownItem(id) }

    let plainTypes: Set<String> = [PasteboardTypes.plainText, PasteboardTypes.fileURL]
    let plainOnly = mode == .plainText && reps.contains { plainTypes.contains($0.type) }
    var selected = plainOnly ? reps.filter { plainTypes.contains($0.type) } : reps
    // No plain text: convert RTF (or else HTML) to plain text once, for this paste (F022).
    if mode == .plainText, !plainOnly,
       let rich = reps.first(where: { $0.type == PasteboardTypes.rtf }) ?? reps.first(where: { $0.type == PasteboardTypes.html }) {
      let text = rich.type == PasteboardTypes.rtf ? TextExtraction.rtf(rich.data) : TextExtraction.html(rich.data)
      selected = [StoredRepresentation(pasteboardItem: rich.pasteboardItem, type: PasteboardTypes.plainText, data: Data(text.utf8))]
    }

    var grouped: [(pasteboardItem: Int, reps: [StoredRepresentation])] = []
    for rep in selected {
      if let lastIndex = grouped.indices.last, grouped[lastIndex].pasteboardItem == rep.pasteboardItem {
        grouped[lastIndex].reps.append(rep)
      } else {
        grouped.append((rep.pasteboardItem, [rep]))
      }
    }

    var items: [[String: WritePlan.Value]] = []
    for group in grouped {
      var item: [String: WritePlan.Value] = [:]
      var files: [[String: WritePlan.Value]] = []
      for rep in group.reps {
        if rep.type == PasteboardTypes.fileURL {
          files.append([rep.type: .data(rep.data)])
          continue
        }
        item[rep.type] = .data(rep.data)
        if RepresentationKind.imageTypes.contains(rep.type) {
          for format in [PasteboardTypes.png, PasteboardTypes.tiff] where format != rep.type {
            item[format] = .lazyImageConversion(fromType: rep.type)
          }
        }
      }
      if !item.isEmpty { items.append(item) }
      items.append(contentsOf: files)
    }

    items[0][PasteboardTypes.orbitItemID] = .data(Data(id.rawValue.utf8))
    if let sourceApp {
      items[0][PasteboardTypes.source] = .data(Data(sourceApp.utf8))
    }
    // Capture recognises the marker without reading it, by remembering this item.
    lock.withLock { lastWrittenItemID = id }
    return WritePlan(items: items, itemID: id)
  }
}
