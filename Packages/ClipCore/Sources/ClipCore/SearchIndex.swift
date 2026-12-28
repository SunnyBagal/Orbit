import Foundation
import GRDB

/// Search (SPEC schema and storage; DD-7; F034–F037).
///
/// Each item has one `item_search` row (a stable integer key, plus the folded preview for
/// 1–2 character `LIKE` queries) and one row in the FTS5 trigram table `item_fts` under
/// that key. Indexed text is folded in Swift (case and diacritics) and queries are folded
/// the same way, so the FTS and `LIKE` paths fold identically (F035). The tokenizer also
/// gets `remove_diacritics 1` when this SQLite has it (checked when the table is made);
/// without it, the Swift folding is SPEC's fallback.
///
/// The index is written in the same transaction as ingest and dedup replacement, and a
/// trigger removes it with the item, so every delete path (delete, clear, eviction) takes
/// the text out too. FTS5 `secure-delete` is checked on every open (`ensureSecureDelete`);
/// it is a setting, not proof that deleted terms have left the index segments.
/// Searchable: plain text (or text extracted from RTF/HTML), file names and
/// image metadata titles, the first ~64 KB. Not searchable: the source app, unknown types.
enum SearchIndex {
  static let textLimit = 65_536
  static let previewLimit = 1_024
  static let pinLimit = 500

  static func fold(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
  }

  /// Titles that stand in for a text and aren't one.
  static let standInTitles: Set<String> = ["Rich text", "Clipboard item"]

  /// The searchable text of an item, before folding. The title that its row shows is always within the first
  /// `previewLimit` characters, the only ones that one or two letters are looked for in.
  static func text(panel: Panel, title: String, representations: [(item: Int, type: String, data: Data)]) -> String {
    var parts: [String] = []
    if panel == .images { parts.append(title) }
    var left = textLimit
    _ = TextExtraction.texts(of: representations, read: { $0 }, goesOn: { data in
      let text = TextExtraction.plain(data)
      parts.append(text)
      // Not the line end between two texts: after a \r it makes one character with it.
      left -= text.prefix(left).count
      return left > 0  // what comes after the limit would be cut off below
    })
    for file in representations where file.type == PasteboardTypes.fileURL {
      if let url = URL(string: String(decoding: file.data, as: UTF8.self)), url.isFileURL {
        parts.append(url.lastPathComponent)
      }
    }
    let text = String(parts.joined(separator: "\n").prefix(textLimit))
    // The names of several files stand on lines of their own in the text.
    let names = title.replacingOccurrences(of: ", ", with: "\n")
    if title.isEmpty || standInTitles.contains(title) || text.hasPrefix(title) || text.hasPrefix(names) { return text }
    // Folded, as it is stored: that can make a text longer.
    let start = fold(String(text.prefix(previewLimit))).prefix(previewLimit)
    if start.contains(fold(title)) || start.contains(fold(names)) { return text }
    return title + "\n" + text
  }

  /// Creates `item_search`, `item_fts` and the delete trigger. Called by a migration.
  static func createTables(_ db: GRDB.Database) throws {
    try db.execute(sql: """
      CREATE TABLE item_search (
        ftsRowid INTEGER PRIMARY KEY,
        itemId TEXT NOT NULL UNIQUE,
        foldedPreview TEXT NOT NULL
      );
      """)
    // Contentless (the text lives in `representation` already) with deletes allowed;
    // the trigram tokenizer with diacritic removal when this SQLite supports it.
    let variants = [
      "content='', contentless_delete=1, tokenize='trigram remove_diacritics 1'",
      "content='', contentless_delete=1, tokenize='trigram'",
      "tokenize='trigram'",
    ]
    var created = false
    for options in variants where !created {
      do {
        try db.execute(sql: "CREATE VIRTUAL TABLE item_fts USING fts5(text, \(options))")
        created = true
      } catch {
        continue
      }
    }
    if !created { try db.execute(sql: "CREATE VIRTUAL TABLE item_fts USING fts5(text)") }
    // On before the migration indexes existing items.
    if supportsSecureDelete() { try enableSecureDelete(db) }
    try db.execute(sql: """
      CREATE TRIGGER item_search_delete BEFORE DELETE ON item BEGIN
        DELETE FROM item_fts WHERE rowid IN (SELECT ftsRowid FROM item_search WHERE itemId = OLD.id);
        DELETE FROM item_search WHERE itemId = OLD.id;
      END;
      """)
  }

