import AppKit

/// How hovering a feed row changes the preview (Settings → Appearance → Hover Preview).
enum HoverPreviewMode: String, CaseIterable, Sendable {
  /// Hover never changes the preview; only clicks and keys do.
  case off
  /// The preview follows the pointer only after it rests on a row, and not while it is on its
  /// way to the preview pane.
  case gentle
  /// Every row the pointer touches is previewed at once (the first redesign's behaviour).
  case instant

  static let defaultsKey = "OrbitLibraryHoverPreview"

  var title: String {
    switch self {
    case .off: "Off"
    case .gentle: "Gentle"
    case .instant: "Instant"
    }
  }

  @MainActor static var current: HoverPreviewMode {
    get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(HoverPreviewMode.init(rawValue:)) ?? .gentle }
    set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
  }

  /// How long the pointer must stay on one row before Gentle previews it.
  static let restDelay: Duration = .milliseconds(270)
}

/// Pointer-aim geometry for hover previews, like the "safe triangle" macOS uses for submenus.
///
/// While the pointer travels from where it last settled toward the preview pane, it stays inside
/// the triangle between that anchor and the pane's near edge. Rows it crosses on the way are
/// ignored, so reaching for the preview's buttons never swaps the clip being previewed.
enum HoverAim {
  /// - Parameters:
  ///   - anchor: where the pointer last settled (window coordinates).
  ///   - point: where it is now (same coordinates).
  ///   - target: the preview pane (same coordinates); it lies to the right of the feed.
  static func isAiming(from anchor: CGPoint, to point: CGPoint, target: CGRect) -> Bool {
    let dx = point.x - anchor.x
    let dy = point.y - anchor.y
    // Heading right, and mostly sideways: a steep move is choosing another row.
    guard dx >= 2, abs(dy) <= dx * 1.5, point.x < target.minX else { return false }
    let top = CGPoint(x: target.minX, y: target.maxY)
    let bottom = CGPoint(x: target.minX, y: target.minY)
    return triangle(anchor, top, bottom, contains: point)
  }

  private static func triangle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, contains p: CGPoint) -> Bool {
    func cross(_ o: CGPoint, _ u: CGPoint, _ v: CGPoint) -> CGFloat {
      (u.x - o.x) * (v.y - o.y) - (u.y - o.y) * (v.x - o.x)
    }
    let d1 = cross(a, b, p)
    let d2 = cross(b, c, p)
    let d3 = cross(c, a, p)
    let hasNegative = d1 < 0 || d2 < 0 || d3 < 0
    let hasPositive = d1 > 0 || d2 > 0 || d3 > 0
    return !(hasNegative && hasPositive)
  }
}

/// Keyboard focus rings show only while someone is navigating with the keyboard.
///
/// Custom controls (pill buttons, sidebar rows, design tiles, the zoom view) used to keep their
/// ring after a mouse click elsewhere: a click on a tab's label never moved focus, so the
/// previously focused tab kept a ring beside the newly selected one. Now Tab or an arrow key turns
/// rings on, any mouse click turns them off, and a control asks `ringBounds(for:)` for its mask,
/// which is empty while rings are off. AppKit only ever draws the ring of the first responder.
@MainActor
enum KeyboardFocusCue {
  private(set) static var isKeyboardNavigating = false

  /// Called by `OrbitCueWindow.sendEvent` for every event the window receives.
  static func note(_ event: NSEvent) {
    switch event.type {
    case .keyDown:
      // Tab, Shift-Tab and arrow keys move focus; typing in a field does not turn rings on.
      if [48, 123, 124, 125, 126].contains(event.keyCode) { setNavigating(true) }
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      setNavigating(false)
    default:
      break
    }
  }

  static func setNavigating(_ on: Bool) {
    guard on != isKeyboardNavigating else { return }
    isKeyboardNavigating = on
    for window in NSApp.windows {
      guard let view = window.firstResponder as? NSView else { continue }
      view.noteFocusRingMaskChanged()
      view.needsDisplay = true
    }
  }

  /// The focus-ring mask bounds a custom control should report.
  static func ringBounds(for view: NSView) -> NSRect {
    isKeyboardNavigating ? view.bounds : .zero
  }
}

/// The Library and Settings windows: an ordinary window that tells `KeyboardFocusCue` whether
/// focus is being moved by keyboard or by mouse.
final class OrbitCueWindow: NSWindow {
  /// True while a mouse press is being delivered, when AppKit moves focus to the pressed view.
  fileprivate private(set) var isDeliveringMouseDown = false

  override func sendEvent(_ event: NSEvent) {
    KeyboardFocusCue.note(event)
    isDeliveringMouseDown = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
    defer { isDeliveringMouseDown = false }
    super.sendEvent(event)
  }
}

extension NSView {
  /// For a control that takes keyboard focus but must not take it from a click, so the list keeps
  /// its arrow keys and Return: such a view accepts first responder only while this is false.
  var isBeingClicked: Bool { (window as? OrbitCueWindow)?.isDeliveringMouseDown ?? false }
}
