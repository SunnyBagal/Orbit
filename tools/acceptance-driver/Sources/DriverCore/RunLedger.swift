/// What the ledger reads from a store: IDs, order, counts and one time. `StoreProbe` answers in the
/// driver, a made-up store in the tests.
public protocol ClipStoreReads {
  func newestCopyTime() throws -> Double?
  func pinnedIDs(panel: String) throws -> [String]
  func unpinnedIDs(panel: String) throws -> [String]
  func quickSlotIDs() throws -> [String]
  func itemCount(panel: String) throws -> Int
  func capturedIDs(after time: Double) throws -> [String]
  func markedItems(_ key: String) throws -> Int
}

/// Which copies and which pasteboard are the run's own: every decision `ClipGuard` takes the
/// driver's word for.
public struct RunLedger {
  /// Orbit's newest copy when the run began. Anything newer must be the run's own.
  public private(set) var startedAfter = 0.0
  /// The pasteboard's change count after the last write known to be the run's.
  public internal(set) var ownChange = 0

  private var changeAtStart = 0

  public init() {}

  public mutating func begin(_ store: some ClipStoreReads, change: Int) throws {
    ownChange = change
    changeAtStart = change
    startedAfter = try store.newestCopyTime() ?? 0
  }

  /// `captured` is read last, so nothing captured before that read is missed.
  public func storeView(_ store: some ClipStoreReads, historyLimit: Int) throws -> ClipGuard.StoreView {
    let text = PinKeyGuard.TextRows(pins: try store.pinnedIDs(panel: "text"), unpinned: try store.unpinnedIDs(panel: "text"))
    let images = PinKeyGuard.TextRows(pins: try store.pinnedIDs(panel: "images"), unpinned: try store.unpinnedIDs(panel: "images"))
    let slots = try store.quickSlotIDs()
    let textItems = try store.itemCount(panel: "text"), imageItems = try store.itemCount(panel: "images")
    return ClipGuard.StoreView(text: text, images: images, slots: slots, textItems: textItems,
                               captured: try store.capturedIDs(after: startedAfter), imageItems: imageItems,
                               atLimit: textItems + imageItems >= historyLimit)
  }

  /// Everything captured since the run began, or nil when any of it isn't the run's.
  public func ownCaptures(_ store: some ClipStoreReads, images: Set<String>, marker: String) throws -> Set<String>? {
    let captured = Set(try store.capturedIDs(after: startedAfter))
    let marked = try store.markedItems(marker)
    guard ClipGuard.allOurs(captured: captured, images: images.intersection(captured), marked: marked),
          Set(try store.capturedIDs(after: startedAfter)) == captured else { return nil }
    return captured
  }

  /// The run may empty the pasteboard at its end: it holds a clip of the run, not what was there before.
  public mutating func holdsOwnClip(created: Set<String>, change: () -> Int, marker: () -> String?) -> Bool {
    pasteboardIsOurs(created: created, change: change, marker: marker) && ownChange != changeAtStart
  }

  /// The pasteboard holds the run's own last write, or Orbit's write of one of the run's items.
  public mutating func pasteboardIsOurs(created: Set<String>, change: () -> Int, marker: () -> String?) -> Bool {
    let now = change()
    if now == ownChange { return true }
    guard let id = marker(), created.contains(id), change() == now else { return false }
    ownChange = now
    return true
  }
}
