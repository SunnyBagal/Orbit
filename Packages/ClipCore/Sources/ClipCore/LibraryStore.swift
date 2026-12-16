import Foundation
import GRDB

/// Deterministic, metadata-only category for browsing saved clips in the Library window.
/// Computed from `ItemSummary` fields without reading external blobs.
public enum LibraryCategory: String, CaseIterable, Codable, Sendable, Identifiable {
  case links
  case code
  case notes
  case snippets
  case files
  case images

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .links: "Links"
    case .code: "Code & Commands"
    case .notes: "Notes & Prompts"
    case .snippets: "Snippets"
    case .files: "Files"
    case .images: "Images"
    }
  }

  public var symbolName: String {
    switch self {
    case .links: "globe"
    case .code: "terminal"
    case .notes: "text.alignleft"
    case .snippets: "text.bubble"
    case .files: "doc"
    case .images: "photo"
    }
  }

  /// Classifies a stored item using only its summary (panel, representation UTIs, title prefix).
  public static func classify(_ item: ItemSummary) -> LibraryCategory {
    if item.panel == .images { return .images }
    if item.representationTypes.contains(PasteboardTypes.fileURL) { return .files }

    let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if isLink(trimmed) { return .links }
    if isCodeOrCommand(trimmed) { return .code }
    if trimmed.count >= 120 || trimmed.contains("\n") || trimmed.contains("\r") { return .notes }
    return .snippets
  }

  private static func isLink(_ text: String) -> Bool {
    guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return false }
    let lower = text.lowercased()
    if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:") {
      return URL(string: text) != nil
    }
    if lower.hasPrefix("www."), text.contains(".") {
      return URL(string: "https://\(text)") != nil
    }
    return false
  }

  private static func isCodeOrCommand(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    let trimmedFirst = firstLine.trimmingCharacters(in: .whitespaces)
    let lowerFirst = trimmedFirst.lowercased()

    let commandPrefixes = [
      "git ", "swift ", "xcodebuild ", "brew ", "npm ", "pnpm ", "yarn ", "bun ",
      "python ", "python3 ", "pip ", "curl ", "ssh ", "scp ", "sudo ", "docker ",
      "kubectl ", "sqlite3 ", "defaults ", "launchctl ", "cd ", "ls ", "rg ", "grep ",
      "hc ", "gh ", "make ", "cargo ", "go ", "kill ", "chmod ", "ditto ", "mkdir ",
      "select ", "create table ", "create database ", "alter table ", "insert into ",
      "update ", "delete from ", "drop table ", "with ", "flush privileges",
      "import ", "export ", "const ", "let ", "var ", "func ", "struct ", "class ",
      "enum ", "def ", "async def ", "return ", "if ", "for ", "while ", "#!/", "```",
    ]
    if let hit = commandPrefixes.first(where: { lowerFirst.hasPrefix($0) }) {
      // "for the record" and "select the file" are prose. "SELECT COUNT(*)" and "git status" are not.
      let prose: Set<String> = [
        "if ", "for ", "while ", "with ", "go ", "make ", "let ", "return ",
        "select ", "update ", "class ", "export ", "import ", "cd ",
      ]
      let second = trimmedFirst.split(separator: " ").dropFirst().first.map { $0.lowercased() } ?? ""
      let stop: Set<String> = [
        "a", "an", "the", "to", "you", "your", "my", "our", "this", "that", "it", "me", "is", "of", "and",
      ]
      if !(prose.contains(hit) && stop.contains(second)) { return true }
    }
    if trimmedFirst.hasPrefix("~/") || trimmedFirst.hasPrefix("/Users/") || trimmedFirst.hasPrefix("/usr/")
      || trimmedFirst.hasPrefix("/var/") || trimmedFirst.hasPrefix("--") {
      return true
    }
    if text.contains("```") || text.contains(" -> ") || text.contains(" => ")
      || text.contains("::") || text.contains("();") || text.contains("{") && text.contains("}") {
      return true
    }
    return false
  }
}

/// Active sidebar selection in the Library window.
public enum LibraryScope: Equatable, Hashable, Sendable {
  case all
  case texts
  case images
  case pinned
  case category(LibraryCategory)
  case app(String)
}

/// Filter parameters for a keyset-paged Library query.
public struct LibraryFilter: Equatable, Sendable {
  public var scope: LibraryScope
  public var query: String

  public init(scope: LibraryScope = .all, query: String = "") {
    self.scope = scope
    self.query = query
  }
}

