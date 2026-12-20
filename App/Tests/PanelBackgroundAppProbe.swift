import AppKit
import ClipCore
import Darwin
import QuartzCore

@main
@MainActor
enum PanelBackgroundAppProbe {
  struct Failure: Error { let message: String }
  struct Reading: Codable {
    let style: String
    let before: UInt64
    let opened: UInt64
    let closed: UInt64
    let peak: UInt64
  }
  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    do {
      if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render" {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-offscreen-\(UUID())")
        let store = try ClipStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await Task.detached { try PanelBackgroundPreview.seed(store) }.value
        try await store.drainBackgroundWork()
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        for style in PanelBackgroundStyle.allCases {
          try await PanelBackgroundPreview.render(store: store, style: style,
            to: output.appendingPathComponent("panels-\(style.rawValue)-render.png"))
        }
        try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Render ordered a window")
        print("Four synthetic off-screen renders written; no windows ordered.")
      } else if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--style" {
        let reading = try await measure(CommandLine.arguments[2])
        print(String(data: try JSONEncoder().encode(reading), encoding: .utf8)!)
      } else {
        try await verify()
        print("Panel backgrounds: one flat color per style, live preference and menu switching, child preservation, and foregrounds passed.")
      }
    } catch { print("Panel background probe failed: \(error)"); exit(1) }
  }
  static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw Failure(message: message) }
  }
  static func verify() async throws {
    let geometry = NotchGeometry(screenFrame: NSRect(x: -1200, y: 0, width: 1200, height: 900),
                                 menuBarHeight: 32, notchWidth: 200)
    let left = OrbitPanel.make(frame: geometry.leftPanelRect, background: .defaultStyle, edge: .left)
    let right = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, edge: .right)
    defer { left.orderOut(nil); right.orderOut(nil) }
    let retained = NSTextField(labelWithString: "Synthetic child")
    right.contentView?.addSubview(retained)
    for style in PanelBackgroundStyle.allCases {
      left.applyBackground(style)
      right.applyBackground(style)
      let color = NSColor(style.color).cgColor
      try require(left.contentView!.layer!.backgroundColor == color && right.contentView!.layer!.backgroundColor == color,
                  "\(style.rawValue): the two panels differ, or aren't the flat color")
      try require(retained.superview === right.contentView, "Style change replaced panel controls")
    }
    // Each panel is fully covered by its own flat colour, the two meet at the seam, and a style change
    // or a reapplied style leaves no gradient, grain, glow or animation and reuses the same layers.
    try require(left.frame.maxX == right.frame.minX && left.frame.union(right.frame) == geometry.panelsRect,
                "The panels don't meet at the seam or cover the pair")
    for panel in [left, right] {
      try require(panel.contentView!.frame.size == panel.frame.size, "A panel's root does not cover it")
    }
    func tree(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(tree) }
    func layers() -> [[CALayer]] { [left, right].map { tree($0.contentView!.layer!) } }
    func still(_ when: String, _ style: PanelBackgroundStyle) throws {
      for panel in [left, right] {
        let all = tree(panel.contentView!.layer!)
        try require(all.allSatisfy { ($0.animationKeys() ?? []).isEmpty }, "\(style.rawValue): a background animates \(when)")
        try require(!all.contains { $0 is CAGradientLayer && !$0.isHidden }, "\(style.rawValue): a gradient or glow is shown \(when)")
        try require(panel.contentView!.frame == NSRect(origin: .zero, size: panel.frame.size), "\(style.rawValue): a root does not cover its panel \(when)")
      }
      for panel in [left, right] { for scale in [1, 2] {
        // A whole 64 pt tile, every device pixel, at this moment: no texture of that period anywhere.
        let device = pixels(panel.contentView!, scale: scale), first = device(100 * scale, 300 * scale)
        for y in (300 * scale)..<(364 * scale) { for x in (100 * scale)..<(164 * scale) {
          try require(device(x, y) == first, "\(style.rawValue) \(scale)x: texture at pixel (\(x), \(y)) \(when)")
        } }
      } }
      let l = left.convertToScreen(left.contentView!.frame), r = right.convertToScreen(right.contentView!.frame)
      try require(l.maxX == r.minX && l.union(r) == geometry.panelsRect, "\(style.rawValue): the roots don't meet or cover the pair \(when)")
    }
    for style in PanelBackgroundStyle.allCases {
      left.applyBackground(style); right.applyBackground(style)
      try still("after the switch", style)
      let before = layers()
      left.applyBackground(style); right.applyBackground(style)
      try still("after reapplying", style)
      let now = layers()
      try require(zip(before, now).allSatisfy { $0.count == $1.count && zip($0, $1).allSatisfy { $0 === $1 } } && retained.superview === right.contentView,
                  "\(style.rawValue): reapplying replaced the panel's layers or controls")
      for panel in [left, right] {
        for scale in [1, 2] {
          let sample = render(panel.contentView!, scale: scale), want = style.color
          // A grid across the body: one flat colour, no grain, gradient or glow. Corners and edges are the shape's.
          for y in stride(from: 40, through: 680, by: 40) { for x in stride(from: 20, through: 420, by: 40) {
            try require(sample(x, y).near(want), "\(style.rawValue) \(scale)x: \(sample(x, y)) at (\(x), \(y)), not the flat colour")
          } }
          // A whole 64 pt tile, every device pixel, so no texture of that period can hide between samples.
          let device = pixels(panel.contentView!, scale: scale), first = device(100 * scale, 300 * scale)
          for y in (300 * scale)..<(364 * scale) { for x in (100 * scale)..<(164 * scale) {
            try require(device(x, y) == first, "\(style.rawValue) \(scale)x: texture at pixel (\(x), \(y))")
          } }
          let seam = panel === left ? 438 : 2
          try require(sample(seam, 360).near(want), "\(style.rawValue) \(scale)x: the seam is not the flat colour")
        }
      }
    }
    try require(!left.isVisible && !right.isVisible, "Verification must stay off screen")
    let suite = "orbit-panel-background-probe-\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = PanelBackgroundController(defaults: defaults)
    var changes: [PanelBackgroundStyle] = []
    controller.onChange = { changes.append($0) }
    defaults.set(PanelBackgroundStyle.orbit.rawValue, forKey: PanelBackgroundStyle.defaultsKey)
    try await Task.sleep(for: .milliseconds(100))
    try require(controller.style == .orbit && changes == [.orbit], "Live preference observation failed")
    let menuItem = controller.menu.items.first { $0.representedObject as? String == "aurora" }!
    _ = menuItem.target?.perform(menuItem.action!, with: menuItem)
    try require(controller.style == .aurora && defaults.string(forKey: PanelBackgroundStyle.defaultsKey) == "aurora",
                "Menu did not persist and switch style")
    try require(controller.menu.items.filter { $0.state == .on }.count == 1 && menuItem.state == .on, "Menu checkmarks incorrect")
    let writer = Process()
    writer.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
    writer.arguments = ["write", suite, PanelBackgroundStyle.defaultsKey, "-string", "slate"]
    try writer.run()
    writer.waitUntilExit()
    try require(writer.terminationReason == .exit && writer.terminationStatus == 0, "External defaults writer failed")
    try await Task.sleep(for: .milliseconds(600))
    try require(controller.style == .slate, "External defaults write did not switch the live preference")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-row-probe-\(UUID())")
    let store = try ClipStore(directory: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await Task.detached { try PanelBackgroundPreview.seed(store) }.value
    let list = TextListController(store: store)
    list.reload()
    let cell = list.tableView(list.table, viewFor: nil, row: 0) as! HistoryCell
    try require(cell.textField?.shadow?.shadowBlurRadius == 2 && cell.textField?.wantsLayer == true,
                "Row title lost its subtle shadow")
    let tile = ImageGridItem()
    _ = tile.view
    try require(tile.view.layer?.backgroundColor == NSColor(PanelBackgroundPalette.imagePlaceholder).cgColor,
                "Missing image lost its readable backing")
    tile.showThumbnail(NSImage(size: NSSize(width: 8, height: 8)))
    try require(tile.view.layer?.backgroundColor == NSColor(PanelBackgroundPalette.imageTile).cgColor,
                "Thumbnail retained the heavy backing")
    tile.prepareForReuse()
    try require(tile.view.layer?.backgroundColor == NSColor(PanelBackgroundPalette.imagePlaceholder).cgColor,
                "Tile reuse failed to restore the placeholder backing")
    let row = list.tableView(list.table, rowViewForRow: 0)!
    row.frame = NSRect(x: 0, y: 0, width: 440, height: 32)
    row.layoutSubtreeIfNeeded()
    let selection = row.layer!.sublayers!.first { $0.name == "row-selection" }!
    // Rows sit directly on the background; selection is a plain neutral
    // fill on the row radius, outlined only under Increase Contrast.
    row.isSelected = true
    let outlined = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    try require(!selection.isHidden && (selection.borderWidth > 0) == outlined
                && selection.backgroundColor == NSColor(PanelBackgroundPalette.selectedFill).cgColor
                && selection.cornerRadius == PanelGraphite.radii.row,
                "Selected row lost its neutral rounded fill")
    try require((selection.sublayers ?? []).isEmpty, "Selected row still has a left edge mark")
    let black = PanelBackgroundStyle.slate.sample(x: 0.3, y: 0.7, grain: 1)
    try require(black.r == 0 && black.g == 0 && black.b == 0, "The default panel background is not pure black")
    try require(selection.frame == row.bounds, "The selection fill does not span the row")
    row.isSelected = false
    try require(selection.isHidden, "Unselected row must hide the selection fill")
    try verifyRenderedRows(list: list)
    try require(row.interiorBackgroundStyle == .normal, "Native selection changed foreground styling")
    try require(row.identifier?.rawValue == "panel-selection-row", "Row has no reuse identifier")
    try verifyRenderedContrast(list: list)
    let bar = SearchBar(frame: NSRect(x: 0, y: 0, width: 400, height: 32))
    let fields = bar.subviews.compactMap { $0 as? NSTextField }
    try require(fields.contains { $0.textColor == NSColor(PanelBackgroundPalette.primary) }, "Search foreground not migrated")
  }

  /// Draws `view`'s layers at `scale`; the result reads a device pixel (y up) as RGBA bytes.
  static func pixels(_ view: NSView, scale: Int) -> (Int, Int) -> [UInt8] {
    let width = Int(view.bounds.width) * scale, height = Int(view.bounds.height) * scale
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    view.layer!.render(in: context)
    let data = Data(bytes: context.data!, count: width * height * 4)
    return { x, y in let o = ((height - 1 - y) * width + x) * 4; return [data[o], data[o + 1], data[o + 2], data[o + 3]] }
  }

  /// Draws `view`'s layers; the result reads a point in view coordinates (y up) as sRGB.
  static func render(_ view: NSView, scale: Int) -> (Int, Int) -> SRGBColor {
    let width = Int(view.bounds.width) * scale, height = Int(view.bounds.height) * scale
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    view.layer!.render(in: context)
    let data = Data(bytes: context.data!, count: width * height * 4)
    return { x, y in
      let offset = ((height - 1 - (y * scale + scale / 2)) * width + x * scale + scale / 2) * 4
      return SRGBColor(r: Double(data[offset]) / 255, g: Double(data[offset + 1]) / 255, b: Double(data[offset + 2]) / 255)
    }
  }

  /// Rows over every style: no darkening outside the selection, top to bottom; the selection is the
  /// neutral fill on the colour itself, clipped at its rounded corners and reaching both ends; and a
  /// row deselected and reused draws exactly what it drew before.
  static func verifyRenderedRows(list: TextListController) throws {
    for style in PanelBackgroundStyle.allCases {
      let panel = OrbitPanel.make(frame: CGRect(x: 440, y: 0, width: 440, height: 720), background: style, edge: .right)
      let view = panel.contentView!
      let row = list.tableView(list.table, rowViewForRow: 0)!
      row.frame = CGRect(x: 8, y: 340, width: 424, height: 32)
      view.addSubview(row)
      func draw(_ selected: Bool) -> (Int, Int) -> SRGBColor {
        row.isSelected = selected
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        row.updateLayer()
        panel.displayIfNeeded()
        view.displayIfNeeded()
        guard row.layer?.superlayer != nil else { return { _, _ in SRGBColor(r: -1, g: -1, b: -1) } } // fails every comparison
        return render(view, scale: 2)
      }
      let flat = style.color, plain = draw(false), before = pixels(view, scale: 2)
      for y in [341, 345, 356, 366, 371] { for x in [10, 60, 220, 380, 430] {
        try require(plain(x, y).near(flat), "\(style.rawValue): an unselected row darkens its ground at (\(x), \(y)): \(plain(x, y))")
      } }
      let lit = draw(true), fill = SRGBColor.composite(PanelBackgroundPalette.selectedFill, over: flat)
      for x in [9, 12, 220, 428, 431] {
        try require(lit(x, 356).near(fill, by: 2), "\(style.rawValue): the selection does not reach \(x): \(lit(x, 356)), want \(fill)")
      }
      for (x, y) in [(8, 340), (431, 340), (8, 371), (431, 371)] {
        try require(lit(x, y).near(flat), "\(style.rawValue): the selection's corner at (\(x), \(y)) is not rounded off")
      }
      // Nothing but the selection under a row, selected or not: no scrim, gradient or backing layer anywhere.
      func backings() -> [CALayer] {
        func tree(_ l: CALayer) -> [CALayer] { [l] + (l.sublayers ?? []).flatMap(tree) }
        // Every visible layer in the row, at any depth, except the selection itself and what it holds.
        func visible(_ l: CALayer) -> [CALayer] {
          guard !l.isHidden, l.opacity > 0, l.name != "row-selection" else { return [] }
          return [l] + (l.sublayers ?? []).flatMap(visible)
        }
        return (row.layer!.sublayers ?? []).flatMap(visible)
          .filter { $0.backgroundColor.map { $0.alpha > 0 } ?? false || $0 is CAGradientLayer || ($0.name ?? "").contains("scrim") }
      }
      try require(backings().isEmpty, "\(style.rawValue): a selected row draws a backing besides its selection: \(backings().map { $0.name ?? "?" })")
      // Selected, the row's own layer stays clear, and the selection holds nothing visible of its own.
      let held = row.layer?.sublayers?.first { $0.name == "row-selection" }?.sublayers ?? []
      try require((row.layer?.backgroundColor?.alpha ?? 0) == 0 && !held.contains { !$0.isHidden && $0.opacity > 0 },
                  "\(style.rawValue): a selected row draws a fill or scrim outside its selection")
      let again = draw(false)
      try require(backings().isEmpty, "\(style.rawValue): a deselected row keeps a backing")
      try require((row.layer?.backgroundColor?.alpha ?? 0) == 0, "\(style.rawValue): a deselected row keeps a fill of its own")
      let selection = row.layer?.sublayers?.first { $0.name == "row-selection" }
      try require(selection?.isHidden == true && selection?.opacity == 1, "\(style.rawValue): the deselected row keeps a trace of its selection")
      _ = again
      let after = pixels(view, scale: 2)
      for y in (338 * 2)..<(374 * 2) { for x in (6 * 2)..<(434 * 2) {
        try require(after(x, y) == before(x, y), "\(style.rawValue): a deselected row did not return to its ground at pixel (\(x), \(y))")
      } }
      row.removeFromSuperview()
    }
  }

  /// Render only the real panel and row backing layers. No title or shadow is
  /// present, so neither can artificially improve the measured contrast.
  static func verifyRenderedContrast(list: TextListController) throws {
    let union = CGRect(x: 0, y: 0, width: 880, height: 720)
    for scale in [1, 2] {
      for style in PanelBackgroundStyle.allCases {
        var worst = Double.infinity
        for selected in [false, true] {
          let panel = OrbitPanel.make(frame: CGRect(x: 440, y: 0, width: 440, height: 720),
                                      background: style, edge: .right)
          let view = panel.contentView!
          // Cover every possible visible row position, rather than only the
          // twelve fixture titles. The real title insets and height are sampled.
          for y in stride(from: 12, through: 644, by: 8) {
            let row = list.tableView(list.table, rowViewForRow: 0)!
            row.frame = CGRect(x: 8, y: y, width: 424, height: 32)
            row.isSelected = selected
            view.addSubview(row)
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
            row.updateLayer()
            panel.displayIfNeeded()
            view.displayIfNeeded()
            try require(row.layer?.superlayer != nil, "Row backing was not attached for rendering")
            let width = 440 * scale
            let height = 720 * scale
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            view.layer!.render(in: context)
            let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
            for py in (y + 8) * scale..<(y + 24) * scale {
              for px in 26 * scale..<418 * scale {
                // Bitmap storage starts at the top; panel coordinates start at the bottom.
                let offset = ((height - 1 - py) * width + px) * 4
                let bg = SRGBColor(r: Double(pixels[offset]) / 255,
                                   g: Double(pixels[offset + 1]) / 255,
                                   b: Double(pixels[offset + 2]) / 255)
                worst = min(worst, SRGBColor.contrastRatio(foreground: .white, over: bg))
              }
            }
            row.removeFromSuperview()
          }
          try require(!panel.isVisible, "Contrast rendering ordered a window")
        }
        print("Rendered row ground \(style.rawValue), \(scale)x: \(worst):1 (no shadow)")
        try require(worst >= 4.5, "Rendered row ground below AA: \(style.rawValue), \(scale)x, \(worst)")
      }
    }
  }

  /// Fixed synthetic workload, identical controls in all variants. Fresh process
  /// per reading; this compares backdrops, not installed-app B02/B04 budgets.
  static func measure(_ raw: String) async throws -> Reading {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-panel-measure-\(UUID())")
    let store = try ClipStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await Task.detached { try PanelBackgroundPreview.seed(store) }.value
    try await store.drainBackgroundWork()
    let geometry = NotchGeometry(screen: NSScreen.main!)
    let left: OrbitPanel
    let right: OrbitPanel
    if raw == "legacy" {
      left = OrbitPanel.make(frame: geometry.leftPanelRect, color: NSColor(PanelPalette.imagesFill), grain: PanelPalette.imagesGrain, edge: .left)
      right = OrbitPanel.make(frame: geometry.rightPanelRect, color: NSColor(PanelPalette.textFill), grain: PanelPalette.textGrain, edge: .right)
    } else {
      let style = PanelBackgroundStyle(rawValue: raw)!
      left = OrbitPanel.make(frame: geometry.leftPanelRect, background: style, edge: .left)
      right = OrbitPanel.make(frame: geometry.rightPanelRect, background: style, edge: .right)
    }
    left.alphaValue = 0.02
    right.alphaValue = 0.02
    let grid = ImageGridController(store: store)
    grid.scrollView.frame = left.contentView!.bounds
    left.contentView?.addSubview(grid.scrollView)
    let list = TextListController(store: store)
    list.scrollView.frame = right.contentView!.bounds
    right.contentView?.addSubview(list.scrollView)
    try await settle()
    let before = memory().0
    grid.reload(); list.reload()
    left.orderFrontRegardless(); right.orderFrontRegardless()
    grid.panelDidAppear()
    try await settle()
    left.displayIfNeeded(); right.displayIfNeeded()
    try await settle()
    let opened = memory().0
    list.releaseWindow(); grid.panelDidClose()
    left.orderOut(nil); right.orderOut(nil)
    try await settle()
    let final = memory()
    return Reading(style: raw, before: before, opened: opened, closed: final.0, peak: final.1)
  }
  static func settle() async throws {
    CATransaction.flush()
    for _ in 0..<4 {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.02, false) }
      try await Task.sleep(for: .milliseconds(200))
    }
  }
  static func memory() -> (UInt64, UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak))) : (0, 0)
  }
}

extension SRGBColor {
  /// Equal within `by` steps of 255 on each channel.
  func near(_ other: SRGBColor, by steps: Double = 1) -> Bool {
    abs(r - other.r) * 255 <= steps + 0.01 && abs(g - other.g) * 255 <= steps + 0.01 && abs(b - other.b) * 255 <= steps + 0.01
  }
}
