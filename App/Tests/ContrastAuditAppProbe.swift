import AppKit
import ClipCore
import ClipCoreTestSupport

/// Rendered text contrast, off-screen. Each design's dark variant, and the light ones of the glass designs, render the
/// Library feed, the Library's embedded Settings page and the Settings window's sections; glass is
/// composited over the worst flat desktop (white for dark, black for light; no blur material).
/// Every visible, enabled label must reach 4.5:1 (3:1 when large), both by its declared colour
/// over the backdrop sampled behind it and by the farthest pixel it actually drew. Synthetic data.
@main
@MainActor
enum ContrastAuditAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      let checked = try await verify()
      print("Contrast audit: \(checked) labels over \(variantCount) variants and \(sceneCount) scenes all reached their ratio.")
    } catch {
      print("Contrast audit failed: \(error)")
      exit(1)
    }
  }

  private static var variantCount = 0
  /// Scenes really rendered and read. One that can't be opened or drawn is a failure, never skipped.
  private static var sceneCount = 0

  static func lum(_ r: Double, _ g: Double, _ b: Double) -> Double {
    func f(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)
  }
  static func ratio(_ a: Double, _ b: Double) -> Double { (max(a, b) + 0.05) / (min(a, b) + 0.05) }

  static func render(_ view: NSView, desktop: (CGFloat, CGFloat, CGFloat)?) -> NSBitmapImageRep? {
    func blurs(_ v: NSView) -> [NSView] { (v is NSVisualEffectView ? [v] : []) + v.subviews.flatMap(blurs) }
    let hidden = desktop != nil ? blurs(view) : []
    hidden.forEach { $0.isHidden = true }
    defer { hidden.forEach { $0.isHidden = false } }
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let d = desktop, let cg = rep.cgImage,
          let ctx = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return rep }
    ctx.setFillColor(CGColor(srgbRed: d.0, green: d.1, blue: d.2, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    return ctx.makeImage().map { NSBitmapImageRep(cgImage: $0) } ?? rep
  }

  /// Labels checked, and the ones under their ratio (both measures).
  static func audit(_ root: NSView, rep: NSBitmapImageRep, scene: String, contentOnly: NSView?) -> (Int, [String]) {
    let scale = CGFloat(rep.pixelsWide) / max(1, root.bounds.width)
    var checked = 0
    var misses: [String] = []
    func disabledAncestor(_ v: NSView) -> Bool {
      var a: NSView? = v
      while let x = a { if let c = x as? NSControl, !c.isEnabled { return true }; a = x.superview }
      return false
    }
    func visit(_ v: NSView) {
      if v.isHiddenOrHasHiddenAncestor { return }
      if let f = v as? NSTextField, !f.stringValue.isEmpty, f.alphaValue > 0.05, !disabledAncestor(f),
         contentOnly == nil || f.isDescendant(of: contentOnly!) {
        // The ink's width, not the field's: a wide field over a narrower plate must not sample the bare tint.
        let ink = f.attributedStringValue.size()
        var rect = root.convert(f.bounds, from: f)
        if f.alignment == .left || f.alignment == .natural { rect.size.width = min(rect.width, ceil(ink.width) + 2) }
        var visible = rect.intersection(root.bounds)
        var anc: NSView? = f.superview
        while let a = anc, a !== root { visible = visible.intersection(root.convert(a.bounds, from: a)); anc = a.superview }
        if visible.width > 4, visible.height > 4, visible.width * visible.height >= 0.9 * rect.width * rect.height {
          let x0 = Int(visible.minX * scale), x1 = Int(visible.maxX * scale)
          let yTop = root.isFlipped ? visible.minY : (root.bounds.height - visible.maxY)
          let y0 = Int(yTop * scale), y1 = Int((yTop + visible.height) * scale)
          var hist: [UInt32: (Int, Double, Double, Double)] = [:]
          var px: [(Double, Double, Double)] = []
          let step = max(1, (x1 - x0) * (y1 - y0) / 4000)
          var n = 0
          for y in y0..<min(y1, rep.pixelsHigh) { for x in x0..<min(x1, rep.pixelsWide) {
            n += 1; if n % step != 0 { continue }
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let t = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
            px.append(t)
            let k = UInt32(t.0 * 31) << 10 | UInt32(t.1 * 31) << 5 | UInt32(t.2 * 31)
            let e = hist[k] ?? (0, 0, 0, 0)
            hist[k] = (e.0 + 1, e.1 + t.0, e.2 + t.1, e.3 + t.2)
          } }
          if let top = hist.max(by: { $0.value.0 < $1.value.0 })?.value, top.0 > 0 {
            let bg = (top.1 / Double(top.0), top.2 / Double(top.0), top.3 / Double(top.0))
            let bl = lum(bg.0, bg.1, bg.2)
            var declared = 99.0
            root.effectiveAppearance.performAsCurrentDrawingAppearance {
              if let tc = f.textColor?.usingColorSpace(.sRGB) {
                let a = Double(tc.alphaComponent)
                declared = ratio(lum(Double(tc.redComponent) * a + bg.0 * (1 - a), Double(tc.greenComponent) * a + bg.1 * (1 - a),
                                     Double(tc.blueComponent) * a + bg.2 * (1 - a)), bl)
              }
            }
            var far = bl
            for p in px { let l = lum(p.0, p.1, p.2); if abs(l - bl) > abs(far - bl) { far = l } }
            let drawn = ratio(far, bl)
            let size = f.font?.pointSize ?? 12
            let bold = f.font.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } ?? false
            let need = (size >= 18 || (size >= 14 && bold)) ? 3.0 : 4.5
            checked += 1
            if declared < need && drawn < need {
              misses.append(String(format: "%@: \"%@\" %.1fpt declared %.2f drawn %.2f need %.1f", scene, String(f.stringValue.prefix(16)), size, declared, drawn, need))
            }
          }
        }
      }
      v.subviews.forEach(visit)
    }
    visit(root)
    return (checked, misses)
  }

  static func settle(_ w: NSWindow?) async {
    for _ in 0..<8 { w?.displayIfNeeded(); try? await Task.sleep(for: .milliseconds(70)) }
  }

  static func verify() async throws -> Int {
    let folder = try makeTemporaryStoreDirectory("contrast-audit-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let apps = ["com.apple.finder", "com.apple.Safari", "com.apple.TextEdit", "com.apple.Terminal"]
    for i in 1...16 {
      _ = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("Synthetic note \(i) " + String(repeating: "lorem ipsum ", count: 2 + i % 4)))]),
        context: CaptureContext(frontmostAppBundleID: apps[i % apps.count], now: Date(timeIntervalSince1970: Double(i) * 60)))
    }
    try await store.drainBackgroundWork()
    let suite = "orbit-contrast-audit-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)

    var total = 0
    var misses: [String] = []
    let variants: [(LibraryDesign, Bool)] = [(.classic, false), (.classic, true), (.graphite, false), (.paper, false), (.slate, false), (.harbor, false), (.frosted, false), (.frosted, true), (.macOS, false), (.macOS, true)]
    variantCount = variants.count
    for (design, light) in variants {
      NSApp.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
      try await Task.sleep(for: .milliseconds(120))
      LibraryTheme.select(design, defaults: defaults, persist: false)
      LibraryTheme.followSystemAppearance(defaults)
      let name = "\(design.displayName)-\(light ? "light" : "dark")"
      let desktop: (CGFloat, CGFloat, CGFloat)? = LibraryTheme.current.isGlass ? (light ? (0, 0, 0) : (1, 1, 1)) : nil

      for (scene, section) in [("feed", LibrarySection.library), ("embedded-settings", .settings)] {
        let library = LibraryWindow()
        library.show(store: store, settings: settings, section: section, onCopy: { _, _, _ in }, onStoreMutated: {})
        guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel else { misses.append("\(name) \(scene): the Library did not open"); continue }
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.setContentSize(NSSize(width: 1340, height: 820))
        for _ in 0..<40 { if model.items.count >= 12 { break }; try await Task.sleep(for: .milliseconds(50)) }
        await settle(window)
        if let rep = render(content, desktop: desktop) {
          let (n, m) = audit(content, rep: rep, scene: "\(name) \(scene)", contentOnly: nil)
          total += n; misses += m; sceneCount += 1
          if n == 0 { misses.append("\(name) \(scene): no label was read") }
        } else { misses.append("\(name) \(scene): not rendered") }
        library.close()
      }
      for tab in [OrbitSettingsViewController.Tab.general, .appearance, .exports, .filters] {
        OrbitSettingsViewController.lastSelectedTab = tab
        let settingsWindow = SettingsWindow()
        settingsWindow.show(settings: settings)
        guard let window = NSApp.windows.first(where: { $0.toolbar != nil && $0.isVisible || $0.title == tab.title }),
              let frame = window.contentView?.superview else { misses.append("\(name) settings-\(tab.title): no window"); settingsWindow.window?.close(); continue }
        window.alphaValue = 0
        await settle(window)
        if let rep = render(frame, desktop: desktop) {
          let (n, m) = audit(frame, rep: rep, scene: "\(name) settings-\(tab.title)", contentOnly: window.contentView)
          total += n; misses += m; sceneCount += 1
          if n == 0 { misses.append("\(name) settings-\(tab.title): no label was read") }
        } else { misses.append("\(name) settings-\(tab.title): not rendered") }
        window.close()
      }
    }
    if sceneCount != variants.count * 6 { misses.append("only \(sceneCount) of \(variants.count * 6) scenes were checked") }
    guard misses.isEmpty else {
      throw Failure(description: "\(misses.count) label(s) under their ratio:\n" + misses.prefix(30).joined(separator: "\n"))
    }
    return total
  }
}
