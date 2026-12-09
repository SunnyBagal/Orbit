import ClipCore
import CoreGraphics
import Testing

@Suite("Side preview placement beside the flush panels (issue 216)")
struct PreviewPlacementTests {
  private let size = CGSize(width: 380, height: 360)

  /// Flush panels centred on a screen of the given width, hanging from a 32 pt menu bar.
  private func panels(screenWidth: CGFloat) -> (image: CGRect, text: CGRect, visible: CGRect) {
    let visible = CGRect(x: 0, y: 0, width: screenWidth, height: 1000)
    let mid = screenWidth / 2
    return (CGRect(x: mid - 440, y: 608, width: 440, height: 360),
            CGRect(x: mid, y: 608, width: 440, height: 360), visible)
  }

  @Test("Right of the text panel, 8 pt away and top-aligned, when there is room")
  func rightSide() {
    let p = panels(screenWidth: 1728)
    let placement = PanelPresentationHelpers.previewPlacement(textPanel: p.text, imagePanel: p.image,
                                                              visibleFrame: p.visible, size: size)
    #expect(placement.side == .right)
    #expect(placement.card == CGRect(x: p.text.maxX + 8, y: p.text.maxY - 360, width: 380, height: 360))
    #expect(placement.card.maxY == p.text.maxY)
    // The window spans the gap, so the pointer crossing it never leaves the hover union.
    #expect(placement.window.minX == p.text.maxX && placement.window.maxX == placement.card.maxX)
    #expect(placement.window.contains(CGPoint(x: p.text.maxX + 4, y: p.text.midY)))
  }

  @Test("Flips to the left of the image panel when the right side has no room")
  func flipsLeft() {
    // The text panel ends 400 pt from the right edge (< 8 + 380 + 8), but the left side is wide.
    let visible = CGRect(x: 0, y: 0, width: 2000, height: 1000)
    let image = CGRect(x: 1160, y: 608, width: 440, height: 360)
    let text = CGRect(x: 1600, y: 608, width: 400 - 16, height: 360)
    let placement = PanelPresentationHelpers.previewPlacement(textPanel: text, imagePanel: image,
                                                              visibleFrame: visible, size: size)
    #expect(placement.side == .left)
    #expect(placement.card == CGRect(x: image.minX - 8 - 380, y: text.maxY - 360, width: 380, height: 360))
    #expect(placement.window.maxX == image.minX && placement.window.minX == placement.card.minX)
  }

  @Test("Keeps clear of the screen edge on the right")
  func screenMargin() {
    let p = panels(screenWidth: 1728)
    let placement = PanelPresentationHelpers.previewPlacement(textPanel: p.text, imagePanel: p.image,
                                                              visibleFrame: p.visible, size: size)
    #expect(placement.card.maxX <= p.visible.maxX - 8)
  }

  @Test("Narrows to fit beside the panels on a 1512 pt laptop screen")
  func narrowsOnLaptop() {
    let p = panels(screenWidth: 1512)
    let placement = PanelPresentationHelpers.previewPlacement(textPanel: p.text, imagePanel: p.image,
                                                              visibleFrame: p.visible, size: size)
    #expect(placement.side == .right)
    #expect(placement.card.minX == p.text.maxX + 8)
    #expect(placement.card.maxX <= p.visible.maxX - 8)
    #expect(placement.card.width >= 240 && placement.card.width < 380)
    #expect(!placement.card.intersects(p.text))
  }

  @Test("Stays on screen when neither side fits even narrowed")
  func neitherFits() {
    let p = panels(screenWidth: 1024)
    let placement = PanelPresentationHelpers.previewPlacement(textPanel: p.text, imagePanel: p.image,
                                                              visibleFrame: p.visible, size: size)
    #expect(placement.side == .overlapping)
    #expect(p.visible.contains(placement.card))
    #expect(placement.window == placement.card)
  }
}
