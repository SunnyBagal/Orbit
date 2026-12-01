import ClipCore
import Testing

@Suite("Panel reload state")
struct PanelReloadStateTests {
  @Test("Select, capture, activate keeps the same ID and visible row")
  func retainsSelectionAcrossCapture() throws {
    let store = try freshStore()
    let clock = Clock()
    for index in 0..<5 {
      try store.copyText("Synthetic specimen \(index)", clock: clock)
    }
    let original = try store.page(.text).items
    let selected = original[3].id
    let topVisible = original[2].id
    let state = PanelReloadState(selection: selected, firstVisible: topVisible)

    let captured = try #require(store.copyText("Synthetic background copy", clock: clock).itemID)
    let updated = try store.page(.text).items
    let restored = state.restoring(in: updated)

    #expect(updated.first?.id == captured)
    let returnRow = try #require(restored.selection)
    let visibleRow = try #require(restored.firstVisible)
    #expect(returnRow == 4)
    #expect(visibleRow == 3)
    #expect(updated[returnRow].id == selected)
    #expect(updated[visibleRow].id == topVisible)
  }

  @Test("Opening and a removed selection fall back to the newest item")
  func fallsBackOnlyWhenNeeded() throws {
    let store = try freshStore()
    let clock = Clock()
    let removed = try #require(store.copyText("Synthetic older specimen", clock: clock).itemID)
    let newest = try #require(store.copyText("Synthetic newest specimen", clock: clock).itemID)
    try store.delete(removed)
    let items = try store.page(.text).items
    let refresh = PanelReloadState(selection: removed, firstVisible: removed).restoring(in: items)
    let opening = PanelReloadState(selection: nil, firstVisible: nil).restoring(in: items)

    let refreshRow = try #require(refresh.selection)
    let openingRow = try #require(opening.selection)
    #expect(items[refreshRow].id == newest)
    #expect(items[openingRow].id == newest)
    #expect(refresh.firstVisible == nil)
    #expect(PanelReloadState(selection: removed, firstVisible: removed).restoring(in: []).selection == nil)
  }
}
