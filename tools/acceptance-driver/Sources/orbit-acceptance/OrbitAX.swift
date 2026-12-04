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
    var stack: [(AXUIElement, Int)] = windows(pid).map { ($0, 0) }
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
