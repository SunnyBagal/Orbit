/// The identity of the selection and of the first visible row before a panel refresh.
public struct PanelReloadState {
  public let selection: ItemID?
  public let firstVisible: ItemID?

  public let followsNewest: Bool

  public init(
    selection: ItemID?, firstVisible: ItemID?, userHasMoved: Bool = true, viewportAtTop: Bool? = nil
  ) {
    followsNewest = !userHasMoved
    self.selection = followsNewest ? nil : selection
    self.firstVisible = (viewportAtTop ?? followsNewest) ? nil : firstVisible
  }

  public func restoring(in rows: [ItemSummary]) -> (selection: Int?, firstVisible: Int?) {
    let selectedRow = selection.flatMap { id in rows.firstIndex { $0.id == id } }
    let firstVisibleRow = firstVisible.flatMap { id in rows.firstIndex { $0.id == id } }
    return (selectedRow ?? rows.indices.first, firstVisibleRow)
  }

  /// Refresh the loaded pages, with one extra page for an anchor shifted by a capture.
  /// If an item moves above the cursor during the refresh, keep the rows already read,
  /// including the new first page.
  public func refreshedPage(
    loadedCount: Int,
    pageSize: Int,
    readPage: (PageCursor?) throws -> Page,
    containsItem: (ItemID) throws -> Bool
  ) rethrows -> Page {
    precondition(pageSize > 0)
    let loadedPages = max(1, loadedCount / pageSize + (loadedCount % pageSize == 0 ? 0 : 1))
    var pagesRead = 1
    var page = try readPage(nil)
    var rows = page.items
    var missing = Set([selection, firstVisible].compactMap { $0 })
    missing.subtract(page.items.map(\.id))
    while let cursor = page.next, pagesRead <= loadedPages {
      if pagesRead == loadedPages, try !missing.contains(where: containsItem) { break }
      page = try readPage(cursor)
      pagesRead += 1
      rows += page.items
      missing.subtract(page.items.map(\.id))
    }
    return Page(items: rows, next: page.next)
  }
}
