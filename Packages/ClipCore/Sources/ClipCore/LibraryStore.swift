import Darwin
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
    return classifyTextTitle(item.title)
  }

  /// Classifies a non-image, non-file clip from its title alone.
  static func classifyTextTitle(_ title: String) -> LibraryCategory {
    var title = title
    return title.withUTF8(classifyPlainTitle) ?? classifyAnyTitle(title)
  }

  /// `classifyAnyTitle` for a title in plain ASCII, byte by byte: a first count reads every title.
  /// Nil when the title has other characters, or a carriage return, which joins the line feed after it.
  static func classifyPlainTitle(_ title: UnsafeBufferPointer<UInt8>) -> LibraryCategory? {
    guard title.allSatisfy({ $0 < 0x80 && $0 != 0x0D }) else { return nil }
    func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
    func trimmed(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> Slice<UnsafeBufferPointer<UInt8>> {
      guard let first = bytes.firstIndex(where: { !isSpace($0) }), let last = bytes.lastIndex(where: { !isSpace($0) })
      else { return bytes.prefix(0) }
      return bytes[first...last]
    }
    let text = trimmed(title[...])
    guard let first = text.first else { return .snippets }
    if "hHmMwW".utf8.contains(first), !text.contains(where: isSpace),
       isLink(String(decoding: text, as: UTF8.self)) { return .links }

    let line = trimmed(text.prefix { !(0x0A...0x0C).contains($0) })
    func lower(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 32 : byte }
    func starts(_ prefix: [UInt8]) -> Bool {
      line.count >= prefix.count && zip(line, prefix).allSatisfy { lower($0) == $1 }
    }
    if let command = plainCommandPrefixes[Int(lower(first))].first(where: { starts($0.bytes) }) {
      guard command.prose else { return .code }
      let second = line.drop { $0 != 0x20 }.drop { $0 == 0x20 }.prefix { $0 != 0x20 }
      if !proseStopWords.contains(String(decoding: second, as: UTF8.self).lowercased()) { return .code }
    }
    if first == UInt8(ascii: "~") || first == UInt8(ascii: "/") || first == UInt8(ascii: "-"),
       ["~/", "/Users/", "/usr/", "/var/", "--"].contains(where: { line.starts(with: $0.utf8) }) { return .code }
    if hasCodeSyntaxMarker(UnsafeBufferPointer(rebasing: text)) { return .code }
    return text.count >= 120 || text.contains(0x0A) ? .notes : .snippets
  }

  /// `commandPrefixes` as bytes, by first byte, in the same order.
  private static let plainCommandPrefixes: [[(bytes: [UInt8], prose: Bool)]] = (0..<128).map { byte in
    commandPrefixesByFirstByte[UInt8(byte), default: []].map { (Array($0.utf8), prosePrefixes.contains($0)) }
  }

  static func classifyAnyTitle(_ title: String) -> LibraryCategory {
    let trimmed: String
    if let first = title.first, let last = title.last, !first.isWhitespace, !last.isWhitespace {
      trimmed = title
    } else {
      trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if isLink(trimmed) { return .links }
    if isCodeOrCommand(trimmed) { return .code }
    if trimmed.count >= 120 || trimmed.contains("\n") || trimmed.contains("\r") { return .notes }
    return .snippets
  }

  private static func isLink(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    // Fast-reject before scanning for whitespace or lowercasing: every link starts with h/H, m/M, or w/W.
    guard let firstByte = text.utf8.first else { return false }
    switch firstByte {
    case UInt8(ascii: "h"), UInt8(ascii: "H"),
         UInt8(ascii: "m"), UInt8(ascii: "M"),
         UInt8(ascii: "w"), UInt8(ascii: "W"):
      break
    default:
      return false
    }
    guard !text.contains(where: \.isWhitespace) else { return false }
    let prefix = text.prefix(8).lowercased()
    if prefix.hasPrefix("https://") || prefix.hasPrefix("http://") || prefix.hasPrefix("mailto:") {
      return URL(string: text) != nil
    }
    if prefix.hasPrefix("www."), text.contains(".") {
      return URL(string: "https://\(text)") != nil
    }
    return false
  }

  private static let commandPrefixes: [String] = [
    "git ", "swift ", "xcodebuild ", "brew ", "npm ", "pnpm ", "yarn ", "bun ",
    "python ", "python3 ", "pip ", "curl ", "ssh ", "scp ", "sudo ", "docker ",
    "kubectl ", "sqlite3 ", "defaults ", "launchctl ", "cd ", "ls ", "rg ", "grep ",
    "hc ", "gh ", "make ", "cargo ", "go ", "kill ", "chmod ", "ditto ", "mkdir ",
    "select ", "create table ", "create database ", "alter table ", "insert into ",
    "update ", "delete from ", "drop table ", "with ", "flush privileges",
    "import ", "export ", "const ", "let ", "var ", "func ", "struct ", "class ",
    "enum ", "def ", "async def ", "return ", "if ", "for ", "while ", "#!/", "```",
  ]

  private static let commandPrefixesByFirstByte: [UInt8: [String]] = {
    var table: [UInt8: [String]] = [:]
    for prefix in commandPrefixes {
      if let b = prefix.utf8.first {
        table[b, default: []].append(prefix)
      }
    }
    return table
  }()

  private static let prosePrefixes: Set<String> = [
    "if ", "for ", "while ", "with ", "go ", "make ", "let ", "return ",
    "select ", "update ", "class ", "export ", "import ", "cd ",
  ]

  private static let proseStopWords: Set<String> = [
    "a", "an", "the", "to", "you", "your", "my", "our", "this", "that", "it", "me", "is", "of", "and",
  ]

  /// Single-pass UTF-8 check for code syntax markers: "```", " -> ", " => ", "::", "();", or both "{" and "}".
  private static func containsCodeSyntaxMarker(_ text: String) -> Bool {
    var text = text
    return text.withUTF8(hasCodeSyntaxMarker)
  }

  private static func hasCodeSyntaxMarker(_ utf8: UnsafeBufferPointer<UInt8>) -> Bool {
    let count = utf8.count
    guard count >= 2 else { return false }
    var hasOpenBrace = false
    var hasCloseBrace = false
    var i = utf8.startIndex
    let end = utf8.endIndex
    while i < end {
      let b = utf8[i]
      switch b {
      case UInt8(ascii: "{"):
        hasOpenBrace = true
        if hasCloseBrace { return true }
      case UInt8(ascii: "}"):
        hasCloseBrace = true
        if hasOpenBrace { return true }
      case UInt8(ascii: ":"):
        let n1 = utf8.index(after: i)
        if n1 < end, utf8[n1] == UInt8(ascii: ":") { return true }
      case UInt8(ascii: "`"):
        let n1 = utf8.index(after: i)
        if n1 < end, utf8[n1] == UInt8(ascii: "`") {
          let n2 = utf8.index(after: n1)
          if n2 < end, utf8[n2] == UInt8(ascii: "`") { return true }
        }
      case UInt8(ascii: "("):
        let n1 = utf8.index(after: i)
        if n1 < end, utf8[n1] == UInt8(ascii: ")") {
          let n2 = utf8.index(after: n1)
          if n2 < end, utf8[n2] == UInt8(ascii: ";") { return true }
        }
      case UInt8(ascii: " "):
        let n1 = utf8.index(after: i)
        if n1 < end {
          let b1 = utf8[n1]
          if b1 == UInt8(ascii: "-") || b1 == UInt8(ascii: "=") {
            let n2 = utf8.index(after: n1)
            if n2 < end, utf8[n2] == UInt8(ascii: ">") {
              let n3 = utf8.index(after: n2)
              if n3 < end, utf8[n3] == UInt8(ascii: " ") { return true }
            }
          }
        }
      default:
        break
      }
      i = utf8.index(after: i)
    }
    return false
  }

  private static func isCodeOrCommand(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    let firstLineSub: Substring
    if let nl = text.firstIndex(where: \.isNewline) {
      firstLineSub = text[..<nl]
    } else {
      firstLineSub = text[...]
    }
    var start = firstLineSub.startIndex
    var end = firstLineSub.endIndex
    while start < end, firstLineSub[start].isWhitespace { start = firstLineSub.index(after: start) }
    while end > start, firstLineSub[firstLineSub.index(before: end)].isWhitespace { end = firstLineSub.index(before: end) }
    let trimmedFirst = firstLineSub[start..<end]

    if let firstRaw = trimmedFirst.utf8.first {
      let firstLower = (firstRaw >= 65 && firstRaw <= 90) ? (firstRaw + 32) : firstRaw
      if let candidates = commandPrefixesByFirstByte[firstLower] {
        // Longest command prefix is 16 characters ("flush privileges" / "create database ").
        let lowerPrefix = trimmedFirst.prefix(20).lowercased()
        if let hit = candidates.first(where: { lowerPrefix.hasPrefix($0) }) {
          // "for the record" and "select the file" are prose. "SELECT COUNT(*)" and "git status" are not.
          if prosePrefixes.contains(hit) {
            var idx = trimmedFirst.startIndex
            while idx < trimmedFirst.endIndex && trimmedFirst[idx] != " " { idx = trimmedFirst.index(after: idx) }
            while idx < trimmedFirst.endIndex && trimmedFirst[idx] == " " { idx = trimmedFirst.index(after: idx) }
            let wordStart = idx
            while idx < trimmedFirst.endIndex && trimmedFirst[idx] != " " { idx = trimmedFirst.index(after: idx) }
            let second = trimmedFirst[wordStart..<idx].lowercased()
            if !proseStopWords.contains(second) { return true }
          } else {
            return true
          }
        }
      }
      if firstRaw == UInt8(ascii: "~") || firstRaw == UInt8(ascii: "/") || firstRaw == UInt8(ascii: "-") {
        if trimmedFirst.hasPrefix("~/") || trimmedFirst.hasPrefix("/Users/") || trimmedFirst.hasPrefix("/usr/")
          || trimmedFirst.hasPrefix("/var/") || trimmedFirst.hasPrefix("--") {
          return true
        }
      }
    }
    return containsCodeSyntaxMarker(text)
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

/// What the Library's header counts: clips per panel, pins and days.
public struct LibraryTotals: Equatable, Sendable {
  public let textItems: Int
  public let imageItems: Int
  public let pinnedItems: Int
  public let todayItems: Int
  public let yesterdayItems: Int
  public var totalItems: Int { textItems + imageItems }
}

extension LibraryStats {
  init(totals: LibraryTotals, totalCopies: Int, storageBytes: Int, topApps: [LibraryAppBucket]) {
    self.init(
      totalItems: totals.totalItems, textItems: totals.textItems, imageItems: totals.imageItems,
      pinnedItems: totals.pinnedItems, todayItems: totals.todayItems, yesterdayItems: totals.yesterdayItems,
      totalCopies: totalCopies, storageBytes: storageBytes, topApps: topApps)
  }

  /// The part that `libraryTotals` answers alone.
  public var totals: LibraryTotals {
    LibraryTotals(textItems: textItems, imageItems: imageItems, pinnedItems: pinnedItems,
                  todayItems: todayItems, yesterdayItems: yesterdayItems)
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

    // Category filters that depend on text/title heuristics or file-URL representation checks
    // scan bounded keyset ranges in a single read transaction, fetching representation types
    // only for matched rows.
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

  /// Makes the full count if there is none yet, and lets pages load between its steps.
  /// With `onlyClips` it stops when the totals are known, before it looks for the files.
  func countInSteps(onlyClips: Bool = false) throws {
    try readAhead()
    while try !db.read({ try tally.advance($0, onlyClips: onlyClips) }) {}
  }

  /// The numbers in the Library's header. They read no clip, so they don't wait for the first full count.
  public func libraryTotals(now: Date = Date(), calendar: Calendar = .current) throws -> LibraryTotals {
    let pending = pendingDeleteSnapshot().ids
    return try db.read { try Self.totals($0, excluding: pending, now: now, calendar: calendar).totals }
  }

  /// The header's numbers, and how often each panel changed.
  private static func totals(
    _ db: GRDB.Database, excluding pending: [String], now: Date, calendar: Calendar
  ) throws -> (totals: LibraryTotals, textVersion: Int, imageVersion: Int) {
    let startOfToday = calendar.startOfDay(for: now)
    let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday.addingTimeInterval(-86_400)
    let todayEpoch = startOfToday.timeIntervalSince1970
    let yesterdayEpoch = startOfYesterday.timeIntervalSince1970
    let pendingClause = pendingExclusionClause(pending: pending)
    var textCount = 0
    var textVersion = 0
    var imageCount = 0
    var imageVersion = 0
    for row in try Row.fetchAll(db, sql: "SELECT panel, itemCount, version FROM panel_stats") {
      let panel: String = row["panel"]
      let count: Int = row["itemCount"]
      let version: Int = row["version"]
      if panel == Panel.text.rawValue {
        textCount = count
        textVersion = version
      } else if panel == Panel.images.rawValue {
        imageCount = count
        imageVersion = version
      }
    }
    if !pending.isEmpty {
      let chunkSize = 500
      var offset = 0
      while offset < pending.count {
        let end = min(offset + chunkSize, pending.count)
        let slice = Array(pending[offset..<end])
        offset = end
        let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
        for row in try Row.fetchAll(
          db,
          sql: "SELECT panel, COUNT(*) AS cnt FROM item WHERE id IN (\(placeholders)) GROUP BY panel",
          arguments: StatementArguments(slice)
        ) {
          let panel: String = row["panel"]
          let count: Int = row["cnt"]
          if panel == Panel.text.rawValue {
            textCount = max(0, textCount - count)
          } else if panel == Panel.images.rawValue {
            imageCount = max(0, imageCount - count)
          }
        }
      }
    }

    let pinned: Int
    if let pendingClause {
      let pinnedArgs = pendingClause.arguments + pendingClause.arguments
      pinned = try Int.fetchOne(db, sql: """
        SELECT
          (SELECT COUNT(*) FROM item INDEXED BY item_pins WHERE panel = 'text' AND pinOrder IS NOT NULL AND \(pendingClause.sql))
          + (SELECT COUNT(*) FROM item INDEXED BY item_pins WHERE panel = 'images' AND pinOrder IS NOT NULL AND \(pendingClause.sql))
        """, arguments: pinnedArgs) ?? 0
    } else {
      pinned = try Int.fetchOne(db, sql: """
        SELECT
          (SELECT COUNT(*) FROM item INDEXED BY item_pins WHERE panel = 'text' AND pinOrder IS NOT NULL)
          + (SELECT COUNT(*) FROM item INDEXED BY item_pins WHERE panel = 'images' AND pinOrder IS NOT NULL)
        """) ?? 0
    }

    let dayRow: Row?
    if let pendingClause {
      var dayArgs: StatementArguments = [todayEpoch]
      dayArgs += pendingClause.arguments
      dayArgs += [todayEpoch]
      dayArgs += pendingClause.arguments
      dayArgs += [yesterdayEpoch, todayEpoch]
      dayArgs += pendingClause.arguments
      dayArgs += [yesterdayEpoch, todayEpoch]
      dayArgs += pendingClause.arguments
      dayRow = try Row.fetchOne(db, sql: """
        SELECT
          (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'text' AND lastCopiedAt >= ? AND \(pendingClause.sql))
          + (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'images' AND lastCopiedAt >= ? AND \(pendingClause.sql)) AS todayCount,
          (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'text' AND lastCopiedAt >= ? AND lastCopiedAt < ? AND \(pendingClause.sql))
          + (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'images' AND lastCopiedAt >= ? AND lastCopiedAt < ? AND \(pendingClause.sql)) AS yesterdayCount
        """, arguments: dayArgs)
    } else {
      dayRow = try Row.fetchOne(db, sql: """
        SELECT
          (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'text' AND lastCopiedAt >= ?)
          + (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'images' AND lastCopiedAt >= ?) AS todayCount,
          (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'text' AND lastCopiedAt >= ? AND lastCopiedAt < ?)
          + (SELECT COUNT(*) FROM item INDEXED BY item_page WHERE panel = 'images' AND lastCopiedAt >= ? AND lastCopiedAt < ?) AS yesterdayCount
        """, arguments: [todayEpoch, todayEpoch, yesterdayEpoch, todayEpoch, yesterdayEpoch, todayEpoch])
    }
    return (LibraryTotals(
      textItems: textCount, imageItems: imageCount, pinnedItems: pinned,
      todayItems: dayRow?["todayCount"] ?? 0, yesterdayItems: dayRow?["yesterdayCount"] ?? 0
    ), textVersion, imageVersion)
  }

  /// Fast aggregate counts and top source-app buckets for the Library sidebar and stats card.
  /// Without `withStorage`, `storageBytes` is 0: adding up the files looks at each one, the first time.
  public func libraryStats(now: Date = Date(), calendar: Calendar = .current, withStorage: Bool = true) throws -> LibraryStats {
    let pendingSnapshot = pendingDeleteSnapshot()
    let pending = pendingSnapshot.ids
    try countInSteps(onlyClips: true)
    let snapshot = try db.read { db -> (
      totals: LibraryTotals,
      signature: String,
      cached: LibraryAggregatesCache?,
      copies: Int,
      apps: [LibraryAppBucket],
      appCounts: [String: Int]
    ) in
      let (totals, textVersion, imageVersion) = try Self.totals(db, excluding: pending, now: now, calendar: calendar)
      let signature = "\(totals.textItems):\(textVersion)|\(totals.imageItems):\(imageVersion)|p:\(pendingSnapshot.version)"
      if let cached = self.cachedLibraryAggregates(for: signature) {
        return (totals, signature, cached, cached.totalCopies, cached.topApps, cached.appCounts)
      }

      // The first time this reads every clip, once for these totals and the categories after them.
      let counts = try self.tally.totals(db, excluding: pending)
      var buckets = counts.apps.map { LibraryAppBucket(bundleID: $0.key, count: $0.value) }
      buckets.sort { lhs, rhs in
        if lhs.count != rhs.count { return lhs.count > rhs.count }
        return lhs.bundleID < rhs.bundleID
      }
      let topApps = Array(buckets.prefix(20))
      return (totals, signature, nil, counts.copies, topApps, counts.apps)
    }

    let blobBytes = snapshot.cached?.storageBytes ?? (withStorage ? blobs.totalBytes() : nil)
    if snapshot.cached == nil || snapshot.cached?.storageBytes != blobBytes {
      storeLibraryAggregates(LibraryAggregatesCache(
        signature: snapshot.signature,
        pendingVersion: pendingSnapshot.version,
        totalItems: snapshot.totals.totalItems,
        totalCopies: snapshot.copies,
        topApps: snapshot.apps,
        appCounts: snapshot.appCounts,
        storageBytes: blobBytes
      ))
    }

    return LibraryStats(
      totals: snapshot.totals,
      totalCopies: snapshot.copies,
      storageBytes: withStorage ? Self.sqliteFilesBytes(in: directory) + (blobBytes ?? 0) : 0,
      topApps: snapshot.apps
    )
  }

  /// Bytes on disk (database, WAL, payloads, thumbnails) for the stats card. Unlike
  /// `diskUsage()`, it doesn't check each blob against the database for orphans: the
  /// Library reloads stats after every capture while it is open, and that check costs one
  /// read per stored file for a number the card never shows.
  func libraryStorageBytes() throws -> Int {
    Self.sqliteFilesBytes(in: directory) + blobs.totalBytes()
  }

  private static func sqliteFilesBytes(in directory: URL) -> Int {
    func fileBytes(_ name: String) -> Int {
      var st = stat()
      let path = directory.appendingPathComponent(name).path
      return stat(path, &st) == 0 ? Int(st.st_size) : 0
    }
    return fileBytes("orbit.sqlite") + fileBytes("orbit.sqlite-wal")
  }

  /// Extracts full readable plain text for exporting a saved item to a `.txt` file.
  public func exportableText(for id: ItemID) throws -> String {
    let summary = try summary(id)
    let reps = try representations(id)
    return Self.extractExportableText(title: summary.title, representations: reps)
  }

  /// Batched plain-text extraction for exporting many saved items in bounded read transactions
  /// instead of two transactions per item. Preserves `exportableText(for:)` precedence exactly
  /// and excludes staged pending-delete items.
  public func exportableTexts(for ids: [ItemID]) throws -> [ItemID: String] {
    let initialPending = Set(pendingDeleteSnapshot().ids)
    var unique: [String] = []
    var seen: Set<String> = []
    unique.reserveCapacity(ids.count)
    for id in ids where !initialPending.contains(id.rawValue) && seen.insert(id.rawValue).inserted {
      unique.append(id.rawValue)
    }
    guard !unique.isEmpty else { return [:] }

    struct RawRep {
      let type: String
      let data: Data
      let blobHash: String?
    }

    let exportTypes = [
      PasteboardTypes.plainText,
      PasteboardTypes.rtf,
      PasteboardTypes.html,
      PasteboardTypes.fileURL,
    ]
    let batchSize = 250
    var result: [ItemID: String] = [:]
    result.reserveCapacity(unique.count)

    var offset = 0
    while offset < unique.count {
      let end = min(offset + batchSize, unique.count)
      let slice = Array(unique[offset..<end]).filter { !isPendingDelete(ItemID($0)) }
      offset = end
      guard !slice.isEmpty else { continue }

      let (titles, rawRepsByItem) = try db.read { db -> ([String: String], [String: [RawRep]]) in
        let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
        let idArgs = StatementArguments(slice)

        var titles: [String: String] = [:]
        titles.reserveCapacity(slice.count)
        let titleRows = try Row.fetchCursor(
          db,
          sql: "SELECT id, title FROM item WHERE id IN (\(placeholders))",
          arguments: idArgs
        )
        while let row = try titleRows.next() {
          titles[row["id"] as String] = row["title"]
        }

        var repsByItem: [String: [RawRep]] = [:]
        repsByItem.reserveCapacity(slice.count)
        var repArgs: [any DatabaseValueConvertible] = slice
        repArgs.append(contentsOf: exportTypes)
        let repRows = try Row.fetchCursor(
          db,
          sql: """
            SELECT itemId, type, data, blobHash FROM representation
            WHERE itemId IN (\(placeholders)) AND type IN (?, ?, ?, ?)
            ORDER BY itemId, pasteboardItem, ord
            """,
          arguments: StatementArguments(repArgs)
        )
        while let row = try repRows.next() {
          let itemID: String = row["itemId"]
          repsByItem[itemID, default: []].append(RawRep(
            type: row["type"],
            data: row["data"],
            blobHash: row["blobHash"]
          ))
        }
        return (titles, repsByItem)
      }

      for id in slice {
        guard let title = titles[id] else { continue }
        let rawReps = rawRepsByItem[id] ?? []
        let text: String = try autoreleasepool {
          func resolve(_ rep: RawRep) throws -> Data {
            if let hash = rep.blobHash { return try blobs.read(hash) }
            return rep.data
          }
          // Plain text of only spaces waits: the rich text beside it may say more.
          let plain = try rawReps.first { $0.type == PasteboardTypes.plainText }.map(resolve) ?? Data()
          if !TextExtraction.isBlank(plain) { return String(decoding: plain, as: UTF8.self) }
          if let rich = rawReps.first(where: { $0.type == PasteboardTypes.rtf }) {
            let extracted = TextExtraction.rtf(try resolve(rich))
            if !TextExtraction.isBlank(extracted) {
              return extracted
            }
          }
          if let markup = rawReps.first(where: { $0.type == PasteboardTypes.html }) {
            let extracted = TextExtraction.html(try resolve(markup))
            if !TextExtraction.isBlank(extracted) {
              return extracted
            }
          }
          if !plain.isEmpty { return String(decoding: plain, as: UTF8.self) }
          let fileReps = rawReps.filter { $0.type == PasteboardTypes.fileURL }
          if !fileReps.isEmpty {
            let fileURLs = try fileReps.compactMap { rep -> String? in
              URL(dataRepresentation: try resolve(rep), relativeTo: nil)?.path
            }
            if !fileURLs.isEmpty {
              return fileURLs.joined(separator: "\n")
            }
          }
          return title
        }
        result[ItemID(id)] = text
      }
    }
    return result
  }

  private static func extractExportableText(title: String, representations reps: [Representation]) -> String {
    // Lossy decode: a stray invalid byte must not drop the whole text for the title.
    // Plain text of only spaces waits: the rich text beside it may say more.
    let plain = reps.first { $0.type == PasteboardTypes.plainText }?.data ?? Data()
    if !TextExtraction.isBlank(plain) { return String(decoding: plain, as: UTF8.self) }
    if let rich = reps.first(where: { $0.type == PasteboardTypes.rtf }) {
      let extracted = TextExtraction.rtf(rich.data)
      if !TextExtraction.isBlank(extracted) {
        return extracted
      }
    }
    if let markup = reps.first(where: { $0.type == PasteboardTypes.html }) {
      let extracted = TextExtraction.html(markup.data)
      if !TextExtraction.isBlank(extracted) {
        return extracted
      }
    }
    if !plain.isEmpty { return String(decoding: plain, as: UTF8.self) }
    let fileURLs = reps.filter { $0.type == PasteboardTypes.fileURL }.compactMap { rep -> String? in
      URL(dataRepresentation: rep.data, relativeTo: nil)?.path
    }
    if !fileURLs.isEmpty {
      return fileURLs.joined(separator: "\n")
    }
    return title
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

  static func fileExtension(forImageType type: String) -> String {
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
    let filter = SearchIndex.Filter(query)
    let pendingClause = Self.pendingExclusionClause(column: "item.id", pending: pendingDeleteSnapshot().ids)
    // After `softScanLimit` examined rows a partial page is returned with a cursor. An empty page
    // is never returned while rows remain: the Library loads the next page when its last row
    // appears, so an empty page with a cursor would strand a rare category as "no clips".
    let softScanLimit = 1_000

    return try db.read { db in
      // Read only where it is used: the search index finds its clips without it.
      func onlyThese() throws -> [String]? { category == .files ? try Self.fewFileClips(db) : nil }
      let sqlSpec: (sql: String, arguments: StatementArguments)?
      switch filter {
      case .all, .preview:
        sqlSpec = try Self.categoryScanSQL(category: category, filter: filter, useFTS: false, onlyThese: onlyThese(), pendingClause: pendingClause, after: cursor)
      case .fts(let phrase, _):
        let plan = try Self.chooseLibraryFTSPlan(db, panels: [.text], sourceApp: nil, phrase: phrase)
        switch plan {
        case .empty:
          sqlSpec = nil
        case .fts:
          sqlSpec = Self.categoryScanSQL(category: category, filter: filter, useFTS: true, pendingClause: pendingClause, after: cursor)
        case .itemPage:
          sqlSpec = try Self.categoryScanSQL(category: category, filter: filter, useFTS: false, onlyThese: onlyThese(), pendingClause: pendingClause, after: cursor)
        }
      }

      guard let sqlSpec else { return LibraryPage(items: [], next: nil) }

      let fileCheck = try db.cachedStatement(
        sql: "SELECT EXISTS(SELECT 1 FROM representation WHERE itemId = ? AND type = ?)"
      )
      let rowCursor = try Row.fetchCursor(db, sql: sqlSpec.sql, arguments: sqlSpec.arguments)

      var matchedIDs: [String] = []
      matchedIDs.reserveCapacity(limit + 1)
      var scanned = 0
      var lastScannedCursor: PageCursor?
      var stoppedEarly = false

      while let row = try rowCursor.next() {
        scanned += 1
        let itemID: String = row[0]
        let lastCopiedAt: Double = row[1]
        lastScannedCursor = PageCursor(lastCopiedAt: Date(timeIntervalSince1970: lastCopiedAt), id: ItemID(itemID))

        if category == .files {
          let isFile = try Bool.fetchOne(fileCheck, arguments: [itemID, PasteboardTypes.fileURL]) ?? false
          if isFile {
            matchedIDs.append(itemID)
            if matchedIDs.count > limit { break }
          }
        } else {
          let title: String = row[2]
          if LibraryCategory.classifyTextTitle(title) == category {
            let isFile = try Bool.fetchOne(fileCheck, arguments: [itemID, PasteboardTypes.fileURL]) ?? false
            if !isFile {
              matchedIDs.append(itemID)
              if matchedIDs.count > limit { break }
            }
          }
        }

        if scanned >= softScanLimit, !matchedIDs.isEmpty {
          stoppedEarly = true
          break
        }
      }

      let pageIDs = Array(matchedIDs.prefix(limit))
      guard !pageIDs.isEmpty else {
        return LibraryPage(items: [], next: stoppedEarly ? lastScannedCursor : nil)
      }
      let placeholders = Array(repeating: "?", count: pageIDs.count).joined(separator: ", ")
      var rowsByID: [String: Row] = [:]
      rowsByID.reserveCapacity(pageIDs.count)
      for row in try Row.fetchAll(db, sql: "SELECT * FROM item WHERE id IN (\(placeholders))", arguments: StatementArguments(pageIDs)) {
        rowsByID[row["id"] as String] = row
      }
      let typesByItem = try Self.typesByItem(db, pageIDs)
      let items = pageIDs.compactMap { id -> ItemSummary? in
        guard let row = rowsByID[id] else { return nil }
        return ItemSummary(row: row, representationTypes: typesByItem[id] ?? [])
      }
      let next: PageCursor?
      if matchedIDs.count > limit {
        next = items.last.map { PageCursor(lastCopiedAt: $0.lastCopiedAt, id: $0.id) }
      } else if stoppedEarly {
        next = lastScannedCursor
      } else {
        next = nil
      }
      return LibraryPage(items: items, next: next)
    }
  }

  /// The clips that hold a file, when there are few; nil when there are many. One pass over the
  /// stored types is far cheaper than asking every clip of a long history for its own.
  private static func fewFileClips(_ db: GRDB.Database, atMost most: Int = 500) throws -> [String]? {
    // In the table's own order. DISTINCT would walk the index by clip and jump to every row.
    var ids: Set<String> = []
    let found = try String.fetchCursor(
      db, sql: "SELECT itemId FROM representation NOT INDEXED WHERE type = ?", arguments: [PasteboardTypes.fileURL])
    while let id = try found.next() {
      ids.insert(id)
      if ids.count > most { return nil }
    }
    return Array(ids)
  }

  /// Builds the streaming SQL query for text-heuristic categories (`.links`, `.code`, `.notes`, `.snippets`).
  /// Prefilters for `.links` and `.notes` are sound supersets of `LibraryCategory.classifyTextTitle`.
  private static func categoryScanSQL(
    category: LibraryCategory,
    filter: SearchIndex.Filter,
    useFTS: Bool,
    onlyThese: [String]? = nil,
    pendingClause: (sql: String, arguments: StatementArguments)?,
    after cursor: PageCursor?
  ) -> (sql: String, arguments: StatementArguments) {
    var from: String
    var conditions: [String] = []
    var arguments: StatementArguments = []

    if useFTS, case .fts(let phrase, _) = filter {
      from = "item_fts CROSS JOIN item_search s ON s.ftsRowid = item_fts.rowid CROSS JOIN item ON item.id = s.itemId"
      conditions.append("item_fts MATCH ?")
      arguments += [phrase]
      conditions.append("item.panel = ?")
      arguments += [Panel.text.rawValue]
    } else {
      // A few known clips are looked up by ID and sorted; `+` keeps SQLite off the panel's index.
      let item = onlyThese == nil ? "item INDEXED BY item_page" : "item"
      switch filter {
      case .all:
        from = item
      case .preview, .fts:
        from = "\(item) CROSS JOIN item_search s ON s.itemId = item.id"
      }
      conditions.append(onlyThese == nil ? "item.panel = ?" : "+item.panel = ?")
      arguments += [Panel.text.rawValue]
      if let onlyThese {
        conditions.append("item.id IN (\(onlyThese.map { _ in "?" }.joined(separator: ", ")))")
        arguments += StatementArguments(onlyThese)
      }
    }

    if let pendingClause {
      conditions.append(pendingClause.sql)
      arguments += pendingClause.arguments
    }

    if let cursor {
      conditions.append("(item.lastCopiedAt, item.id) < (?, ?)")
      arguments += [cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
    }

    if !useFTS {
      switch filter {
      case .all:
        break
      case .preview(_, let folded):
        conditions.append("instr(s.foldedPreview, ?) > 0")
        arguments += [folded]
      case .fts(let phrase, let folded):
        let match = SearchIndex.scanCondition(phrase: phrase, folded: folded)
        conditions.append(match.sql)
        arguments += match.arguments
      }
    }

    switch category {
    case .links:
      conditions.append(
        "(item.title LIKE '%http://%' OR item.title LIKE '%https://%' OR item.title LIKE '%mailto:%' OR item.title LIKE '%www.%')"
      )
    case .notes:
      // Bytes, not characters: length() of a text stops at its first NUL.
      conditions.append(
        "(length(CAST(item.title AS BLOB)) >= 120 OR instr(item.title, char(10)) > 0 OR instr(item.title, char(13)) > 0)"
      )
    case .code, .snippets, .files, .images:
      break
    }

    // `.files` needs only `(id, lastCopiedAt)` so `item_page` serves as a covering index scan.
    let selectCols = category == .files ? "item.id, item.lastCopiedAt" : "item.id, item.lastCopiedAt, item.title"
    let sql = """
      SELECT \(selectCols) FROM \(from)
      WHERE \(conditions.joined(separator: " AND "))
      ORDER BY item.lastCopiedAt DESC, item.id DESC
      """
    return (sql, arguments)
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

  /// Chooses between FTS-driven join and `item_page` scan for Library queries.
  /// Mirrors `ClipStore.chooseFTSPlan`, generalized across one or both panels and optional `sourceApp`.
  static func chooseLibraryFTSPlan(
    _ db: GRDB.Database,
    panels: [Panel],
    sourceApp: String?,
    phrase: String,
    probeLimit: Int = 2_000,
    maxFTSScan: Int = 10_000
  ) throws -> FTSSearchPlan {
    var totalPanelCount = 0
    for panel in panels {
      totalPanelCount += try Int.fetchOne(
        db, sql: "SELECT itemCount FROM panel_stats WHERE panel = ?", arguments: [panel.rawValue]
      ) ?? 0
    }
    if totalPanelCount == 0 { return .empty }
    if totalPanelCount <= probeLimit { return .itemPage }

    // Unfiltered `.all` scope can count FTS hits directly without touching `item_search` or `item`.
    if panels.count == 2 && sourceApp == nil {
      let hits = try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM (SELECT rowid FROM item_fts WHERE item_fts MATCH ? LIMIT ?)",
        arguments: [phrase, probeLimit + 1]
      ) ?? 0
      if hits == 0 { return .empty }
      return hits > probeLimit ? .itemPage : .fts
    }

    let allowedPanels = Set(panels.map(\.rawValue))
    let scanLimit = min(totalPanelCount, maxFTSScan)
    var scanned = 0
    var scopeHits = 0
    let cursor = try Row.fetchCursor(
      db,
      sql: """
        SELECT item.panel, item.sourceApp FROM item_fts
        CROSS JOIN item_search s ON s.ftsRowid = item_fts.rowid
        CROSS JOIN item ON item.id = s.itemId
        WHERE item_fts MATCH ?
        """,
      arguments: [phrase]
    )
    while let row = try cursor.next() {
      scanned += 1
      let panel: String = row["panel"]
      let matchesPanel = allowedPanels.contains(panel)
      let matchesApp = sourceApp == nil || (row["sourceApp"] as String?) == sourceApp
      if matchesPanel && matchesApp {
        scopeHits += 1
        if scopeHits > probeLimit { return .itemPage }
      }
      if scanned > scanLimit { return .itemPage }
    }
    return scopeHits == 0 ? .empty : .fts
  }

  private func fetchLibrarySQLPage(
    _ db: GRDB.Database,
    scope: LibraryScope,
    query: String,
    after cursor: PageCursor?,
    limit: Int
  ) throws -> LibraryPage {
    let filter = SearchIndex.Filter(query)
    let pendingClause = Self.pendingExclusionClause(column: "item.id", pending: pendingDeleteSnapshot().ids)
    let fetchLimit = limit + 1
    let rows: [Row]

    switch scope {
    case .texts:
      rows = try fetchPanelRows(db, panel: .text, sourceApp: nil, filesOnly: false, filter: filter, pendingClause: pendingClause, after: cursor, floor: nil, limit: fetchLimit)

    case .images, .category(.images):
      rows = try fetchPanelRows(db, panel: .images, sourceApp: nil, filesOnly: false, filter: filter, pendingClause: pendingClause, after: cursor, floor: nil, limit: fetchLimit)

    case .category(.files):
      rows = try fetchPanelRows(db, panel: .text, sourceApp: nil, filesOnly: true, filter: filter, pendingClause: pendingClause, after: cursor, floor: nil, limit: fetchLimit)

    case .category:
      rows = try fetchPanelRows(db, panel: .text, sourceApp: nil, filesOnly: false, filter: filter, pendingClause: pendingClause, after: cursor, floor: nil, limit: fetchLimit)

    case .pinned:
      rows = try fetchPinnedRows(db, filter: filter, pendingClause: pendingClause, after: cursor, limit: fetchLimit)

    case .all:
      rows = try fetchMultiPanelRows(db, sourceApp: nil, filter: filter, pendingClause: pendingClause, after: cursor, limit: fetchLimit)

    case .app(let bundleID):
      rows = try fetchMultiPanelRows(db, sourceApp: bundleID, filter: filter, pendingClause: pendingClause, after: cursor, limit: fetchLimit)
    }

    let pageRows = Array(rows.prefix(limit))
    let typesByItem = try Self.typesByItem(db, pageRows.map { $0["id"] as String })
    let items = pageRows.map { row in
      ItemSummary(row: row, representationTypes: typesByItem[row["id"] as String] ?? [])
    }
    let next = rows.count > limit ? items.last.map { PageCursor(lastCopiedAt: $0.lastCopiedAt, id: $0.id) } : nil
    return LibraryPage(items: items, next: next)
  }

  /// Fetches newest-first rows across both `.text` and `.images` using `item_page` (or `item_fts`
  /// when a 3+ char query is selective). When scanning `item_page`, the `.text` branch runs first
  /// and bounds the `.images` branch to rows strictly newer than `.text`'s `(limit+1)`-th row so
  /// a sparse predicate never scans the full `.images` panel unnecessarily.
  private func fetchMultiPanelRows(
    _ db: GRDB.Database,
    sourceApp: String?,
    filter: SearchIndex.Filter,
    pendingClause: (sql: String, arguments: StatementArguments)?,
    after cursor: PageCursor?,
    limit: Int
  ) throws -> [Row] {
    if case .fts(let phrase, _) = filter {
      let plan = try Self.chooseLibraryFTSPlan(db, panels: [.text, .images], sourceApp: sourceApp, phrase: phrase)
      switch plan {
      case .empty:
        return []
      case .fts:
        return try fetchFTSDrivenRows(db, panel: nil, sourceApp: sourceApp, filesOnly: false, phrase: phrase, pendingClause: pendingClause, after: cursor, limit: limit)
      case .itemPage:
        break
      }
    }

    // For a very sparse sourceApp (<1% of a large store), a sequential table scan avoids tens of
    // thousands of random-I/O index lookups on `item_page`.
    if case .all = filter, let sourceApp, let density = cachedAppDensity(for: sourceApp),
       density.totalItems >= 10_000, density.appCount < max(1_000, density.totalItems / 100) {
      var conditions = ["item.sourceApp = ?"]
      var arguments: StatementArguments = [sourceApp]
      if let pendingClause {
        conditions.append(pendingClause.sql)
        arguments += pendingClause.arguments
      }
      if let cursor {
        conditions.append("(item.lastCopiedAt, item.id) < (?, ?)")
        arguments += [cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
      }
      let sql = """
        SELECT item.* FROM item
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY item.lastCopiedAt DESC, item.id DESC
        LIMIT ?
        """
      arguments += [limit]
      return try Row.fetchAll(db, sql: sql, arguments: arguments)
    }

    let textRows = try fetchItemPageRows(
      db, panel: .text, sourceApp: sourceApp, filesOnly: false, filter: filter, pendingClause: pendingClause, after: cursor, floor: nil, limit: limit
    )
    let floor: PageCursor?
    if textRows.count >= limit, let last = textRows.last {
      floor = PageCursor(lastCopiedAt: Date(timeIntervalSince1970: last["lastCopiedAt"]), id: ItemID(last["id"]))
    } else {
      floor = nil
    }
    let imageRows = try fetchItemPageRows(
      db, panel: .images, sourceApp: sourceApp, filesOnly: false, filter: filter, pendingClause: pendingClause, after: cursor, floor: floor, limit: limit
    )
    return Self.mergeDescending(textRows, imageRows, limit: limit)
  }

  private func fetchPanelRows(
    _ db: GRDB.Database,
    panel: Panel,
    sourceApp: String?,
    filesOnly: Bool,
    filter: SearchIndex.Filter,
    pendingClause: (sql: String, arguments: StatementArguments)?,
    after cursor: PageCursor?,
    floor: PageCursor?,
    limit: Int
  ) throws -> [Row] {
    if case .fts(let phrase, _) = filter {
      let plan = try Self.chooseLibraryFTSPlan(db, panels: [panel], sourceApp: sourceApp, phrase: phrase)
      switch plan {
      case .empty:
        return []
      case .fts:
        return try fetchFTSDrivenRows(db, panel: panel, sourceApp: sourceApp, filesOnly: filesOnly, phrase: phrase, pendingClause: pendingClause, after: cursor, limit: limit)
      case .itemPage:
        break
      }
    }
    return try fetchItemPageRows(
      db, panel: panel, sourceApp: sourceApp, filesOnly: filesOnly, filter: filter, pendingClause: pendingClause, after: cursor, floor: floor, limit: limit
    )
  }

  private func fetchItemPageRows(
    _ db: GRDB.Database,
    panel: Panel,
    sourceApp: String?,
    filesOnly: Bool,
    filter: SearchIndex.Filter,
    pendingClause: (sql: String, arguments: StatementArguments)?,
    after cursor: PageCursor?,
    floor: PageCursor?,
    limit: Int
  ) throws -> [Row] {
    let from: String
    switch filter {
    case .all:
      from = "item INDEXED BY item_page"
    case .preview, .fts:
      from = "item INDEXED BY item_page CROSS JOIN item_search s ON s.itemId = item.id"
    }

    var conditions: [String] = ["item.panel = ?"]
    var arguments: StatementArguments = [panel.rawValue]

    if let pendingClause {
      conditions.append(pendingClause.sql)
      arguments += pendingClause.arguments
    }
    if let cursor {
      conditions.append("(item.lastCopiedAt, item.id) < (?, ?)")
      arguments += [cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
    }
    if let floor {
      conditions.append("(item.lastCopiedAt, item.id) > (?, ?)")
      arguments += [floor.lastCopiedAt.timeIntervalSince1970, floor.id.rawValue]
    }
    if let sourceApp {
      conditions.append("item.sourceApp = ?")
      arguments += [sourceApp]
    }
    if filesOnly {
      conditions.append("EXISTS (SELECT 1 FROM representation r WHERE r.itemId = item.id AND r.type = ?)")
      arguments += [PasteboardTypes.fileURL]
    }

    switch filter {
    case .all:
      break
    case .preview(_, let folded):
      conditions.append("instr(s.foldedPreview, ?) > 0")
      arguments += [folded]
    case .fts(let phrase, let folded):
      let match = SearchIndex.scanCondition(phrase: phrase, folded: folded)
      conditions.append(match.sql)
      arguments += match.arguments
    }

    let sql = """
      SELECT item.* FROM \(from)
      WHERE \(conditions.joined(separator: " AND "))
      ORDER BY item.lastCopiedAt DESC, item.id DESC
      LIMIT ?
      """
    arguments += [limit]
    return try Row.fetchAll(db, sql: sql, arguments: arguments)
  }

  private func fetchFTSDrivenRows(
    _ db: GRDB.Database,
    panel: Panel?,
    sourceApp: String?,
    filesOnly: Bool,
    phrase: String,
    pendingClause: (sql: String, arguments: StatementArguments)?,
    after cursor: PageCursor?,
    limit: Int
  ) throws -> [Row] {
    var conditions: [String] = ["item_fts MATCH ?"]
    var arguments: StatementArguments = [phrase]
    if let panel {
      conditions.append("item.panel = ?")
      arguments += [panel.rawValue]
    }
    if let sourceApp {
      conditions.append("item.sourceApp = ?")
      arguments += [sourceApp]
    }
    if filesOnly {
      conditions.append("EXISTS (SELECT 1 FROM representation r WHERE r.itemId = item.id AND r.type = ?)")
      arguments += [PasteboardTypes.fileURL]
    }
    if let pendingClause {
      conditions.append(pendingClause.sql)
      arguments += pendingClause.arguments
    }
    if let cursor {
      conditions.append("(item.lastCopiedAt, item.id) < (?, ?)")
      arguments += [cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
    }
    let sql = """
      SELECT item.* FROM item_fts
      CROSS JOIN item_search s ON s.ftsRowid = item_fts.rowid
      CROSS JOIN item ON item.id = s.itemId
      WHERE \(conditions.joined(separator: " AND "))
      ORDER BY item.lastCopiedAt DESC, item.id DESC
      LIMIT ?
      """
    arguments += [limit]
    return try Row.fetchAll(db, sql: sql, arguments: arguments)
  }

  private func fetchPinnedRows(
    _ db: GRDB.Database,
    filter: SearchIndex.Filter,
    pendingClause: (sql: String, arguments: StatementArguments)?,
    after cursor: PageCursor?,
    limit: Int
  ) throws -> [Row] {
    func fetchForPanel(_ panel: Panel) throws -> [Row] {
      let from: String
      switch filter {
      case .all:
        from = "item INDEXED BY item_pins"
      case .preview, .fts:
        from = "item INDEXED BY item_pins CROSS JOIN item_search s ON s.itemId = item.id"
      }
      var conditions: [String] = ["item.panel = ?", "item.pinOrder IS NOT NULL"]
      var arguments: StatementArguments = [panel.rawValue]
      if let pendingClause {
        conditions.append(pendingClause.sql)
        arguments += pendingClause.arguments
      }
      if let cursor {
        conditions.append("(item.lastCopiedAt, item.id) < (?, ?)")
        arguments += [cursor.lastCopiedAt.timeIntervalSince1970, cursor.id.rawValue]
      }
      switch filter {
      case .all:
        break
      case .preview(_, let folded):
        conditions.append("instr(s.foldedPreview, ?) > 0")
        arguments += [folded]
      case .fts(let phrase, let folded):
        conditions.append(
          "(instr(s.foldedPreview, ?) > 0 OR EXISTS (SELECT 1 FROM item_fts WHERE item_fts.rowid = s.ftsRowid AND item_fts MATCH ?))"
        )
        arguments += [folded, phrase]
      }
      let sql = """
        SELECT item.* FROM \(from)
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY item.lastCopiedAt DESC, item.id DESC
        LIMIT ?
        """
      arguments += [limit]
      return try Row.fetchAll(db, sql: sql, arguments: arguments)
    }

    let textRows = try fetchForPanel(.text)
    let imageRows = try fetchForPanel(.images)
    return Self.mergeDescending(textRows, imageRows, limit: limit)
  }

  private static func mergeDescending(_ a: [Row], _ b: [Row], limit: Int) -> [Row] {
    if b.isEmpty { return a.count > limit ? Array(a.prefix(limit)) : a }
    if a.isEmpty { return b.count > limit ? Array(b.prefix(limit)) : b }
    var result: [Row] = []
    result.reserveCapacity(min(limit, a.count + b.count))
    var i = 0
    var j = 0
    while result.count < limit && i < a.count && j < b.count {
      let ta: Double = a[i]["lastCopiedAt"]
      let tb: Double = b[j]["lastCopiedAt"]
      let takeA: Bool
      if ta != tb {
        takeA = ta > tb
      } else {
        let ida: String = a[i]["id"]
        let idb: String = b[j]["id"]
        // SQLite TEXT BINARY collation compares raw UTF-8 bytes.
        takeA = idb.utf8.lexicographicallyPrecedes(ida.utf8)
      }
      if takeA {
        result.append(a[i])
        i += 1
      } else {
        result.append(b[j])
        j += 1
      }
    }
    while result.count < limit && i < a.count {
      result.append(a[i])
      i += 1
    }
    while result.count < limit && j < b.count {
      result.append(b[j])
      j += 1
    }
    return result
  }
}
