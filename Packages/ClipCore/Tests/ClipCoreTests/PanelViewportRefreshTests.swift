import ClipCore
import Testing

@Suite("Panel viewport refresh")
struct PanelViewportRefreshTests {
  @Test("Untouched selection follows newest while the viewport keeps its scroll anchor")
  func selectionAndViewportAreIndependent() throws {
    let store = try freshStore()
    let clock = Clock()
    for index in 0..<5 {
      try store.copyText("Synthetic viewport item \(index)", clock: clock)
    }
    let before = try store.page(.text).items
    let initialSelection = before[0].id
    let firstVisible = before[2].id
    let newCopy = try #require(store.copyText("Synthetic new viewport item", clock: clock).itemID)
    let after = try store.page(.text).items

    let scrolled = PanelReloadState(
      selection: initialSelection, firstVisible: firstVisible, userHasMoved: false, viewportAtTop: false
    ).restoring(in: after)
    #expect(scrolled.selection.map { after[$0].id } == newCopy)
    #expect(scrolled.firstVisible.map { after[$0].id } == firstVisible)

    let atTop = PanelReloadState(
      selection: initialSelection, firstVisible: initialSelection, userHasMoved: false, viewportAtTop: true
    ).restoring(in: after)
    #expect(atTop.selection == 0)
    #expect(atTop.firstVisible == nil)
  }
}
