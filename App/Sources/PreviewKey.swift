import AppKit

/// A key that scrolls a preview's text, or moves and zooms its picture. Which modifiers it needs is up
/// to the view that has the keyboard.
enum PreviewKey {
  case up, down, left, right, pageUp, pageDown, top, bottom, zoomIn, zoomOut, fit

  init?(_ event: NSEvent) {
    switch event.keyCode {
    case 126: self = .up
    case 125: self = .down
    case 123: self = .left
    case 124: self = .right
    case 116: self = .pageUp
    case 121: self = .pageDown
    case 115: self = .top
    case 119: self = .bottom
    case 29, 82: self = .fit // 0 by its place: French needs Shift for it
    default:
      switch event.commandKey {
      case "+", "=": self = .zoomIn
      case "-": self = .zoomOut
      default: return nil
      }
    }
  }

  var zooms: Bool { self == .zoomIn || self == .zoomOut || self == .fit }

  @MainActor
  func scroll(_ view: NSScrollView) {
    let clip = view.contentView, page = max(40, clip.bounds.height - 40)
    var to = clip.bounds
    switch self {
    case .up: to.origin.y -= 40
    case .down: to.origin.y += 40
    case .pageUp: to.origin.y -= page
    case .pageDown: to.origin.y += page
    case .top: to.origin.y = 0
    case .bottom: to.origin.y = view.documentView?.frame.height ?? 0
    case .left, .right, .zoomIn, .zoomOut, .fit: return
    }
    clip.scroll(to: clip.constrainBoundsRect(to).origin)
    view.reflectScrolledClipView(clip)
  }
}
