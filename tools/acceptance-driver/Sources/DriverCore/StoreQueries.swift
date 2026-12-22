/// Every statement the driver runs against Orbit's store, which it opens read-only
/// (`file:…?mode=ro`). Shape only (CLAUDE.md, Privacy): IDs, panels, timestamps, counts,
/// pin state and byte sizes. No statement selects a title, the folded preview, the search
/// index or representation bytes; the only ones that touch them count rows matching the
/// driver's own marker (A023). `DriverCoreTests` checks that.
public enum StoreQueries {
  public static let itemCount = "SELECT COUNT(*) FROM item"

  /// The newest item overall.
  public static let newestItem = """
    SELECT id, panel, firstCopiedAt, lastCopiedAt, numberOfCopies, pinOrder IS NOT NULL
    FROM item ORDER BY lastCopiedAt DESC, id DESC LIMIT 1
    """

  public static let itemByID = """
    SELECT id, panel, firstCopiedAt, lastCopiedAt, numberOfCopies, pinOrder IS NOT NULL
    FROM item WHERE id = ?1
    """

  /// Bytes of stored plain text held inline (the driver's tokens are all inline-sized).
  public static let plainTextBytes = """
    SELECT COALESCE(SUM(length(data)), 0) FROM representation
    WHERE itemId = ?1 AND type = 'public.utf8-plain-text' AND blobHash IS NULL
    """

  /// Representations of a type, by count only.
  public static let representationCount = "SELECT COUNT(*) FROM representation WHERE itemId = ?1 AND type = ?2"

  /// Items copied since the run began: anything here that the run didn't make is someone else's
  /// copy. Two halves, so each uses its own index on a long history.
  public static let capturedSince = """
    SELECT id FROM item WHERE pinOrder IS NULL AND lastCopiedAt > ?1
    UNION ALL SELECT id FROM item WHERE pinOrder IS NOT NULL AND lastCopiedAt > ?1
    """

  public static let panelItemCount = "SELECT COUNT(*) FROM item WHERE panel = ?1"

  /// ⌘1–9: the nine newest unpinned items across both panels (SPEC: Selection).
  public static let quickSlots = """
    SELECT id, panel FROM item WHERE pinOrder IS NULL ORDER BY lastCopiedAt DESC, id DESC LIMIT 9
    """

  public static let pinnedIDs = "SELECT id FROM item WHERE pinOrder IS NOT NULL"

  public static let pinCount = "SELECT COUNT(*) FROM item WHERE panel = ?1 AND pinOrder IS NOT NULL"

  /// Unpinned items in the same panel that sort above the given (lastCopiedAt, id).
  public static let unpinnedRank = """
    SELECT COUNT(*) FROM item WHERE panel = ?1 AND pinOrder IS NULL
    AND (lastCopiedAt > ?2 OR (lastCopiedAt = ?2 AND id > ?3))
    """

  /// A panel's unpinned items, newest first (slice 2: selection steps).
  public static let unpinnedInPanel = """
    SELECT id FROM item WHERE panel = ?1 AND pinOrder IS NULL ORDER BY lastCopiedAt DESC, id DESC LIMIT 12
    """

  /// A panel's pins in display order (slice 2: reordering).
  public static let pinsInPanel = "SELECT id FROM item WHERE panel = ?1 AND pinOrder IS NOT NULL ORDER BY pinOrder"

  /// A023 only: how many rows hold the driver's own synthetic marker (`MarkedCopies`), to
  /// prove a skipped copy left none. `COUNT(*)` only, on a pattern the driver made: nothing
  /// is selected, and the title, preview and index text never leave SQLite.
  public static let markerItemRows = "SELECT COUNT(*) FROM item WHERE title LIKE ?1"
  public static let markerIndexRows = "SELECT COUNT(*) FROM item_fts WHERE item_fts MATCH ?1"
  public static let markerPreviewRows = "SELECT COUNT(*) FROM item_search WHERE foldedPreview LIKE ?1"

  /// The shape queries: IDs, times, counts, pins and sizes.
  public static let shapeQueries: [String] = [
    itemCount, newestItem, itemByID, plainTextBytes, representationCount, quickSlots, pinnedIDs, pinCount,
    unpinnedRank, unpinnedInPanel, pinsInPanel, capturedSince, panelItemCount,
  ]
  public static let markerCounts: [String] = [markerItemRows, markerIndexRows, markerPreviewRows]
  public static let all: [String] = shapeQueries + markerCounts
}