/// One application entry in the Library sidebar, ordered by saved item count.
public struct LibraryAppBucket: Equatable, Sendable, Identifiable {
  public let bundleID: String
  public let count: Int
  public var id: String { bundleID }

  public init(bundleID: String, count: Int) {
    self.bundleID = bundleID
    self.count = count
  }
}

/// Aggregate shape-only statistics for the Library window header/stats card.
public struct LibraryStats: Equatable, Sendable {
  public let totalItems: Int
  public let textItems: Int
  public let imageItems: Int
  public let pinnedItems: Int
  public let todayItems: Int
  public let yesterdayItems: Int
  public let totalCopies: Int
  public let storageBytes: Int
  public let topApps: [LibraryAppBucket]

  public init(
    totalItems: Int,
    textItems: Int,
    imageItems: Int,
    pinnedItems: Int,
    todayItems: Int,
    yesterdayItems: Int,
    totalCopies: Int,
    storageBytes: Int,
    topApps: [LibraryAppBucket]
  ) {
    self.totalItems = totalItems
    self.textItems = textItems
    self.imageItems = imageItems
    self.pinnedItems = pinnedItems
    self.todayItems = todayItems
    self.yesterdayItems = yesterdayItems
    self.totalCopies = totalCopies
    self.storageBytes = storageBytes
    self.topApps = topApps
  }
}

/// One keyset-paged slice of Library items.
public struct LibraryPage: Equatable, Sendable {
  public let items: [ItemSummary]
  public let next: PageCursor?

  public init(items: [ItemSummary], next: PageCursor?) {
    self.items = items
    self.next = next
  }
}

/// Stored original image bytes + canonical file extension ready for export.
public struct ExportableImage: Equatable, Sendable {
  public let type: String
  public let fileExtension: String
  public let data: Data

  public init(type: String, fileExtension: String, data: Data) {
    self.type = type
    self.fileExtension = fileExtension
    self.data = data
  }
}

extension ClipStore {
  /// Fetches one keyset-paged slice for the Library window across all scopes, categories,
  /// source apps, and optional search queries. Never loads the full history table.
  public func libraryPage(
    filter: LibraryFilter = LibraryFilter(),
    after cursor: PageCursor? = nil,
    limit: Int = 50
  ) throws -> LibraryPage {
    let clampedLimit = max(1, min(limit, 200))
    let trimmedQuery = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)

    // Category filters that depend on text/title heuristics scan bounded keyset batches
    // so even a 100,000-row store stays fast and memory-bounded.
    if case .category(let category) = filter.scope, category != .images {
      return try libraryCategoryPage(
        category: category,
        query: trimmedQuery,
        after: cursor,
        limit: clampedLimit
      )
    }

