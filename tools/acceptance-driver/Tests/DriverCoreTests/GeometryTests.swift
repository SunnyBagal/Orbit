import CoreGraphics
import DriverCore
import Testing

@Suite("Panel geometry")
struct GeometryTests {
  let images = CGRect(x: 100, y: 37, width: 440, height: 360)
  let text = CGRect(x: 740, y: 37, width: 440, height: 360)

  @Test("Finds the two panels among Orbit's status-level windows")
  func findsPanels() {
    let windows = [
      WindowInfo(number: 1, layer: 25, bounds: text), WindowInfo(number: 2, layer: 25, bounds: images),
      WindowInfo(number: 3, layer: 25, bounds: CGRect(x: 540, y: 0, width: 200, height: 37)),  // notch tracker
      WindowInfo(number: 4, layer: 25, bounds: CGRect(x: 548, y: 0, width: 184, height: 30)),  // search pill
      WindowInfo(number: 5, layer: 0, bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
    ]
    #expect(PanelFrames.find(in: windows, statusLayer: 25) == PanelFrames(images: images, text: text))
    #expect(PanelFrames.find(in: Array(windows.dropFirst()), statusLayer: 25) == nil)
  }

  @Test("Text rows: 32 pt high under a 12 pt inset, history after the pins section")
  func textRows() {
    #expect(TextRows.firstHistoryRow(pinCount: 0) == 0)
    #expect(TextRows.firstHistoryRow(pinCount: 3) == 5)
    #expect(TextRows.frame(row: 0, panel: text) == CGRect(x: 748, y: 49, width: 424, height: 32))
    #expect(TextRows.frame(row: 5, panel: text).minY == 209)
    #expect(TextRows.row(atY: 209 + 16, panel: text) == 5)
    #expect(TextRows.row(atY: 40, panel: text) == nil)
  }

  @Test("Image tiles mirror the grid: 3 columns, 133 pt tiles at 440 pt, headings with pins")
  func imageTiles() {
    #expect(ImageTiles.localFrame(index: 0, width: 440, headings: []) == CGRect(x: 12, y: 12, width: 133, height: 133))
    #expect(ImageTiles.localFrame(index: 4, width: 440, headings: []) == CGRect(x: 153, y: 153, width: 133, height: 133))
    // Two pins: heading 0, pins 1–2, heading 3, history from 4.
    let headings = ImageTiles.headings(pinCount: 2)
    #expect(headings == [0, 3] && ImageTiles.firstHistoryTile(pinCount: 2) == 4)
    #expect(ImageTiles.localFrame(index: 0, width: 440, headings: headings).height == 22)
    #expect(ImageTiles.localFrame(index: 1, width: 440, headings: headings).minY == 42)
    #expect(ImageTiles.localFrame(index: 3, width: 440, headings: headings).minY == 183)
    #expect(ImageTiles.localFrame(index: 4, width: 440, headings: headings) == CGRect(x: 12, y: 213, width: 133, height: 133))
    let tile = ImageTiles.frame(index: 4, panel: images, pinCount: 2)
    #expect(ImageTiles.index(at: tile.center, panel: images, pinCount: 2) == 4)
  }

  @Test("Badge labels: only ⌘1–⌘9 are kept")
  func badgeLabels() {
    #expect(BadgeLabel.slot("⌘3") == 3)
    #expect(BadgeLabel.slot("⌘0") == nil && BadgeLabel.slot("3") == nil && BadgeLabel.slot("⌘10") == nil)
    #expect(BadgeLabel.slot(nil) == nil && BadgeLabel.slot("Pins") == nil)
  }
}
