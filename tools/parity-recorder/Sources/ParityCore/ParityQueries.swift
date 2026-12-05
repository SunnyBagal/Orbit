/// Every statement the recorder runs. Both stores are opened read-only (`file:…?mode=ro`,
/// `mode=ro` first). Only `contentQueries` read representation bytes (Orbit's `data`, Maccy's
/// `ZVALUE`), and only into memory, to compute lengths, the first differing byte and a short
/// SHA-256 prefix. No statement reads a title, a source app, the search index or a preview.
/// `ParityCoreTests/PrivacyTests` checks this list and that nothing else runs.
public enum ParityQueries {
  /// Column names of a table (structure only), to check the schema before reading.
  public static let columns = "SELECT name FROM pragma_table_info(?1)"

  // MARK: Orbit (`~/Library/Application Support/Orbit/orbit.sqlite`)

  public static let orbitItemsAfter = """
    SELECT id, lastCopiedAt, numberOfCopies, pinOrder IS NOT NULL FROM item
    WHERE lastCopiedAt > ?1 ORDER BY lastCopiedAt ASC, id ASC LIMIT 50
    """
  public static let orbitRepresentations = """
    SELECT type, data, blobHash FROM representation WHERE itemId = ?1 ORDER BY pasteboardItem, ord
    """
  public static let orbitUnpinnedAbove = "SELECT COUNT(*) FROM item WHERE pinOrder IS NULL AND lastCopiedAt > ?1"
  /// Every item's ID and copy count, once at start (shape only), to tell Orbit's own-write
  /// touches (DD-14) of older items from re-copies.
  public static let orbitCopyCounts = "SELECT id, numberOfCopies FROM item"

  // MARK: Maccy (SwiftData: `ZHISTORYITEM`, `ZHISTORYITEMCONTENT`)

  public static let maccyNewest = "SELECT COALESCE(MAX(ZLASTCOPIEDAT), 0) FROM ZHISTORYITEM"
  public static let maccyItemsAfter = """
    SELECT Z_PK, ZLASTCOPIEDAT, ZNUMBEROFCOPIES, ZPIN IS NOT NULL FROM ZHISTORYITEM
    WHERE ZLASTCOPIEDAT > ?1 ORDER BY ZLASTCOPIEDAT ASC, Z_PK ASC LIMIT 50
    """
  public static let maccyRepresentations = "SELECT ZTYPE, ZVALUE FROM ZHISTORYITEMCONTENT WHERE ZITEM = ?1 ORDER BY Z_PK"
  public static let maccyUnpinnedAbove = "SELECT COUNT(*) FROM ZHISTORYITEM WHERE ZPIN IS NULL AND ZLASTCOPIEDAT > ?1"

  /// The two statements that read representation bytes (into memory only).
  public static let contentQueries = [orbitRepresentations, maccyRepresentations]

  public static let all = [
    columns, orbitItemsAfter, orbitRepresentations, orbitUnpinnedAbove, orbitCopyCounts,
    maccyNewest, maccyItemsAfter, maccyRepresentations, maccyUnpinnedAbove,
  ]

  /// Columns each reader needs; checked before the first read.
  public static let orbitSchema: [String: Set<String>] = [
    "item": ["id", "lastCopiedAt", "numberOfCopies", "pinOrder"],
    "representation": ["itemId", "ord", "pasteboardItem", "type", "data", "blobHash"],
  ]
  public static let maccySchema: [String: Set<String>] = [
    "ZHISTORYITEM": ["Z_PK", "ZLASTCOPIEDAT", "ZNUMBEROFCOPIES", "ZPIN"],
    "ZHISTORYITEMCONTENT": ["Z_PK", "ZITEM", "ZTYPE", "ZVALUE"],
  ]
}
