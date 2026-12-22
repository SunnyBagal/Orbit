import AppKit

/// Every product logo, drawn offscreen in light and dark at the sizes the app uses, and the exact
/// lookup behind them. The probe host has no asset catalog, so this reads the catalog's own files.
/// It leaves a picture of them all, `company-logos.png`, in its temporary folder.
@main
@MainActor
enum CompanyLogoAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }
  static var kept: [NSImage] = []

  static func main() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try lookup()
      try missing()
      let assets = try load()
      try pictures(assets)
      print("Company logos: \(CompanyLogo.allCases.count) products, \(assets.count) files, light and dark at 14, 23, 39 and 48 points.")
    } catch {
      print("CompanyLogoAppProbe failed: \(error)")
      exit(1)
    }
  }

  static func lookup() throws {
    for logo in CompanyLogo.allCases { try require(CompanyLogo.named(logo.rawValue) == logo, "\(logo) isn't found by its name") }
    try require(CompanyLogo.named("GitHub Copilot") == .copilot, "GitHub Copilot isn't found")
    try require(CompanyLogo.named("Claude Code") == .claudeCode, "Claude Code shows another logo")
    for name in ["", " ", "Other", "Agent", "Codex project", "Claude notes", "My Cursor", "Ampere", "Rexx", "Gemini.app",
                 "Brave Browser", "T3", "T3 Stack", "Cursor\n", "Сursor", "claude"] {
      try require(CompanyLogo.named(name) == nil, "\"\(name)\" shows a logo")
    }
    let apps: [String: CompanyLogo] = [
      "com.ardia.browser": .ardia, "com.brave.Browser": .brave, "com.anthropic.claudefordesktop": .claude,
      "com.todesktop.230313mzl4w4u92": .cursor, "dev.herdr.app": .herdr,
    ]
    for (bundle, logo) in apps {
      try require(CompanyLogo.app(bundle) == logo, "\(bundle) isn't found")
      for other in [bundle + ".helper", "x" + bundle, String(bundle.dropLast()), logo.rawValue] {
        try require(CompanyLogo.app(other) == nil, "\(other) shows a logo")
      }
    }
    for bundle in ["", "com.openai.codex", "com.example.Claude", "com.steipete.codexbar"] {
      try require(CompanyLogo.app(bundle) == nil, "\(bundle) shows a logo")
    }
  }

  /// Before any file is loaded, every logo is missing: it must say so and draw nothing, not even Herdr's tile.
  static func missing() throws {
    for logo in CompanyLogo.allCases {
      for light in [false, true] {
        var drawn = true
        let rep = bitmap(28, 28) { drawn = logo.draw(in: $0, light: light) }
        try require(!drawn, "\(logo) claims to draw without its file")
        try require(count(rep) { $0[3] > 0 } == 0, "\(logo) drew something without its file")
      }
    }
  }

  static func load() throws -> Set<String> {
    // The host's manifest names the checkout it was built from.
    let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
    guard let match = manifest.firstMatch(of: /name:"ClipCore",path:"([^"]+)\/Packages\/ClipCore"/) else {
      throw Failure(description: "No checkout in the host's manifest")
    }
    let catalog = URL(fileURLWithPath: String(match.1) + "/App/Resources/Assets.xcassets/CompanyLogos")
    let sets = try FileManager.default.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil).filter { $0.pathExtension == "imageset" }
    struct Contents: Decodable { struct Image: Decodable { let filename: String }; let images: [Image] }
    for set in sets {
      let contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: set.appendingPathComponent("Contents.json")))
      let files = try FileManager.default.contentsOfDirectory(atPath: set.path).filter { $0 != "Contents.json" }
      let name = set.deletingPathExtension().lastPathComponent
      try require(contents.images.map(\.filename) == files, "\(name): its files and Contents.json differ")
      let file = set.appendingPathComponent(files[0])
      guard let image = NSImage(contentsOf: file) else { throw Failure(description: "\(name): unreadable") }
      try require(image.setName(name), "\(name): name taken")
      kept.append(image)
    }
    let names = Set(sets.map { $0.deletingPathExtension().lastPathComponent })
    let used = Set(CompanyLogo.allCases.flatMap { [$0.asset(light: false), $0.asset(light: true)] })
    try require(names == used, "Unused or missing files: \(names.symmetricDifference(used).sorted())")
    return names
  }

  static func pictures(_ assets: Set<String>) throws {
    let sizes: [CGFloat] = [14, 23, 39, 48]
    // The notch, the dark Library and the light Library.
    let surfaces: [(white: CGFloat, light: Bool)] = [(0, false), (0.12, false), (0.95, true)]
    for logo in CompanyLogo.allCases {
      for surface in surfaces {
        guard let image = NSImage(named: logo.asset(light: surface.light)) else { throw Failure(description: "\(logo) has no file") }
        for size in sizes {
          let side = Int(size) * 2, label = "\(logo) at \(Int(size)) on \(surface.white)"
          var drawn = false
          // Wider than tall, so a stretched logo would show.
          let wide = bitmap(side + 40, side) { drawn = logo.draw(in: $0, light: surface.light) }
          try require(drawn, "\(label): not drawn")
          let scale = min(CGFloat(side + 40) / image.size.width, CGFloat(side) / image.size.height)
          let w = image.size.width * scale, h = image.size.height * scale
          let tile = logo == .herdr && !surface.light
          let plain = bitmap(side + 40, side) { rect in
            let fit = NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
            if tile { NSColor.white.setFill(); NSBezierPath(roundedRect: fit, xRadius: w * 0.2, yRadius: h * 0.2).fill() }
            image.draw(in: fit, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                       hints: [.interpolation: NSImageInterpolation.high.rawValue])
          }
          try require(difference(wide, plain) <= 2, "\(label): recoloured, stretched or cropped")
          let shown = bitmap(side, side) { rect in
            NSColor(srgbRed: surface.white, green: surface.white, blue: surface.white, alpha: 1).setFill()
            rect.fill()
            logo.draw(in: rect, light: surface.light)
          }
          let ground = Int(surface.white * 255)
          let visible = count(shown) { p in (0..<3).contains { abs(Int(p[$0]) - ground) > 60 } }
          try require(visible * 100 >= side * side * 8, "\(label): only \(visible) of \(side * side) pixels stand out")
        }
      }
    }
    try sheet(sizes, surfaces)
  }

  static func sheet(_ sizes: [CGFloat], _ surfaces: [(white: CGFloat, light: Bool)]) throws {
    let row = 56, band = 164, width = band * surfaces.count, logos = CompanyLogo.allCases
    let rep = bitmap(width * 2, row * logos.count * 2) { _ in
      NSGraphicsContext.current?.cgContext.scaleBy(x: 2, y: 2)
      for (column, surface) in surfaces.enumerated() {
        NSColor(srgbRed: surface.white, green: surface.white, blue: surface.white, alpha: 1).setFill()
        NSRect(x: column * band, y: 0, width: band, height: row * logos.count).fill()
        for (index, logo) in logos.enumerated() {
          var x = CGFloat(column * band) + 8
          for size in sizes {
            let mid = CGFloat((logos.count - 1 - index) * row) + CGFloat(row) / 2
            logo.draw(in: NSRect(x: x, y: mid - size / 2, width: size, height: size), light: surface.light)
            x += size + 8
          }
        }
      }
    }
    try rep.representation(using: .png, properties: [:])?
      .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("company-logos.png"))
  }

  static func bitmap(_ w: Int, _ h: Int, _ draw: (NSRect) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!.retagging(with: .sRGB)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(NSRect(x: 0, y: 0, width: w, height: h))
    NSGraphicsContext.restoreGraphicsState()
    return rep
  }

  static func count(_ rep: NSBitmapImageRep, _ matches: (UnsafeMutablePointer<UInt8>) -> Bool) -> Int {
    let data = rep.bitmapData!
    return (0..<(rep.pixelsWide * rep.pixelsHigh)).reduce(0) { $0 + (matches(data + $1 * 4) ? 1 : 0) }
  }

  static func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Int {
    let x = a.bitmapData!, y = b.bitmapData!
    return (0..<(a.pixelsWide * a.pixelsHigh * 4)).reduce(0) { max($0, abs(Int(x[$1]) - Int(y[$1]))) }
  }
}
