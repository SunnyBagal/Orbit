// Renders the app icon sizes from the glyph master, off-screen (no window).
//   swiftc -O docs/brand/make-app-icon.swift -o /tmp/make-app-icon
//   /tmp/make-app-icon docs/brand/orbit-app-glyph.svg squircle App/Resources/Assets.xcassets/AppIcon.appiconset
// `squircle` (shipped): light glyph on a dark continuous-corner body on the macOS grid (824 of 1024,
// with the standard drop shadow), so the system doesn't put it in a grey container on macOS 26+.
// `bare`: the black glyph alone at 824 px wide, for comparison; it disappears on a dark Dock.
import AppKit
let args = CommandLine.arguments
let svg = URL(fileURLWithPath: args[1]); let variant = args[2]; let out = URL(fileURLWithPath: args[3])
guard let glyph = NSImage(contentsOf: svg), glyph.size.width > 0 else { fatalError("svg did not load") }

func superellipse(in r: NSRect, n: CGFloat = 5) -> NSBezierPath {
  let p = NSBezierPath(); let a = r.width / 2, b = r.height / 2, cx = r.midX, cy = r.midY
  let steps = 720
  for i in 0...steps {
    let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
    let c = cos(t), s = sin(t)
    let x = cx + a * copysign(pow(abs(c), 2 / n), c)
    let y = cy + b * copysign(pow(abs(s), 2 / n), s)
    i == 0 ? p.move(to: NSPoint(x: x, y: y)) : p.line(to: NSPoint(x: x, y: y))
  }
  p.close(); return p
}

/// Tints the black template glyph with `color`.
func tinted(_ color: NSColor, size: NSSize) -> NSImage {
  NSImage(size: size, flipped: false) { rect in
    glyph.draw(in: rect); color.set(); rect.fill(using: .sourceAtop); return true
  }
}

func render(px: Int) -> Data {
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                             bytesPerRow: 0, bitsPerPixel: 0)!
  rep.size = NSSize(width: 1024, height: 1024) // draw in 1024-pt design units
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  NSGraphicsContext.current?.imageInterpolation = .high
  let canvas = NSRect(x: 0, y: 0, width: 1024, height: 1024)
  NSColor.clear.set(); canvas.fill()
  let aspect = glyph.size.height / glyph.size.width
  if variant == "bare" {
    let w: CGFloat = 824, h = w * aspect
    tinted(.black, size: NSSize(width: w, height: h))
      .draw(in: NSRect(x: (1024 - w) / 2, y: (1024 - h) / 2, width: w, height: h))
  } else {
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = superellipse(in: body)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow(); shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.shadowBlurRadius = 24; shadow.shadowColor = NSColor.black.withAlphaComponent(0.30); shadow.set()
    NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1).set(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState(); shape.addClip()
    NSGradient(starting: NSColor(srgbRed: 0.20, green: 0.22, blue: 0.29, alpha: 1),
               ending: NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1))!.draw(in: body, angle: -90)
    // Hairline inner rim so the edge reads on a dark Dock.
    NSColor.white.withAlphaComponent(0.10).set(); shape.lineWidth = 4; shape.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let w: CGFloat = 664, h = w * aspect
    tinted(NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1), size: NSSize(width: w, height: h))
      .draw(in: NSRect(x: (1024 - w) / 2, y: (1024 - h) / 2, width: w, height: h))
  }
  NSGraphicsContext.restoreGraphicsState()
  return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (base, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
  for s in scales {
    let name = s == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
    try render(px: base * s).write(to: out.appendingPathComponent(name))
  }
}
print("ok", glyph.size)