    return try db.read { db in
      try fetchLibrarySQLPage(
        db,
        scope: filter.scope,
        query: trimmedQuery,
        after: cursor,
        limit: clampedLimit
      )
    }
  }

  /// Fast aggregate counts and top source-app buckets for the Library sidebar and stats card.
  public func libraryStats(now: Date = Date(), calendar: Calendar = .current) throws -> LibraryStats {
    let startOfToday = calendar.startOfDay(for: now)
    let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday.addingTimeInterval(-86_400)
    let todayEpoch = startOfToday.timeIntervalSince1970
    let yesterdayEpoch = startOfYesterday.timeIntervalSince1970

    let pending = pendingDeleteSnapshot().ids
    let snapshot = try db.read { db -> (
      total: Int, text: Int, images: Int, pinned: Int,
      today: Int, yesterday: Int, copies: Int, apps: [LibraryAppBucket]
    ) in
      var statsSQL = """
        SELECT
          COUNT(*) AS total,
          COALESCE(SUM(CASE WHEN panel = 'text' THEN 1 ELSE 0 END), 0) AS textCount,
          COALESCE(SUM(CASE WHEN panel = 'images' THEN 1 ELSE 0 END), 0) AS imageCount,
          COALESCE(SUM(CASE WHEN pinOrder IS NOT NULL THEN 1 ELSE 0 END), 0) AS pinnedCount,
          COALESCE(SUM(CASE WHEN lastCopiedAt >= ? THEN 1 ELSE 0 END), 0) AS todayCount,
          COALESCE(SUM(CASE WHEN lastCopiedAt >= ? AND lastCopiedAt < ? THEN 1 ELSE 0 END), 0) AS yesterdayCount,
          COALESCE(SUM(numberOfCopies), 0) AS totalCopies
        FROM item
        """
      var statsArgs: StatementArguments = [todayEpoch, yesterdayEpoch, todayEpoch]
      if let excl = Self.pendingExclusionClause(pending: pending) {
        statsSQL += " WHERE \(excl.sql)"
        statsArgs += excl.arguments
      }
      let row = try Row.fetchOne(db, sql: statsSQL, arguments: statsArgs)

      var appSQL = "SELECT sourceApp, COUNT(*) AS cnt FROM item WHERE sourceApp IS NOT NULL AND sourceApp <> ''"
      var appArgs: StatementArguments = []
      if let excl = Self.pendingExclusionClause(pending: pending) {
        appSQL += " AND \(excl.sql)"
        appArgs += excl.arguments
      }
      appSQL += " GROUP BY sourceApp ORDER BY cnt DESC, sourceApp ASC LIMIT 20"
      let appRows = try Row.fetchAll(db, sql: appSQL, arguments: appArgs)
      let apps = appRows.map { LibraryAppBucket(bundleID: $0["sourceApp"], count: $0["cnt"]) }

      return (
        total: row?["total"] ?? 0,
        text: row?["textCount"] ?? 0,
        images: row?["imageCount"] ?? 0,
        pinned: row?["pinnedCount"] ?? 0,
        today: row?["todayCount"] ?? 0,
        yesterday: row?["yesterdayCount"] ?? 0,
        copies: row?["totalCopies"] ?? 0,
        apps: apps
      )
    }

    let storageBytes = (try? libraryStorageBytes()) ?? 0
    return LibraryStats(
      totalItems: snapshot.total,
      textItems: snapshot.text,
      imageItems: snapshot.images,
      pinnedItems: snapshot.pinned,
      todayItems: snapshot.today,
      yesterdayItems: snapshot.yesterday,
      totalCopies: snapshot.copies,
      storageBytes: storageBytes,
      topApps: snapshot.apps
    )
  }

  /// Bytes on disk (database, WAL, payloads, thumbnails) for the stats card. Unlike
  /// `diskUsage()`, it doesn't check each blob against the database for orphans: the
  /// Library reloads stats after every capture while it is open, and that check costs one
  /// read per stored file for a number the card never shows.
  func libraryStorageBytes() throws -> Int {
    func bytes(_ file: String) -> Int {
      let url = directory.appendingPathComponent(file)
      return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    }
    let usage = try blobs.usage { hashes in Array(repeating: true, count: hashes.count) }
    return bytes("orbit.sqlite") + bytes("orbit.sqlite-wal") + usage.bytes
  }

  /// Extracts full readable plain text for exporting a saved item to a `.txt` file.
  public func exportableText(for id: ItemID) throws -> String {
    let summary = try summary(id)
    let reps = try representations(id)
    if let plain = reps.first(where: { $0.type == PasteboardTypes.plainText }), !plain.data.isEmpty {
      // Lossy decode: a stray invalid byte must not drop the whole text for the title.
      return String(decoding: plain.data, as: UTF8.self)
    }
    if let rich = reps.first(where: { $0.type == PasteboardTypes.rtf }) {
      let extracted = TextExtraction.rtf(rich.data)
      if !extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return extracted
      }
    }
    if let markup = reps.first(where: { $0.type == PasteboardTypes.html }) {
      let extracted = TextExtraction.html(markup.data)
      if !extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return extracted
      }
    }
    let fileURLs = reps.filter { $0.type == PasteboardTypes.fileURL }.compactMap { rep -> String? in
      URL(dataRepresentation: rep.data, relativeTo: nil)?.path
    }
    if !fileURLs.isEmpty {
      return fileURLs.joined(separator: "\n")
    }
    return summary.title
  }

  /// Loads the stored image representation bytes and canonical extension for exporting an image item.
  public func exportableImage(for id: ItemID) throws -> ExportableImage? {
    let summary = try summary(id)
    guard summary.panel == .images else { return nil }
    let reps = try representations(id)
    for type in RepresentationKind.imageTypes {
      if let rep = reps.first(where: { $0.type == type }), !rep.data.isEmpty {
        return ExportableImage(type: rep.type, fileExtension: Self.fileExtension(forImageType: rep.type), data: rep.data)
      }
    }
    return nil
  }

  private static func fileExtension(forImageType type: String) -> String {
    switch type {
    case PasteboardTypes.png: "png"
    case PasteboardTypes.jpeg: "jpg"
    case PasteboardTypes.heic: "heic"
    case PasteboardTypes.gif: "gif"
    case PasteboardTypes.tiff: "tiff"
    default: "png"
    }
  }

  private func libraryCategoryPage(
    category: LibraryCategory,
    query: String,
    after cursor: PageCursor?,
    limit: Int
  ) throws -> LibraryPage {
    var collected: [ItemSummary] = []
    var scanCursor = cursor
    let batchSize = max(limit * 2, 100)
    // After `softBatchLimit` batches a partial page is returned with a cursor. An empty page
    // is never returned while rows remain: the Library loads the next page when its last row
    // appears, so an empty page with a cursor would strand a rare category as "no clips".
    let softBatchLimit = 10
    var batches = 0

    while true {
      if batches >= softBatchLimit, !collected.isEmpty {
        return LibraryPage(items: collected, next: scanCursor)
      }
      batches += 1
      let batch = try db.read { db in
        try fetchLibrarySQLPage(
          db,
          scope: .texts,
          query: query,
          after: scanCursor,
          limit: batchSize
        )
      }
      if batch.items.isEmpty {
        return LibraryPage(items: collected, next: nil)
      }
      for (index, item) in batch.items.enumerated() {
        let itemCursor = PageCursor(lastCopiedAt: item.lastCopiedAt, id: item.id)
        if LibraryCategory.classify(item) == category {
          collected.append(item)
          if collected.count == limit {
            let hasMore = index + 1 < batch.items.count || batch.next != nil
            return LibraryPage(items: collected, next: hasMore ? itemCursor : nil)
          }
        }
        scanCursor = itemCursor
      }
      guard let nextCursor = batch.next else {
        return LibraryPage(items: collected, next: nil)
      }
      scanCursor = nextCursor
    }
  }

  /// Representation types for a page of items in one query (pages hold at most 201 ids,
  /// far below SQLite's bound-parameter limit), in `ord` order per item.
  static func typesByItem(_ db: GRDB.Database, _ ids: [String]) throws -> [String: [String]] {
    guard !ids.isEmpty else { return [:] }
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
    var result: [String: [String]] = [:]
    result.reserveCapacity(ids.count)
    let rows = try Row.fetchCursor(db, sql: """
      SELECT itemId, type FROM representation WHERE itemId IN (\(placeholders)) ORDER BY itemId, ord
      """, arguments: StatementArguments(ids))
    while let row = try rows.next() {
      result[row["itemId"] as String, default: []].append(row["type"])
    }
    return result
  }

  private func fetchLibrarySQLPage(
    _ db: GRDB.Database,
    scope: LibraryScope,
    query: String,
    after cursor: PageCursor?,
    limit: Int
  ) throws -> LibraryPage {
    var from = "item"
    var conditions: [String] = []
    var arguments: StatementArguments = []

    if !query.isEmpty {
      let filter = SearchIndex.Filter(query).clauses
      from = filter.from
      conditions.append("(\(filter.condition))")
      arguments += filter.arguments
    }

    switch scope {
    case .all:
      break
    case .texts:
      conditions.append("item.panel = ?")
      arguments += [Panel.text.rawValue]
    case .images, .category(.images):
      conditions.append("item.panel = ?")
      arguments += [Panel.images.rawValue]
    case .pinned:
      conditions.append("item.pinOrder IS NOT NULL")
    case .app(let bundleID):
      conditions.append("item.sourceApp = ?")
      arguments += [bundleID]
    case .category:
      conditions.append("item.panel = ?")
      arguments += [Panel.text.rawValue]
    }

    if let excl = Self.pendingExclusionClause(column: "item.id", pending: pendingDeleteSnapshot().ids) {
      conditions.append(excl.sql)
      arguments += excl.arguments
    }

    if let cursor {
      let t = cursor.lastCopiedAt.timeIntervalSince1970
      conditions.append("(item.lastCopiedAt < ? OR (item.lastCopiedAt = ? AND item.id < ?))")
      arguments += [t, t, cursor.id.rawValue]
    }

    let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
    let sql = """
      SELECT item.* FROM \(from)
      \(whereClause)
      ORDER BY item.lastCopiedAt DESC, item.id DESC
      LIMIT ?
      """
    arguments += [limit + 1]

    let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
    let pageRows = Array(rows.prefix(limit))
    let typesByItem = try Self.typesByItem(db, pageRows.map { $0["id"] as String })
    let items = pageRows.map { row in
      ItemSummary(row: row, representationTypes: typesByItem[row["id"] as String] ?? [])
    }
    let next = rows.count > limit ? items.last.map { PageCursor(lastCopiedAt: $0.lastCopiedAt, id: $0.id) } : nil
    return LibraryPage(items: items, next: next)
  }
}
