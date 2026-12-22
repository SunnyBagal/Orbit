import AcceptanceChecks
import DriverCore
import AppKit
import ApplicationServices

/// Accessibility queries of Orbit's panels. Reads roles, frames and selection counts.
/// The only text it reads is a quick-slot badge ("⌘1"–"⌘9"): a static text no bigger than
/// a badge, whose value is dropped unless it is exactly a badge label. Row titles and tile
/// labels (clipboard content) are never read.
@MainActor
enum OrbitAX {
  struct Badge: Equatable {
    let slot: Int
    let center: CGPoint
  }

  private static func windows(_ pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    return axAttribute(app, kAXWindowsAttribute) ?? []
  }

  private static func role(_ element: AXUIElement) -> String? { axAttribute(element, kAXRoleAttribute) }

  private static func frame(_ element: AXUIElement) -> CGRect? {
    guard let positionValue: AXValue = axAttribute(element, kAXPositionAttribute),
          let sizeValue: AXValue = axAttribute(element, kAXSizeAttribute) else { return nil }
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size) else {
      return nil
    }
    return CGRect(origin: position, size: size)
  }

  /// Depth-first walk, bounded so a large table can't stall the run.
  private static func walk(_ roots: [AXUIElement], visit: (AXUIElement, String) -> Bool) {
    var stack: [(AXUIElement, Int)] = roots.map { ($0, 0) }
    var visited = 0
    while let (element, depth) = stack.popLast(), visited < 4_000 {
      visited += 1
      guard let role = role(element) else { continue }
      if !visit(element, role) { return }
      guard depth < 16, let children: [AXUIElement] = axAttribute(element, kAXChildrenAttribute) else { continue }
      stack.append(contentsOf: children.map { ($0, depth + 1) })
    }
  }

  /// The text panel's table. Scoped to that panel: the Library window has tables of its own.
  private static func table(_ pid: pid_t, panel: CGRect) -> AXUIElement? {
    guard let window = window(pid, at: panel) else { return nil }
    var table: AXUIElement?
    walk([window]) { element, role in
      if role == kAXTableRole as String { table = element }
      return table == nil
    }
    return table
  }

  /// Selected rows in the text list (`AXSelectedRows`), or nil if the table isn't found.
  static func selectedTextRows(_ pid: pid_t, panel: CGRect) -> Int? {
    table(pid, panel: panel).map { ((axAttribute($0, kAXSelectedRowsAttribute) as [AXUIElement]?) ?? []).count }
  }

  /// The text list's selected display row (`AXIndex` of the selected row), or nil.
  static func selectedTextRow(_ pid: pid_t, panel: CGRect) -> Int? {
    guard let table = table(pid, panel: panel) else { return nil }
    let rows: [AXUIElement]? = axAttribute(table, kAXSelectedRowsAttribute)
    return rows?.first.flatMap { axAttribute($0, kAXIndexAttribute) }
  }

  /// How many rows the text list has, headings included, without reading any.
  static func textRowCount(_ pid: pid_t, panel: CGRect) -> Int? {
    var count: CFIndex = 0
    guard let table = table(pid, panel: panel),
          AXUIElementGetAttributeValueCount(table, kAXRowsAttribute as CFString, &count) == .success else { return nil }
    return count
  }

  /// Frame of display row `row` of the text list, or nil.
  static func textRowFrame(_ pid: pid_t, panel: CGRect, row: Int) -> CGRect? {
    guard row >= 0, let table = table(pid, panel: panel) else { return nil }
    var values: CFArray?
    guard AXUIElementCopyAttributeValues(table, kAXRowsAttribute as CFString, row, 1, &values) == .success,
          let element = (values as? [AXUIElement])?.first else { return nil }
    return frame(element)
  }

  /// Frames of the image tiles, in display order. Each tile is one button (`ImagePressTarget`),
  /// and nothing else in the image panel is.
  static func tileFrames(_ pid: pid_t, panel: CGRect) -> [CGRect] { (tiles(pid, panel: panel) ?? []).map(\.frame) }

  /// The image tiles in display order, and whether each is selected (nil when it doesn't say).
  /// nil when the image window can't be read.
  static func tiles(_ pid: pid_t, panel: CGRect) -> [(frame: CGRect, selected: Bool?)]? {
    guard let window = window(pid, at: panel) else { return nil }
    var tiles: [(frame: CGRect, selected: Bool?)] = []
    walk([window]) { element, role in
      if role == kAXButtonRole as String, let frame = frame(element), frame.width >= 40, frame.height >= 40 {
        tiles.append((frame, axAttribute(element, kAXSelectedAttribute)))
      }
      return true
    }
    return ClassicTiles.readingOrder(tiles.map(\.frame)).compactMap { frame in tiles.first { $0.frame == frame } }
  }

  /// The element of `role` under global point `point` (hit test, then its ancestors).
  private static func element(at point: CGPoint, _ pid: pid_t, role wanted: String) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
          var element = hit else { return nil }
    for _ in 0..<8 {
      if role(element) == wanted { return element }
      guard let parent: AXUIElement = axAttribute(element, kAXParentAttribute) else { return nil }
      element = parent
    }
    return nil
  }

  /// The text row under `point`: its display row, frame and badges.
  static func seenRow(at point: CGPoint, _ pid: pid_t, panels: PanelFrames) -> ClickTarget.Seen? {
    guard let row = element(at: point, pid, role: kAXRowRole as String), let frame = frame(row) else { return nil }
    return ClickTarget.Seen(index: axAttribute(row, kAXIndexAttribute), frame: frame,
                            badges: slots(inside: frame, pid, panels: panels))
  }

  /// The image tile under `point`: its place among the tiles, frame and badges.
  static func seenTile(at point: CGPoint, _ pid: pid_t, panels: PanelFrames) -> ClickTarget.Seen? {
    guard let tile = element(at: point, pid, role: kAXButtonRole as String), let frame = frame(tile) else { return nil }
    let index = tileFrames(pid, panel: panels.images).firstIndex {
      abs($0.minX - frame.minX) <= 1 && abs($0.minY - frame.minY) <= 1
    }
    return ClickTarget.Seen(index: index, frame: frame, badges: slots(inside: frame, pid, panels: panels))
  }

  private static func slots(inside frame: CGRect, _ pid: pid_t, panels: PanelFrames) -> [Int] {
    badges(pid, panels: panels).filter { frame.contains($0.center) }.map(\.slot).sorted()
  }

  /// The search field at the top of the text panel: whether it takes typing (its role) and how
  /// many characters it holds (`AXNumberOfCharacters`), never its text.
  static func searchField(_ pid: pid_t, panel: CGRect) -> (kind: OrbitWindows.SearchField, characters: Int?)? {
    guard let window = window(pid, at: panel) else { return nil }
    let strip = ClassicPanel.searchField(in: panel)
    var found: (OrbitWindows.SearchField, Int?)?
    walkOutsideTables(window) { element, role in
      let kind: OrbitWindows.SearchField? = switch role {
      case kAXTextFieldRole: .textField
      case kAXStaticTextRole: .staticText
      default: nil
      }
      // The "Paused" tag in the same strip is a short static text.
      guard let kind, let frame = frame(element), frame.width >= 120, strip.contains(frame.center) else { return true }
      found = (kind, axAttribute(element, kAXNumberOfCharactersAttribute))
      return false
    }
    return found.map { (kind: $0.0, characters: $0.1) }
  }

  /// Whether the Orbit window drawn at `bounds` holds a button. Roles only.
  static func hasButton(_ pid: pid_t, inWindowAt bounds: CGRect) -> Bool {
    guard let window = window(pid, at: bounds) else { return false }
    var found = false
    walk([window]) { _, role in
      found = role == kAXButtonRole as String
      return !found
    }
    return found
  }

  // MARK: Slice 3 (roles, counts and frames only)

  /// An Orbit dialog (an alert) is open.
  static func dialogShown(_ pid: pid_t) -> Bool {
    windows(pid).contains { window in
      let subrole: String? = axAttribute(window, kAXSubroleAttribute)
      return subrole == kAXDialogSubrole as String || subrole == kAXSystemDialogSubrole as String
    }
  }

  /// The AX window drawn at `frame` (a panel), matched within 2 pt.
  private static func window(_ pid: pid_t, at frame: CGRect) -> AXUIElement? {
    windows(pid).first { window in
      guard let own = self.frame(window) else { return false }
      return abs(own.minX - frame.minX) <= 2 && abs(own.minY - frame.minY) <= 2
        && abs(own.width - frame.width) <= 2 && abs(own.height - frame.height) <= 2
    }
  }

  /// Depth-first walk that doesn't enter a table, so a long history can't stall it.
  private static func walkOutsideTables(_ root: AXUIElement, visit: (AXUIElement, String) -> Bool) {
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (element, depth) = stack.popLast(), visited < 4_000 {
      visited += 1
      guard let role = role(element), role != kAXTableRole as String else { continue }
      if !visit(element, role) { return }
      if depth < 16, let children: [AXUIElement] = axAttribute(element, kAXChildrenAttribute) {
        stack.append(contentsOf: children.map { ($0, depth + 1) })
      }
    }
  }

  /// The empty-state label: a static text wider than a badge in `list`, outside any table. The
  /// "Images" title and the search field are above the lists, so they don't count.
  private static func hasWideLabel(_ root: AXUIElement, in list: CGRect) -> Bool {
    var found = false
    walkOutsideTables(root) { element, role in
      if role == kAXStaticTextRole as String, let frame = frame(element), frame.width > 40, frame.height > 0,
         list.contains(frame.center) { found = true }
      return !found
    }
    return found
  }

  /// What the two lists show: the text table's row count, image tiles and
  /// whether each panel shows an empty-state label. Counts and roles only.
  static func listStates(_ pid: pid_t, panels: PanelFrames) -> ListStates {
    var rows: Int?
    var textLabel = false
    if let text = window(pid, at: panels.text) {
      walk([text]) { element, role in
        guard role == kAXTableRole as String else { return true }
        rows = (axAttribute(element, kAXRowsAttribute) as [AXUIElement]?)?.count
        return false
      }
      textLabel = hasWideLabel(text, in: ClassicPanel.textList(in: panels.text))
    }
    let images = window(pid, at: panels.images)
    let imagesLabel = images.map { hasWideLabel($0, in: ClassicPanel.imageList(in: panels.images)) } ?? false
    return ListStates(textRows: rows, textEmptyLabel: textLabel,
                      imageTiles: images.map { _ in tileFrames(pid, panel: panels.images).count },
                      imagesEmptyLabel: imagesLabel)
  }

  /// Visible quick-slot badges in the two panels and where they are.
  static func badges(_ pid: pid_t, panels: PanelFrames) -> [Badge] {
    var badges: [Badge] = []
    // Only the rows on screen: walking a long history would run out before reaching the first ones.
    let rows: [AXUIElement] = table(pid, panel: panels.text).flatMap { axAttribute($0, kAXVisibleRowsAttribute) } ?? []
    walk(rows + [window(pid, at: panels.images)].compactMap { $0 }) { element, role in
      guard role == kAXStaticTextRole as String, let frame = frame(element),
            frame.width > 0, frame.width <= 40, frame.height > 0, frame.height <= 24 else { return true }
      let value: String? = axAttribute(element, kAXValueAttribute)
      if let slot = BadgeLabel.slot(value) { badges.append(Badge(slot: slot, center: frame.center)) }
      return true
    }
    return badges
  }
}
