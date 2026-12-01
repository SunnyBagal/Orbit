/// The identity of the selection and of the first visible row before a panel refresh.
public struct PanelReloadState {
  public let selection: ItemID?
  public let firstVisible: ItemID?

  public init(selection: ItemID?, firstVisible: ItemID?) {
    self.selection = selection
    self.firstVisible = firstVisible
  }

  public func restoring(in rows: [ItemSummary]) -> (selection: Int?, firstVisible: Int?) {
    let selectedRow = selection.flatMap { id in rows.firstIndex { $0.id == id } }
    let firstVisibleRow = firstVisible.flatMap { id in rows.firstIndex { $0.id == id } }
    return (selectedRow ?? rows.indices.first, firstVisibleRow)
  }
}
