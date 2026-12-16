import Foundation

/// Contiguous packed UTF-8 buffer for a loaded `PanelDisplayWindow`.
///
/// Packs all row IDs and titles for a window into one `[UInt8]` slab plus fixed-width
/// offset/length entries instead of retaining hundreds of individual heap-allocated Swift
/// `String` and `PanelDisplayRow` instances across scroll churn. On macOS `xzone_malloc`,
/// avoiding repeated small-string allocations reduces `Malloc Small` slab fragmentation and
/// peak memory during panel scrolling and reload bursts.
public struct CompactRowBuffer: Equatable, Sendable {
  public struct Row: Equatable, Sendable {
    public let id: ItemID
    public let title: String

    public init(id: ItemID, title: String) {
      self.id = id
      self.title = title
    }
  }

  private struct Entry: Equatable, Sendable {
    let idOffset: UInt32
    let idLen: UInt32
    let titleOffset: UInt32
    let titleLen: UInt32
    let present: Bool
  }

  private static let reloadMargin = 12

  public let start: Int
  public var range: Range<Int> { start..<(start + entries.count) }
  public var count: Int { entries.count }
  public var isEmpty: Bool { entries.isEmpty }

  private var bytes: [UInt8]
  private var entries: [Entry]

  /// Packs every row of `window` into one contiguous UTF-8 byte buffer.
  public init(from window: PanelDisplayWindow) {
    self.start = window.start
    let rowCount = window.rows.count
    var packedEntries: [Entry] = []
    packedEntries.reserveCapacity(rowCount)
    var packedBytes: [UInt8] = []
    packedBytes.reserveCapacity(rowCount * 96)

    for row in window.rows {
      let idUTF8 = row.id.rawValue.utf8
      let idOffset = UInt32(packedBytes.count)
      packedBytes.append(contentsOf: idUTF8)
      let idLen = UInt32(packedBytes.count) - idOffset

      let titleUTF8 = row.title.utf8
      let titleOffset = UInt32(packedBytes.count)
      packedBytes.append(contentsOf: titleUTF8)
      let titleLen = UInt32(packedBytes.count) - titleOffset

      packedEntries.append(Entry(
        idOffset: idOffset,
        idLen: idLen,
        titleOffset: titleOffset,
        titleLen: titleLen,
        present: true
      ))
    }

    self.bytes = packedBytes
    self.entries = packedEntries
  }

  /// Creates a compact buffer directly from `(start, rows)` for unit testing and reuse checks.
  public init(start: Int = 0, rows: [Row]) {
    self.start = start
    var packedEntries: [Entry] = []
    packedEntries.reserveCapacity(rows.count)
    var packedBytes: [UInt8] = []
    packedBytes.reserveCapacity(rows.count * 96)

    for row in rows {
      let idUTF8 = row.id.rawValue.utf8
      let idOffset = UInt32(packedBytes.count)
      packedBytes.append(contentsOf: idUTF8)
      let idLen = UInt32(packedBytes.count) - idOffset

      let titleUTF8 = row.title.utf8
      let titleOffset = UInt32(packedBytes.count)
      packedBytes.append(contentsOf: titleUTF8)
      let titleLen = UInt32(packedBytes.count) - titleOffset

      packedEntries.append(Entry(
        idOffset: idOffset,
        idLen: idLen,
        titleOffset: titleOffset,
        titleLen: titleLen,
        present: true
      ))
    }

    self.bytes = packedBytes
    self.entries = packedEntries
  }

  /// Returns the decoded `(id, title)` at `rawIndex`, or `nil` when out of bounds.
  public func row(at rawIndex: Int) -> Row? {
    guard range.contains(rawIndex) else { return nil }
    let entry = entries[rawIndex - start]
    guard entry.present else { return nil }
    let idStart = Int(entry.idOffset)
    let idEnd = idStart + Int(entry.idLen)
    let titleStart = Int(entry.titleOffset)
    let titleEnd = titleStart + Int(entry.titleLen)
    let id = ItemID(String(decoding: bytes[idStart..<idEnd], as: UTF8.self))
    let title = String(decoding: bytes[titleStart..<titleEnd], as: UTF8.self)
    return Row(id: id, title: title)
  }

  /// Returns only the `ItemID` at `rawIndex` without decoding the title string.
  public func itemID(at rawIndex: Int) -> ItemID? {
    guard range.contains(rawIndex) else { return nil }
    let entry = entries[rawIndex - start]
    guard entry.present else { return nil }
    let idStart = Int(entry.idOffset)
    let idEnd = idStart + Int(entry.idLen)
    return ItemID(String(decoding: bytes[idStart..<idEnd], as: UTF8.self))
  }

  /// Mirrors `PanelDisplayWindow.covers(_:totalRows:)` using the same reload margin.
  public func covers(_ visibleRows: Range<Int>, totalRows: Int) -> Bool {
    let leading = start == 0 ? 0 : start + Self.reloadMargin
    let trailing = range.upperBound >= totalRows ? totalRows : range.upperBound - Self.reloadMargin
    return visibleRows.lowerBound >= leading && visibleRows.upperBound <= trailing
  }
}
