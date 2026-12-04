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

/// Orbit's two history panels: images on the left of the notch, text on the right.
public struct PanelFrames: Sendable, Equatable {
  public let images: CGRect
  public let text: CGRect

  public init(images: CGRect, text: CGRect) {
    self.images = images
    self.text = text
  }

  /// The two panel windows among Orbit's on-screen windows at the status-bar level.
  /// The notch tracking window, the search pill and the status item are far smaller.
  public static func find(in windows: [WindowInfo], statusLayer: Int) -> PanelFrames? {
    let panels = windows
      .filter { $0.layer == statusLayer && $0.bounds.width >= 300 && $0.bounds.height >= 200 }
      .sorted { $0.bounds.minX < $1.bounds.minX }
    guard panels.count == 2 else { return nil }
    return PanelFrames(images: panels[0].bounds, text: panels[1].bounds)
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

public enum ClickPlan {
  /// Pointer movement between mouse-down and mouse-up, cycling through 0–3 px
  /// (Euclidean length) in every direction. A005 needs each to paste.
  public static let offsets: [CGVector] = [
    CGVector(dx: 0, dy: 0), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 1),
    CGVector(dx: 2, dy: 0), CGVector(dx: 0, dy: 2), CGVector(dx: -2, dy: -2), CGVector(dx: 3, dy: 0),
    CGVector(dx: 0, dy: -3), CGVector(dx: -3, dy: 0), CGVector(dx: 2, dy: -2), CGVector(dx: 0, dy: 3),
  ]

  public static func offset(forTrial trial: Int) -> CGVector { offsets[trial % offsets.count] }

  public static func length(_ vector: CGVector) -> CGFloat { (vector.dx * vector.dx + vector.dy * vector.dy).squareRoot() }
}

public enum BadgeLabel {
  /// "⌘1"…"⌘9" → 1…9; anything else → nil, and the caller drops the value unrecorded.
  public static func slot(_ value: String?) -> Int? {
    guard let value, value.count == 2, value.first == "⌘", let digit = value.last?.wholeNumberValue,
          (1...9).contains(digit) else { return nil }
    return digit
  }
}

/// A007: each quick-slot badge sits on its item's row or tile.
public enum BadgeCheck {
  public struct Outcome: Equatable, Sendable {
    public var verified = 0
    public var offscreen = 0
    public var mismatched = 0
    public init(verified: Int = 0, offscreen: Int = 0, mismatched: Int = 0) {
      self.verified = verified
      self.offscreen = offscreen
      self.mismatched = mismatched
    }
  }

  /// `expected[slot]` is the frame of that slot's row or tile; `visible` the panels' list
  /// areas. A slot whose frame isn't fully visible can't be checked (offscreen). A visible
  /// slot passes when exactly one badge names it and that badge lies inside its frame.
  /// A badge naming a slot with no expected frame is a mismatch.
  public static func evaluate(expected: [Int: CGRect], visible: [CGRect],
                              badges: [(slot: Int, center: CGPoint)]) -> Outcome {
    var outcome = Outcome()
    for slot in 1...9 {
      guard let frame = expected[slot] else {
        if badges.contains(where: { $0.slot == slot }) { outcome.mismatched += 1 }
        continue
      }
      guard visible.contains(where: { $0.contains(frame) }) else {
        outcome.offscreen += 1
        continue
      }
      let named = badges.filter { $0.slot == slot }
      if named.count == 1, frame.contains(named[0].center) { outcome.verified += 1 } else { outcome.mismatched += 1 }
    }
    return outcome
  }
}
