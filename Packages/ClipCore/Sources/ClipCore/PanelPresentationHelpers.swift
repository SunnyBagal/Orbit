import CoreGraphics
import Foundation

/// Pure presentation helpers for panel row text and under-notch search pill placement
/// (2026-12-09 audit findings L3 and L5).
public enum PanelPresentationHelpers {
  /// Collapses CRLF, CR, LF, and tab characters so fixed-height text rows stay single-line.
  public static func singleLineRowTitle(_ title: String) -> String {
    title
      .replacingOccurrences(of: "\r\n", with: " ⏎ ")
      .replacingOccurrences(of: "\r", with: " ⏎ ")
      .replacingOccurrences(of: "\n", with: " ⏎ ")
      .replacingOccurrences(of: "\t", with: " ")
  }

  /// Computes the under-notch search pill frame, shifting it cleanly below the 68×18
  /// paused indicator (`notchRect.minY - 20 ... -2`) when capture is paused.
  public static func searchPillFrame(notchRect: CGRect, keyboard: Bool, paused: Bool) -> CGRect {
    let width = keyboard ? max(100, min(184, notchRect.width - 12)) : 30
    let topGap: CGFloat = paused ? 26 : 8
    let height: CGFloat = 30
    return CGRect(
      x: notchRect.midX - width / 2,
      y: notchRect.minY - topGap - height,
      width: width,
      height: height
    )
  }
}
