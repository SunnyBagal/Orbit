import Foundation
import GRDB

extension Settings {
  /// The app rule for one source; nil means the app is unknown. An identifier means the same app
  /// whatever its case, and the list can be typed by hand.
  public func permitsCapture(from app: String?) -> Bool {
    guard let app else { return !ignoreAllAppsExceptListed }
    let listed = ignoredApps.contains { $0.caseInsensitiveCompare(app) == .orderedSame }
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
  internal let tally = LibraryTally()
  internal let steadyClock: SteadyClock
  internal let reserve: DiskReserve
  internal let removals = UnfinishedRemovals()
  private let thumbnailQueue = DispatchQueue(label: "com.sunnybagal.orbit.thumbnails", qos: .utility)
  private let thumbnailGenerator: @Sendable (URL) -> Data?
  private let lock = NSLock()
  private var _settings: Settings
  private let regexFilter: RegexFilter
  private var lastOwnWrite: (itemID: ItemID, changeCount: Int)?
  internal let joins = JoinedCopies()
  /// How many clips the last run had staged for deletion, and this one deleted when it opened the store.
  public private(set) var deletedAtLaunch = 0
  /// The last half of a copy that joined an older clip, and that clip: see `current`. `isClip`: the half
  /// only equalled a clip that was there before, which stays one of its own.
  private var lastJoin: (half: ItemID, clip: ItemID, isClip: Bool)?
  /// Copies whose date is too early for when they came, in the order they came, each with the date of the
  /// clip it came after. The limits remove clips in that order. Kept over a restart: see `keepMisdated`.
  private(set) var misdated: [(id: String, place: Double)] = []
  private var _lastDropped: [DroppedRepresentation] = []
  private var _lastMissing: Set<NamedFormat> = []
  private var erasureCheckpointPending = false
  private var rebuildStepsSinceMaintenance = 0
  private var rebuildStartedAt: TimeInterval?
  private var rebuildDeadline: TimeInterval = ClipStore.defaultSearchRebuildDeadline
  private var rebuildClock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  /// The item Orbit most recently planned or recorded a pasteboard write for. With the
  /// item-id marker on the type list, this identifies the own write without reading it.
  private var lastWrittenItemID: ItemID?
  private var queuedThumbnails: [String] = []
  private var inFlightThumbnail: String?
  private var failedThumbnails: Set<String> = []
  private var singleDeleteHandler: (@Sendable () -> Void)?
  private var logKeptHandler: (@Sendable () -> Void)?
  private var rewriteFailedHandler: (@Sendable () -> Void)?
  private var limitsTightenedHandler: (@Sendable () -> Void)?
  private var captureChangeOrder: ((@escaping @Sendable () -> Void) -> Void)?
  private var thumbnailWaiters: [String: [ThumbnailWaiter]] = [:]
  private var cachedLibraryAggregates: LibraryAggregatesCache?

  struct LibraryAggregatesCache: Sendable {
    let signature: String
    let pendingVersion: Int
    let totalItems: Int
    let totalCopies: Int
    let topApps: [LibraryAppBucket]
    let appCounts: [String: Int]
    /// Nil until someone asks for the size: see `libraryStats`.
    let storageBytes: Int?
  }

  func cachedLibraryAggregates(for signature: String) -> LibraryAggregatesCache? {
    lock.withLock {
      guard let cached = cachedLibraryAggregates, cached.signature == signature else { return nil }
      return cached
    }
  }

  func cachedAppDensity(for bundleID: String) -> (appCount: Int, totalItems: Int)? {
    lock.withLock {
      guard let cached = cachedLibraryAggregates, cached.pendingVersion == pendingDeleteVersion else { return nil }
      return (cached.appCounts[bundleID] ?? 0, cached.totalItems)
    }
  }

  func storeLibraryAggregates(_ cache: LibraryAggregatesCache) {
    lock.withLock { cachedLibraryAggregates = cache }
  }

  func invalidateLibraryAggregatesCache() {
    lock.withLock { cachedLibraryAggregates = nil }
  }

  /// Bit 2 of `PRAGMA user_version` (bit 0 = SearchIndex FTS rebuild pending,
  /// bit 1 = chunked Delete Last Hour resume, bit 2 = staged Library undo delete).
  private static let pendingDeleteVersionBit = 4
  /// Staged Library deletes awaiting the undo window, keyed by staging token.
  private var pendingDeleteTokens: [Int: Set<String>] = [:]
  private var nextPendingDeleteToken = 0
  private var pendingDeleteVersion = 0
  /// Staged deletes whose Undo failed, and whom to tell once their clips are back: see `keepStaged`.
  private var wantedTokens: [Int: (triesOnCopy: Bool, onBack: @Sendable ([ItemID: ItemID]) -> Void)] = [:]
  /// Clips that joined a wanted one in a committed write that hasn't told anyone yet.
  private var wantedJoins: [ItemID: ItemID] = [:]
  /// Clips that joined one that came back, since launch: a list can still show them under their own ID.
  private var joinedClips: [ItemID: ItemID] = [:]

  public var settings: Settings { lock.withLock { _settings } }
  /// How many deletes were staged so far. Read when the person asks for another delete, which can then wait
  /// in a queue: those staged after it keep their Undo.
  public var stagedSoFar: Int { lock.withLock { nextPendingDeleteToken } }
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
      // Secrets that are still to go are hidden whatever becomes of their staged delete. So are clips that
      // still have something of one.
      var all = removals.ids.union(joins.ids)
      guard !pendingDeleteTokens.isEmpty || !all.isEmpty else { return ([], pendingDeleteVersion) }
      for ids in pendingDeleteTokens.values { all.formUnion(ids) }
      return (all.sorted(), pendingDeleteVersion)
    }
  }

  /// Whether a delete of this clip waits or runs; its row may still be there. Asks memory, not the database.
  public func isPendingDelete(_ id: ItemID) -> Bool {
    lock.withLock {
      if removals.all[id] != nil || joins.all[id] != nil { return true }
      guard !pendingDeleteTokens.isEmpty else { return false }
      return pendingDeleteTokens.values.contains { $0.contains(id.rawValue) }
    }
  }

  /// What `joins` hides has changed, so lists that were read before are out of date.
  internal func hiddenChanged() { lock.withLock { pendingDeleteVersion &+= 1 } }

  internal static func pendingExclusionClause(
    column: String = "id", pending: [String]
  ) -> (sql: String, arguments: StatementArguments)? {
    guard !pending.isEmpty else { return nil }
    let placeholders = Array(repeating: "?", count: pending.count).joined(separator: ", ")
    return ("\(column) NOT IN (\(placeholders))", StatementArguments(pending))
  }

  private static func databaseURL(in directory: URL) -> URL { directory.appendingPathComponent("orbit.sqlite") }

  /// Whether a store was ever made in `directory`. Doesn't open or create anything.
  public static func exists(in directory: URL) -> Bool {
    FileManager.default.fileExists(atPath: databaseURL(in: directory).path)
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
    self.steadyClock = SteadyClock(directory: directory)
    self._settings = settings
    self.thumbnailGenerator = thumbnailGenerator
    self.regexFilter = RegexFilter(rules: settings.regexRules)
    let reserve = DiskReserve(directory: directory)
    self.reserve = reserve
    // On a full disk even SQLite's small files beside the history, and marks on its folder, find no room.
    let loan = reserve.isDiskFull ? reserve.borrow() : nil
    defer {
      loan?.end()
      reserve.keep()
    }
    try Self.prepareDataFolder(directory, excludeFromBackup: settings.excludeFromBackup)
    blobs = try BlobStore(directory: directory)
    // Beside the opening and the sweep below, and done before the first copy can be saved.
    // What can't be removed is logged there and must not keep the history shut.
    let leftovers = DispatchQueue(label: "com.sunnybagal.orbit.leftovers", qos: .userInitiated)
    leftovers.async { [blobs] in try? blobs.removeLeftovers() }
    defer { leftovers.sync {} }
    let dbURL = Self.databaseURL(in: directory)
    // A log can hold clips that were being removed. Marked at nearly every start: a normal end leaves an empty one.
    erasureCheckpointPending = blobs.exists(directory.appendingPathComponent("orbit.sqlite-wal"))
    do { db = try Schema.makeQueue(at: dbURL, blobs: blobs) } catch { throw reserve.cause(of: error) }
    db.add(transactionObserver: tally, extent: .databaseLifetime)
    // Without it the limits go by the dates alone, which is no reason to keep the history shut.
    misdated = (try? db.read(Self.keptMisdated)) ?? []
    deletedAtLaunch = try countStagedDeletes()
    try recoverStagedDeletesOnLaunch()
    resumeRemovals()
    resumeWithdrawals()
    // A file that can't be removed is logged there, and must not keep the history shut. Only a clear has to say so.
    do { _ = try sweepOrphans() } catch where !(error is DatabaseError) {}
    // With room, the first pass over the limits empties the log. On a full disk only the loan makes that possible.
    if loan != nil { checkpointAfterRemoval(required: false) }
    try Schema.stopWaiting(db)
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
    let tightened: (@Sendable () -> Void)? = try lock.withLock {
      var updated = _settings
      edit(&updated)
      if updated.excludeFromBackup != _settings.excludeFromBackup {
        try Self.setBackupExclusion(updated.excludeFromBackup, at: directory)
      }
      if updated.regexRules != _settings.regexRules {
        regexFilter.update(rules: updated.regexRules)
      }
      let isTighter = updated.historyLimit < _settings.historyLimit
        || updated.diskBudgetBytes < _settings.diskBudgetBytes
        || (updated.ageLimit ?? .infinity) < (_settings.ageLimit ?? .infinity)
      _settings = updated
      return isTighter ? limitsTightenedHandler : nil
    }
    tightened?()
  }

  /// Told when a setting lowers a limit. Set by the running capture, which applies the limits.
  func setLimitsTightenedHandler(_ handler: @escaping @Sendable () -> Void) {
    lock.withLock { limitsTightenedHandler = handler }
  }

  /// Runs a change of what may be saved behind the copies made before it. Set by the running capture.
  public func setCaptureChangeOrder(_ order: @escaping (@escaping @Sendable () -> Void) -> Void) {
    lock.withLock { captureChangeOrder = order }
  }

  /// For pause and Ignore Next Copy: a copy made before the change is judged by the old setting.
  /// Applies at once unless such a copy still waits to be saved. Call it where capture polls.
  func changeCapture(_ edit: @escaping @Sendable (inout Settings) -> Void) {
    let order = lock.withLock { captureChangeOrder }
    guard let order else { try? update(settings: edit); return }
    order { [weak self] in try? self?.update(settings: edit) }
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

  func ingest(
    _ snapshot: any PasteboardSnapshot,
    context: CaptureContext,
    skipExistingHash: Bool,
    completing: ItemID? = nil,
    halfWasOlder: Bool = false,
    isOrbitText: Bool = false,
    isPolled: Bool = false,
    missing known: Set<NamedFormat> = []
  ) throws -> IngestOutcome? {
    let types = snapshot.allTypes
    lock.withLock { (_lastDropped, _lastMissing) = ([], []) }
    // Another copy is the newest one now, so nothing is added to the one before.
    if isPolled, completing == nil { joins.clear() }
    // A clip that still has something of a secret copy gets rid of it before an equal copy looks for it.
    if !joins.ids.isEmpty { finishWithdrawals() }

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
    // The rest of a copy that is saved already isn't the next copy, and its app can still say that it must go.
    let isRest = completing != nil
    if current.paused, !isRest { return .skipped(.paused) }
    // Ignore Next Copy is for what the person copies, so a text of Orbit's own doesn't use it up.
    let ignoresNext = current.ignoreNextCopy && !isOrbitText
    if ignoresNext, !isRest {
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
    // An app can name a text, or itself, and give it a moment later. The rules need both.
    var missing: Set<NamedFormat> = []
    var sourceApp: String?
    for (index, item) in snapshot.items.enumerated() where item.types.contains(PasteboardTypes.source) {
      guard let bytes = item.data(forType: PasteboardTypes.source),
            let app = String(data: bytes, encoding: .utf8), !app.isEmpty else {
        missing.insert(NamedFormat(item: index, type: PasteboardTypes.source))
        continue
      }
      guard current.permitsCapture(from: app) else { return .skipped(.ignoredApp) }
      if sourceApp == nil { sourceApp = app }
    }
    if sourceApp == nil {
      sourceApp = context.frontmostAppBundleID
      guard current.permitsCapture(from: sourceApp) else { return .skipped(.ignoredApp) }
    }
    if isRest, current.paused || ignoresNext { return .skipped(current.paused ? .paused : .ignoreNext) }

    // 4–5. Choose representations, capping each as it is read. Multiple pasteboard items
    // merge into one history item, keyed by (pasteboardItem, type). Deny-listed types,
    // markers, and unchosen images are never read.
    let chosenImage = RepresentationKind.imageTypes.first(where: types.contains)
    var readImage = false
    var representations: [(item: Int, type: String, data: Data)] = []
    var dropped: [DroppedRepresentation] = []
    var startsOfBigTexts: [String] = []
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
        guard let data = item.data(forType: type), !data.isEmpty else {
          if type == PasteboardTypes.plainText { missing.insert(NamedFormat(item: index, type: type)) }
          continue
        }
        let typeCap = kind == .unknown ? RepresentationKind.unknownTypeCap : RepresentationKind.allowListedCap
        if data.count > typeCap {
          dropped.append(DroppedRepresentation(type: type, byteCount: data.count, reason: .overTypeCap))
          if type == PasteboardTypes.plainText { startsOfBigTexts.append(Self.start(ofText: data)) }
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
    lock.withLock { (_lastDropped, _lastMissing) = (dropped, missing) }
    guard snapshot.currentChangeCount == snapshot.changeCount else { return .skipped(.changedDuringCapture) }
    if !known.isEmpty, missing == known { return nil }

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
    let decodedPlainTexts = plainReps.map { TextExtraction.plain($0.data) }
    let hasRich = representations.contains { $0.type == PasteboardTypes.rtf || $0.type == PasteboardTypes.html }
    if image == nil, files.isEmpty, !hasRich, !plainReps.isEmpty,
       decodedPlainTexts.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
      return .skipped(.whitespaceOnly)
    }
    // The rules also see the start of a text that is too big to store while its other formats stay.
    if let reason = regexFilter.evaluate(plainTexts: decodedPlainTexts + startsOfBigTexts) {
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
    let ownTitle = image?.title ?? Self.fileTitle(files.map(\.data)) ?? Self.ownTitle(plain: titlePlain, hasRich: hasRich)
    let title = ownTitle ?? (hasRich ? "Rich text" : "Clipboard item")
    let panel: Panel = image == nil ? .text : .images
    let searchText = SearchIndex.text(panel: panel, title: ownTitle ?? "", representations: representations)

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
    var back = Back(), fillsStaged = false
    do {
      (outcome, replaced, discardedRepresentation) = try db.write { db in
        // Not between two halves of a copy: the first one could join a clip that comes back.
        if completing == nil { back = bringBackWanted(db) }
        let newest = try Self.newestDate(db)
        let writePending = pendingDeleteSnapshot().ids.filter { !back.clips.contains($0) }
        var lookupSQL = "SELECT id, lastCopiedAt, sourceApp FROM item WHERE contentHash = ?"
        var lookupArgs: StatementArguments = hash.map { [$0] } ?? []
        if let excl = Self.pendingExclusionClause(pending: writePending) {
          lookupSQL += " AND \(excl.sql)"
          lookupArgs += excl.arguments
        }
        lookupSQL += " LIMIT 1"
        let equal = hash == nil ? nil : try Row.fetchOne(db, sql: lookupSQL, arguments: lookupArgs)
        var target: String? = equal?["id"], newCopies = 1, joined: [String] = [], wasDeleted = false, gaveBack: JoinedCopy?
        // Before a half joins it, which changes its dates. A drop, or a clip that takes the rest of its own copy, isn't taken back.
        var join: JoinedCopy?
        if isPolled, let equal, let target, target != completing?.rawValue {
          join = Self.joinedCopy(db, target, at: now, before: equal, misdated: misdated, blobs: blobs)
        }
        if let half = completing?.rawValue {
          let copies = try Int.fetchOne(db, sql: "SELECT numberOfCopies FROM item WHERE id = ?", arguments: [half])
          wasDeleted = copies == nil
          let isStaged = writePending.contains(half), isGone = copies == nil || isStaged
          fillsStaged = isStaged && !halfWasOlder && copies == 1
          guard !isGone || halfWasOlder || fillsStaged else { return (nil, [], false) }
          if fillsStaged {
            // Only this copy, and Undo can still bring it back: it gets the rest and stays staged.
            newCopies = 0
            target = half
          } else if isGone {
            // Deleted since, but it was there before this copy: Undo brings it back without the half.
            if copies != nil { gaveBack = try takeBack(db, half, at: now) }
          } else if half == target {
            newCopies = 0
          } else if let copies, copies > 1 {
            // The half equals an older clip, which isn't this copy.
            gaveBack = try takeBack(db, half, at: now)
          } else {
            // A clip with one copy is the half itself, and that copy is this one.
            newCopies = 0
            if let target { joined = try Self.join(db, half, into: target) } else { target = half }
          }
        }
        if let existing = target {
          if skipExistingHash {
            return (nil, [], false)
          }
          if let join, join.clip == existing {
            db.afterNextTransaction { [gaveBack] _ in self.joins.pass(gaveBack, to: join) }
          } else if let gaveBack { db.afterNextTransaction { _ in self.joins.pass(gaveBack, to: nil) } }
          // The newest set replaces the stored one, keeping firstCopiedAt and the pin.
          let old = try Self.blobHashes(db, itemID: existing) + joined
          let discarded = try Self.discardsUnhashedRepresentation(db, itemID: existing, replacingWith: prepared)
          try db.execute(sql: """
            UPDATE item SET panel = ?, title = ?, lastCopiedAt = ?, numberOfCopies = numberOfCopies + ?, sourceApp = ?,
              contentHash = ?
            WHERE id = ?
            """, arguments: [panel.rawValue, title, now, newCopies, sourceApp, hash, existing])
          try db.execute(sql: "DELETE FROM representation WHERE itemId = ?", arguments: [existing])
          try insertRepresentations(db, itemID: existing, prepared)
          try SearchIndex.write(db, itemID: existing, text: searchText)
          // Inside the write, so that no pass over the limits comes between.
          try noteArrival(db, ItemID(existing), at: now, after: newest, gaveBack: gaveBack)
          if let completing, completing.rawValue != existing {
            // With the commit, so that a delete that waits for this write knows it. An older clip that was deleted
            // between the two looks didn't join: it was one of its own.
            let isClip = try wasDeleted || Self.itemExists(db, completing)
            db.afterNextTransaction { _ in self.lock.withLock { self.lastJoin = (completing, ItemID(existing), isClip) } }
          } else if completing == nil {
            // Copied again by itself, so its ID means this clip and no longer the one its copy joined.
            db.afterNextTransaction { _ in
              self.lock.withLock {
                if self.lastJoin?.half.rawValue == existing { self.lastJoin = nil }
              }
            }
          }
          return (.merged(ItemID(existing)), old, discarded)
        }
        let id = ItemID(UUID().uuidString)
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies, sourceApp, contentHash)
          VALUES (?, ?, ?, ?, ?, 1, ?, ?)
          """, arguments: [id.rawValue, panel.rawValue, title, now, now, sourceApp, hash])
        try insertRepresentations(db, itemID: id.rawValue, prepared)
        try SearchIndex.write(db, itemID: id.rawValue, text: searchText)
        try noteArrival(db, id, at: now, after: newest, gaveBack: gaveBack)
        if let gaveBack { db.afterNextTransaction { _ in self.joins.pass(gaveBack, to: nil) } }
        return (.stored(id), [], false)
      }
    } catch {
      // A failed transaction may have published a complete file before rolling back.
      removeUnreferenced(prepared.compactMap { $0.blob?.hash })
      throw error
    }
    endStaged(back.tokens)
    removeUnreferenced(back.blobs)
    guard let outcome else { return nil }
    removeUnreferenced(replaced)
    if let image, let blob = prepared.first(where: { $0.type == image.type })?.blob {
      // A new file: the thumbnail may have failed on a damaged one.
      if blob.temporary != nil { lock.withLock { _ = failedThumbnails.remove(blob.hash) } }
      enqueueThumbnail(blob.hash)
    }
    checkpointAfterRemoval(required: discardedRepresentation)
    // The clip is hidden, so nothing was saved for the person to see.
    return fillsStaged ? nil : outcome
  }

  /// The clip that `id` is now. A half that has just joined an older clip can still be on show, or on its
  /// way to an app, under its own ID. One that is a clip of its own is itself again once the other is deleted.
  public func current(_ id: ItemID) -> ItemID {
    let clip = currentInMemory(id)
    guard clip != id, let join = lock.withLock({ lastJoin }), join.half == id, join.isClip,
          (try? missingClips([clip.rawValue]))?.isEmpty == false else { return clip }
    // Deleted for good, so nothing brings it back.
    lock.withLock { if let last = lastJoin, last == join { lastJoin = nil } }
    return currentInMemory(id)
  }

  /// As `current`, but asks no database, so it doesn't see that the other clip is deleted for good.
  func currentInMemory(_ id: ItemID) -> ItemID {
    let (own, clip, isClip) = lock.withLock {
      let join = lastJoin?.half == id ? lastJoin : nil
      return (joinedLocked(id), joinedLocked(join?.clip ?? id), join?.isClip == true)
    }
    return isClip && isPendingDelete(clip) ? own : clip
  }

  /// The copy whose half joined `clip` is taken back from it, so the half's ID means itself again.
  func forgetHalf(of clip: ItemID) { lock.withLock { if lastJoin?.clip == clip { lastJoin = nil } } }

  /// As `current`, but for the clip and its places, not for what is pasted: a half that is a clip of its own is
  /// always itself, so it can be deleted, or put on a shelf, while the whole copy stays. Asks no database.
  public func ownClip(_ id: ItemID) -> ItemID {
    lock.withLock {
      guard let join = lastJoin, join.half == id, !join.isClip else { return joinedLocked(id) }
      return joinedLocked(join.clip)
    }
  }

  /// The clip that `id` joined when that one came back. Call with `lock` held.
  private func joinedLocked(_ id: ItemID) -> ItemID {
    var id = id
    while let clip = joinedClips[id] { id = clip }
    return id
  }

  /// `clip` got a copy that turned out to be the first half of another one. It gives that copy back,
  /// and its time and app too, unless it was copied again since. Not what the merge replaced: formats
  /// private to an app (up to 4 MB) are lost to it, as when a clip is copied again without them.
  /// A copy that turned out to be secret leaves nothing behind: see `withdraw`.
  /// Returns what the copy did, if the clip has its time back.
  private func takeBack(_ db: GRDB.Database, _ clip: String, at time: Double) throws -> JoinedCopy? {
    try db.execute(sql: "UPDATE item SET numberOfCopies = numberOfCopies - 1 WHERE id = ?", arguments: [clip])
    guard let copy = joins.newest, copy.clip == clip, copy.at == time else { return nil }
    try db.execute(sql: "UPDATE item SET lastCopiedAt = ?, sourceApp = ? WHERE id = ? AND lastCopiedAt = ?",
                   arguments: [copy.time, copy.app, clip, time])
    return db.changesCount > 0 ? copy : nil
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

  static func blobHashes(_ db: GRDB.Database, itemID: String) throws -> [String] {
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
  /// `retriesStuck`: files that couldn't be removed before get another try. Only for a delete by the person,
  /// as each try holds the writer. A clear and the start try all of them with their sweep.
  func removeUnreferenced(_ hashes: [String], retriesStuck: Bool = false) {
    let hashes = retriesStuck ? hashes + blobs.stuckToRetry : hashes
    guard !hashes.isEmpty else { return }
    var removedAny = false
    try? db.write { db in
      for hash in Set(hashes) where try !Self.blobIsReferenced(db, hash: hash) {
        try? blobs.remove(hash)
        removedAny = true
      }
    }
    if removedAny { invalidateLibraryAggregatesCache() }
  }

  /// As much of a text as the rules read, with wrong bytes replaced. Without its byte order mark, which
  /// would keep a rule with `^` from matching. Three bytes more, so that the limit never cuts a letter.
  private static func start(ofText data: Data) -> String {
    let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
    let text = data.starts(with: mark) ? data.dropFirst(mark.count) : data
    return RegexFilter.prefixWithinUTF8Limit(
      String(decoding: text.prefix(RegexFilter.maxPlainTextUTF8Bytes + 3), as: UTF8.self))
  }

  /// Plain-text prefix for the row. Content: shown in the UI, never logged.
  /// Nil if the clip has no text for its row: then the row says what kind of clip it is.
  private static func ownTitle(plain: String?, hasRich: Bool) -> String? {
    if let plain, !plain.isEmpty {
      let start = plain.prefix(1_000)
      guard start.allSatisfy(\.isWhitespace) else { return String(start) }
      // Only blanks so far: the row starts at the first letter, if there is one.
      let words = plain.drop(while: \.isWhitespace).prefix(1_000)
      if words.isEmpty, hasRich { return nil }
      return String(words.isEmpty ? start : words)
    }
    return nil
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
      let newest = try Self.newestDate(db), time = date.timeIntervalSince1970
      try db.execute(sql: "UPDATE item SET lastCopiedAt = ? WHERE id = ?", arguments: [time, id.rawValue])
      try noteArrival(db, id, at: time, after: newest)
    }
  }

  /// The texts, and the names of its app, that the copy of the most recent `ingest` named and didn't have.
  public var lastMissing: Set<NamedFormat> { lock.withLock { _lastMissing } }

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

  /// Releases SQLite's idle page cache when the UI has been closed for a while.
  public func releaseIdleMemory() {
    try? db.read { db in
      try db.execute(sql: "PRAGMA shrink_memory")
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
    let filter = SearchIndex.Filter(query)
    let pending = pendingDeleteSnapshot().ids
    let pendingClause = Self.pendingExclusionClause(column: "item.id", pending: pending)
    return try db.read { db in
      let pins: [ItemSummary]
      if cursor == nil {
        // Pins are always a small bounded set; drive from the partial `item_pins` index
        // instead of scanning tens of thousands of unpinned FTS matches.
        let hasPins = try Bool.fetchOne(
          db,
          sql: "SELECT EXISTS(SELECT 1 FROM item INDEXED BY item_pins WHERE panel = ? AND pinOrder IS NOT NULL)",
          arguments: [panel.rawValue]
        ) ?? false
        if hasPins {
          let pinRows: [Row]
          switch filter {
          case .all:
            var sql = "SELECT item.* FROM item INDEXED BY item_pins WHERE item.panel = ? AND item.pinOrder IS NOT NULL"
            var args: StatementArguments = [panel.rawValue]
            if let pendingClause { sql += " AND \(pendingClause.sql)"; args += pendingClause.arguments }
            sql += " ORDER BY item.pinOrder LIMIT ?"
            args += [SearchIndex.pinLimit]
            pinRows = try Row.fetchAll(db, sql: sql, arguments: args)
          case .preview(let pattern, _):
            var sql = """
              SELECT item.* FROM item INDEXED BY item_pins
              CROSS JOIN item_search s ON s.itemId = item.id
              WHERE item.panel = ? AND item.pinOrder IS NOT NULL AND s.foldedPreview LIKE ? ESCAPE '\\'
              """
            var args: StatementArguments = [panel.rawValue, pattern]
            if let pendingClause { sql += " AND \(pendingClause.sql)"; args += pendingClause.arguments }
            sql += " ORDER BY item.pinOrder LIMIT ?"
            args += [SearchIndex.pinLimit]
            pinRows = try Row.fetchAll(db, sql: sql, arguments: args)
          case .fts(let phrase, let folded):
            var sql = """
              SELECT item.* FROM item INDEXED BY item_pins
              CROSS JOIN item_search s ON s.itemId = item.id
              WHERE item.panel = ? AND item.pinOrder IS NOT NULL
                AND (instr(s.foldedPreview, ?) > 0
                     OR EXISTS (SELECT 1 FROM item_fts WHERE item_fts.rowid = s.ftsRowid AND item_fts MATCH ?))
              """
            var args: StatementArguments = [panel.rawValue, folded, phrase]
            if let pendingClause { sql += " AND \(pendingClause.sql)"; args += pendingClause.arguments }
            sql += " ORDER BY item.pinOrder LIMIT ?"
            args += [SearchIndex.pinLimit]
            pinRows = try Row.fetchAll(db, sql: sql, arguments: args)
          }
          pins = try pinRows.map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
        } else {
          pins = []
        }
      } else {
        pins = []
      }

      let rows: [Row]
      switch filter {
      case .all, .preview:
        let (from, condition, filterArguments) = filter.clauses
        var sql = "SELECT item.* FROM \(from) WHERE \(condition) AND item.panel = ? AND item.pinOrder IS NULL"
        var arguments = filterArguments + [panel.rawValue]
        if let pendingClause { sql += " AND \(pendingClause.sql)"; arguments += pendingClause.arguments }
        if let cursor {
          sql += " AND (item.lastCopiedAt < ? OR (item.lastCopiedAt = ? AND item.id < ?))"
          let t = cursor.lastCopiedAt.timeIntervalSince1970
          arguments += [t, t, cursor.id.rawValue]
        }
        sql += " ORDER BY item.lastCopiedAt DESC, item.id DESC LIMIT ?"
        arguments += [limit + 1]
        rows = try Row.fetchAll(db, sql: sql, arguments: arguments)

      case .fts(let phrase, let folded):
        let plan = try Self.chooseFTSPlan(db, panel: panel, phrase: phrase)
        switch plan {
        case .empty:
          rows = []
        case .itemPage:
          var sql = """
            SELECT item.* FROM item INDEXED BY item_page
            CROSS JOIN item_search s ON s.itemId = item.id
            WHERE item.panel = ? AND item.pinOrder IS NULL
            """
          var arguments: StatementArguments = [panel.rawValue]
          if let pendingClause { sql += " AND \(pendingClause.sql)"; arguments += pendingClause.arguments }
          if let cursor {
            sql += " AND (item.lastCopiedAt < ? OR (item.lastCopiedAt = ? AND item.id < ?))"
            let t = cursor.lastCopiedAt.timeIntervalSince1970
            arguments += [t, t, cursor.id.rawValue]
          }
          let match = SearchIndex.scanCondition(phrase: phrase, folded: folded)
          sql += " AND \(match.sql) ORDER BY item.lastCopiedAt DESC, item.id DESC LIMIT ?"
          arguments += match.arguments + [limit + 1]
          rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        case .fts:
          var sql = """
            SELECT item.* FROM item_fts
            CROSS JOIN item_search s ON s.ftsRowid = item_fts.rowid
            CROSS JOIN item ON item.id = s.itemId
            WHERE item_fts MATCH ? AND item.panel = ? AND item.pinOrder IS NULL
            """
          var arguments: StatementArguments = [phrase, panel.rawValue]
          if let pendingClause { sql += " AND \(pendingClause.sql)"; arguments += pendingClause.arguments }
          if let cursor {
            sql += " AND (item.lastCopiedAt < ? OR (item.lastCopiedAt = ? AND item.id < ?))"
            let t = cursor.lastCopiedAt.timeIntervalSince1970
            arguments += [t, t, cursor.id.rawValue]
          }
          sql += " ORDER BY item.lastCopiedAt DESC, item.id DESC LIMIT ?"
          arguments += [limit + 1]
          rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
        }
      }

      let items = try rows.prefix(limit).map { ItemSummary(row: $0, representationTypes: try Self.types(db, $0["id"])) }
      let next = rows.count > limit ? items.last.map { PageCursor(lastCopiedAt: $0.lastCopiedAt, id: $0.id) } : nil
      return SearchPage(pins: pins, unpinned: Page(items: items, next: next))
    }
  }

  /// Execution plan chosen for an FTS search on a given panel (exposed internally for tests).
  enum FTSSearchPlan: Equatable {
    case empty
    case fts
    case itemPage
  }

  /// Chooses between FTS-driven join and `item_page` scan by counting unpinned FTS hits in the
  /// requested panel only, bounded so cross-panel skew never scans all 100k rows.
  static func chooseFTSPlan(
    _ db: GRDB.Database,
    panel: Panel,
    phrase: String,
    probeLimit: Int = 2_000,
    maxFTSScan: Int = 10_000
  ) throws -> FTSSearchPlan {
    let panelCount = try Int.fetchOne(
      db, sql: "SELECT itemCount FROM panel_stats WHERE panel = ?", arguments: [panel.rawValue]
    ) ?? 0
    if panelCount == 0 { return .empty }
    if panelCount <= probeLimit { return .itemPage }

    let scanLimit = min(panelCount, maxFTSScan)
    var scanned = 0
    var panelHits = 0
    let cursor = try Row.fetchCursor(
      db,
      sql: """
        SELECT item.panel, item.pinOrder FROM item_fts
        CROSS JOIN item_search s ON s.ftsRowid = item_fts.rowid
        CROSS JOIN item ON item.id = s.itemId
        WHERE item_fts MATCH ?
        """,
      arguments: [phrase]
    )
    while let row = try cursor.next() {
      scanned += 1
      if (row["panel"] as String?) == panel.rawValue && (row["pinOrder"] as Int?) == nil {
        panelHits += 1
        if panelHits > probeLimit { return .itemPage }
      }
      if scanned > scanLimit { return .itemPage }
    }
    return panelHits == 0 ? .empty : .fts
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
      try storedRepresentations(db, itemID: id).map {
        Representation(type: $0.type, data: $0.data, pasteboardItem: $0.pasteboardItem)
      }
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
        if stored { invalidateLibraryAggregatesCache() }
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
      // All of them: a pin past those that lists show could never be moved among them.
      sql += " ORDER BY pinOrder"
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
  ///
  /// `asked`: the person deletes these clips, so they are taken as `asForPerson` says.
  public func persistStagedDelete(token: Int, asked: Bool = false) throws {
    let ids: [String]? = lock.withLock {
      pendingDeleteTokens[token].map { Array($0) }
    }
    guard let ids, !ids.isEmpty else { return }
    try removing { db in
      // Re-check inside serialized writer in case undo or commit raced before db.write acquired.
      guard var active = lock.withLock({ pendingDeleteTokens[token].map { Array($0) } }), !active.isEmpty else { return }
      if asked {
        let all = try asForPerson(db, active)
        active = all
        db.afterNextTransaction { _ in self.lock.withLock { self.moveStagedLocked(all, to: token) } }
      }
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
    // Deletes that have nothing left to bring back.
    if asked { endStaged(lock.withLock { Set(wantedTokens.keys.filter { pendingDeleteTokens[$0]?.isEmpty == true }) }) }
  }

  /// What the person means with a delete of `ids`: the newest wish counts. A clip that has joined another one
  /// stands for that one, and a clip with the same content whose Undo failed goes along.
  private func asForPerson(_ db: GRDB.Database, _ ids: [String]) throws -> [String] {
    var ids = ids
    // Not one that was an older clip and only equalled the first half of a copy: a second delete of it, once it
    // is gone, must not take the whole copy.
    if let join = lock.withLock({ lastJoin }), !join.isClip, let place = ids.firstIndex(of: join.half.rawValue), try !Self.itemExists(db, join.half) {
      ids[place] = join.clip.rawValue
    }
    let (now, wanted): (Set<String>, Set<String>) = lock.withLock {
      (Set(ids.map { joinedLocked(ItemID($0)).rawValue }),
       wantedTokens.keys.reduce(into: []) { $0.formUnion(pendingDeleteTokens[$1] ?? []) })
    }
    return try Array(now) + wanted.subtracting(now).filter { try !now.isDisjoint(with: Self.twins(db, of: $0, excluding: [])) }
  }

  /// `ids` belong to the delete `token` now, and no longer to one whose Undo failed. Call with `lock` held.
  private func moveStagedLocked(_ ids: [String], to token: Int) {
    guard pendingDeleteTokens[token] != nil else { return }
    wantedTokens.keys.forEach { pendingDeleteTokens[$0]?.subtract(ids) }
    pendingDeleteTokens[token] = Set(ids)
    pendingDeleteVersion &+= 1
  }

  /// Convenience for staging and persisting in one call (used by ClipCore tests and sync callers).
  @discardableResult
  public func stageDelete(_ ids: [ItemID], asked: Bool = false) throws -> Int {
    let token = beginStagingDelete(ids)
    do {
      try persistStagedDelete(token: token, asked: asked)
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
  /// Clears `pending_delete` and bit 2 inside one write transaction BEFORE dropping the
  /// in-memory token, so a write failure never leaves memory and disk inconsistent and a
  /// quit/kill right after Undo returns never re-deletes the restored rows on launch.
  /// Returns the item IDs that were still present and restored (empty if already committed).
  /// A clip with the same content that was copied meanwhile joins the restored one: `onJoin` gets
  /// each such clip with the one it became.
  @discardableResult
  public func undoStagedDelete(token: Int, onJoin: ([ItemID: ItemID]) -> Void = { _ in }) throws -> [ItemID] {
    var (restored, joined, blobs): ([ItemID], [ItemID: ItemID], [String]) = try db.write { db in
      let (tokenIDs, stillStagedElsewhere): ([String], Set<String>) = lock.withLock {
        guard let ids = pendingDeleteTokens[token] else { return ([], []) }
        var other = Set<String>()
        for (otherToken, otherIDs) in pendingDeleteTokens where otherToken != token {
          other.formUnion(otherIDs)
        }
        return (Array(ids), other)
      }
      guard !tokenIDs.isEmpty else { return ([], [:], []) }
      let toClear = tokenIDs.filter { !stillStagedElsewhere.contains($0) }
      guard !toClear.isEmpty else { return ([], [:], []) }
      return try unstage(db, toClear, excluding: stillStagedElsewhere)
    }
    lock.withLock {
      if pendingDeleteTokens.removeValue(forKey: token) != nil {
        pendingDeleteVersion &+= 1
      }
      wantedTokens[token] = nil
      // A delete that brought them back a moment ago leaves telling to this Undo.
      let back = Set(restored), earlier = wantedJoins.filter { back.contains($0.value) }
      earlier.keys.forEach { wantedJoins[$0] = nil }
      joined.merge(earlier) { new, _ in new }
      noteJoinedLocked(joined)
    }
    if !joined.isEmpty {
      removeUnreferenced(blobs)
      onJoin(joined)
    }
    return restored
  }

  /// Takes clips off the list of staged ones. Returns those that are still stored, the clips that joined
  /// them, and the blobs that those may have been the last to need. Of two equal ones the older one stays.
  private func unstage(
    _ db: GRDB.Database, _ ids: [String], excluding staged: Set<String>
  ) throws -> (back: [ItemID], joined: [ItemID: ItemID], blobs: [String]) {
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
    if try Self.hasPendingDeleteBit(db) {
      try db.execute(sql: "DELETE FROM pending_delete WHERE itemID IN (\(placeholders))", arguments: StatementArguments(ids))
      try Self.cleanupPendingDeleteTableIfEmpty(db)
    }
    let present = try String.fetchAll(
      db, sql: "SELECT id FROM item WHERE id IN (\(placeholders)) ORDER BY firstCopiedAt, id",
      arguments: StatementArguments(ids))
    let (joined, blobs) = try joinTwins(db, of: present, excluding: staged)
    return (present.map(ItemID.init).filter { joined[$0] == nil }, joined, blobs)
  }

  /// Undo of this staged delete failed, but the person wants the clips. Only noted in memory, so it can't
  /// fail. The next delete that works brings them back instead of committing them, unless it covers them
  /// itself, and then calls `onBack` on its own thread, with the clips that joined them meanwhile.
  /// `triesOnCopy`: so does the next new copy that is saved, so that a crash later doesn't lose them.
  public func keepStaged(token: Int, triesOnCopy: Bool = false, onBack: @escaping @Sendable ([ItemID: ItemID]) -> Void) {
    lock.withLock { if pendingDeleteTokens[token] != nil { wantedTokens[token] = (triesOnCopy, onBack) } }
  }

  /// Whether a delete waits for the few seconds in which it can be undone, or runs right now. Not one that
  /// can last: a failed Undo, a delete the store refused, or a secret that is still to go.
  var isUndoOnOffer: Bool {
    guard hasPendingDeletes else { return false }
    let lasting = Set(removals.all.values.map(\.token) + removals.allRefused.map(\.token))
    return lock.withLock { pendingDeleteTokens.keys.contains { wantedTokens[$0] == nil && !lasting.contains($0) } }
  }

  /// What a write brought back. `tokens` go to `endStaged` once it is committed.
  private struct Back { var tokens: Set<Int> = [], clips: Set<String> = [], blobs: [String] = [] }

  /// Tries the failed Undos again inside the write that saves a copy. If that is refused, the copy is still saved.
  private func bringBackWanted(_ db: GRDB.Database) -> Back {
    var back = Back(), others = Set<String>()
    lock.withLock {
      for (token, ids) in pendingDeleteTokens {
        if wantedTokens[token]?.triesOnCopy == true {
          back.tokens.insert(token)
          back.clips.formUnion(ids)
        } else { others.formUnion(ids) }
      }
    }
    back.clips.subtract(others)
    guard !back.clips.isEmpty else { return Back() }
    do {
      try db.inSavepoint {
        let (_, joined, blobs) = try unstage(db, Array(back.clips), excluding: others)
        noteWantedJoins(db, joined)
        back.blobs = blobs
        return .commit
      }
      return back
    } catch { return Back() }
  }

  /// Only once it is committed. Another write can follow before this one has told whoever wants them.
  private func noteWantedJoins(_ db: GRDB.Database, _ joined: [ItemID: ItemID]) {
    guard !joined.isEmpty else { return }
    db.afterNextTransaction { _ in self.lock.withLock { self.wantedJoins.merge(joined) { _, new in new } } }
  }

  /// The clipboard can still hold Orbit's own write of a clip that joined. Call with `lock` held.
  private func noteJoinedLocked(_ joined: [ItemID: ItemID]) {
    if let last = lastWrittenItemID, let id = joined[last] { lastWrittenItemID = id }
    if let last = lastOwnWrite, let id = joined[last.itemID] { lastOwnWrite = (id, last.changeCount) }
  }

  /// Clips that come back take in those with the same content that were copied meanwhile.
  private func joinTwins(_ db: GRDB.Database, of ids: [String], excluding staged: Set<String>) throws -> (joined: [ItemID: ItemID], blobs: [String]) {
    var joined: [ItemID: ItemID] = [:], blobs: [String] = []
    for id in ids {
      for twin in try Self.twins(db, of: id, excluding: staged) {
        blobs += try Self.join(db, twin, into: id)
        joined[ItemID(twin)] = ItemID(id)
      }
    }
    if !joined.isEmpty {
      let new = joined
      db.afterNextTransaction { _ in self.lock.withLock { self.joinedClips.merge(new) { _, new in new } } }
    }
    return (joined, blobs)
  }

  private static func twins(_ db: GRDB.Database, of id: String, excluding staged: Set<String>) throws -> [String] {
    try String.fetchAll(db, sql: """
      SELECT id FROM item WHERE id <> ? AND contentHash = (SELECT contentHash FROM item WHERE id = ?)
      """, arguments: [id, id]).filter { !staged.contains($0) }
  }

  /// `twin` was copied after `id` and has the same content, or the first half of it. `id` stays, with its
  /// place in lists that only know IDs; it takes the later time, the copies, and the pin if it has none itself.
  /// Returns the blobs that `twin` may have been the last to need.
  private static func join(_ db: GRDB.Database, _ twin: String, into id: String) throws -> [String] {
    let blobs = try blobHashes(db, itemID: twin)
    try db.execute(sql: """
      UPDATE item SET
        firstCopiedAt = MIN(item.firstCopiedAt, twin.firstCopiedAt),
        lastCopiedAt = MAX(item.lastCopiedAt, twin.lastCopiedAt),
        numberOfCopies = item.numberOfCopies + twin.numberOfCopies,
        pinOrder = COALESCE(item.pinOrder, twin.pinOrder)
      FROM item AS twin WHERE item.id = ? AND twin.id = ?
      """, arguments: [id, twin])
    try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [twin])
    return blobs
  }

  /// Commits a staged delete batch permanently (secure_delete, blob cleanup, FTS rebuild flag,
  /// checkpoint, and `singleDeleteHandler`). Safe no-op if Undo already cancelled `token`.
  @discardableResult
  public func commitStagedDelete(token: Int, onCommit: @Sendable () -> Void = {}) throws -> Bool {
    let chunkSize = 500
    let staged = { (_: GRDB.Database) in self.lock.withLock { Array(self.pendingDeleteTokens[token] ?? []) } }
    let (removed, deleted): ([String], Bool) = try removing(staged, onCutShort: onCommit) { db in
      let ids: [String]? = lock.withLock { pendingDeleteTokens[token].map { Array($0) } }
      guard let ids, !ids.isEmpty else { return ([], false) }
      var hashes: Set<String> = []
      var deletedAny = false
      let hasBit = try Self.hasPendingDeleteBit(db)
      var offset = 0
      while offset < ids.count {
        let end = min(offset + chunkSize, ids.count)
        let slice = Array(ids[offset..<end])
        offset = end
        let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
        let args = StatementArguments(slice)
        let sliceHashes = try String.fetchAll(
          db,
          sql: "SELECT DISTINCT blobHash FROM representation WHERE itemId IN (\(placeholders)) AND blobHash IS NOT NULL",
          arguments: args
        )
        hashes.formUnion(sliceHashes)
        try db.execute(sql: "DELETE FROM item WHERE id IN (\(placeholders))", arguments: args)
        if db.changesCount > 0 { deletedAny = true }
        if hasBit {
          try db.execute(sql: "DELETE FROM pending_delete WHERE itemID IN (\(placeholders))", arguments: args)
        }
      }
      if hasBit {
        try Self.cleanupPendingDeleteTableIfEmpty(db)
      }
      if deletedAny { try SearchIndex.setRebuildPending(db, true) }
      return (Array(hashes), deletedAny)
    }
    lock.withLock {
      if pendingDeleteTokens.removeValue(forKey: token) != nil {
        pendingDeleteVersion &+= 1
      }
    }
    if deleted { onCommit() }
    removeUnreferenced(removed, retriesStuck: true)
    if deleted {
      checkpointAfterRemoval()
      lock.withLock { singleDeleteHandler }?()
    }
    return deleted
  }

  private func countStagedDeletes() throws -> Int {
    try db.read { db in
      guard try Self.hasPendingDeleteBit(db), try db.tableExists("pending_delete") else { return 0 }
      return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE id IN (SELECT itemID FROM pending_delete)") ?? 0
    }
  }

  /// Crash recovery on launch: if the previous process died mid-undo-window (`user_version` bit 2
  /// set), permanently delete every staged item and scrub FTS before returning from `init`.
  private func recoverStagedDeletesOnLaunch() throws {
    let needsRecovery = try db.read(Self.hasPendingDeleteBit)
    guard needsRecovery else { return }
    let staged = { (db: GRDB.Database) in (try? String.fetchAll(db, sql: "SELECT itemID FROM pending_delete")) ?? [] }
    let (removed, deleted): ([String], Bool) = try removing(staged) { db in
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
  /// Those that the person wants back (`keepStaged`) are only taken off the list. Clips staged after
  /// `last` stay staged. Hand `tokens` to `endStaged` after the write.
  private func deleteAllStagedLockedInWrite(
    _ db: GRDB.Database, upTo last: Int? = nil
  ) throws -> (hashes: [String], deleted: Bool, tokens: Set<Int>) {
    let (tokens, wanted, ended, later): (Set<Int>, Set<String>, Set<String>, Set<String>) = lock.withLock {
      var tokens = Set<Int>(), wanted = Set<String>(), ended = Set<String>(), later = Set<String>()
      for (token, ids) in pendingDeleteTokens {
        let isWanted = wantedTokens[token] != nil
        if isWanted { wanted.formUnion(ids) }
        if isWanted || token <= last ?? token {
          tokens.insert(token)
          ended.formUnion(ids)
        } else { later.formUnion(ids) }
      }
      // A clip that turned out to be secret is not wanted any more.
      return (tokens, wanted.subtracting(removals.ids), ended, later.subtracting(ended))
    }
    var allIDs = ended
    if try Self.hasPendingDeleteBit(db) {
      let tableExists = try Bool.fetchOne(
        db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete')"
      ) ?? false
      if tableExists {
        let diskIDs = Set(try String.fetchAll(db, sql: "SELECT itemID FROM pending_delete")), over = diskIDs.subtracting(later)
        allIDs.formUnion(over)
        if over == diskIDs {
          try db.execute(sql: "DROP TABLE IF EXISTS pending_delete")
        } else {
          for raw in over { try db.execute(sql: "DELETE FROM pending_delete WHERE itemID = ?", arguments: [raw]) }
        }
      }
      try Self.cleanupPendingDeleteTableIfEmpty(db)
    }
    guard !allIDs.isEmpty else { return ([], false, tokens) }
    var hashes: [String] = []
    var deletedAny = false
    for raw in allIDs where !wanted.contains(raw) {
      hashes.append(contentsOf: try Self.blobHashes(db, itemID: raw))
      try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [raw])
      if db.changesCount > 0 { deletedAny = true }
    }
    let (joined, blobs) = try joinTwins(db, of: Array(wanted), excluding: later)
    hashes += blobs
    noteWantedJoins(db, joined)
    return (hashes, deletedAny, tokens)
  }

  /// The search index keeps the item's terms until a batched rewrite (owner decision
  /// 2026-12-15): the delete persists a "rebuild pending" flag in its own transaction, then
  /// tells the handler set with `setSingleDeleteHandler`, which schedules the rewrite.
  /// `onCommit` runs on the deleting thread after the transaction, before blob cleanup.
  /// `asked`: `stagedSoFar` when the person asked for this delete. What was staged after that stays staged,
  /// and the clip is taken as `asForPerson` says.
  public func delete(_ id: ItemID, asked: Int? = nil, onCommit: @Sendable () -> Void = {}) throws {
    if asked != nil { return try delete([id], asked: asked, onCommit: onCommit) }
    let (removed, deleted, ended) = try removing { db in
      var hashes = try Self.blobHashes(db, itemID: id.rawValue)
      try db.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [id.rawValue])
      var deleted = db.changesCount > 0
      let staged = try deleteAllStagedLockedInWrite(db)
      hashes.append(contentsOf: staged.hashes)
      if staged.deleted { deleted = true }
      if deleted { try SearchIndex.setRebuildPending(db, true) }
      return (hashes, deleted, staged.tokens)
    }
    endStaged(ended)
    if deleted { onCommit() }
    removeUnreferenced(removed, retriesStuck: true)
    checkpointAfterRemoval()
    if deleted { lock.withLock { singleDeleteHandler }?() }
  }

  /// Removes multiple items in one write transaction, followed by a single unreferenced-blob
  /// sweep, one WAL checkpoint, and one `singleDeleteHandler` notification for the batched FTS
  /// rewrite. Empty or all-missing lists are no-ops. `asked` is as for a single clip.
  public func delete(_ ids: [ItemID], asked: Int? = nil, onCommit: @Sendable () -> Void = {}) throws {
    var unique: [String] = []
    var seen: Set<String> = []
    unique.reserveCapacity(ids.count)
    for id in ids where seen.insert(id.rawValue).inserted {
      unique.append(id.rawValue)
    }
    guard !unique.isEmpty else { return }

    let chunkSize = 500
    let asGiven = unique
    let meant = { (db: GRDB.Database) in asked == nil ? asGiven : try self.asForPerson(db, asGiven) }
    var inParts: [String]?
    let (removed, deleted, ended) = try removing({ db in
      let all = try meant(db)
      inParts = all
      return all
    }, onCutShort: onCommit) { db -> ([String], Bool, Set<Int>) in
      // Not asked again after the parts: the clips that tell which others are meant can be gone.
      unique = try inParts ?? meant(db)
      var hashes: Set<String> = []
      var deletedCount = 0
      var offset = 0
      while offset < unique.count {
        let end = min(offset + chunkSize, unique.count)
        let slice = Array(unique[offset..<end])
        offset = end
        let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
        let args = StatementArguments(slice)
        let sliceHashes = try String.fetchAll(
          db,
          sql: "SELECT DISTINCT blobHash FROM representation WHERE itemId IN (\(placeholders)) AND blobHash IS NOT NULL",
          arguments: args
        )
        hashes.formUnion(sliceHashes)
        try db.execute(sql: "DELETE FROM item WHERE id IN (\(placeholders))", arguments: args)
        deletedCount += db.changesCount
      }
      let staged = try deleteAllStagedLockedInWrite(db, upTo: asked)
      hashes.formUnion(staged.hashes)
      if staged.deleted { deletedCount += 1 }
      if deletedCount > 0 { try SearchIndex.setRebuildPending(db, true) }
      return (Array(hashes), deletedCount > 0, staged.tokens)
    }
    endStaged(ended)
    if deleted { onCommit() }
    removeUnreferenced(removed, retriesStuck: true)
    checkpointAfterRemoval()
    if deleted { lock.withLock { singleDeleteHandler }?() }
  }

  /// Called after each committed single delete, on the deleting thread.
  public func setSingleDeleteHandler(_ handler: (@Sendable () -> Void)?) {
    lock.withLock { singleDeleteHandler = handler }
  }
  func tellSingleDelete() { lock.withLock { singleDeleteHandler }?() }

  /// Called when the log could not be emptied and can still hold what was removed, on the removing thread.
  func setLogKeptHandler(_ handler: (@Sendable () -> Void)?) {
    lock.withLock { logKeptHandler = handler }
  }
  private func tellIfLogKept() { lock.withLock { erasureCheckpointPending ? logKeptHandler : nil }?() }

  /// Called when a step of the search index rewrite failed, whoever ran it, on that thread.
  func setRewriteFailedHandler(_ handler: (@Sendable () -> Void)?) {
    lock.withLock { rewriteFailedHandler = handler }
  }

  /// Whether a single delete is still waiting for its index rewrite (persisted).
  public func isSearchRebuildPending() throws -> Bool {
    try db.read(SearchIndex.isRebuildPending)
  }

  /// Result of one incremental FTS5 merge chunk in `stepSearchIndexRebuild(pages:)`.
  public enum SearchRebuildStepResult: Equatable, Sendable {
    /// No rebuild was pending; nothing ran.
    case idle
    /// One bounded merge chunk committed; more merge chunks remain and the pending flag stays set.
    case moreWork
    /// The merge converged to a single segment and cleared the persisted pending flag.
    case completed
  }

  /// Default FTS5 page budget merged per incremental chunk (~15–45 ms on 100k rows).
  public static let defaultSearchRebuildPages = SearchIndex.mergePagesPerStep

  /// Seconds after a user-initiated delete by which deleted terms must have left the index
  /// segments. Chunked merging falls behind under steady capture (each capture adds a segment),
  /// so past this the remaining merge runs in one step: a single bounded stall. A step that failed
  /// ends the count, and the next try starts a new one.
  public static let defaultSearchRebuildDeadline: TimeInterval = 10

  /// Overrides the deadline above (tests use a short one).
  public func setSearchRebuildDeadline(_ seconds: TimeInterval) {
    lock.withLock { rebuildDeadline = seconds }
  }

  /// The clock that the deadline above is measured on (tests move their own).
  func setSearchRebuildClock(_ clock: @escaping @Sendable () -> TimeInterval) {
    lock.withLock { rebuildClock = clock }
  }

  /// Merge page budget for the next rewrite step: `pages`, or everything once the rewrite
  /// has been pending past the deadline. The first call after the flag is set starts the clock.
  private func rebuildStepPages(_ pages: Int) -> Int {
    lock.withLock {
      let now = rebuildClock()
      let started = rebuildStartedAt ?? now
      rebuildStartedAt = started
      return now - started >= rebuildDeadline ? 1_000_000_000 : pages
    }
  }

  /// Bit 1 of `PRAGMA user_version`: set while a multi-batch Delete Last Hour still has
  /// persisted remaining IDs in `pending_delete_hour` (bit 0 = SearchIndex FTS rebuild
  /// pending, bit 1 = chunked Delete Last Hour resume, bit 2 = staged Library undo delete).
  private static let deleteLastHourPendingFlag = 2

  /// Whether a chunked Delete Last Hour was interrupted before all target batches committed.
  public func hasPendingDeleteLastHour() throws -> Bool {
    try db.read { try Self.isDeleteLastHourPending($0) }
  }

  private static func isDeleteLastHourPending(_ db: Database) throws -> Bool {
    ((try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0) & deleteLastHourPendingFlag) != 0
  }

  private static func setDeleteLastHourPending(_ db: Database, _ pending: Bool) throws {
    let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    let updated = pending ? (version | deleteLastHourPendingFlag) : (version & ~deleteLastHourPendingFlag)
    if updated != version { try db.execute(sql: "PRAGMA user_version = \(updated)") }
  }

  private static func persistPendingDeleteIds(_ db: Database, ids: [String], hourEnding end: TimeInterval) throws {
    guard !ids.isEmpty else { return }
    try db.execute(sql: """
      CREATE TABLE IF NOT EXISTS pending_delete_hour (
        itemId TEXT PRIMARY KEY NOT NULL,
        hourEnd DOUBLE NOT NULL
      ) WITHOUT ROWID
      """)
    let statement = try db.makeStatement(
      sql: "INSERT OR REPLACE INTO pending_delete_hour (itemId, hourEnd) VALUES (?, ?)"
    )
    for id in ids {
      try statement.execute(arguments: [id, end])
    }
    try setDeleteLastHourPending(db, true)
  }

  private static func consumePendingDeleteIds(_ db: Database, ids: [String]) throws {
    guard try isDeleteLastHourPending(db) else { return }
    if !ids.isEmpty {
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
      try db.execute(
        sql: "DELETE FROM pending_delete_hour WHERE itemId IN (\(placeholders))",
        arguments: StatementArguments(ids)
      )
    }
    let hasMore = try Int.fetchOne(db, sql: "SELECT 1 FROM pending_delete_hour LIMIT 1") != nil
    if !hasMore {
      try db.execute(sql: "DROP TABLE IF EXISTS pending_delete_hour")
      try setDeleteLastHourPending(db, false)
    }
  }

  private static func clearPendingDeleteHour(_ db: Database) throws {
    guard try isDeleteLastHourPending(db) else { return }
    try db.execute(sql: "DROP TABLE IF EXISTS pending_delete_hour")
    try setDeleteLastHourPending(db, false)
  }

  /// Deletes one bounded batch of rows persisted by an interrupted multi-batch Delete Last Hour.
  /// Returns `true` while more persisted rows remain, or `false` once the remainder is cleared
  /// (dropping `pending_delete_hour`, clearing the header bit, and sweeping orphan blobs).
  @discardableResult
  public func stepPendingDeleteLastHour(batchSize: Int = ClipStore.defaultClearDeleteBatchSize) throws -> Bool {
    guard try hasPendingDeleteLastHour() else { return false }
    let batchLimit = min(max(1, batchSize), 500)
    let (didWork, morePending): (Bool, Bool) = try removing { db in
      guard try Self.isDeleteLastHourPending(db) else { return (false, false) }
      let tableExists = try Int.fetchOne(
        db,
        sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete_hour'"
      ) != nil
      guard tableExists else {
        try Self.setDeleteLastHourPending(db, false)
        return (false, false)
      }
      let rows = try Row.fetchAll(
        db,
        sql: "SELECT itemId, hourEnd FROM pending_delete_hour LIMIT ?",
        arguments: [batchLimit]
      )
      guard !rows.isEmpty else {
        try Self.clearPendingDeleteHour(db)
        return (true, false)
      }
      var grouped: [TimeInterval: [String]] = [:]
      var consumed: [String] = []
      consumed.reserveCapacity(rows.count)
      for row in rows {
        let id: String = row["itemId"]
        let end: TimeInterval = row["hourEnd"]
        grouped[end, default: []].append(id)
        consumed.append(id)
      }
      for (end, ids) in grouped {
        _ = try Self.deleteItemBatch(db: db, ids: ids, hourEnding: end)
      }
      try Self.consumePendingDeleteIds(db, ids: consumed)
      return (true, try Self.isDeleteLastHourPending(db))
    }
    if didWork && !morePending {
      _ = try? sweepOrphans()
      checkpointAfterRemoval()
    }
    return morePending
  }

  /// Runs one bounded FTS5 incremental merge chunk (~15–45 ms on a 100k-row store) if a rebuild
  /// is pending (first draining any persisted Delete Last Hour batches left by a crash),
  /// releasing the database queue after each chunk so captures and reads do not wait behind a
  /// multi-second monolithic rewrite. The exception is a rewrite pending past
  /// `defaultSearchRebuildDeadline` (steady capture keeps the chunks from converging): its last
  /// step merges everything at once and holds the queue for 1.6-3.3 s on a 100k store. Polled
  /// copies made meanwhile are read at the poll (see `SealedCapture`), so they wait but are not lost.
  ///
  /// The persisted pending flag is cleared only inside the final chunk's transaction once all
  /// deleted terms have left the index segments. A crash or error mid-merge leaves the flag set
  /// so `SearchIndexRebuilder` or the next launch resumes cleanly.
  ///
  /// `onlyIndex` is for a retry: it leaves the persisted Delete Last Hour batches alone, and on a full disk it
  /// fails, also while a removal has the reserve's room.
  /// The reserve is for the first try: with a loan, `removing` also deletes clips and tells of it.
  /// Emptying the log afterwards may borrow it: that deletes nothing.
  @discardableResult
  public func stepSearchIndexRebuild(
    pages: Int = ClipStore.defaultSearchRebuildPages, onlyIndex: Bool = false
  ) throws -> SearchRebuildStepResult {
    do { return try nextRebuildStep(pages: pages, onlyIndex: onlyIndex) } catch {
      let tellFailed = lock.withLock {
        // The wait for the next try is no work: each try has the whole deadline for its small pieces.
        rebuildStartedAt = nil
        return rewriteFailedHandler
      }
      tellFailed?()
      throw error
    }
  }

  private func nextRebuildStep(pages requestedPages: Int, onlyIndex: Bool) throws -> SearchRebuildStepResult {
    let pages = rebuildStepPages(requestedPages)
    if try !onlyIndex && hasPendingDeleteLastHour() {
      _ = try stepPendingDeleteLastHour()
      if try hasPendingDeleteLastHour() || isSearchRebuildPending() {
        return .moreWork
      }
      lock.withLock { rebuildStartedAt = nil }
      return .completed
    }
    guard try isSearchRebuildPending() else {
      lock.withLock { rebuildStartedAt = nil }
      return .idle
    }
    func merge(_ db: GRDB.Database) throws -> SearchRebuildStepResult {
      guard try SearchIndex.isRebuildPending(db) else { return .idle }
      let moreWork = try SearchIndex.mergeStep(db, pages: pages)
      if moreWork { return .moreWork }
      try SearchIndex.setRebuildPending(db, false)
      return .completed
    }
    let outcome = try onlyIndex ? db.write {
      // Asked in here, where no loan for emptying the log is under way: one that is seen is for a removal.
      if reserve.isLent { throw StorageFailure.diskFull }
      return try merge($0)
    } : removing { try merge($0) }
    switch outcome {
    case .idle:
      break
    case .moreWork:
      let shouldMaintain = lock.withLock {
        rebuildStepsSinceMaintenance += 1
        if rebuildStepsSinceMaintenance >= 16 {
          rebuildStepsSinceMaintenance = 0
          return true
        }
        return false
      }
      if shouldMaintain {
        db.writeWithoutTransaction { db in
          _ = try? db.checkpoint(.passive)
          try? db.execute(sql: "PRAGMA shrink_memory")
        }
      }
    case .completed:
      lock.withLock {
        rebuildStepsSinceMaintenance = 0
        rebuildStartedAt = nil
      }
      checkpointAfterRemoval()
      db.writeWithoutTransaction { db in
        try? db.execute(sql: "PRAGMA shrink_memory")
      }
    }
    return outcome
  }

  /// Rewrites the search index in bounded incremental chunks if a deletion left the flag set,
  /// clearing the flag once all deleted terms have left the index segments. A failure leaves the
  /// flag set so the next launch retries. Returns whether any rebuild work ran.
  @discardableResult
  public func rebuildSearchIndexIfPending(pages: Int = ClipStore.defaultSearchRebuildPages) throws -> Bool {
    var ran = false
    while true {
      switch try stepSearchIndexRebuild(pages: pages) {
      case .idle: return ran
      case .moreWork: ran = true
      case .completed: return true
      }
    }
  }

  /// Run after a committed removal so secure-deleted pages replace older WAL frames.
  /// The queue serializes one connection, so contention comes from a separate connection.
  /// Keep an unsuccessful checkpoint pending for the next write after the committed result, and for `LogEmptier`.
  @discardableResult
  func checkpointAfterRemoval(required: Bool = true) -> Bool {
    let pending = lock.withLock {
      if required { erasureCheckpointPending = true }
      return erasureCheckpointPending
    }
    guard pending else { return true }
    let isEmpty = db.writeWithoutTransaction { db in
      // Another writer may have already checkpointed while this call was queued.
      guard lock.withLock({ erasureCheckpointPending }) else { return true }
      do { try db.checkpoint(.truncate) } catch {
        // A log can't even be made shorter on a full disk, and it still holds what was removed.
        // Room doesn't help while another connection reads.
        guard (error as? DatabaseError)?.resultCode.primaryResultCode != .SQLITE_BUSY, reserve.mayBeFull else { return false }
        let loan = reserve.borrow()
        defer { loan.end() }
        guard (try? db.checkpoint(.truncate)) != nil else { return false }
      }
      lock.withLock { erasureCheckpointPending = false }
      return true
    }
    if !isEmpty { tellIfLogKept() }
    return isEmpty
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

  /// Default row batch size for chunked Delete Last Hour so dense hourly deletes yield the
  /// database lock and work queue to concurrent captures well within B9's 1.0 s budget.
  public static let defaultClearDeleteBatchSize = 100

  /// Incremental state for a chunked `Clear History`, `Clear All`, or `Delete Last Hour` run.
  public struct ClearBatchState: @unchecked Sendable {
    fileprivate let preservingPins: Bool
    fileprivate let hourEnding: TimeInterval?
    fileprivate let reportRewriteFailure: Bool
    /// `stagedSoFar` when this was made: a clip that the Library deletes later keeps its Undo, unless it is cleared too.
    fileprivate let staged: Int
    fileprivate var anyDeleted = false
    fileprivate var rowsFinished = false
    fileprivate var pendingDeleteIds: [String]? = nil
    fileprivate var deleteBatchesSinceMaintenance = 0
    fileprivate var rewriteError: (any Error)?

    fileprivate init(preservingPins: Bool, hourEnding: TimeInterval?, reportRewriteFailure: Bool, staged: Int) {
      self.preservingPins = preservingPins
      self.hourEnding = hourEnding
      self.reportRewriteFailure = reportRewriteFailure
      self.staged = staged
    }
  }

  /// Creates incremental clear state for `ClearHistoryDispatcher` to advance chunk-by-chunk.
  public func makeClearBatch(preservingPins: Bool, hourEnding: Date? = nil, reportRewriteFailure: Bool = false) -> ClearBatchState {
    ClearBatchState(
      preservingPins: preservingPins,
      hourEnding: hourEnding?.timeIntervalSince1970,
      reportRewriteFailure: reportRewriteFailure,
      staged: stagedSoFar
    )
  }

  /// Advances a clear/delete-last-hour operation by one bounded chunk (either up to
  /// `deleteBatchSize` row deletions for Delete Last Hour, a single atomic delete for full
  /// clears, or one `mergePagesPerStep` FTS5 incremental merge chunk).
  ///
  /// Returns `true` when more chunks remain, or `false` once rows, FTS5 segments, orphan blobs,
  /// and the final WAL checkpoint have finished. For stores at or below `deleteBatchSize` rows,
  /// Delete Last Hour remains a single atomic transaction.
  @discardableResult
  public func stepClear(
    _ state: inout ClearBatchState,
    deleteBatchSize: Int = ClipStore.defaultClearDeleteBatchSize,
    mergePagesPerStep: Int = ClipStore.defaultSearchRebuildPages
  ) throws -> Bool {
    // Keep bound SQL parameters well under SQLite's variable limit.
    let batchLimit = min(max(1, deleteBatchSize), 500)
    if !state.rowsFinished {
      let preservingPins = state.preservingPins
      let hourEnding = state.hourEnding
      let deletedCount: Int
      let hasMoreRowBatches: Bool
      if let end = hourEnding {
        if var remaining = state.pendingDeleteIds {
          let take = min(batchLimit, remaining.count)
          let batch = Array(remaining[(remaining.count - take)...])
          remaining.removeLast(take)
          let finishing = remaining.isEmpty
          deletedCount = try deleteItemBatch(ids: batch, hourEnding: end, stagedUpTo: finishing ? state.staged : nil)
          state.pendingDeleteIds = remaining
          hasMoreRowBatches = !finishing
        } else {
          // Snapshot matching IDs once inside chunk 1's write transaction so:
          // (1) items captured after Delete Last Hour starts can never be deleted by later chunks,
          //     even under a frozen clock,
          // (2) subsequent chunks use indexed primary-key lookups instead of re-scanning `item`, and
          // (3) any remaining IDs are persisted atomically with batch 1 so a crash mid-delete
          //     resumes cleanly on next launch or in the quit drain.
          let last = state.staged
          let (count, remaining, ended): (Int, [String], Set<Int>) = try removing { db in
            var ended: Set<Int> = []
            var ids = try String.fetchAll(
              db,
              sql: "SELECT id FROM item WHERE pinOrder IS NULL AND lastCopiedAt BETWEEN ? AND ?",
              arguments: [end - 3_600, end]
            )
            var deleted = 0
            if !ids.isEmpty {
              let take = min(batchLimit, ids.count)
              let batch = Array(ids[(ids.count - take)...])
              ids.removeLast(take)
              deleted = try Self.deleteItemBatch(db: db, ids: batch, hourEnding: end)
            }
            if !ids.isEmpty {
              try Self.persistPendingDeleteIds(db, ids: ids, hourEnding: end)
            } else {
              // Finishing the hour in this write: commit any staged Library deletes too (even if out-of-hour or pinned).
              let staged = try deleteAllStagedLockedInWrite(db, upTo: last)
              ended = staged.tokens
              if staged.deleted {
                deleted += 1
                try SearchIndex.setRebuildPending(db, true)
              }
            }
            return (deleted, ids, ended)
          }
          endStaged(ended)
          deletedCount = count
          state.pendingDeleteIds = remaining
          hasMoreRowBatches = !remaining.isEmpty
        }
      } else {
        // Full clears keep a single delete transaction: chunking 100k row deletes across
        // hundreds of commits triggers repeated FTS5 segment flushes (4x slower).
        let last = state.staged, ended: Set<Int>
        let which = preservingPins ? "FROM item WHERE pinOrder IS NULL" : "FROM item"
        (deletedCount, ended) = try removing(
          { try String.fetchAll($0, sql: "SELECT id \(which)") }, sparesPins: preservingPins,
          inFirstPart: { try Self.noteClear($0, keepsPins: preservingPins) }, onCutShort: forgetUnfinishedClear
        ) { db in
          try db.execute(sql: "DELETE \(which)")
          var count = db.changesCount
          let staged = try deleteAllStagedLockedInWrite(db, upTo: last)
          if staged.deleted { count += 1 }
          if count > 0 { try SearchIndex.setRebuildPending(db, true) }
          try Self.clearPendingDeleteHour(db)
          try Self.endClearNote(db)
          return (count, staged.tokens)
        }
        endStaged(ended)
        hasMoreRowBatches = false
      }
      if deletedCount > 0 { state.anyDeleted = true }
      if !hasMoreRowBatches {
        state.rowsFinished = true
        state.pendingDeleteIds = nil
        if !state.preservingPins {
          lock.withLock { failedThumbnails.removeAll() }
        }
      } else {
        state.deleteBatchesSinceMaintenance += 1
        if state.deleteBatchesSinceMaintenance >= 16 {
          state.deleteBatchesSinceMaintenance = 0
          db.writeWithoutTransaction { db in
            _ = try? db.checkpoint(.passive)
            try? db.execute(sql: "PRAGMA shrink_memory")
          }
        }
        return true
      }
    }

    // Rows are deleted; advance incremental FTS5 merge one chunk at a time until converged
    // (or record a rewrite failure and proceed to orphan sweep, preserving error priority).
    if state.rewriteError == nil {
      do {
        if try stepSearchIndexRebuild(pages: mergePagesPerStep) == .moreWork {
          return true
        }
      } catch {
        state.rewriteError = error
      }
    }

    defer { checkpointAfterRemoval() }
    let leftovers = Result { try blobs.removeLeftovers() }
    _ = try sweepOrphans()
    if let rewriteError = state.rewriteError {
      guard state.reportRewriteFailure else { throw rewriteError }
      throw ClearSearchRewriteFailure(failure: StorageFailure(rewriteError))
    }
    try leftovers.get()
    return false
  }

  /// These staged deletes are over: committed, or their clips are back. Tells whoever wanted them back.
  private func endStaged(_ tokens: Set<Int>) {
    guard !tokens.isEmpty else { return }
    let back: [(tell: @Sendable ([ItemID: ItemID]) -> Void, joined: [ItemID: ItemID])] = lock.withLock {
      let back = tokens.compactMap { token in
        wantedTokens.removeValue(forKey: token).map { wanted in
          (tell: wanted.onBack, joined: wantedJoins.filter { pendingDeleteTokens[token]?.contains($0.value.rawValue) == true })
        }
      }
      for (_, joined) in back {
        noteJoinedLocked(joined)
        joined.keys.forEach { wantedJoins[$0] = nil }
      }
      tokens.forEach { pendingDeleteTokens[$0] = nil }
      pendingDeleteVersion &+= 1
      return back
    }
    back.forEach { $0.tell($0.joined) }
  }

  private func deleteItemBatch(ids: [String], hourEnding end: TimeInterval, stagedUpTo last: Int?) throws -> Int {
    guard !ids.isEmpty || last != nil else { return 0 }
    var ended: Set<Int> = []
    let count = try removing { db in
      var total = try Self.deleteItemBatch(db: db, ids: ids, hourEnding: end)
      try Self.consumePendingDeleteIds(db, ids: ids)
      if let last {
        let staged = try deleteAllStagedLockedInWrite(db, upTo: last)
        ended = staged.tokens
        if staged.deleted {
          total += 1
          try SearchIndex.setRebuildPending(db, true)
        }
      }
      return total
    }
    endStaged(ended)
    return count
  }

  private static func deleteItemBatch(db: Database, ids: [String], hourEnding end: TimeInterval) throws -> Int {
    guard !ids.isEmpty else { return 0 }
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
    var args: [any DatabaseValueConvertible] = ids
    args.append(end - 3_600)
    args.append(end)
    // Re-check pinOrder and lastCopiedAt so an item pinned or re-copied between chunks stays.
    try db.execute(
      sql: "DELETE FROM item WHERE id IN (\(placeholders)) AND pinOrder IS NULL AND lastCopiedAt BETWEEN ? AND ?",
      arguments: StatementArguments(args)
    )
    let count = db.changesCount
    if count > 0 { try SearchIndex.setRebuildPending(db, true) }
    return count
  }

  private func clear(preservingPins: Bool, hourEnding end: TimeInterval? = nil,
                     reportRewriteFailure: Bool = false) throws {
    var state = ClearBatchState(
      preservingPins: preservingPins,
      hourEnding: end,
      reportRewriteFailure: reportRewriteFailure,
      staged: stagedSoFar
    )
    while try stepClear(&state) {}
  }

  // MARK: Retention and storage

  public func evict(now: Date = Date()) throws -> EvictionReport {
    let evicted = try enforceLimits(now: now)
    return EvictionReport(evictedItems: evicted, usageAfter: try diskUsage())
  }

  /// At quit: the minutes since the last copy also count for the hour that `SteadyClock` waits after a long absence.
  /// No clip goes here, so an hour that is over stays for the next pass over the limits.
  public func noteTime(now: Date = Date()) { _ = steadyClock.isSteady(at: now, accepts: false) }

  /// How many clips an age limit would remove now. Only the number, read from the index alone.
  public func countUnpinned(olderThan age: TimeInterval, now: Date = Date()) throws -> Int {
    let pending = pendingDeleteSnapshot().ids
    return try db.read { db in
      var sql = "SELECT COUNT(*) FROM item WHERE pinOrder IS NULL AND lastCopiedAt < ?"
      var arguments: StatementArguments = [now.timeIntervalSince1970 - max(0, age)]
      if let excl = Self.pendingExclusionClause(pending: pending) {
        sql += " AND \(excl.sql)"
        arguments += excl.arguments
      }
      return try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0
    }
  }

  /// What limits that aren't used yet would remove now.
  public struct LimitsEffect: Sendable, Equatable {
    /// Unpinned clips over the number to keep, or too old.
    public var clips = 0
    /// Clips that are too old, but stay until the Mac's clock can be trusted.
    public var waiting = 0
    /// The history also takes up more than the disk budget, so more of the oldest may go.
    public var isOverBudget = false
    public init(clips: Int = 0, waiting: Int = 0, isOverBudget: Bool = false) {
      (self.clips, self.waiting, self.isOverBudget) = (clips, waiting, isOverBudget)
    }
  }

  /// Only counts, and removes nothing. The number and the age take the same oldest clips first, so the larger one holds.
  public func effect(of limits: Settings, now: Date = Date()) throws -> LimitsEffect {
    let all = try countUnpinned(olderThan: 0, now: .distantFuture)
    let tooMany = max(0, all - max(0, limits.historyLimit))
    let tooOld = try limits.ageLimit.map { try countUnpinned(olderThan: $0, now: now) } ?? 0
    let isSteady = steadyClock.isSteady(at: now), budget = max(0, limits.diskBudgetBytes)
    let used = try bytesForBudget()
    return LimitsEffect(
      clips: isSteady ? max(tooMany, tooOld) : tooMany,
      waiting: isSteady ? 0 : max(0, tooOld - tooMany),
      isOverBudget: try all > 0 && used > budget && used > pinnedBytes() + Self.unpinnedShare(of: budget)
    )
  }

  /// The pass after every capture: `evict` without its usage report. The report looks each stored
  /// file up in the database to count orphans, which costs more than everything else here and
  /// decides nothing: the budget needs only the bytes.
  func enforceLimits(now: Date) throws -> [ItemID] {
    var pass = LimitsPass()
    while try stepLimits(&pass, now: now) {}
    return pass.evicted
  }

  /// Where a pass over the limits stands between two steps.
  struct LimitsPass {
    fileprivate enum Stage { case rows, reclaim, budget }
    var evicted: [ItemID] = []
    fileprivate var stage = Stage.rows
    fileprivate var reclaimed = false
    /// Counted once: a pin made meanwhile counts in the next pass.
    fileprivate var pinnedBytes: Int?
    /// The disk turned out to be full: the reserve's room, for the rest of the pass.
    fileprivate var loan: DiskReserve.Loan?
    fileprivate var batchSize: Int { loan == nil ? ClipStore.limitsBatchSize : ClipStore.fullDiskBatchSize }

    /// Checks every limit again, for a copy that came in meanwhile. What was removed still counts.
    mutating func startAgain() {
      stage = .rows
      reclaimed = false
    }
  }

  /// Clips removed in one write. Every write rewrites the index pages it touches, and the clips are
  /// spread over nearly all of them, so few large writes cost far less than many small ones.
  /// Larger still would hold up reads and copies.
  static let limitsBatchSize = 512
  /// Pages returned to the disk in one write.
  private static let vacuumPagesPerStep = 4_096

  /// One short step of the limits, so that a copy or a read gets in between two of them.
  /// Returns `true` when more remains. The space is returned and the log emptied once, after the
  /// last clip went: until then removed clips are out of the database, but can still be in the log.
  /// If Orbit ends before that, the next launch goes on and empties the log (`erasureCheckpointPending`).
  func stepLimits(_ pass: inout LimitsPass, now: Date) throws -> Bool {
    var hasMore = false
    defer {
      if !hasMore, let loan = pass.loan {
        pass.loan = nil
        checkpointAfterRemoval()
        loan.end()
      }
      // A step that failed after clips went leaves the log without a try.
      if !hasMore { tellIfLogKept() }
    }
    do {
      hasMore = try nextLimitsStep(&pass, now: now)
    } catch where StorageFailure(error) == .diskFull && pass.loan == nil && reserve.mayBeFull {
      // The same step again, with the reserve's room and in small batches.
      pass.loan = reserve.borrow()
      checkpointAfterRemoval()
      hasMore = true
    }
    return hasMore
  }

  private func nextLimitsStep(_ pass: inout LimitsPass, now: Date) throws -> Bool {
    // Read again at each step: a limit that was raised meanwhile saves the clips still here.
    let limits = settings
    // No orphan sweep here: this runs after every capture, and a sweep holds the writer
    // for a scan of every file. Orphans are swept at launch and on Clear (SPEC pipeline 10).
    switch pass.stage {
    case .rows:
      // Here because this runs after every copy: the disk can fill up while Orbit runs.
      reserve.keep()
      let historyLimit = max(0, limits.historyLimit)
      // Asked without an age limit too, so that the time is known when one is set.
      let isSteady = steadyClock.isSteady(at: now)
      let ageCutoff = isSteady ? limits.ageLimit.map { now.timeIntervalSince1970 - max(0, $0) } : nil
      let maximumBatch = pass.batchSize
      let batch = try evictOldestUnpinned(expiredBefore: ageCutoff) { db in
        // All clips less the pins: counting the unpinned ones would read an index entry for each.
        let count = try Int.fetchOne(db, sql: """
          SELECT (SELECT IFNULL(SUM(itemCount), 0) FROM panel_stats)
            - (SELECT COUNT(*) FROM item WHERE pinOrder IS NOT NULL)
          """) ?? 0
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
      if !batch.ids.isEmpty {
        lock.withLock { erasureCheckpointPending = true }
        pass.evicted.append(contentsOf: batch.ids)
        removeUnreferenced(batch.hashes)
        if pass.loan != nil { checkpointAfterRemoval() }
        // A smaller batch was the last one.
        if batch.ids.count == maximumBatch { return true }
      }
      pass.stage = pass.evicted.isEmpty ? .budget : .reclaim
      return true

    case .reclaim:
      if try returnPagesToDisk() { return true }
      checkpointAfterRemoval()
      pass.stage = .budget
      return true

    case .budget:
      // Left by a removal that Orbit didn't live to finish.
      checkpointAfterRemoval(required: false)
      let diskBudget = max(0, limits.diskBudgetBytes)
      let used = try bytesForBudget()
      guard used > diskBudget else { return false }
      // Pins never go, so beside many of them the other clips keep a share of their own. Without it
      // every new copy would be removed right after it was saved.
      let pinned = try pass.pinnedBytes ?? pinnedBytes()
      pass.pinnedBytes = pinned
      let excess = used - max(diskBudget, pinned + Self.unpinnedShare(of: diskBudget))
      guard excess > 0 else { return false }
      if !pass.reclaimed {
        pass.reclaimed = true
        // Free stale WAL frames and unused pages before spending any more history.
        guard reclaimStorageAfterEviction() else { return false }
        // Something else may have removed files. History is only spent on what is really there.
        blobs.forgetTotalBytes()
        return true
      }
      // A single large blob can meet the budget. Stop as soon as enough was freed.
      let most = pass.batchSize
      let batch = try evictOldestUnpinned { min(most, try clipsFarWithin($0, excess: excess)) }
      guard !batch.ids.isEmpty else { return false }
      pass.evicted.append(contentsOf: batch.ids)
      removeUnreferenced(batch.hashes)
      // A blocked checkpoint still counts in usage; keep the remaining history.
      return reclaimStorageAfterEviction()
    }
  }

  /// What the disk budget is compared with. The space shown to the person counts every file.
  private func bytesForBudget() throws -> Int {
    let stuck = blobs.stuckBytes() // first: it notices files that are gone
    return try libraryStorageBytes() - stuck
  }

  /// What clips that aren't pinned may always use, however much the pins take.
  private static func unpinnedShare(of budget: Int) -> Int { budget / 10 }

  /// What the pinned clips take up: their files, once each, with thumbnails, and their short texts.
  /// Their titles and their part of the search index aren't counted, so it is a little too low.
  func pinnedBytes() throws -> Int {
    let (texts, hashes) = try db.read { db in
      let pinned = "FROM representation WHERE itemId IN (SELECT id FROM item WHERE pinOrder IS NOT NULL)"
      return (try Int.fetchOne(db, sql: "SELECT IFNULL(SUM(LENGTH(data)), 0) \(pinned)") ?? 0,
              try String.fetchAll(db, sql: "SELECT DISTINCT blobHash \(pinned) AND blobHash IS NOT NULL"))
    }
    return texts + blobs.bytes(of: hashes)
  }

  /// Whether pinned clips leave the others no more than their share of the disk budget.
  public func pinsFillBudget() throws -> Bool {
    let budget = max(0, settings.diskBudgetBytes)
    return try pinnedBytes() > budget - Self.unpinnedShare(of: budget)
  }

  /// How many of the oldest clips can go in one write without freeing more than `excess`, at least one.
  /// A clip takes up a few times its text, with its title, preview and index: an eighth of the excess
  /// leaves room for that. A clip with a file of its own can free a lot, so it goes alone.
  private func clipsFarWithin(_ db: GRDB.Database, excess: Int) throws -> Int {
    let size = try db.cachedStatement(sql: """
      SELECT IFNULL(SUM(LENGTH(data)), 0) AS bytes, COUNT(blobHash) > 0 AS hasFile FROM representation WHERE itemId = ?
      """)
    var count = 0, bytes = 0
    for id in try oldestUnpinned(db, limit: Self.limitsBatchSize) {
      guard let clip = try Row.fetchOne(size, arguments: [id]), !(clip["hasFile"] as Bool) else { break }
      bytes += (clip["bytes"] as Int) + 512
      guard bytes <= excess / 8 else { break }
      count += 1
    }
    return max(1, count)
  }

  /// Returns `true` while there are more free pages to return. A failure, or a database that can't
  /// return any, leaves them for the next removal.
  private func returnPagesToDisk() throws -> Bool {
    func freePages(_ db: GRDB.Database) throws -> Int { try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0 }
    return try db.writeWithoutTransaction { db in
      let before = try freePages(db)
      do { try db.execute(sql: "PRAGMA incremental_vacuum(\(Self.vacuumPagesPerStep))") } catch { return false }
      let left = try freePages(db)
      return left > 0 && left < before
    }
  }

  public func sweepOrphans() throws -> Int {
    let removed = try db.write { db in
      try blobs.sweepOrphans { hash in try Self.blobIsReferenced(db, hash: hash) }
    }
    if removed > 0 { invalidateLibraryAggregatesCache() }
    return removed
  }

  /// The date of the newest unpinned clip, read before a copy is saved: see `noteArrival`.
  private static func newestDate(_ db: GRDB.Database) throws -> Double? {
    try Double.fetchOne(db, sql: "SELECT lastCopiedAt FROM item WHERE pinOrder IS NULL ORDER BY lastCopiedAt DESC, id DESC LIMIT 1")
  }

  /// Remembers a copy that is dated before the clip that was the newest: the clock is behind, or was ahead.
  /// `gaveBack`: the clip that this copy was first taken for stands where it stood before.
  private func noteArrival(_ db: GRDB.Database, _ id: ItemID, at time: Double, after newest: Double?, gaveBack: JoinedCopy? = nil) throws {
    let was = lock.withLock { misdated }
    var now = (gaveBack?.givingBack(was) ?? was).filter { $0.id != id.rawValue }
    if let newest {
      // The clip they came after may be gone. No place is later than the newest clip that is still here,
      // or a copy made from now on would go before them.
      for index in now.indices { now[index].place = min(now[index].place, newest) }
      if time < newest { now.append((id.rawValue, newest)) }
      if now.count > 1_000 { now.removeFirst() }
    } else { now = [] }
    try keepMisdated(db, was, now, arrived: id.rawValue)
  }

  /// Writes what changed from `was` to `now`. With the clock right there is no table and nothing to write.
  /// The list in memory changes with the commit, before any other write, so a write that is rolled back
  /// changes neither.
  internal func keepMisdated(
    _ db: GRDB.Database, _ was: [(id: String, place: Double)], _ now: [(id: String, place: Double)], arrived: String? = nil
  ) throws {
    guard !was.isEmpty || !now.isEmpty else { return }
    db.afterNextTransaction { _ in self.lock.withLock { self.misdated = now } }
    guard !now.isEmpty else { return try db.execute(sql: "DROP TABLE IF EXISTS misdated") }
    try db.execute(sql: "CREATE TABLE IF NOT EXISTS misdated (itemID TEXT NOT NULL PRIMARY KEY, place DOUBLE NOT NULL)")
    let left = Set(now.map(\.id)), stay = was.filter { left.contains($0.id) && $0.id != arrived }
    var places = Dictionary(uniqueKeysWithValues: was.map { ($0.id, $0.place) })
    if now.prefix(stay.count).map(\.id) != stay.map(\.id) {
      // A clip is back between two others, and the table keeps the order of its rows: all of them again.
      try db.execute(sql: "DELETE FROM misdated")
      places = [:]
    }
    for clip in was where !left.contains(clip.id) {
      try db.execute(sql: "DELETE FROM misdated WHERE itemID = ?", arguments: [clip.id])
    }
    for clip in now {
      if clip.id == arrived || places[clip.id] == nil {
        // A new row goes to the end, also for a clip that came again.
        try db.execute(sql: "INSERT OR REPLACE INTO misdated (itemID, place) VALUES (?, ?)", arguments: [clip.id, clip.place])
      } else if places[clip.id] != clip.place {
        try db.execute(sql: "UPDATE misdated SET place = ? WHERE itemID = ?", arguments: [clip.place, clip.id])
      }
    }
  }

  private static func keptMisdated(_ db: GRDB.Database) throws -> [(id: String, place: Double)] {
    guard try db.tableExists("misdated") else { return [] }
    return try Row.fetchAll(db, sql: "SELECT itemID, place FROM misdated ORDER BY rowid").map { ($0[0], $0[1]) }
  }

  /// Forgets the misdated clips that are gone or pinned, and those that are in order by their date again
  /// because the later-dated clips before them are gone. Returns the rest.
  private func currentMisdated(_ db: GRDB.Database) throws -> [(id: String, place: Double)] {
    let noted = lock.withLock { misdated }
    guard !noted.isEmpty else { return [] }
    let marks = Array(repeating: "?", count: noted.count).joined(separator: ", "), ids = StatementArguments(noted.map(\.id))
    let dates = try Row.fetchAll(db, sql: "SELECT id, lastCopiedAt FROM item WHERE pinOrder IS NULL AND id IN (\(marks))", arguments: ids)
      .reduce(into: [String: Double]()) { $0[$1[0]] = $1[1] }
    var kept: [(id: String, place: Double)] = [], before: (place: Double, date: Double?)?
    // The latest date of those that are in order again: a clip after them can be dated before it.
    var inOrder: Double?
    for clip in noted {
      guard let date = dates[clip.id] else { continue }
      if before?.place != clip.place {
        before = (clip.place, try Double.fetchOne(db, sql: """
          SELECT lastCopiedAt FROM item WHERE pinOrder IS NULL AND lastCopiedAt <= ? AND id NOT IN (\(marks))
          ORDER BY lastCopiedAt DESC, id DESC LIMIT 1
          """, arguments: [clip.place] + ids))
      }
      if (before?.date ?? date) > date || (kept.last?.place ?? date) > date || (inOrder ?? date) > date {
        kept.append(clip)
      } else {
        inOrder = max(inOrder ?? date, date)
      }
    }
    if kept.count < noted.count { try keepMisdated(db, noted, kept) }
    return kept
  }

  /// The unpinned clips that came first. A misdated one stands where it came, unless it is too old by its own date.
  private func oldestUnpinned(_ db: GRDB.Database, limit: Int, expiredBefore cutoff: Double? = nil) throws -> [String] {
    let misdated = try currentMisdated(db)
    let marks = Array(repeating: "?", count: misdated.count).joined(separator: ", ")
    let ids = StatementArguments(misdated.map(\.id))
    // Read by the index of the dates alone, so a long list costs little.
    var clips = try Row.fetchAll(db, sql: """
      SELECT id, lastCopiedAt FROM item WHERE pinOrder IS NULL AND id NOT IN (\(marks)) ORDER BY lastCopiedAt, id LIMIT ?
      """, arguments: ids + [limit]).map { (id: $0[0] as String, place: $0[1] as Double, order: 0) }
    guard !misdated.isEmpty else { return clips.map(\.id) }
    let dates = try Row.fetchAll(db, sql: "SELECT id, lastCopiedAt FROM item WHERE pinOrder IS NULL AND id IN (\(marks))", arguments: ids)
      .reduce(into: [String: Double]()) { $0[$1[0]] = $1[1] }
    for (index, clip) in misdated.enumerated() {
      guard let date = dates[clip.id] else { continue }
      let isExpired = cutoff.map { date < $0 } ?? false
      clips.append((clip.id, isExpired ? date : clip.place, index + 1))
    }
    return clips.sorted { ($0.place, $0.order, $0.id) < ($1.place, $1.order, $1.id) }.prefix(limit).map(\.id)
  }

  private func evictOldestUnpinned(
    expiredBefore cutoff: Double? = nil, limit: (GRDB.Database) throws -> Int
  ) throws -> (ids: [ItemID], hashes: [String]) {
    try db.write { db in
      let limit = try limit(db)
      guard limit > 0 else { return ([], []) }
      let ids = try oldestUnpinned(db, limit: limit, expiredBefore: cutoff)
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

  /// A clip's text and its files.
  private func plainText(of rows: [Row], goesOn: () -> Bool) throws -> [StoredRepresentation] {
    let formats = rows.map { (item: $0["pasteboardItem"] as Int, type: $0["type"] as String, data: $0) }
    func read(_ row: Row) throws -> Data {
      guard goesOn() else { throw CancellationError() }
      return try (row["blobHash"] as String?).map(blobs.read) ?? row["data"]
    }
    let files = try formats.filter { $0.type == PasteboardTypes.fileURL }
      .map { StoredRepresentation(pasteboardItem: $0.item, type: $0.type, data: try read($0.data)) }
    var texts = try TextExtraction.texts(of: formats, read: read)
    // Only a tab or spaces, in formatted text: that is what the person copied, unless there is a picture or a file.
    if texts.isEmpty, files.isEmpty, !formats.contains(where: { RepresentationKind.imageTypes.contains($0.type) }) {
      texts = try TextExtraction.texts(of: formats, keepsBlank: true, read: read)
    }
    return (texts.map { StoredRepresentation(pasteboardItem: $0.item, type: PasteboardTypes.plainText, data: $0.data) } + files)
      .sorted { $0.pasteboardItem < $1.pasteboardItem }
  }

  /// Whether `id` has more formatted text than is good for the main thread: over 64 KB. Looks at sizes only, also
  /// if plain text stands beside it: whether that holds a letter shows only when it is read.
  public func readsMuchForPlainText(_ id: ItemID) throws -> Bool {
    let id = current(id)
    let formats = try db.read { db in
      try Row.fetchAll(db, sql: "SELECT length(data) AS size, blobHash FROM representation WHERE itemId = ? AND type IN (?, ?)",
                       arguments: [id.rawValue, PasteboardTypes.rtf, PasteboardTypes.html])
    }
    var size = 0
    for format in formats {
      size += try (format["blobHash"] as String?).map { try blobs.payloadURL($0).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 } ?? format["size"]
      if size > 65_536 { return true }
    }
    return false
  }

  /// What to put on the pasteboard for `id`. Every plan carries the item-id marker and
  /// the original source app.
  /// `remember: false` reads a plan ahead of time: the pasteboard still holds an earlier item, so
  /// capture must not take the marker there for this one. `recordOwnWrite` names it once written.
  /// `goesOn` is asked before each format that a plain paste reads. After a no this throws `CancellationError`.
  /// The files of a plain paste are read outside the database's queue, so a slow one holds up nobody else.
  public func writePlan(for id: ItemID, mode: WriteMode, remember: Bool = true, goesOn: () -> Bool = { true }) throws -> WritePlan {
    // Before `current`: a clip that waits for its delete isn't given out as the whole copy it equalled half of.
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    let id = current(id)
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    func appName(_ db: GRDB.Database) throws -> String? {
      guard let row = try Row.fetchOne(db, sql: "SELECT sourceApp FROM item WHERE id = ?", arguments: [id.rawValue])
      else { throw ClipCoreError.unknownItem(id) }
      return row["sourceApp"]
    }
    var (sourceApp, selected): (String?, [StoredRepresentation]) = (nil, [])
    if mode == .plainText {
      let rows: [Row]
      (sourceApp, rows) = try db.read { db in
        try (appName(db), Row.fetchAll(db, sql: """
          SELECT pasteboardItem, type, CASE WHEN type IN (?2, ?3, ?4, ?5) THEN data END AS data, blobHash
          FROM representation WHERE itemId = ?1 ORDER BY pasteboardItem, ord
          """, arguments: [id.rawValue, PasteboardTypes.plainText, PasteboardTypes.rtf, PasteboardTypes.html, PasteboardTypes.fileURL]))
      }
      selected = try plainText(of: rows, goesOn: goesOn)
    }
    // One with neither text nor files is pasted as it is (F022).
    if selected.isEmpty { (sourceApp, selected) = try db.read { try (appName($0), storedRepresentations($0, itemID: id)) } }
    guard !selected.isEmpty else { throw ClipCoreError.unknownItem(id) }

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
    if remember { lock.withLock { lastWrittenItemID = id } }
    return WritePlan(items: items, itemID: id)
  }
}
