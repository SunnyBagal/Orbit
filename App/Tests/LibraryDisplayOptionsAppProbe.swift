import AppKit
import ClipCore

/// Increase Contrast and Reduce Transparency reach the custom Library palette, in every design:
/// Reduce Transparency makes the surfaces opaque (the backdrop no longer shows through), and
/// Increase Contrast lifts secondary text to at least 7:1 (WCAG AAA) and hairlines to at least
/// 1.5:1 on the surfaces, never lowering any ratio. No windows.
@main
@MainActor
enum LibraryDisplayOptionsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func srgb(_ color: NSColor) -> SRGBColor {
    let c = color.usingColorSpace(.sRGB) ?? color
    return SRGBColor(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
  }

  static func ratio(_ fg: NSColor, on ground: NSColor, canvas: NSColor) -> Double {
    let base = srgb(canvas).withAlpha(1)
    let g = SRGBColor.composite(srgb(ground), over: base)
    return SRGBColor.contrastRatio(foreground: srgb(fg), over: g)
  }

  static func main() {
    do {
      for design in LibraryDesign.allCases {
        let plain = LibraryTheme.make(design).adjusted(increaseContrast: false, reduceTransparency: false).colors
        let both = LibraryTheme.make(design).adjusted(increaseContrast: true, reduceTransparency: true).colors
        let name = design.displayName
        for (label, color) in [("surface", both.surface), ("footer", both.surfaceFooter), ("settings card", both.settingsCard)] {
          try require(color.alphaComponent == 1, "\(name): Reduce Transparency left the \(label) translucent")
        }
        for (label, fg, base) in [("subtle", both.subtleText, plain.subtleText), ("muted", both.mutedText, plain.mutedText),
                                  ("sidebar", both.sidebarText, plain.sidebarText)] {
          let lifted = ratio(fg, on: both.surface, canvas: both.canvas)
          try require(lifted >= ratio(base, on: plain.surface, canvas: plain.canvas),
                      "\(name): Increase Contrast lowered \(label) text contrast")
          try require(lifted >= 7, "\(name): \(label) text is \(String(format: "%.2f", lifted)):1 with Increase Contrast, needs 7")
        }
        let hairline = ratio(both.border, on: both.surface, canvas: both.canvas)
        try require(hairline >= 1.5, "\(name): border is \(String(format: "%.2f", hairline)):1 with Increase Contrast")
        print("  PASS \(name)")
      }
      print("Library display options: Increase Contrast and Reduce Transparency reach all designs.")
    } catch {
      print("Library display options probe failed: \(error)")
      exit(1)
    }
  }
}
