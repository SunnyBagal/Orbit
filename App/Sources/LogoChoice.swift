import AppKit

/// The user's colour for the logo, and where it shows.
@MainActor
extension LogoColour {
  static let didChange = Notification.Name("OrbitLogoColourDidChange")
  static let key = "OrbitLogoColour"
  static let menuBarKey = "OrbitLogoColourInMenuBar"

  /// Dusk without a choice, and for a value this version doesn't know.
  static func saved(in defaults: UserDefaults) -> LogoColour {
    defaults.string(forKey: key).flatMap(LogoColour.init(rawValue:)) ?? .dusk
  }

  static var current: LogoColour {
    get { saved(in: .standard) }
    set {
      guard newValue != current else { return }
      UserDefaults.standard.set(newValue.rawValue, forKey: key)
      applyToApp()
      NotificationCenter.default.post(name: didChange, object: nil)
    }
  }

  /// Off, the menu bar icon is a template like its neighbours.
  static var showsInMenuBar: Bool {
    get { UserDefaults.standard.bool(forKey: menuBarKey) }
    set {
      guard newValue != showsInMenuBar else { return }
      UserDefaults.standard.set(newValue, forKey: menuBarKey)
      NotificationCenter.default.post(name: didChange, object: nil)
    }
  }

  /// The icon in the Dock, the app switcher, About and alerts. It changes the running app only: writing
  /// to the bundle would break its signature. Dusk is the bundle's own icon, so it needs no picture.
  static func applyToApp() {
    NSApp.applicationIconImage = current == .dusk ? nil : current.appIcon()
  }

  /// 128 pt at 2x is the largest the Dock shows; the two small ones have their own drawing.
  func appIcon() -> NSImage {
    let image = NSImage(size: NSSize(width: 128, height: 128))
    for (points, scale) in [(16, 1), (32, 1), (128, 2)] {
      guard let picture = OrbitLogo.icon(self, points: points, scale: scale) else { continue }
      let rep = NSBitmapImageRep(cgImage: picture)
      rep.size = NSSize(width: points, height: points)
      image.addRepresentation(rep)
    }
    return image
  }
}

/// The logo on its icon, in the user's colour. Decorative: the name stands beside it.
final class LogoBadge: NSView {
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    setAccessibilityElement(false)
    NotificationCenter.default.addObserver(self, selector: #selector(colourChanged), name: LogoColour.didChange, object: nil)
  }
  required init?(coder: NSCoder) { nil }
  @objc private func colourChanged() { needsDisplay = true }
  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    OrbitLogo.drawIcon(.current, body: bounds, in: context)
  }
}
