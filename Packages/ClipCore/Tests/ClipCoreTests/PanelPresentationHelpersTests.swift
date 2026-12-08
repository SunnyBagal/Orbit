import ClipCore
import CoreGraphics
import Testing

@Suite("Panel presentation helpers")
struct PanelPresentationHelpersTests {
  @Test("Row title collapses CRLF, CR, LF, and tab characters onto one line")
  func collapsesAllLineEndingsAndTabs() {
    #expect(PanelPresentationHelpers.singleLineRowTitle("a\r\nb\rc\nd\te") == "a ⏎ b ⏎ c ⏎ d e")
    #expect(PanelPresentationHelpers.singleLineRowTitle("plain") == "plain")
  }

  @Test("Search pill shifts below the 68x18 Paused indicator without overlapping")
  func searchPillClearsPausedIndicator() {
    let notch = CGRect(x: 656, y: 945, width: 200, height: 37)
    let pausedMark = CGRect(
      x: (notch.midX - 34).rounded(),
      y: (notch.minY - 18 - 2).rounded(),
      width: 68,
      height: 18
    )

    let normalKeyboard = PanelPresentationHelpers.searchPillFrame(notchRect: notch, keyboard: true, paused: false)
    #expect(normalKeyboard == CGRect(x: notch.midX - 92, y: notch.minY - 38, width: 184, height: 30))

    let pausedKeyboard = PanelPresentationHelpers.searchPillFrame(notchRect: notch, keyboard: true, paused: true)
    #expect(!pausedKeyboard.intersects(pausedMark))
    #expect(pausedKeyboard.maxY <= pausedMark.minY - 6)

    let pausedHover = PanelPresentationHelpers.searchPillFrame(notchRect: notch, keyboard: false, paused: true)
    #expect(pausedHover.width == 30)
    #expect(!pausedHover.intersects(pausedMark))
  }
}