  /// FTS5 added the `secure-delete` option in SQLite 3.42.0.
  static func supportsSecureDelete(sqliteVersion: CInt = GRDB.Database.sqliteLibVersionNumber) -> Bool {
    sqliteVersion >= 3_042_000
  }

  /// Turns FTS5 `secure-delete` back on if the index has it off or unset. Call after migrating.
  /// Writes nothing when it is already on. An older SQLite can't have the option, so the
  /// store opens without it; anywhere else, failing to set it is an error.
  static func ensureSecureDelete(
    _ queue: DatabaseQueue, sqliteVersion: CInt = GRDB.Database.sqliteLibVersionNumber
  ) throws {
    guard supportsSecureDelete(sqliteVersion: sqliteVersion) else { return }
    if try queue.read(isSecureDeleteOn) { return }
    try queue.write(enableSecureDelete)
  }

  private static func isSecureDeleteOn(_ db: GRDB.Database) throws -> Bool {
    try Bool.fetchOne(
      db, sql: "SELECT EXISTS(SELECT 1 FROM item_fts_config WHERE k = 'secure-delete' AND v = 1)") ?? false
  }

  private static func enableSecureDelete(_ db: GRDB.Database) throws {
    try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('secure-delete', 1)")
    guard try isSecureDeleteOn(db) else {
      throw DatabaseError(message: "FTS5 secure-delete did not turn on")
    }
  }

  /// Default number of FTS5 pages merged per incremental step (~15–45 ms on a 100k-row store).
  static let mergePagesPerStep = 128

  /// Merges the index into one segment (FTS5 `optimize`), which drops the terms of deleted
  /// rows from its segments. It rewrites about the whole index, so only user-initiated
  /// deletions run it, never capture or retention.
  static func optimize(_ db: GRDB.Database) throws {
    try db.execute(sql: "INSERT INTO item_fts(item_fts) VALUES ('optimize')")
  }

  /// Runs one bounded FTS5 incremental merge step (`merge` with negative page budget `-pages`)
  /// inside the caller's write transaction.
  ///
  /// Returns `true` if more merge work remains, or `false` when the index has converged to a
  /// single segment with deleted terms removed. On small indexes (or the final partial chunk),
  /// runs one confirming check in the same transaction so small stores finish in a single commit.
  static func mergeStep(_ db: GRDB.Database, pages: Int = mergePagesPerStep) throws -> Bool {
    let budget = max(1, pages)
    let before = db.totalChangesCount
    try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('merge', ?)", arguments: [-budget])
    let delta = db.totalChangesCount - before
    if delta < 2 { return false }
    if delta < budget {
      let checkBefore = db.totalChangesCount
      try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('merge', ?)", arguments: [-budget])
      if db.totalChangesCount - checkBefore < 2 { return false }
    }
    return true
  }

  /// A single delete leaves its terms in the index until a batched rewrite. The flag is bit 0
  /// of the database header's `user_version` (bit 0 = FTS rebuild pending, bit 1 = chunked
  /// Delete Last Hour resume, bit 2 = staged Library undo delete; GRDB's migrator keeps its
  /// own table): it commits and rolls back with the transaction, with no schema change.
  static func isRebuildPending(_ db: GRDB.Database) throws -> Bool {
    (try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0) & 1 == 1
  }

  static func setRebuildPending(_ db: GRDB.Database, _ pending: Bool) throws {
    let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    let updated = pending ? version | 1 : version & ~1
    if updated != version { try db.execute(sql: "PRAGMA user_version = \(updated)") }
  }

