import AcceptanceChecks
import CoreGraphics

/// Orbit's Classic panels, as `App/Sources/Panels.swift` and `ImageGridController.swift` lay them
/// out. The driver uses an element's own Accessibility frame where it can read one; these numbers
/// are the fallback, and say which part of a panel is list, search field or heading. They only
/// aim: `ClickTarget` decides whether anything is clicked.
///
/// `TextRows` and `ImageTiles` in `Geometry.swift` describe the older 32 pt rows and square tiles.
/// Only their row and tile numbering (headings and pins first) is still right.
public enum ClassicPanel {
  /// `OrbitPanel.contentLevel`: the panels, the preview and the rail sit one level above the
  /// status-bar level, where the shape behind them, the hints and the paused mark are.
  public static func layer(statusLayer: Int) -> Int { statusLayer + 1 }

  /// `TextPanelLayout`: 14 pt, the 35 pt search field, 12 pt, then the list down to 25 pt above
  /// the bottom edge. 25 pt outside, 10 pt at the seam.
  public static let outerInset: CGFloat = 25
  public static let seamInset: CGFloat = 10
  public static let topInset: CGFloat = 14
  public static let searchHeight: CGFloat = 35
  public static let listTop: CGFloat = 61
  public static let listBottom: CGFloat = 25

  /// The search field, along the top of the text panel.
  public static func searchField(in text: CGRect) -> CGRect {
    CGRect(x: text.minX + seamInset, y: text.minY + topInset, width: text.width - seamInset - outerInset,
           height: searchHeight)
  }

  /// The part of the text panel that shows rows.
  public static func textList(in text: CGRect) -> CGRect {
    CGRect(x: text.minX + seamInset, y: text.minY + listTop, width: text.width - seamInset - outerInset,
           height: max(0, text.height - listTop - listBottom))
  }

  /// The part of the image panel that shows tiles, its margins included.
  public static func imageList(in images: CGRect) -> CGRect {
    CGRect(x: images.minX, y: images.minY + listTop, width: images.width,
           height: max(0, images.height - listTop - listBottom))
  }
}

/// The text list: 43 pt rows with no gap.
public enum ClassicRows {
  public static let height: CGFloat = 43

  /// Frame of display row `row` while the list is scrolled to the top.
  public static func frame(row: Int, panel: CGRect) -> CGRect {
    let list = ClassicPanel.textList(in: panel)
    return CGRect(x: list.minX, y: list.minY + CGFloat(row) * height, width: list.width, height: height)
  }
}

/// The image grid: three columns of 1.17:1 tiles, 7 pt gaps, 22 pt section headings.
public enum ClassicTiles {
  static let gap: CGFloat = 7
  static let headingHeight: CGFloat = 22
  static let aspect: CGFloat = 1.17

  /// Global frame of display index `index` (headings included, as in `ImageTiles`) while the grid
  /// is scrolled to the top.
  public static func frame(index: Int, panel: CGRect, pinCount: Int) -> CGRect {
    let columns = ImageTiles.columns
    let list = ClassicPanel.imageList(in: panel)
    let room = list.width - ClassicPanel.outerInset - ClassicPanel.seamInset
    let width = max(1, (room - 2 * gap) / CGFloat(columns))
    let height = (width / aspect).rounded()
    let left = list.minX + ClassicPanel.outerInset
    var start = 0
    var top = list.minY
    for heading in ImageTiles.headings(pinCount: pinCount) {
      if index < heading { break }
      top += CGFloat((heading - start + columns - 1) / columns) * (height + gap)
      if index == heading { return CGRect(x: left, y: top, width: max(1, room), height: headingHeight) }
      start = heading + 1
      top += headingHeight + gap
    }
    let offset = index - start
    return CGRect(x: left + CGFloat(offset % columns) * (width + gap),
                  y: top + CGFloat(offset / columns) * (height + gap), width: width, height: height)
  }

  /// Tile frames in display order: down the rows, then left to right.
  public static func readingOrder(_ frames: [CGRect]) -> [CGRect] {
    frames.sorted { abs($0.minY - $1.minY) > 2 ? $0.minY < $1.minY : $0.minX < $1.minX }
  }
}

