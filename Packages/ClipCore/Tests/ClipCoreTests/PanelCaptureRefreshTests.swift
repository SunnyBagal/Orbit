import ClipCore
import ClipCoreTestSupport
import Testing

@Suite("Panel capture refresh")
struct PanelCaptureRefreshTests {
  @Test("Untouched selection follows the newest copy and the top of the list")
  func untouchedPanelFollowsNewest() throws {
    let store = try freshStore()
    let clock = Clock()
    let selected = try #require(store.copyText("Synthetic initial selection", clock: clock).itemID)
    let newCopy = try #require(store.copyText("Synthetic copy polled after opening", clock: clock).itemID)
    let items = try store.page(.text).items
    let untouched = PanelReloadState(selection: selected, firstVisible: selected, userHasMoved: false)
    let moved = PanelReloadState(selection: selected, firstVisible: selected, userHasMoved: true)

    let untouchedRow = try #require(untouched.restoring(in: items).selection)
    #expect(items[untouchedRow].id == newCopy)
    #expect(untouched.restoring(in: items).firstVisible == nil)
    #expect(untouched.followsNewest)

    let movedRow = try #require(moved.restoring(in: items).selection)
    #expect(items[movedRow].id == selected)
    #expect(moved.restoring(in: items).firstVisible == movedRow)
    #expect(!moved.followsNewest)
  }

  @Test("An anchor that moves behind the cursor leaves the refresh bounded")
  func stopsAfterOneExtraPage() throws {
    let store = try freshStore()
    let clock = Clock()
    for index in 0..<20 {
      try store.copyText("Synthetic row \(index)", clock: clock)
    }
    let chosen = try #require(try store.page(.text, limit: 4).items.last?.id)
    let captured = try #require(store.copyText("Synthetic new copy", clock: clock).itemID)
    let state = PanelReloadState(selection: chosen, firstVisible: chosen)
    var pageReads = 0

    let page = try state.refreshedPage(
      loadedCount: 4, pageSize: 2,
      readPage: { cursor in
        pageReads += 1
        if pageReads == 2 {
          _ = try store.writePlan(for: chosen, mode: .normal)
          let moved = try store.copy([(T.orbitItemID, .text(chosen.rawValue))], clock: clock).0
          #expect(moved == .ownWriteTouched(chosen))
        }
        return try store.page(.text, after: cursor, limit: 2)
      },
      containsItem: { id in try store.summary(id).panel == .text }
    )

    #expect(pageReads == 3)
    #expect(page.items.first?.id == captured)
    #expect(!page.items.contains { $0.id == chosen })
    #expect(page.next != nil)
  }
}
