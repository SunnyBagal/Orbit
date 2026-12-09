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

  /// Depth-first walk over Orbit's windows, bounded so a large table can't stall the run.
  private static func walk(_ pid: pid_t, visit: (AXUIElement, String) -> Bool) {
    walk(windows(pid), visit: visit)
  }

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

  /// Selected rows in the text list (`AXSelectedRows`), or nil if the table isn't found.
  static func selectedTextRows(_ pid: pid_t) -> Int? {
    var count: Int?
    walk(pid) { element, role in
      guard role == kAXTableRole as String else { return true }
      let rows: [AXUIElement]? = axAttribute(element, kAXSelectedRowsAttribute)
      count = rows?.count ?? 0
      return false
    }
    return count
  }

  /// The text list's selected display row (`AXIndex` of the selected row), or nil.
  static func selectedTextRow(_ pid: pid_t) -> Int? {
    var index: Int?
    walk(pid) { element, role in
      guard role == kAXTableRole as String else { return true }
      let rows: [AXUIElement]? = axAttribute(element, kAXSelectedRowsAttribute)
      index = rows?.first.flatMap { axAttribute($0, kAXIndexAttribute) }
      return false
    }
    return index
  }

  /// The text list's display row under global point `point` (hit test, then `AXIndex` of the
  /// enclosing row), or nil.
  static func textRow(at point: CGPoint, _ pid: pid_t) -> Int? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
          var element = hit else { return nil }
    for _ in 0..<8 {
      if role(element) == kAXRowRole as String { return axAttribute(element, kAXIndexAttribute) }
      guard let parent: AXUIElement = axAttribute(element, kAXParentAttribute) else { return nil }
      element = parent
    }
    return nil
  }

  /// Characters in the search field (`AXNumberOfCharacters`), never its text. The field is
  /// the text field in the 30 pt search pill window.
  static func queryLength(_ pid: pid_t) -> Int? {
    let pills = windows(pid).filter { frame($0).map { abs($0.height - OrbitWindows.pillHeight) <= 4 } ?? false }
    var count: Int?
    walk(pills) { element, role in
      guard role == kAXTextFieldRole as String else { return true }
      count = axAttribute(element, kAXNumberOfCharactersAttribute)
      return false
    }
    return count
  }

  /// Whether any of Orbit's windows, other than the panels and short auxiliary windows,
  /// holds a button (an alert or explanation). Roles only.
  static func hasButtonOutsidePanels(_ pid: pid_t) -> Bool {
    let allWindows = windows(pid)
    let frames = allWindows.compactMap(frame)
    let panelFrames = frames.filter(PanelFrames.isPanelFrame).sorted { $0.minX < $1.minX }
    let matchedPanels: [CGRect] = if panelFrames.count == 2,
                                     abs(panelFrames[0].minY - panelFrames[1].minY) <= PanelFrames.tolerance,
                                     abs(panelFrames[0].height - panelFrames[1].height) <= PanelFrames.tolerance,
                                     panelFrames[1].minX >= panelFrames[0].maxX - PanelFrames.tolerance {
      panelFrames
    } else {
      []
    }
    let others = allWindows.filter { window in
      guard let frame = frame(window) else { return false }
      let isPanel = matchedPanels.contains {
        abs($0.minX - frame.minX) <= 1 && abs($0.minY - frame.minY) <= 1
          && abs($0.width - frame.width) <= 1 && abs($0.height - frame.height) <= 1
      } || PanelFrames.isPanelFrame(frame)
      return !isPanel && frame.height > 40  // not a panel, pill, or notch hover window
    }
    var found = false
    walk(others) { _, role in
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

  /// Visible static texts wider than a badge, outside any table (the empty-state label).
  private static func hasWideLabel(_ root: AXUIElement) -> Bool {
    var found = false
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (element, depth) = stack.popLast(), visited < 4_000, !found {
      visited += 1
      guard let role = role(element), role != kAXTableRole as String else { continue }
      if role == kAXStaticTextRole as String, let frame = frame(element), frame.width > 40, frame.height > 0 { found = true }
      if depth < 16, let children: [AXUIElement] = axAttribute(element, kAXChildrenAttribute) {
        stack.append(contentsOf: children.map { ($0, depth + 1) })
      }
    }
    return found
  }

  /// Frames of the image views in the panel drawn at `panel`.
  static func imageFrames(_ pid: pid_t, panel: CGRect) -> [CGRect]? {
    guard let window = window(pid, at: panel) else { return nil }
    var frames: [CGRect] = []
    walk([window]) { element, role in
      if role == kAXImageRole as String, let frame = frame(element), frame.width > 0 { frames.append(frame) }
      return true
    }
    return frames
  }

  /// What the two lists show: the text table's row count, image tiles (thumbnail views) and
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
      textLabel = hasWideLabel(text)
    }
    let images = imageFrames(pid, panel: panels.images)
    let imagesLabel = window(pid, at: panels.images).map(hasWideLabel) ?? false
    return ListStates(textRows: rows, textEmptyLabel: textLabel, imageTiles: images.map { TileImages.tileCount(imageFrames: $0) },
                      imagesEmptyLabel: imagesLabel)
  }

  /// Visible quick-slot badges and where they are.
  static func badges(_ pid: pid_t) -> [Badge] {
    var badges: [Badge] = []
    walk(pid) { element, role in
      guard role == kAXStaticTextRole as String, let frame = frame(element),
            frame.width > 0, frame.width <= 40, frame.height > 0, frame.height <= 24 else { return true }
      let value: String? = axAttribute(element, kAXValueAttribute)
      if let slot = BadgeLabel.slot(value) { badges.append(Badge(slot: slot, center: frame.center)) }
      return true
    }
    return badges
  }
}
