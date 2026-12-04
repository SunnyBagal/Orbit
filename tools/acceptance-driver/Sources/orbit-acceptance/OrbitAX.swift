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

  /// Whether any of Orbit's windows, other than the panels and the pill, holds a button
  /// (an alert or explanation). Roles only.
  static func hasButtonOutsidePanels(_ pid: pid_t) -> Bool {
    let others = windows(pid).filter { window in
      guard let frame = frame(window) else { return false }
      let panel = abs(frame.width - 440) <= 4 && abs(frame.height - 360) <= 4
      return !panel && frame.height > 40  // not a panel, the pill or a hover window
    }
    var found = false
    walk(others) { _, role in
      found = role == kAXButtonRole as String
      return !found
    }
    return found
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