/// The last check before a click: is the row or tile under the point the driver's own item?
public enum ClickTarget {
  /// What Accessibility reports under a point.
  public struct Seen: Equatable, Sendable {
    /// The text list's display row, or the tile's place among the tiles (headings not counted).
    public var index: Int?
    public var frame: CGRect
    /// Quick-slot badges drawn inside it.
    public var badges: [Int]

    public init(index: Int?, frame: CGRect, badges: [Int]) {
      self.index = index
      self.frame = frame
      self.badges = badges
    }
  }

  /// The farthest a click moves between mouse-down and mouse-up (A005: 0–3 px), and 1 pt more.
  public static let movement: CGFloat = 4

  /// Why the driver must not click at `point`, or nil when what is drawn there looks like the item:
  /// its place in the list, its ⌘1–⌘9 badge and room to move. That isn't proof. A newer clip takes
  /// over both the place and ⌘1, so `ClipGuard` asks the store right before the click.
  public static func refusal(at point: CGPoint, index: Int, slot: Int?, list: CGRect, seen: Seen?) -> String? {
    guard let slot else { return "did not click: the item has no quick slot to confirm it by" }
    guard let seen else { return "did not click: no row or tile could be read under the pointer" }
    guard list.contains(point) else { return "did not click: the point is outside the list" }
    guard seen.index == index else { return "did not click: another row or tile is under the pointer" }
    guard seen.frame.insetBy(dx: movement, dy: movement).contains(point) else {
      return "did not click: the point is too close to the edge of the row or tile"
    }
    guard seen.badges == [slot] else { return "did not click: the row or tile does not carry the item's badge" }
    return nil
  }

  /// Returns once `look` finds no reason against the click; throws its last reason after `looks` looks.
  public static func confirm(looks: Int = 50, settle: () -> Void, look: () -> String?) throws {
    var refusal = look()
    for _ in 1..<max(looks, 1) where refusal != nil {
      settle()
      refusal = look()
    }
    if let refusal { throw HarnessError(refusal) }
  }
}

extension OrbitWindows {
  /// What the search field is right now. `SearchBar.setKeyboard` makes it editable in keyboard
  /// mode only, so Accessibility reports a text field there and a static text in hover mode.
  public enum SearchField: Sendable, Equatable { case textField, staticText }

  /// The panels and their mode. Without a readable search field the mode is unknown, never guessed.
  public static func panels(_ frames: PanelFrames?, searchField: SearchField?) -> PanelsObservation {
    guard let frames else { return PanelsObservation(state: .closed) }
    let state: PanelState = switch searchField {
    case .textField: .keyboard
    case .staticText: .hover
    case nil: .openUnknownMode
    }
    return PanelsObservation(state: state, images: frames.images, text: frames.text)
  }

  /// A Workspace section in place of the history panels (`WorkspaceNotch.surface`): one window on
  /// the panels' level, 450 pt wide (Watch) or more. One history panel is 440 pt, the preview at most 388, the rail 41 high.
  public static func sectionOpen(in windows: [WindowInfo], statusLayer: Int) -> Bool {
    windows.contains {
      $0.layer == ClassicPanel.layer(statusLayer: statusLayer) && $0.bounds.width >= 445 && $0.bounds.height >= 76
    }
  }

  /// The preview card's window (`PreviewPopover`, `previewPlacement`): on the panels' level, level
  /// with their top edge, 240–380 pt wide plus the 8 pt gap, and no taller than a panel.
  public static func previewOpen(in windows: [WindowInfo], panels: PanelFrames?, statusLayer: Int) -> Bool {
    guard let panels else { return false }
    return windows.contains { window in
      let frame = window.bounds
      return window.layer == ClassicPanel.layer(statusLayer: statusLayer) && !PanelFrames.isPanelFrame(frame)
        && frame.width >= 236 && frame.width <= 392 && frame.height >= 236
        && frame.height <= panels.text.height + PanelFrames.tolerance
        && abs(frame.minY - panels.text.minY) <= PanelFrames.tolerance
    }
  }

