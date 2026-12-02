import ClipCore
import ClipCoreTestSupport
import Testing

@Suite("Adjacent panel windows")
struct PanelAdjacentWindowTests {
  @Test("Adjacent windows match indexed jumps and recover from a change")
  func scrollsFromBothEdges() throws {
    let store = try freshStore()
    let clock = Clock()
    for index in 0..<350 {
      try store.copyText("Synthetic neighboring item \(index)", clock: clock)
    }

    let initial = try store.panelDisplayRows(.text, startingAt: 0)
    let down = try store.panelDisplayRows(.text, startingAt: 87, neighboring: initial)
    let up = try store.panelDisplayRows(.text, startingAt: 49, neighboring: down)
    #expect(down.rows == (try store.panelDisplayRows(.text, startingAt: 87)).rows)
    #expect(up.rows == (try store.panelDisplayRows(.text, startingAt: 49)).rows)

    let added = try #require(store.copyText("Synthetic new neighboring item", clock: clock).itemID)
    let state = PanelReloadState(selection: nil, firstVisible: nil, userHasMoved: false, viewportAtTop: true)
    let afterCapture = try store.panelDisplaySnapshot(.text, firstVisibleRow: 0, restoring: state)
    #expect(afterCapture.totalRows == 351)
    #expect(afterCapture.selectedID == added)
    let staleRefresh = try store.panelDisplayRows(.text, startingAt: 87, neighboring: initial)
    #expect(staleRefresh.rows == (try store.panelDisplayRows(.text, startingAt: 87)).rows)
    #expect(staleRefresh[87]?.id == initial[86]?.id)

    try store.delete(added)
    let afterDeletion = try store.panelDisplaySnapshot(.text, firstVisibleRow: 0, restoring: state)
    #expect(afterDeletion.totalRows == 350)
    #expect(afterDeletion.window.rows == initial.rows)

    let moved = try #require(initial[100]?.id)
    _ = try store.writePlan(for: moved, mode: .normal)
    let touch = try store.copy([(T.orbitItemID, .text(moved.rawValue))], clock: clock).0
    #expect(touch == .ownWriteTouched(moved))
    let afterTouch = try store.panelDisplaySnapshot(.text, firstVisibleRow: 0, restoring: state)
    #expect(afterTouch.totalRows == 350)
    #expect(afterTouch.selectedID == moved)
    let afterReorder = try store.panelDisplayRows(.text, startingAt: 87, neighboring: afterDeletion.window)
    #expect(afterReorder.rows == (try store.panelDisplayRows(.text, startingAt: 87)).rows)
  }
}
