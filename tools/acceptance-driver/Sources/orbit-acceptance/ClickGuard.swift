import AcceptanceChecks
import DriverCore
import CoreGraphics

/// Every click on a row or tile goes through here: `point(for:in:)` finds the item's place from the store,
/// `confirm` reads what is really under the point just before the click and stops if it isn't it.
extension Session {
  struct Aim {
    let point: CGPoint
    /// Display row, or place among the tiles.
    let index: Int
    let slot: Int?
    let isTile: Bool
  }

  /// Frame of display row `row`: the row's own, or the panels' layout when Accessibility gives none.
  func textRowFrame(_ row: Int, in frames: PanelFrames) -> CGRect {
    OrbitAX.textRowFrame(orbit.processIdentifier, panel: frames.text, row: row)
      ?? ClassicRows.frame(row: row, panel: frames.text)
  }

  func slot(of item: SyntheticItem) throws -> Int? {
    try store.quickSlots().firstIndex { $0.id == item.id }.map { $0 + 1 }
  }

  /// Throws, clicking nothing, unless the row or tile under the point is the aimed item. Reads
  /// again for up to a second, since rows can still be filling just after the panels open.
  func confirm(_ aim: Aim) throws {
    var refusal: String?
    guard wait(1, every: 0.02, until: {
      refusal = self.refusal(aim)
      return refusal == nil
    }) else { throw DriverError(refusal ?? "did not click: the target was not confirmed") }
  }

  private func refusal(_ aim: Aim) -> String? {
    guard let frames = panelFrames() else { return "did not click: the panels were not open" }
    let pid = orbit.processIdentifier
    let seen = aim.isTile ? OrbitAX.seenTile(at: aim.point, pid, panels: frames)
      : OrbitAX.seenRow(at: aim.point, pid, panels: frames)
    let list = aim.isTile ? ClassicPanel.imageList(in: frames.images) : ClassicPanel.textList(in: frames.text)
    return ClickTarget.refusal(at: aim.point, index: aim.index, slot: aim.slot, list: list, seen: seen)
  }
}
