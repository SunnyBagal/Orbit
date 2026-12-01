import ClipCore
import Testing

@Suite("Text panel display window")
struct PanelDisplayWindowTests {
  @Test("Moving through the history in either direction keeps windows small and ordered")
  func pagesInBothDirections() throws {
    let store = try freshStore()
    let clock = Clock()
    let count = 350
    var oldestFirst = [ItemID]()
    for index in 0..<count {
      let copy = try store.copyText("Synthetic \(index) " + String(repeating: "x", count: 1_000), clock: clock)
      oldestFirst.append(try #require(copy.itemID))
    }
    let expected = Array(oldestFirst.reversed())
    let starts = Array(stride(from: 0, to: count, by: PanelDisplayWindow.capacity))
    var down = [ItemID]()
    for start in starts {
      let window = try store.panelDisplayRows(.text, startingAt: start)
      #expect(window.start == start)
      #expect(window.rows.count <= PanelDisplayWindow.capacity)
      #expect(window.rows.allSatisfy { $0.title.count <= 120 })
      down += window.rows.map(\.id)
    }
    var up = [ItemID]()
    for start in starts.reversed() {
      let window = try store.panelDisplayRows(.text, startingAt: start)
      up += window.rows.reversed().map(\.id)
    }
    #expect(down == expected)
    #expect(up == oldestFirst)
    #expect(try store.panelDisplayRows(.text, startingAt: count).rows.isEmpty)
  }

  @Test("A capture resolves an off-window selection and a visible anchor by ID")
  func selectionAndAnchorSurviveCapture() throws {
    let store = try freshStore()
    let clock = Clock()
    var oldestFirst = [ItemID]()
    for index in 0..<220 {
      oldestFirst.append(try #require(store.copyText("Synthetic copy \(index)", clock: clock).itemID))
    }
    let expected = Array(oldestFirst.reversed())
    let selected = expected[5]
    let visible = expected[177]
    let newest = try #require(store.copyText("Synthetic late copy", clock: clock).itemID)
    let moved = PanelReloadState(
      selection: selected, firstVisible: visible, userHasMoved: true, viewportAtTop: false
    )
    let restored = try store.panelDisplaySnapshot(.text, firstVisibleRow: 177, restoring: moved)
    #expect(restored.totalRows == 221)
    #expect(restored.selectedID == selected)
    #expect(restored.selectedRow == 6)
    #expect(restored.firstVisibleRow == 178)
    #expect(restored.window[178]?.id == visible)
    #expect(restored.window[6] == nil)

    try store.delete(selected)
    let fallback = try store.panelDisplaySnapshot(.text, firstVisibleRow: 178, restoring: moved)
    #expect(fallback.selectedID == newest)
    #expect(fallback.selectedRow == 0)
    #expect(fallback.firstVisibleRow == 177)
    #expect(fallback.window[177]?.id == visible)
  }
}
