import Foundation

/// ClipCore's single public entry point (test seam 1 in SPEC.md).
///
/// Every method is declared from the spec and not yet implemented: each throws
/// `ClipCoreError.notImplemented` naming the features.json entry that will make it
/// real. Do not replace a throw with a fake return value to turn a test green.
public final class ClipStore {
  public let directory: URL
  public private(set) var settings: Settings

  /// Opens (or creates) the store in `directory`.
  public init(directory: URL, settings: Settings = Settings()) throws {
    self.directory = directory
    self.settings = settings
  }

  public func update(settings: Settings) { self.settings = settings }

  // MARK: Capture

  /// Capture one pasteboard change. Must never be required to run on the main thread.
  public func ingest(_ snapshot: any PasteboardSnapshot, context: CaptureContext) throws -> IngestOutcome {
    throw ClipCoreError.notImplemented("F001-F020, F024-F025, F040")
  }

  /// Representations dropped by the most recent `ingest` (type and size only).
  public func lastDroppedRepresentations() throws -> [DroppedRepresentation] {
    throw ClipCoreError.notImplemented("F012-F013")
  }

  /// Tell capture that Orbit just wrote the pasteboard for `itemID`, producing `changeCount`.
  public func recordOwnWrite(itemID: ItemID, changeCount: Int) throws {
    throw ClipCoreError.notImplemented("F019")
  }

  /// Waits for background work started by capture (thumbnails, eviction) to finish.
  public func drainBackgroundWork() async throws {
    throw ClipCoreError.notImplemented("F041")
  }

  public func regexRuleStatus() throws -> [String: RegexRuleStatus] {
    throw ClipCoreError.notImplemented("F007")
  }

  // MARK: Reading

  public func page(_ panel: Panel, after cursor: PageCursor? = nil, limit: Int = 50) throws -> Page {
    throw ClipCoreError.notImplemented("F036-F037")
  }

  public func pins(_ panel: Panel) throws -> [ItemSummary] {
    throw ClipCoreError.notImplemented("F038")
  }

  public func search(_ query: String, in panel: Panel, after cursor: PageCursor? = nil, limit: Int = 50) throws -> SearchPage {
    throw ClipCoreError.notImplemented("F034-F036")
  }

  /// The nine newest unpinned items across both panels (⌘1–9), newest first.
  public func quickSlots() throws -> [ItemSummary] {
    throw ClipCoreError.notImplemented("F039")
  }

  /// Initial selection when the panels open: newest unpinned item overall, never a pin.
  public func initialSelection() throws -> ItemSummary? {
    throw ClipCoreError.notImplemented("F039")
  }

  public func summary(_ id: ItemID) throws -> ItemSummary {
    throw ClipCoreError.notImplemented("F036")
  }

  public func representations(_ id: ItemID) throws -> [Representation] {
    throw ClipCoreError.notImplemented("F011")
  }

  /// On-disk thumbnail for an image item, once generated.
  public func thumbnailURL(_ id: ItemID) throws -> URL? {
    throw ClipCoreError.notImplemented("F041")
  }

  // MARK: Mutations

  public func pin(_ id: ItemID) throws { throw ClipCoreError.notImplemented("F038") }
  public func unpin(_ id: ItemID) throws { throw ClipCoreError.notImplemented("F038") }
  public func movePin(_ id: ItemID, by offset: Int) throws { throw ClipCoreError.notImplemented("F038") }
  public func delete(_ id: ItemID) throws { throw ClipCoreError.notImplemented("F033") }
  public func clearHistory() throws { throw ClipCoreError.notImplemented("F033") }
  public func clearAll() throws { throw ClipCoreError.notImplemented("F033") }

  // MARK: Retention and storage

  public func evict(now: Date = Date()) throws -> EvictionReport {
    throw ClipCoreError.notImplemented("F029-F031")
  }

  public func sweepOrphans() throws -> Int {
    throw ClipCoreError.notImplemented("F032")
  }

  public func diskUsage() throws -> DiskUsage {
    throw ClipCoreError.notImplemented("F030")
  }

  /// `PRAGMA` values as the store's connection reports them (e.g. "auto_vacuum", "secure_delete").
  public func pragma(_ name: String) throws -> String {
    throw ClipCoreError.notImplemented("F028")
  }

  // MARK: Writing (own writes)

  public func writePlan(for id: ItemID, mode: WriteMode) throws -> WritePlan {
    throw ClipCoreError.notImplemented("F021-F023")
  }
}
