import CoreGraphics

/// One on-screen window as the window server lists it. `bounds` uses global top-left
/// coordinates, the same space as CGEvent mouse locations and Accessibility frames.
public struct WindowInfo: Sendable, Equatable {
  public let number: Int
  public let layer: Int
  public let bounds: CGRect

  public init(number: Int, layer: Int, bounds: CGRect) {
    self.number = number
    self.layer = layer
    self.bounds = bounds
  }
}

/// Orbit's two history panels: images on the left, text on the right, hanging flush
/// side by side from the menu bar (440 pt wide each; 720 pt tall by default, clamped
/// down to 240 pt on shorter displays).
public struct PanelFrames: Sendable, Equatable {
  public static let panelWidth: CGFloat = 440
  public static let minimumHeight: CGFloat = 240
  public static let maximumHeight: CGFloat = 720
  public static let tolerance: CGFloat = 4

  public let images: CGRect
  public let text: CGRect

  public init(images: CGRect, text: CGRect) {
    self.images = images
    self.text = text
  }

  /// Whether a window frame matches one of Orbit's 440 pt panels (any valid clamped height).
  public static func isPanelFrame(_ frame: CGRect) -> Bool {
    abs(frame.width - panelWidth) <= tolerance
      && frame.height >= minimumHeight - tolerance
      && frame.height <= maximumHeight + tolerance
  }

  /// The two panel windows among Orbit's on-screen windows at the status-bar level,
  /// matched by their 440 pt width, valid height (240–720 pt), matching top edge/height,
  /// and side-by-side placement (excluding notch trackers, alerts, and the narrower side preview).
  public static func find(in windows: [WindowInfo], statusLayer: Int) -> PanelFrames? {
    let panels = windows
      .filter { $0.layer == statusLayer && isPanelFrame($0.bounds) }
      .sorted { $0.bounds.minX < $1.bounds.minX }
    guard panels.count == 2 else { return nil }
    let left = panels[0].bounds
    let right = panels[1].bounds
    guard abs(left.minY - right.minY) <= tolerance,
          abs(left.height - right.height) <= tolerance,
          right.minX >= left.maxX - tolerance else { return nil }
    return PanelFrames(images: left, text: right)
  }
}

/// Mirrors the text list's fixed layout (32 pt rows, list inset 8 × 12 pt) and the
/// pins prefix (a "Pins" heading, the pins, a "History" heading, then history).
public enum TextRows {
  public static let rowHeight: CGFloat = 32
  public static let insetX: CGFloat = 8
  public static let insetY: CGFloat = 12

  public static func firstHistoryRow(pinCount: Int) -> Int { pinCount == 0 ? 0 : pinCount + 2 }

  /// Frame of display row `row` while the list is scrolled to the top.
  public static func frame(row: Int, panel: CGRect) -> CGRect {
    CGRect(x: panel.minX + insetX, y: panel.minY + insetY + CGFloat(row) * rowHeight,
           width: panel.width - 2 * insetX, height: rowHeight)
  }

  /// Display row under global point `y`, or nil outside the list.
  public static func row(atY y: CGFloat, panel: CGRect) -> Int? {
    let offset = y - (panel.minY + insetY)
    guard offset >= 0, y < panel.maxY - insetY else { return nil }
    return Int(offset / rowHeight)
  }
}

/// Mirrors the image grid's layout: three square columns, 12 pt inset, 8 pt gaps,
/// 22 pt section headings when pins exist.
public enum ImageTiles {
  public static let columns = 3
  static let inset: CGFloat = 12
  static let gap: CGFloat = 8
  static let headingHeight: CGFloat = 22

  public static func headings(pinCount: Int) -> [Int] { pinCount == 0 ? [] : [0, pinCount + 1] }
  public static func firstHistoryTile(pinCount: Int) -> Int { pinCount == 0 ? 0 : pinCount + 2 }

  /// Frame of display index `index` in panel-local flipped coordinates.
  public static func localFrame(index: Int, width: CGFloat, headings: [Int]) -> CGRect {
    let side = max(1, ((width - 2 * inset - 2 * gap) / CGFloat(columns)).rounded(.down))
    let stride = side + gap
    var start = 0
    var top = inset
    for heading in headings {
      if index < heading { break }
      top += CGFloat((heading - start + columns - 1) / columns) * stride
      if index == heading {
        return CGRect(x: inset, y: top, width: max(1, width - 2 * inset), height: headingHeight)
      }
      start = heading + 1
      top += headingHeight + gap
    }
    let offset = index - start
    return CGRect(x: inset + CGFloat(offset % columns) * stride, y: top + CGFloat(offset / columns) * stride,
                  width: side, height: side)
  }

  /// Global frame of display index `index` while the grid is scrolled to the top.
  public static func frame(index: Int, panel: CGRect, pinCount: Int) -> CGRect {
    localFrame(index: index, width: panel.width, headings: headings(pinCount: pinCount))
      .offsetBy(dx: panel.minX, dy: panel.minY)
  }

  /// Display index whose tile contains `point`, searching the first `limit` indices.
  public static func index(at point: CGPoint, panel: CGRect, pinCount: Int, limit: Int = 60) -> Int? {
    let skip = Set(headings(pinCount: pinCount))
    return (0..<limit).first { !skip.contains($0) && frame(index: $0, panel: panel, pinCount: pinCount).contains(point) }
  }
}

extension CGRect {
  public var center: CGPoint { CGPoint(x: midX, y: midY) }
}

public enum BadgeLabel {
  /// "⌘1"…"⌘9" → 1…9; anything else → nil, and the caller drops the value unrecorded.
  public static func slot(_ value: String?) -> Int? {
    guard let value, value.count == 2, value.first == "⌘", let digit = value.last?.wholeNumberValue,
          (1...9).contains(digit) else { return nil }
    return digit
  }
}
