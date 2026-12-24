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

  /// The icon in the Dock and the app switcher while Orbit runs. About gets its own from `AboutPanel`;
  /// macOS draws alerts with the bundle's icon. That one stays Dusk: writing to the bundle would break
  /// its signature. So Dusk needs no picture here.
  static func applyToApp() {
    NSApp.applicationIconImage = current == .dusk ? nil : current.appIcon()
  }

  /// 128 pt at 2x, the largest the Dock shows.
  func appIcon() -> NSImage? {
    OrbitLogo.icon(self, points: 128, scale: 2).map { NSImage(cgImage: $0, size: NSSize(width: 128, height: 128)) }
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
