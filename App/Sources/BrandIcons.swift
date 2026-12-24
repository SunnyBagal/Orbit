import AppKit

/// The logo as an image.
@MainActor
enum BrandIcons {
  /// Every state of the status item fills this box, so the menu bar doesn't move when one replaces another.
  static let menuBarSide: CGFloat = 18

  /// The status item's icon: a template, so it follows light, dark and tinted menu bars, unless the
  /// user asked for their colour there.
  static func menuBar(accessibilityDescription: String) -> NSImage? {
    let colour = LogoColour.showsInMenuBar ? LogoColour.current : nil
    // Drawn again whenever the menu bar turns light or dark.
    let image = NSImage(size: NSSize(width: menuBarSide, height: menuBarSide), flipped: true) { rect in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      let logo = OrbitLogo.small, box = logo.bounds
      // On a screen without Retina the drawing's own gap, about 1 pt, falls between pixels and turns grey.
      let transform = context.userSpaceToDeviceSpaceTransform, isCoarse = hypot(transform.c, transform.d) < 1.5
      // 16 x 12 pt, the size of Wi-Fi and Control Centre beside it.
      logo.draw(colour.map { isDark ? $0.onDark : $0.onLight } ?? .init(top: 0, bottom: 0, ring: 0),
                width: 16, point: CGPoint(x: box.midX, y: box.midY), at: CGPoint(x: rect.midX, y: rect.midY),
                gap: isCoarse ? 1.5 : 0, in: context)
      return true
    }
    image.isTemplate = colour == nil
    image.accessibilityDescription = accessibilityDescription
    return image
  }

  /// A symbol that takes the planet's place in the menu bar.
  static func menuBar(symbol: String, accessibilityDescription: String) -> NSImage? {
    guard let source = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return nil }
    let image = NSImage(size: NSSize(width: menuBarSide, height: menuBarSide), flipped: false) { rect in
      let size = source.size
      source.draw(in: NSRect(x: ((rect.width - size.width) / 2).rounded(), y: ((rect.height - size.height) / 2).rounded(),
                             width: size.width, height: size.height))
      return true
    }
    image.isTemplate = true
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
