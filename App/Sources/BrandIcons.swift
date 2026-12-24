import AppKit

/// The logo as an image.
@MainActor
enum BrandIcons {
  /// The status item's icon: a template, so it follows light, dark and tinted menu bars, unless the
  /// user asked for their colour there.
  static func menuBar(accessibilityDescription: String) -> NSImage? {
    let colour = LogoColour.showsInMenuBar ? LogoColour.current : nil
    // Drawn again whenever the menu bar turns light or dark.
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      let logo = OrbitLogo.small, box = logo.bounds
      logo.draw(colour.map { isDark ? $0.onDark : $0.onLight } ?? .init(top: 0, bottom: 0, ring: 0),
                width: 16, point: CGPoint(x: box.midX, y: box.midY), at: CGPoint(x: rect.midX, y: rect.midY), in: context)
      return true
    }
    image.isTemplate = colour == nil
    image.accessibilityDescription = accessibilityDescription
    return image
  }

  /// The planet alone, as a template that fits a box of this size.
  static func mark(_ size: NSSize) -> NSImage {
    let image = NSImage(size: size, flipped: true) { rect in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      let logo = OrbitLogo.full, box = logo.bounds
      logo.draw(.init(top: 0, bottom: 0, ring: 0), width: min(rect.width, rect.height * box.width / box.height),
                point: CGPoint(x: box.midX, y: box.midY), at: CGPoint(x: rect.midX, y: rect.midY), in: context)
      return true
    }
    image.isTemplate = true
    return image
  }
}