  /// Writes (or replaces) an item's index rows. Call inside the item's write transaction.
  static func write(_ db: GRDB.Database, itemID: String, text: String) throws {
    let folded = fold(text)
    let preview = String(folded.prefix(previewLimit))
    if let rowid = try Int64.fetchOne(db, sql: "SELECT ftsRowid FROM item_search WHERE itemId = ?", arguments: [itemID]) {
      try db.execute(sql: "DELETE FROM item_fts WHERE rowid = ?", arguments: [rowid])
      try db.execute(sql: "UPDATE item_search SET foldedPreview = ? WHERE ftsRowid = ?", arguments: [preview, rowid])
      try db.execute(sql: "INSERT INTO item_fts(rowid, text) VALUES (?, ?)", arguments: [rowid, folded])
    } else {
      try db.execute(sql: "INSERT INTO item_search(itemId, foldedPreview) VALUES (?, ?)", arguments: [itemID, preview])
      try db.execute(sql: "INSERT INTO item_fts(rowid, text) VALUES (?, ?)", arguments: [db.lastInsertedRowID, folded])
    }
  }

  /// Whether a clip holds a query of 3 or more characters, for queries that scan clips newest
  /// first (`item_search` as `s`) instead of starting from the index. The preview decides most
  /// clips. It can't rule one out when it is full, as the word may come later, or when it holds
  /// a NUL, which the index skips and `instr` doesn't; then the index is asked.
  /// The size is in bytes: `length()` of a text stops at its first NUL.
  static func scanCondition(phrase: String, folded: String) -> (sql: String, arguments: StatementArguments) {
    ("""
      (instr(s.foldedPreview, ?) > 0
       OR ((length(CAST(s.foldedPreview AS BLOB)) >= ? OR instr(s.foldedPreview, char(0)) > 0)
           AND EXISTS (SELECT 1 FROM item_fts WHERE item_fts.rowid = s.ftsRowid AND item_fts MATCH ?)))
      """, [folded, previewLimit, phrase])
  }

  /// The filter for a query: none for an empty one, `LIKE` on the folded preview for
  /// 1–2 characters, an FTS5 trigram phrase for 3 or more.
  ///
  /// The phrase leaves out the query's NULs: the index skips them in clips, and in a `MATCH` text
  /// they end it early, an error. `folded` keeps them, to compare with the preview exactly. A phrase
  /// left with fewer than 3 characters matches nothing in the index, without an error.
  enum Filter {
    case all
    case preview(pattern: String, folded: String)
    case fts(phrase: String, folded: String)

    init(_ query: String) {
      let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
      let length = trimmed.count
      let folded = SearchIndex.fold(trimmed)
      if length == 0 {
        self = .all
      } else if length < 3, folded.unicodeScalars.count(where: { $0 != "\0" }) < 3 {
        // The index counts scalars: "👩‍👩‍👧" or "स्ते" is one letter to a person, and enough for it.
        let escaped = folded.replacingOccurrences(of: "\\", with: "\\\\")
          .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        self = .preview(pattern: "%\(escaped)%", folded: folded)
      } else {
        // Quotes are doubled before NULs go, so that no quote ends up next to a mark that followed a
        // NUL. `.literal`, as the default search doesn't find a NUL with a combining mark after it.
        let quoted = "\"" + folded.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        self = .fts(phrase: quoted.replacingOccurrences(of: "\0", with: "", options: .literal), folded: folded)
      }
    }

    /// FROM clause (join order forced: the FTS match drives, the item order doesn't) and
    /// WHERE condition, with their arguments.
    var clauses: (from: String, condition: String, arguments: StatementArguments) {
      switch self {
      case .all:
        return ("item", "1", [])
      case .preview(let pattern, _):
        return ("item CROSS JOIN item_search s ON s.itemId = item.id",
                "s.foldedPreview LIKE ? ESCAPE '\\'", [pattern])
      case .fts(let phrase, _):
        return ("item_fts CROSS JOIN item_search s ON s.ftsRowid = item_fts.rowid CROSS JOIN item ON item.id = s.itemId",
                "item_fts MATCH ?", [phrase])
      }
    }
  }
}
