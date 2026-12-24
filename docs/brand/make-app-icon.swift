// Writes the app icon, Orbit's logo in Dusk, in every size. The drawing is the app's own.
//   swiftc -swift-version 6 -parse-as-library docs/brand/make-app-icon.swift \
//     App/Sources/OrbitLogo.swift App/Sources/SVGOutline.swift -o <folder>/make-app-icon
//   <folder>/make-app-icon App/Resources/Assets.xcassets/AppIcon.appiconset
import AppKit

@main enum MakeAppIcon {
  static func main() throws {
    let out = URL(fileURLWithPath: CommandLine.arguments[1])
    for points in [16, 32, 128, 256, 512] {
      for scale in [1, 2] {
        guard let icon = OrbitLogo.icon(.dusk, points: points, scale: scale),
              let png = NSBitmapImageRep(cgImage: icon).representation(using: .png, properties: [:])
        else { fatalError("no picture") }
        try png.write(to: out.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
      }
    }
  }
}
