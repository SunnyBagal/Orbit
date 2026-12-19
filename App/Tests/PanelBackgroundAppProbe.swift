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
        print("Panel backgrounds: shared geometry/grain, live preference and menu switching, child preservation, and foregrounds passed.")
      }
    } catch { print("Panel background probe failed: \(error)"); exit(1) }
  }
  static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw Failure(message: message) }
  }
  static func verify() async throws {
    let geometry = NotchGeometry(screenFrame: NSRect(x: -1200, y: 0, width: 1200, height: 900),
                                 menuBarHeight: 32, notchWidth: 200)
    let left = OrbitPanel.make(frame: geometry.leftPanelRect, background: .redBlue, union: geometry.panelsRect, edge: .left)
    let right = OrbitPanel.make(frame: geometry.rightPanelRect, background: .redBlue, union: geometry.panelsRect, edge: .right)
    defer { left.orderOut(nil); right.orderOut(nil) }
    let retained = NSTextField(labelWithString: "Synthetic child")
    right.contentView?.addSubview(retained)
    for style in PanelBackgroundStyle.allCases {
      left.applyBackground(style, union: geometry.panelsRect)
      right.applyBackground(style, union: geometry.panelsRect)
      let l = left.contentView!.layer!.sublayers!.first { $0.name == "panel-background-union" }!
      let r = right.contentView!.layer!.sublayers!.first { $0.name == "panel-background-union" }!
      try require(l.bounds == r.bounds && l.bounds.size == geometry.panelsRect.size, "Union dimensions differ")
      try require(l.frame.origin.x == 0 && r.frame.origin.x == -geometry.leftPanelRect.width, "Panel slice translation incorrect")
      let lg = l.sublayers!.first { $0.name == "aligned-grain" }!
      let rg = r.sublayers!.first { $0.name == "aligned-grain" }!
      try require(lg.frame == rg.frame, "Grain coordinate phase differs")
      for glow in l.sublayers!.compactMap({ $0 as? CAGradientLayer }) where glow.type == .radial {
        try require(glow.endPoint.x != glow.startPoint.x && glow.endPoint.y != glow.startPoint.y,
                    "Radial field has a degenerate radius")
      }
      try require(l.animationKeys() == nil && r.animationKeys() == nil, "Static backdrop unexpectedly animated")
      try require(retained.superview === right.contentView, "Style change replaced panel controls")
      left.applyBackground(style, union: geometry.panelsRect)
      try require(left.contentView!.layer!.sublayers!.contains { $0 === l }, "Unchanged style rebuilt layers")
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
    let scrim = row.layer!.sublayers!.first { $0.name == "row-contrast-scrim" } as! CAGradientLayer
    let selection = row.layer!.sublayers!.first { $0.name == "row-selection" }!
    // Black (the default): rows sit on the surface with no scrim; selection is a plain neutral
    // fill on the row radius, outlined only under Increase Contrast.
    let panelRow = row as! PanelSelectionRowView
    panelRow.setPanelStyle(.slate)
    row.isSelected = true
    try require(scrim.isHidden, "Rows on black must not carry a dark scrim")
    let outlined = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    try require(!selection.isHidden && (selection.borderWidth > 0) == outlined
                && selection.backgroundColor == NSColor(PanelBackgroundPalette.selectedFill).cgColor
                && selection.cornerRadius == PanelGraphite.radii.row,
                "Selected row lost its neutral rounded fill")
    try require((selection.sublayers ?? []).isEmpty, "Selected row still has a left edge mark")
    let black = PanelBackgroundStyle.slate.sample(x: 0.3, y: 0.7, grain: 1)
    try require(black.r == 0 && black.g == 0 && black.b == 0, "The default panel background is not pure black")
    // Vivid backdrops keep the translucent local scrim for contrast.
    panelRow.setPanelStyle(.redBlue)
    let selected = (scrim.colors![1] as! CGColor).alpha
    try require(!scrim.isHidden && selected > PanelBackgroundPalette.rowScrim.a && selected < 1,
                "Selected row lost the translucent local scrim")
    row.isSelected = false
    try require(selection.isHidden, "Unselected row must hide the selection fill")
    try require(row.interiorBackgroundStyle == .normal, "Native selection changed foreground styling")
    row.isSelected = false
    try require(abs((scrim.colors![1] as! CGColor).alpha - PanelBackgroundPalette.rowScrim.a) < 0.0001,
                "Deselection did not restore the local ground")
    try require(row.identifier?.rawValue == "panel-selection-row", "Row has no reuse identifier")
    try require(scrim.mask is CAGradientLayer, "Row lost its vertical feather")
    try verifyRenderedContrast(list: list)
    let bar = SearchBar(frame: NSRect(x: 0, y: 0, width: 400, height: 32))
    let fields = bar.subviews.compactMap { $0 as? NSTextField }
    try require(fields.contains { $0.textColor == NSColor(PanelBackgroundPalette.primary) }, "Search foreground not migrated")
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
                                      background: style, union: union, edge: .right)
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
      left = OrbitPanel.make(frame: geometry.leftPanelRect, background: style, union: geometry.panelsRect, edge: .left)
      right = OrbitPanel.make(frame: geometry.rightPanelRect, background: style, union: geometry.panelsRect, edge: .right)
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
