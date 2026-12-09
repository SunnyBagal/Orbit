import AppKit

/// Orbit's own artwork from the asset catalog (masters in `docs/brand/`).
@MainActor
enum BrandIcons {
  /// Menu bar height of the ringed-planet glyph; its width follows the artwork (~2.2:1).
  static let menuBarHeight: CGFloat = 12

  /// The status item glyph: a template image, so it follows light, dark and tinted menu bars.
  static func menuBar(accessibilityDescription: String) -> NSImage? {
    guard let source = NSImage(named: "MenuBarIcon"), let image = source.copy() as? NSImage,
          source.size.height > 0 else { return nil }
    image.isTemplate = true
    image.size = NSSize(width: (menuBarHeight * source.size.width / source.size.height).rounded(),
                        height: menuBarHeight)
    image.accessibilityDescription = accessibilityDescription
    return image
  }
}
