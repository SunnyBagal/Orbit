import ClipCore
import ClipCoreTestSupport
import Foundation

typealias T = PasteboardTypes

/// A fresh store per test, in its own temp directory.
func freshStore(_ settings: Settings = Settings(), label: String = #function) throws -> ClipStore {
  try ClipStore(directory: try makeTemporaryStoreDirectory(label), settings: settings)
}

/// Monotonic change counts so each copy is a new pasteboard change.
final class Clock: @unchecked Sendable {
  private(set) var changeCount = 0
  private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
  func tick(seconds: TimeInterval = 1) -> (Int, Date) {
    changeCount += 1
    now += seconds
    return (changeCount, now)
  }
}

extension ClipStore {
  /// Copy a single-item pasteboard; returns the snapshot so tests can inspect reads.
  @discardableResult
  func copy(
    _ entries: [(String, Provider)], app: String? = "com.example.app", clock: Clock
  ) throws -> (IngestOutcome, RecordingSnapshot) {
    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, entries)
    return (try ingest(snapshot, context: CaptureContext(frontmostAppBundleID: app, now: now)), snapshot)
  }

  @discardableResult
  func copyText(_ text: String, clock: Clock, app: String? = "com.example.app") throws -> IngestOutcome {
    try copy([(T.plainText, .text(text))], app: app, clock: clock).0
  }

  /// All items in a panel, following cursors (tests only; the app never does this).
  func allItems(_ panel: Panel) throws -> [ItemSummary] {
    var result: [ItemSummary] = []
    var cursor: PageCursor?
    repeat {
      let page = try page(panel, after: cursor, limit: 200)
      result += page.items
      cursor = page.next
    } while cursor != nil
    return result
  }
}

extension IngestOutcome {
  var itemID: ItemID? {
    switch self {
    case .stored(let id), .merged(let id), .ownWriteTouched(let id): id
    case .skipped: nil
    }
  }
}

/// Every regular file under `directory`, recursively.
func filesUnder(_ directory: URL) -> [URL] {
  guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
  return enumerator.compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
}

/// True if `needle` occurs anywhere in any file under `directory`.
func anyFile(under directory: URL, contains needle: Data) -> Bool {
  filesUnder(directory).contains { (try? Data(contentsOf: $0))?.range(of: needle) != nil }
}
