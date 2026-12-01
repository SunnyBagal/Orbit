/// Lightweight rows for the panel. Titles come from the store already truncated.
public struct PanelDisplayRow: Equatable, Sendable {
  let cursor: PageCursor
  public let title: String

  public var id: ItemID { cursor.id }
}

public struct PanelDisplayWindow: Equatable, Sendable {
  public static let capacity = 128
  static let leadingBuffer = 32
  private static let reloadMargin = 12

  let panel: Panel
  let version: Int
  public let start: Int
  public let rows: [PanelDisplayRow]

  public var range: Range<Int> { start..<(start + rows.count) }

  public subscript(index: Int) -> PanelDisplayRow? {
    range.contains(index) ? rows[index - start] : nil
  }

  public static func start(near firstVisibleRow: Int) -> Int {
    max(0, firstVisibleRow - leadingBuffer)
  }

  public func covers(_ visibleRows: Range<Int>, totalRows: Int) -> Bool {
    let leading = start == 0 ? 0 : start + Self.reloadMargin
    let trailing = range.upperBound >= totalRows ? totalRows : range.upperBound - Self.reloadMargin
    return visibleRows.lowerBound >= leading && visibleRows.upperBound <= trailing
  }
}

/// Counts, selection and viewport anchors read together with the corresponding rows.
public struct PanelDisplaySnapshot: Equatable, Sendable {
  public let window: PanelDisplayWindow
  public let totalRows: Int
  public let selectedID: ItemID?
  public let selectedRow: Int?
  public let firstVisibleRow: Int
}