  /// Hints that appeared since `before` (`AccessibilityPasteHint.panelSize`: 58 pt high, at least
  /// 288 pt wide). The rail, the watch chips and the shape behind the panels also come and go, so
  /// "some new window" is not a hint.
  public static func hints(in windows: [WindowInfo], since before: Set<Int>, statusLayer: Int) -> [WindowInfo] {
    windows.filter {
      !before.contains($0.number) && $0.layer == statusLayer && abs($0.bounds.height - 58) <= 2 && $0.bounds.width >= 286
    }
  }
}

extension Luminance {
  /// A row's text and the worst case of the panel behind it, for light text on a dark panel or the
  /// reverse. The row's middle value is its background, since text covers a small part of it; the
  /// text is the far end on the side that contrasts more. One stray pixel can't stand for the text.
  public static func ink(row: [Double]) -> (value: Double, isLight: Bool)? {
    guard let middle = percentile(row, 0.5), let low = percentile(row, 0.01), let high = percentile(row, 0.99) else {
      return nil
    }
    let light = PanelLuminance.contrast(high, middle) >= PanelLuminance.contrast(low, middle)
    return light ? (high, true) : (low, false)
  }

  /// The part of a panel's background closest to the text: the light end under light text.
  public static func worstBackground(_ strip: [Double], lightText: Bool) -> Double? {
    percentile(strip, lightText ? 1 - backgroundPercentile : backgroundPercentile)
  }

  /// The title inside a text row: right of the kind icon, left of the app name and badge.
  public static func title(in row: CGRect) -> CGRect {
    CGRect(x: row.minX + 48, y: row.midY - 9, width: max(0, row.width - 48 - 150), height: 18)
  }
}

/// A027: what a tile shows, from its rendered colour. Tiles draw into layers, so Accessibility has
/// no image views to tell a placeholder from a thumbnail.
public enum TileColour {
  public typealias RGB = [Double]  // 0–255: red, green, blue

  /// `PanelBackgroundPalette.imagePlaceholder` (#242426).
  static let placeholder: RGB = [36, 36, 38]
  static let tolerance = 24.0

  /// The driver's large image is noise of 0–31 above `base`, so its thumbnail averages 15.5 more.
  public static func expected(base: [UInt8]) -> RGB { base.map { Double($0) + 15.5 } }

  /// A base colour nobody could take for the placeholder: its brightest channel is at least 128.
  /// `base` channels are 32–223, so adding the image's noise never overflows.
  public static func distinct(_ base: [UInt8]) -> [UInt8] {
    guard let top = base.max(), top < 128, let index = base.firstIndex(of: top) else { return base }
    var out = base
    out[index] = max(128, top + 96)
    return out
  }

  /// Between the placeholder's 18 pt icon and the tile's border.
  public static func sample(in tile: CGRect) -> CGRect {
    CGRect(x: tile.minX + tile.width * 0.12, y: tile.minY + tile.height * 0.35,
           width: tile.width * 0.22, height: tile.height * 0.3)
  }

  /// Average colour in `rect` (pixel coordinates, top-left origin) of an RGBA8 buffer.
  public static func mean(rgba: [UInt8], width: Int, height: Int, in rect: CGRect) -> RGB? {
    let area = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    guard !area.isNull, area.width >= 1, area.height >= 1 else { return nil }
    var sums = [0, 0, 0]
    for y in Int(area.minY)..<Int(area.maxY) {
      for x in Int(area.minX)..<Int(area.maxX) {
        for channel in 0..<3 { sums[channel] += Int(rgba[(y * width + x) * 4 + channel]) }
      }
    }
    return sums.map { Double($0) / Double(area.width * area.height) }
  }

  /// nil when the tile shows neither the placeholder nor this image.
  public static func state(mean: RGB?, expected: RGB) -> TileImage? {
    guard let mean, mean.count == 3, expected.count == 3 else { return nil }
    func near(_ other: RGB) -> Bool { zip(mean, other).allSatisfy { abs($0 - $1) <= tolerance } }
    if near(expected) { return .thumbnail }
    return near(placeholder) ? .placeholder : nil
  }
}
