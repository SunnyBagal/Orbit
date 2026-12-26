import CoreGraphics
import Foundation

/// Pure presentation helpers for panel row text and under-notch search pill placement
/// (2026-12-09 audit findings L3 and L5).
public enum PanelPresentationHelpers {
  /// Collapses line breaks of every kind and tabs so fixed-height text rows stay single-line.
  /// Word writes a break within a paragraph as U+000B, web pages as U+2028.
  public static func singleLineRowTitle(_ title: String) -> String {
    var row = ""
    for character in title {
      if character.isNewline { row += " ⏎ " } else { row.append(character == "\t" ? " " : character) }
    }
    return row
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

  /// Where the side preview goes, beside the flush pair of panels (issue 216).
  public struct PreviewPlacement: Equatable, Sendable {
    public enum Side: Equatable, Sendable { case right, left, overlapping }
    /// The visible card.
    public let card: CGRect
    /// The card plus the gap between it and the panels: the preview window's frame and the
    /// extra region that counts as "inside" for hover dismissal.
    public let window: CGRect
    public let side: Side
  }

  /// Top-aligned to the right of the text panel, `gap` away and `gap` clear of the screen edge.
  /// Flips to the left of the image panel when the full card doesn't fit on the right. When it
  /// fits on neither side (a 1512 pt laptop screen leaves ~316 pt beside the 880 pt panels), it
  /// takes the roomier side and narrows to fit, down to `minimumWidth`; below that it stays on
  /// screen at the right edge, over the text panel. Image previews prefer the left edge,
  /// narrowing on that side and using the overlapping result to signal no exterior room.
  public static func previewPlacement(textPanel: CGRect, imagePanel: CGRect, visibleFrame: CGRect,
                                      size: CGSize, gap: CGFloat = 8,
                                      minimumWidth: CGFloat = 240, preferLeft: Bool = false) -> PreviewPlacement {
    let top = textPanel.maxY
    let rightRoom = visibleFrame.maxX - gap - (textPanel.maxX + gap)
    let leftRoom = (imagePanel.minX - gap) - (visibleFrame.minX + gap)

    func right(_ width: CGFloat) -> PreviewPlacement {
      let card = CGRect(x: textPanel.maxX + gap, y: top - size.height, width: width, height: size.height)
      let window = CGRect(x: textPanel.maxX, y: card.minY, width: card.maxX - textPanel.maxX, height: size.height)
      return PreviewPlacement(card: card, window: window, side: .right)
    }
    func left(_ width: CGFloat) -> PreviewPlacement {
      let card = CGRect(x: imagePanel.minX - gap - width, y: top - size.height, width: width, height: size.height)
      let window = CGRect(x: card.minX, y: card.minY, width: imagePanel.minX - card.minX, height: size.height)
      return PreviewPlacement(card: card, window: window, side: .left)
    }

    if preferLeft {
      if leftRoom >= 1 {
        return left(min(size.width, leftRoom.rounded(.down)))
      }
      let clamped = CGRect(x: visibleFrame.minX, y: top - size.height,
                           width: min(size.width, visibleFrame.width), height: size.height)
      return PreviewPlacement(card: clamped, window: clamped, side: .overlapping)
    }
    if rightRoom >= size.width { return right(size.width) }
    if leftRoom >= size.width { return left(size.width) }
    if max(rightRoom, leftRoom) >= minimumWidth {
      return rightRoom >= leftRoom ? right(rightRoom.rounded(.down)) : left(leftRoom.rounded(.down))
    }
    let clamped = CGRect(x: max(visibleFrame.minX, visibleFrame.maxX - size.width), y: top - size.height,
                         width: min(size.width, visibleFrame.width), height: size.height)
    return PreviewPlacement(card: clamped, window: clamped, side: .overlapping)
  }
}
