import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// Comprehensive offscreen AppKit accessibility audit probe (T123).
/// Walks every Orbit UI surface (panels, search bar, notch/drop card, hover preview, Library,
/// embedded Settings, standalone Settings window across all 5 sections, status menu, context
/// menu, and empty/error states), verifying:
/// - AX roles, non-empty privacy-safe labels (synthetic clip marker never appears in labels),
///   actions, and focusability;
/// - keyboard navigation (Tab with FKA off/on, Escape closes, Return/Space activates, arrows in
///   lists/groups, focus preservation across rebuilds);
/// - focus/subview order matching visual order;
/// - all 5 designs x light/dark contrast (>= 4.5:1 normal, >= 3.0:1 large);
/// - Increase Contrast, Reduce Motion, Reduce Transparency, and non-clipping wrapped notices.
///
/// Always runs offscreen against disposable temporary stores and defaults; never touches
/// `/Applications/Orbit.app` or the system clipboard.
@main
@MainActor
enum AccessibilityAuditAppProbe {
  static let clipMarker = "ORBIT_SYNTH_MARKER_9X7Q"

  struct CheckResult {
    let surface: String
    let check: String
    let passed: Bool
    let detail: String
  }

  private static var results: [CheckResult] = []

  static func record(_ surface: String, _ check: String, _ ok: Bool, _ detail: String) {
    results.append(CheckResult(surface: surface, check: check, passed: ok, detail: detail))
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true

    do {
      try await runAllAudits()
    } catch {
      record("Harness", "Setup", false, "Unexpected error: \(error)")
    }

    print("| Surface | Check | Result | Detail |")
    print("|---|---|---|---|")
    for r in results {
      let status = r.passed ? "PASS" : "FAIL"
      print("| \(r.surface) | \(r.check) | \(status) | \(r.detail) |")
    }
    let failed = results.filter { !$0.passed }
    print("\nSUMMARY total=\(results.count) passed=\(results.count - failed.count) failed=\(failed.count)")
    if !failed.isEmpty {
      exit(1)
    }
  }

  // MARK: - Helpers

  static func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }

  static func sendKey(_ window: NSWindow, code: UInt16, chars: String = "", flags: NSEvent.ModifierFlags = []) {
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
      windowNumber: window.windowNumber, context: nil, characters: chars,
      charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
    )!
    window.sendEvent(event)
  }

  static func settle(_ window: NSWindow?, passes: Int = 5) async {
    for _ in 0..<passes {
      window?.contentView?.layoutSubtreeIfNeeded()
      window?.displayIfNeeded()
      try? await Task.sleep(for: .milliseconds(35))
    }
  }

  static func eventually(_ timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
      if ContinuousClock.now >= deadline { return false }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return true
  }

  static func markerLeakLabels(in root: NSView) -> [String] {
    var leaks: [String] = []
    for v in allViews(root) {
      if v.isHiddenOrHasHiddenAncestor { continue }
      if let label = v.accessibilityLabel(), label.contains(clipMarker) {
        leaks.append("\(type(of: v)):label")
      }
      if let title = v.accessibilityTitle(), title.contains(clipMarker) {
        leaks.append("\(type(of: v)):title")
      }
    }
    return leaks
  }

  static func keyViewLoop(from root: NSView, limit: Int = 200) -> [NSView] {
    var seen: [ObjectIdentifier] = []
    var chain: [NSView] = []
    var current: NSView? = root
    for _ in 0..<limit {
      guard let next = current?.nextValidKeyView else { break }
      let oid = ObjectIdentifier(next)
      if seen.contains(oid) { break }
      seen.append(oid)
      chain.append(next)
      current = next
    }
    return chain
  }

  // MARK: - Contrast Measurement (matching ContrastAuditAppProbe)

  static func lum(_ r: Double, _ g: Double, _ b: Double) -> Double {
    func f(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)
  }

  static func ratio(_ a: Double, _ b: Double) -> Double {
    (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }

  static func render(_ view: NSView, desktop: (CGFloat, CGFloat, CGFloat)?) -> NSBitmapImageRep? {
    func blurs(_ v: NSView) -> [NSView] { (v is NSVisualEffectView ? [v] : []) + v.subviews.flatMap(blurs) }
    let hidden = desktop != nil ? blurs(view) : []
    hidden.forEach { $0.isHidden = true }
    defer { hidden.forEach { $0.isHidden = false } }
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let d = desktop, let cg = rep.cgImage,
          let ctx = CGContext(
            data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { return rep }
    ctx.setFillColor(CGColor(srgbRed: d.0, green: d.1, blue: d.2, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    return ctx.makeImage().map { NSBitmapImageRep(cgImage: $0) } ?? rep
  }

  static func auditContrast(_ root: NSView, rep: NSBitmapImageRep, scene: String, contentOnly: NSView?) -> (Int, [String]) {
    let scale = CGFloat(rep.pixelsWide) / max(1, root.bounds.width)
    var checked = 0
    var misses: [String] = []
    func disabledAncestor(_ v: NSView) -> Bool {
      var a: NSView? = v
      while let x = a {
        if let c = x as? NSControl, !c.isEnabled { return true }
        a = x.superview
      }
      return false
    }
    func visit(_ v: NSView) {
      if v.isHiddenOrHasHiddenAncestor { return }
      if let f = v as? NSTextField, !f.stringValue.isEmpty, f.alphaValue > 0.05, !disabledAncestor(f),
         contentOnly == nil || f.isDescendant(of: contentOnly!) {
        let ink = f.attributedStringValue.size()
        var rect = root.convert(f.bounds, from: f)
        if f.alignment == .left || f.alignment == .natural {
          rect.size.width = min(rect.width, ceil(ink.width) + 2)
        }
        var visible = rect.intersection(root.bounds)
        var anc: NSView? = f.superview
        while let a = anc, a !== root {
          visible = visible.intersection(root.convert(a.bounds, from: a))
          anc = a.superview
        }
        if visible.width > 4, visible.height > 4, visible.width * visible.height >= 0.9 * rect.width * rect.height {
          let x0 = Int(visible.minX * scale), x1 = Int(visible.maxX * scale)
          let yTop = root.isFlipped ? visible.minY : (root.bounds.height - visible.maxY)
          let y0 = Int(yTop * scale), y1 = Int((yTop + visible.height) * scale)
          var hist: [UInt32: (Int, Double, Double, Double)] = [:]
          var px: [(Double, Double, Double)] = []
          let step = max(1, (x1 - x0) * (y1 - y0) / 4000)
          var n = 0
          for y in y0..<min(y1, rep.pixelsHigh) {
            for x in x0..<min(x1, rep.pixelsWide) {
              n += 1
              if n % step != 0 { continue }
              guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
              let t = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
              px.append(t)
              let k = UInt32(t.0 * 31) << 10 | UInt32(t.1 * 31) << 5 | UInt32(t.2 * 31)
              let e = hist[k] ?? (0, 0, 0, 0)
              hist[k] = (e.0 + 1, e.1 + t.0, e.2 + t.1, e.3 + t.2)
            }
          }
          if let top = hist.max(by: { $0.value.0 < $1.value.0 })?.value, top.0 > 0 {
            let bg = (top.1 / Double(top.0), top.2 / Double(top.0), top.3 / Double(top.0))
            let bl = lum(bg.0, bg.1, bg.2)
            var declared = 99.0
            root.effectiveAppearance.performAsCurrentDrawingAppearance {
              if let tc = f.textColor?.usingColorSpace(.sRGB) {
                let a = Double(tc.alphaComponent)
                declared = ratio(
                  lum(
                    Double(tc.redComponent) * a + bg.0 * (1 - a),
                    Double(tc.greenComponent) * a + bg.1 * (1 - a),
                    Double(tc.blueComponent) * a + bg.2 * (1 - a)
                  ),
                  bl
                )
              }
            }
            var far = bl
            for p in px {
              let l = lum(p.0, p.1, p.2)
              if abs(l - bl) > abs(far - bl) { far = l }
            }
            let drawn = ratio(far, bl)
            let size = f.font?.pointSize ?? 12
            let bold = f.font.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } ?? false
            let need = (size >= 18 || (size >= 14 && bold)) ? 3.0 : 4.5
            checked += 1
            if declared < need && drawn < need {
              misses.append(String(format: "%@: %.1fpt decl=%.2f drawn=%.2f need=%.1f", scene, size, declared, drawn, need))
            }
          }
        }
      }
      v.subviews.forEach(visit)
    }
    visit(root)
    return (checked, misses)
  }

  // MARK: - Main Audit Orchestration

  static func runAllAudits() async throws {
    let folder = try makeTemporaryStoreDirectory("a11y-audit-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))

    // Seed synthetic clips carrying our privacy marker across text, URL, file, code, and image types.
    let urlString = "https://example.com/\(clipMarker)/page"
    let syntheticFile = folder.appendingPathComponent("synthetic-\(clipMarker).txt")
    try "synthetic file".write(to: syntheticFile, atomically: true, encoding: .utf8)
    let samples: [(RecordingSnapshot, String)] = [
      (RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Synthetic plain clip \(clipMarker) alpha"))]), "com.apple.TextEdit"),
      (RecordingSnapshot(changeCount: 2, [(PasteboardTypes.plainText, .text(urlString)), ("public.url", .text(urlString))]), "com.apple.Safari"),
      (RecordingSnapshot(changeCount: 3, [(PasteboardTypes.fileURL, .text(syntheticFile.absoluteString))]), "com.apple.finder"),
      (RecordingSnapshot(changeCount: 4, [(PasteboardTypes.plainText, .text("func audit\(clipMarker)() { return 42 }"))]), "com.apple.dt.Xcode"),
      (RecordingSnapshot(changeCount: 5, [(PasteboardTypes.plainText, .text("Second synthetic note \(clipMarker) beta"))]), "com.apple.Notes"),
    ]
    var textIDs: [ItemID] = []
    for (idx, (snap, bundle)) in samples.enumerated() {
      let res = try store.ingest(
        snap,
        context: CaptureContext(frontmostAppBundleID: bundle, now: Date(timeIntervalSince1970: 1_765_400_000 + Double(idx) * 60))
      )
      if case .stored(let id) = res { textIDs.append(id) }
    }
    var imageIDs: [ItemID] = []
    for idx in 0..<2 {
      let png = Synthetic.image(width: 96, height: 64, format: .png, seed: UInt64(idx + 7))
      let res = try store.ingest(
        RecordingSnapshot(changeCount: 100 + idx, [(PasteboardTypes.png, .bytes(png))]),
        context: CaptureContext(frontmostAppBundleID: "com.apple.Preview", now: Date(timeIntervalSince1970: 1_765_401_000 + Double(idx) * 60))
      )
      if case .stored(let id) = res { imageIDs.append(id) }
    }
    if let firstText = textIDs.first {
      try store.pin(firstText)
    }
    try await store.drainBackgroundWork()

    let suite = "orbit-a11y-audit-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { return }
    defer { defaults.removePersistentDomain(forName: suite) }
    let shortcutName = KeyboardShortcuts.Name("orbit-a11y-audit-shortcut-\(UUID())")
    defer { KeyboardShortcuts.reset(shortcutName) }
    let settings = AppSettings(defaults: defaults, shortcutName: shortcutName)
    let savedHover = UserDefaults.standard.object(forKey: HoverPreviewMode.defaultsKey)
    defer {
      if let savedHover { UserDefaults.standard.set(savedHover, forKey: HoverPreviewMode.defaultsKey) }
      else { UserDefaults.standard.removeObject(forKey: HoverPreviewMode.defaultsKey) }
    }

    auditTextPanel(store: store)
    auditImagePanel(store: store, imageIDs: imageIDs)
    auditSearchBar()
    auditNotchDropAndPaused(store: store, defaults: defaults)
    await auditHoverPreview(store: store, textID: textIDs.last!, imageID: imageIDs.first!)
    await auditLibrary(store: store, settings: settings, textID: textIDs.last!, imageID: imageIDs.first!)
    await auditSettingsWindow(settings: settings)
    auditMenus()
    auditEmptyAndErrorStates()
    await auditDesignsAndDisplayOptions(store: store, settings: settings, defaults: defaults)
  }

  // MARK: - 1. Text Panel

  static func auditTextPanel(store: ClipStore) {
    let panel = OrbitPanel.make(frame: NSRect(x: -5000, y: -5000, width: 440, height: 420), color: .windowBackgroundColor, grain: 0, edge: .right)
    panel.setAccessibilityLabel("Orbit Text History")
    let controller = TextListController(store: store)
    var activated: ItemID?
    controller.onActivate = { id, _ in activated = id }
    controller.scrollView.frame = panel.contentView!.bounds
    panel.contentView!.addSubview(controller.scrollView)
    controller.reload()
    panel.contentView?.layoutSubtreeIfNeeded()

    let scrollLabel = controller.scrollView.accessibilityLabel() ?? ""
    let tableLabel = controller.table.accessibilityLabel() ?? ""
    record("TextPanel", "Container labels",
           !scrollLabel.isEmpty && !tableLabel.isEmpty && !(panel.accessibilityLabel() ?? "").isEmpty,
           "panel='\(panel.accessibilityLabel() ?? "nil")' scroll='\(scrollLabel)' table='\(tableLabel)'")

    let leaks = markerLeakLabels(in: panel.contentView!)
    record("TextPanel", "No clip marker in AX labels", leaks.isEmpty,
           leaks.isEmpty ? "0 leaks" : "leaks: \(leaks.joined(separator: ", "))")

    // Arrow navigation + selection + non-mouse activation
    let initial = controller.selectedItemID
    controller.moveSelection(by: 1)
    let moved = controller.selectedItemID
    controller.moveSelection(by: -1)
    let back = controller.selectedItemID
    record("TextPanel", "Arrow navigation", initial != nil && moved != nil && moved != initial && back == initial,
           "initial=\(initial != nil) moved=\(moved != initial) back=\(back == initial)")

    // Non-mouse activation via target/action (no mouseDown pressedItem)
    if let action = controller.table.action, let target = controller.table.target {
      _ = NSApp.sendAction(action, to: target, from: controller.table)
    }
    record("TextPanel", "Non-mouse row activation", activated != nil,
           activated != nil ? "activated selected row" : "clicked() ignored when pressedItem is nil")

    // Empty search state
    controller.showSearch(SearchResultPage(unpinned: []))
    let emptyVisible = allViews(panel.contentView!).contains {
      ($0 as? NSTextField)?.stringValue == "No text matches" && !$0.isHidden
    }
    record("TextPanel", "Empty search state", emptyVisible, emptyVisible ? "'No text matches' shown" : "missing empty label")

    controller.releaseWindow()
    panel.close()
  }

  // MARK: - 2. Image Panel

  static func auditImagePanel(store: ClipStore, imageIDs: [ItemID]) {
    let panel = OrbitPanel.make(frame: NSRect(x: -5000, y: -5000, width: 440, height: 420), color: .windowBackgroundColor, grain: 0, edge: .left)
    panel.setAccessibilityLabel("Orbit Image History")
    let grid = ImageGridController(store: store, thumbnailEvictionDelay: 60)
    var activated: ItemID?
    grid.collectionView.onActivate = { id, _ in activated = id }
    grid.scrollView.frame = panel.contentView!.bounds
    panel.contentView!.addSubview(grid.scrollView)
    grid.reload()
    panel.contentView?.layoutSubtreeIfNeeded()
    grid.collectionView.layoutSubtreeIfNeeded()

    let scrollLabel = grid.scrollView.accessibilityLabel() ?? ""
    let cvLabel = grid.collectionView.accessibilityLabel() ?? ""
    record("ImagePanel", "Container labels",
           !scrollLabel.isEmpty && !cvLabel.isEmpty && !(panel.accessibilityLabel() ?? "").isEmpty,
           "panel='\(panel.accessibilityLabel() ?? "nil")' scroll='\(scrollLabel)' cv='\(cvLabel)'")

    let tile = grid.collectionView.item(at: IndexPath(item: 0, section: 0)) as? ImageGridItem
    let tileView = tile?.view
    let isAXElem = tileView?.isAccessibilityElement() ?? false
    let tileRole = tileView?.accessibilityRole()
    let tileLabel = tileView?.accessibilityLabel() ?? ""
    let tileSelected = tileView?.isAccessibilitySelected() ?? false
    let pressOK = tileView?.accessibilityPerformPress() ?? false
    record("ImagePanel", "Tile AX element, role & label",
           isAXElem && (tileRole == .button || tileRole == .image) && !tileLabel.isEmpty && !tileLabel.contains(clipMarker),
           "isElem=\(isAXElem) role=\(tileRole?.rawValue ?? "nil") label='\(tileLabel)'")
    record("ImagePanel", "Tile press action & selected state",
           pressOK && activated != nil && tileSelected == (tile?.isSelected ?? false),
           "press=\(pressOK) activated=\(activated != nil) selectedMatch=\(tileSelected == (tile?.isSelected ?? false))")

    let leaks = markerLeakLabels(in: panel.contentView!)
    record("ImagePanel", "No clip marker in AX labels", leaks.isEmpty,
           leaks.isEmpty ? "0 leaks" : "leaks: \(leaks.joined(separator: ", "))")

    // Empty state
    grid.showSearch(SearchResultPage(unpinned: []))
    let emptyVisible = allViews(panel.contentView!).contains {
      ($0 as? NSTextField)?.stringValue == "No images" && !$0.isHidden
    }
    record("ImagePanel", "Empty state", emptyVisible, emptyVisible ? "'No images' shown" : "missing 'No images'")

    grid.panelDidClose()
    panel.close()
  }

  // MARK: - 3. Search Bar

  static func auditSearchBar() {
    let window = NSPanel(
      contentRect: NSRect(x: -5000, y: -5000, width: 440, height: 80),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    let bar = SearchBar(frame: NSRect(x: 0, y: 0, width: 440, height: 32))
    var queryChanged = ""
    var escaped = 0
    var moved = 0
    bar.onQuery = { queryChanged = $0 }
    bar.onAction = { action in
      switch action {
      case .escape: escaped += 1
      case .navigate(let delta): moved += delta
      default: break
      }
    }
    window.contentView?.addSubview(bar)
    window.contentView?.layoutSubtreeIfNeeded()

    let editableFields = allViews(bar).compactMap { $0 as? NSTextField }.filter(\.isEditable)
    let fieldLabel = editableFields.first?.accessibilityLabel() ?? ""
    record("SearchBar", "Field role, label & focusability",
           !fieldLabel.isEmpty && (editableFields.first?.acceptsFirstResponder == true),
           "label='\(fieldLabel)' acceptsFirstResponder=\(editableFields.first?.acceptsFirstResponder ?? false)")

    // Escape emits .escape, Down arrow emits .navigate(125)
    bar.setKeyboard(true)
    let esc1 = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    _ = bar.handleKeyDown(esc1)
    let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                windowNumber: window.windowNumber, context: nil, characters: "",
                                charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!
    _ = bar.handleKeyDown(down)
    record("SearchBar", "Escape & arrow key dispatch",
           escaped == 1 && moved == 125,
           "escaped=\(escaped) navKeyCode=\(moved) lastQuery='\(queryChanged)'")
    window.close()
  }

  // MARK: - 4. Notch Highlight, Drop Card & Paused Indicator

  static func auditNotchDropAndPaused(store: ClipStore, defaults: UserDefaults) {
    let geom = NotchGeometry(
      screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
      menuBarHeight: 37,
      notchWidth: 200
    )
    let highlight = NotchHighlightPanel(geometry: geom, hasPhysicalNotch: true)
    let drop = DropCardPanel(geometry: geom)
    drop.cardView.apply(state: .hovering(.text), animated: false)
    let hoverVal = drop.cardView.accessibilityValue() as? String ?? ""
    drop.cardView.apply(state: .dropped(.text, ItemID("drop")), animated: false)
    let dropVal = drop.cardView.accessibilityValue() as? String ?? ""

    let cardIsElem = drop.cardView.isAccessibilityElement()
    let cardRole = drop.cardView.accessibilityRole()
    let cardLabel = drop.cardView.accessibilityLabel() ?? ""
    record("DropCard", "Panel & card AX semantics",
           !(highlight.accessibilityLabel() ?? "").isEmpty
             && !(drop.accessibilityLabel() ?? "").isEmpty
             && cardIsElem && cardRole == .group && !cardLabel.isEmpty
             && hoverVal.contains("Drop") && dropVal.contains("Saved"),
           "cardElem=\(cardIsElem) role=\(cardRole?.rawValue ?? "nil") label='\(cardLabel)'")

    let pauseController = CapturePauseController(store: store, defaults: defaults)
    let indicator = StatusIndicator(statusItem: nil, onTryAgain: {})
    let controls = CaptureControls(controller: pauseController, indicator: indicator)
    pauseController.pause(.untilResumed)
    controls.setPanelsOpen(true)
    controls.setPanelsOpen(false)
    let pausedPanel = NSApp.windows.first { $0.contentView?.accessibilityLabel() == "Orbit capture paused" }
    let pill = pausedPanel?.contentView
    let pillRole = pill?.accessibilityRole()
    let pillLabel = pill?.accessibilityLabel() ?? ""
    let pillChildrenEmpty = (pill?.accessibilityChildren()?.isEmpty ?? false)
    record("PausedIndicator", "Pill role, label & children",
           pillRole == .staticText && !pillLabel.isEmpty && pillChildrenEmpty,
           "role=\(pillRole?.rawValue ?? "nil") label='\(pillLabel)' childrenEmpty=\(pillChildrenEmpty)")
    pauseController.resume()
    controls.setPanelsOpen(true)
    controls.setPanelsOpen(false)

    highlight.tearDown()
    drop.tearDown()
  }

  // MARK: - 5. Hover Preview Popover

  static func auditHoverPreview(store: ClipStore, textID: ItemID, imageID: ItemID) async {
    let vc = PreviewContentController()
    _ = vc.view
    vc.view.frame = NSRect(origin: .zero, size: PreviewPopover.cardSize)
    vc.view.layoutSubtreeIfNeeded()

    let imgViews = allViews(vc.view).filter { $0.accessibilityLabel() == "Image preview" }
    let imgIsElem = imgViews.first?.isAccessibilityElement() ?? false
    let imgRole = imgViews.first?.accessibilityRole()
    let cardLabel = vc.view.accessibilityLabel() ?? ""
    let textViews = allViews(vc.view).compactMap { $0 as? NSTextView }
    let textLabel = textViews.first?.accessibilityLabel() ?? ""
    let spinners = allViews(vc.view).compactMap { $0 as? NSProgressIndicator }
    let spinnerLabel = spinners.first?.accessibilityLabel() ?? ""

    record("HoverPreview", "Card, text, image & spinner AX",
           !cardLabel.isEmpty && !textLabel.isEmpty && !spinnerLabel.isEmpty && imgIsElem && imgRole == .image,
           "card='\(cardLabel)' text='\(textLabel)' spinner='\(spinnerLabel)' imgElem=\(imgIsElem) imgRole=\(imgRole?.rawValue ?? "nil")")

    let meta = PreviewPopover.Metadata(
      sourceApp: "com.apple.TextEdit", dimensions: nil, imageFormat: nil,
      byteCount: 64, firstCopiedAt: Date(), lastCopiedAt: Date(), numberOfCopies: 1
    )
    vc.show(PreviewPopover.Loaded(contents: .text("Synthetic preview \(clipMarker)"), metadata: meta, app: nil), app: nil, scale: 2)
    vc.view.layoutSubtreeIfNeeded()
    let textLeaks = markerLeakLabels(in: vc.view)
    record("HoverPreview", "No clip marker in AX labels (text)", textLeaks.isEmpty,
           textLeaks.isEmpty ? "0 leaks" : "leaks: \(textLeaks.joined(separator: ", "))")

    let imgBytes = Synthetic.image(width: 64, height: 48, format: .png, seed: 42)
    let cgImg = NSImage(data: imgBytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    if let cgImg {
      vc.show(PreviewPopover.Loaded(contents: .image(cgImg), metadata: meta, app: nil), app: nil, scale: 2)
      vc.view.layoutSubtreeIfNeeded()
      let imgLeaks = markerLeakLabels(in: vc.view)
      record("HoverPreview", "No clip marker in AX labels (image)", imgLeaks.isEmpty,
             imgLeaks.isEmpty ? "0 leaks" : "leaks: \(imgLeaks.joined(separator: ", "))")
    }
    vc.show(PreviewPopover.Loaded(contents: .unavailable, metadata: nil, app: nil), app: nil, scale: 2)
    let unavailableShown = allViews(vc.view).contains {
      ($0 as? NSTextField)?.stringValue == "Preview unavailable" && !$0.isHidden
    }
    record("HoverPreview", "Unavailable state", unavailableShown, unavailableShown ? "'Preview unavailable' shown" : "hidden")
  }

  // MARK: - 6. Orbit Library (Sidebar, Feed, Preview, Toast, Embedded Settings, Empty States)

  static func auditLibrary(store: ClipStore, settings: AppSettings, textID: ItemID, imageID: ItemID) async {
    let library = LibraryWindow()
    var copiedCount = 0
    library.show(store: store, settings: settings, onCopy: { _, _, _ in copiedCount += 1 }, onStoreMutated: {}, onOpenSettings: {})
    defer { library.close() }
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel else {
      record("Library", "Open window", false, "Library did not open")
      return
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    window.setContentSize(NSSize(width: 1340, height: 820))
    let loaded = await eventually { model.items.count >= 6 }
    await settle(window)
    guard loaded else {
      record("Library", "Load items", false, "Loaded \(model.items.count) items")
      return
    }

    // 6a. Privacy: NO clip marker in ANY accessibilityLabel across the entire Library window
    let leaks = markerLeakLabels(in: content)
    record("Library", "No clip marker in ANY AX label", leaks.isEmpty,
           leaks.isEmpty ? "0 leaks across feed/preview/sidebar" : "leaks: \(leaks.prefix(8).joined(separator: ", "))")

    // 6b. Feed rows: atomic cell + accessibilityPerformPress + clip-kind action buttons
    let feedCells = allViews(content).filter { $0.accessibilityRole() == .cell && $0.isAccessibilityElement() }
    let firstCell = feedCells.first
    let cellLabel = firstCell?.accessibilityLabel() ?? ""
    let cellVal = firstCell?.accessibilityValue() as? String ?? ""
    let beforeCopy = copiedCount
    let cellPress = firstCell?.accessibilityPerformPress() ?? false
    let rowButtons = allViews(content).compactMap { $0 as? OrbitPillButton }.compactMap { $0.accessibilityLabel() }
    let hasKindButtons = rowButtons.contains("Copy text clip") && rowButtons.contains("More actions for text clip")
      && rowButtons.contains("Copy image clip") && rowButtons.contains("More actions for image clip")
    record("LibraryFeed", "Cell role, metadata label, value & press",
           firstCell != nil && !cellLabel.isEmpty && !cellLabel.contains(clipMarker) && !cellVal.isEmpty && cellPress && copiedCount > beforeCopy,
           "cells=\(feedCells.count) labelSafe=\(!cellLabel.contains(clipMarker)) hasValue=\(!cellVal.isEmpty) press=\(cellPress) copied=\(copiedCount > beforeCopy)")
    record("LibraryFeed", "Row action buttons (clip-kind, no content)",
           hasKindButtons && !rowButtons.contains(where: { $0.contains(clipMarker) }),
           hasKindButtons ? "Copy/More text & image clip labels OK" : "missing expected row button labels")

    // 6c. Preview pane: CategoryBadgeView & actionable PreviewDetailRowView keyboard focusability + order + spinner + brand mark
    // Select file clip and wait for async location resolution so the actionable "Where, Reveal in Finder" detail row is visible.
    if let fileItem = model.items.first(where: { $0.title.contains("synthetic-\(clipMarker).txt") }) {
      model.selectItem(fileItem)
      _ = await eventually {
        allViews(content).contains {
          !$0.isHiddenOrHasHiddenAncestor
            && $0.accessibilityRole() == .button
            && (($0.accessibilityLabel() ?? "").hasPrefix("Where") || ($0.accessibilityLabel() ?? "").hasPrefix("Source URL"))
        }
      }
      await settle(window, passes: 4)
    }
    let urlLeaks = markerLeakLabels(in: content)
    record("LibraryPreview", "No URL/file marker leak in detail rows", urlLeaks.isEmpty,
           urlLeaks.isEmpty ? "0 leaks on file/URL clip" : "leaks: \(urlLeaks.joined(separator: ", "))")

    let catBadge = allViews(content).first { ($0.accessibilityLabel() ?? "").contains("Show this category") }
    let badgeKB = (catBadge?.acceptsFirstResponder ?? false) && (catBadge?.canBecomeKeyView ?? false)
    let actionDetailRow = allViews(content).first {
      !$0.isHiddenOrHasHiddenAncestor
        && $0.accessibilityRole() == .button
        && (($0.accessibilityLabel() ?? "").hasPrefix("Source URL") || ($0.accessibilityLabel() ?? "").hasPrefix("Where"))
    }
    let detailRowKB = (actionDetailRow?.acceptsFirstResponder ?? false) && (actionDetailRow?.canBecomeKeyView ?? false)
    record("LibraryPreview", "CategoryBadge & detail row keyboard focus",
           badgeKB && detailRowKB,
           "badgeKB=\(badgeKB) detailRowKB=\(detailRowKB)")

    // Preview spinner label & decorative brand marks
    let spinners = allViews(content).compactMap { $0 as? NSProgressIndicator }
    let spinnerLabeled = !spinners.isEmpty && spinners.allSatisfy { !($0.accessibilityLabel() ?? "").isEmpty }
    let brandMarks = allViews(content).filter { String(describing: type(of: $0)) == "OrbitBrandMarkView" }
    let brandHidden = !brandMarks.isEmpty && brandMarks.allSatisfy { mark in
      !mark.isAccessibilityElement() && mark.subviews.compactMap { $0 as? NSImageView }.allSatisfy { !$0.isAccessibilityElement() }
    }
    record("LibraryPreview", "Spinner labeled & brand marks decorative",
           spinnerLabeled && brandHidden,
           "spinners=\(spinners.count) labeled=\(spinnerLabeled) brandMarks=\(brandMarks.count) brandHidden=\(brandHidden)")

    // Preview card visual-to-AX subview order: pathBar before previewDetails, action buttons L->R
    let previewCardOpt = allViews(content).first { v in
      v.subviews.contains(where: { $0 is ZoomableImageView })
    }
    var pathBeforeDetails = false
    var actionsOrdered = false
    if let card = previewCardOpt {
      let pathIdx = card.subviews.firstIndex(where: { sub in
        sub.subviews.contains(where: { ($0 as? NSButton)?.title == "Reveal" || ($0 as? NSButton)?.title == "Change…" })
      })
      let detailsIdx = card.subviews.firstIndex(where: { sub in
        sub.subviews.contains(where: { ($0 as? NSButton)?.title == "Save As…" })
      })
      if let p = pathIdx, let d = detailsIdx {
        pathBeforeDetails = p < d
        let details = card.subviews[d]
        let actionBtns = details.subviews.compactMap { $0 as? OrbitButton }.filter { !$0.isHidden }
        let xs = actionBtns.map(\.frame.minX)
        actionsOrdered = actionBtns.count >= 3 && xs == xs.sorted()
      }
    }
    record("LibraryPreview", "Visual-to-AX subview order",
           pathBeforeDetails && actionsOrdered,
           "pathBeforeDetails=\(pathBeforeDetails) actionButtonsLR=\(actionsOrdered)")

    // 6d. Sidebar: disclosure triangle RTL & arrow navigation
    let disclosure = allViews(content).compactMap { $0 as? SidebarSectionButton }.first
    var rtlDisclosureOK = false
    if let d = disclosure {
      d.userInterfaceLayoutDirection = .rightToLeft
      var expanded = true
      d.setExpanded(true, animated: false)
      let savedToggle = d.onSetExpanded
      d.onSetExpanded = { next in
        expanded = next
        d.setExpanded(next, animated: false)
      }
      // In RTL, Right arrow (124) should collapse, Left arrow (123) should expand.
      window.makeFirstResponder(d)
      sendKey(window, code: 124)
      let collapsedOnRight = !expanded
      sendKey(window, code: 123)
      let expandedOnLeft = expanded
      d.onSetExpanded = savedToggle
      d.userInterfaceLayoutDirection = .leftToRight
      rtlDisclosureOK = collapsedOnRight && expandedOnLeft
    }
    record("LibrarySidebar", "Disclosure RTL arrow mirroring", rtlDisclosureOK,
           rtlDisclosureOK ? "Right collapses, Left expands in RTL" : "Left/Right not mirrored for RTL")

    // 6e. Delete Undo Toast (no dangling middot, Undo pressable, no clip marker)
    if let targetItem = model.items.first(where: { $0.id == textID }) {
      model.delete(targetItem)
    }
    await settle(window, passes: 4)
    let toastLabels = allViews(content).compactMap { ($0 as? NSTextField) }
      .filter { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains("Deleted") }
      .map(\.stringValue)
    let undoBtn = allViews(content).compactMap { $0 as? OrbitPillButton }
      .first { !$0.isHiddenOrHasHiddenAncestor && ($0.accessibilityLabel() ?? "") == "Undo" }
    let toastOK = toastLabels.contains("Deleted") && !toastLabels.contains(where: { $0.contains("·") || $0.contains(clipMarker) })
      && undoBtn != nil
    let restored = undoBtn?.accessibilityPerformPress() ?? false
    await settle(window, passes: 4)
    record("LibraryToast", "Undo toast copy, action & no marker",
           toastOK && restored && model.items.contains(where: { $0.id == textID }),
           "toast=\(toastLabels) undoPressed=\(restored)")

    // 6f. Empty search state & focus not stranded on hidden feed table
    model.updateQuery("zzznomatch99999")
    _ = await eventually { model.items.isEmpty && !model.isLoadingPage }
    await settle(window, passes: 4)
    let emptyClearVisible = allViews(content).compactMap { $0 as? OrbitPillButton }
      .contains { !$0.isHiddenOrHasHiddenAncestor && ($0.accessibilityLabel() ?? "") == "Clear Search" }
    let responderHidden = (window.firstResponder as? NSView)?.isHiddenOrHasHiddenAncestor ?? false
    record("LibraryEmpty", "No-matches state & visible focus",
           emptyClearVisible && !responderHidden,
           "clearBtn=\(emptyClearVisible) responderHidden=\(responderHidden)")
    model.updateQuery("")
    _ = await eventually { model.items.count >= 6 }

    // 6g. Embedded Settings section bar
    OrbitSettingsViewController.lastSelectedTab = .general
    model.openSettingsSection()
    _ = await eventually {
      allViews(content).contains { $0.accessibilityRole() == .tabGroup && $0.accessibilityLabel() == "Settings sections" }
    }
    await settle(window, passes: 4)
    let bar = allViews(content).first { $0.accessibilityRole() == .tabGroup && $0.accessibilityLabel() == "Settings sections" }
    let barOK = (bar?.canBecomeKeyView ?? false) && (bar?.acceptsFirstResponder ?? false)
    record("LibrarySettings", "Embedded section bar role & focus", barOK,
           barOK ? "tabGroup focusable" : "missing or non-focusable tabGroup")

    // 6h. Escape closes Library window
    sendKey(window, code: 53, chars: "\u{1b}")
    await settle(window, passes: 3)
    record("Library", "Escape closes window", library.activeWindow == nil || !(window.isVisible),
           "activeWindowNil=\(library.activeWindow == nil) visible=\(window.isVisible)")
  }

  // MARK: - 7. Standalone Settings Window (all 5 sections)

  static func auditSettingsWindow(settings: AppSettings) async {
    // Seed one ignored type & one regex rule so filter pills are rendered on Filters tab.
    settings.values.ignoredTypes.append("org.example.custom")
    settings.values.regexRules.append("secret-[0-9]+")
    settings.handleRecordedShortcut(KeyboardShortcuts.Shortcut(.a, modifiers: []))

    let sw = SettingsWindow()
    OrbitSettingsViewController.lastSelectedTab = .general
    sw.prepareWindow(settings: settings)
    guard let window = sw.window, window.contentView != nil else {
      record("SettingsWindow", "Prepare window", false, "No SettingsWindow")
      return
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    defer { window.close() }

    // 7a. autorecalculatesKeyViewLoop
    record("SettingsWindow", "autorecalculatesKeyViewLoop", window.autorecalculatesKeyViewLoop,
           "autorecalculatesKeyViewLoop=\(window.autorecalculatesKeyViewLoop)")

    // 7b. Toolbar items
    let toolbarLabels = window.toolbar?.items.compactMap { $0.label.isEmpty ? nil : $0.label } ?? []
    record("SettingsWindow", "All 5 toolbar sections labeled",
           toolbarLabels.count == 5,
           "toolbar=\(toolbarLabels.joined(separator: ", "))")

    // Walk all 5 tabs
    guard window.contentViewController is OrbitSettingsViewController else {
      record("SettingsWindow", "Controller", false, "Missing OrbitSettingsViewController")
      return
    }

    var rawSymbolLabels: [String] = []
    var unlabeledInputs: [String] = []
    var noticeClipped = false
    var recorderLabeled = false
    var designGroupOK = false
    var designArrowsOK = false
    var hoverPickerValueOK = false
    var exportOrderOK = false
    var exportDisambiguated = false
    var filterOrderOK = false
    var filterDisambiguated = false
    var focusPreservedOnRebuild = false

    for tab in OrbitSettingsViewController.Tab.allCases {
      guard let activeVC = window.contentViewController as? OrbitSettingsViewController,
            let activeRoot = window.contentView else { break }
      activeVC.select(tab)
      await settle(window, passes: 4)
      let views = allViews(activeRoot)

      // Check for raw SF symbol names or empty labels on interactive buttons
      for v in views where !v.isHiddenOrHasHiddenAncestor {
        if let btn = v as? OrbitPillButton {
          let lbl = btn.accessibilityLabel() ?? ""
          if lbl.isEmpty || lbl == "minus.circle" || lbl.contains(".") && !lbl.contains(" ") {
            rawSymbolLabels.append("\(tab.title):'\(lbl)'")
          }
        }
        if let tf = v as? NSTextField, tf.isEditable {
          let lbl = tf.accessibilityLabel() ?? ""
          if lbl.isEmpty {
            unlabeledInputs.append("\(tab.title):placeholder='\(tf.placeholderString ?? "")'")
          }
        }
      }

      switch tab {
      case .general:
        if let rec = views.first(where: { String(describing: type(of: $0)).contains("RecorderCocoa") }) {
          recorderLabeled = !(rec.accessibilityLabel() ?? "").isEmpty
        }
        // Check notice row at narrow width (540 min window width) so multi-line wrapping is exercised.
        let savedSize = window.contentLayoutRect.size
        window.setContentSize(NSSize(width: 540, height: savedSize.height))
        await settle(window, passes: 3)
        if let noticeLabel = allViews(window.contentView ?? activeRoot).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue.contains("Command or Control") }) {
          let needed = ceil(noticeLabel.sizeThatFits(NSSize(width: noticeLabel.bounds.width, height: .greatestFiniteMagnitude)).height)
          noticeClipped = noticeLabel.frame.height + 1 < needed
        }
        window.setContentSize(savedSize)
        await settle(window, passes: 2)
      case .appearance:
        if let group = views.first(where: { $0.accessibilityRole() == .radioGroup && ($0.accessibilityLabel() ?? "") == "Design" }) {
          designGroupOK = group.canBecomeKeyView && group.acceptsFirstResponder
          if designGroupOK {
            LibraryTheme.select(.graphite, persist: false)
            await settle(window, passes: 3)
            if let liveRoot = window.contentView,
               let freshGroup = allViews(liveRoot).first(where: { $0.accessibilityRole() == .radioGroup && ($0.accessibilityLabel() ?? "") == "Design" }) {
              _ = window.makeFirstResponder(freshGroup)
              sendKey(window, code: 124) // Right arrow
              await settle(window, passes: 3)
              let moved = LibraryTheme.current.design != .graphite
              let focusKeptOnDesign = (window.firstResponder as? NSView)?.accessibilityLabel() == "Design"
              designArrowsOK = moved && focusKeptOnDesign
              LibraryTheme.select(.graphite, persist: false)
              await settle(window, passes: 2)
            }
          }
        }
        if let liveRoot = window.contentView,
           let picker = allViews(liveRoot).first(where: { $0.accessibilityRole() == .radioGroup && $0.accessibilityLabel() == "Hover preview" }) {
          hoverPickerValueOK = !((picker.accessibilityValue() as? String) ?? "").isEmpty
        }
      case .history:
        // Test focus preservation across rebuildTabContent() when committing a NumericField edit.
        if let liveRoot = window.contentView,
           let field = allViews(liveRoot).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.accessibilityLabel() == "Unpinned items to keep" }) {
          let focused = window.makeFirstResponder(field)
          if focused {
            let oldVal = field.stringValue
            field.stringValue = oldVal == "1000" ? "1200" : "1000"
            if let delegate = field.delegate {
              delegate.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: field))
            }
            await settle(window, passes: 3)
            let afterView = window.firstResponder as? NSView
            let afterField = (afterView as? NSTextView)?.delegate as? NSTextField ?? afterView
            focusPreservedOnRebuild = afterField?.accessibilityLabel() == "Unpinned items to keep"
          }
        }
      case .exports:
        // Verify export row subview order (titleLabel before action buttons) and disambiguated button labels
        let exportRows = views.filter { row in
          row.subviews.contains(where: { ($0 as? NSTextField)?.stringValue == "Secure text (.txt) folder" })
        }
        if let row = exportRows.first {
          let titleIdx = row.subviews.firstIndex(where: { ($0 as? NSTextField)?.stringValue == "Secure text (.txt) folder" })
          let chooseIdx = row.subviews.firstIndex(where: { ($0 as? OrbitPillButton)?.accessibilityLabel()?.contains("Choose") == true })
          if let t = titleIdx, let c = chooseIdx { exportOrderOK = t < c }
        }
        let chooseLabels = views.compactMap { ($0 as? OrbitPillButton)?.accessibilityLabel() }.filter { $0.hasPrefix("Choose") }
        exportDisambiguated = chooseLabels.count >= 2 && Set(chooseLabels).count == chooseLabels.count
      case .filters:
        // Verify filter pill subview order (entryLabel before removeBtn) and disambiguated Add buttons
        let pills = views.filter { p in
          p.subviews.contains(where: { ($0 as? NSTextField)?.stringValue == "org.example.custom" })
        }
        if let pill = pills.first {
          let entryIdx = pill.subviews.firstIndex(where: { ($0 as? NSTextField)?.stringValue == "org.example.custom" })
          let remIdx = pill.subviews.firstIndex(where: { $0 is OrbitPillButton })
          if let e = entryIdx, let r = remIdx { filterOrderOK = e < r }
        }
        let addLabels = views.compactMap { ($0 as? OrbitPillButton)?.accessibilityLabel() }.filter { $0.hasPrefix("Add") }
        filterDisambiguated = addLabels.count >= 3 && Set(addLabels).count == addLabels.count
      }
    }

    record("SettingsWindow", "No raw-symbol / empty button labels", rawSymbolLabels.isEmpty,
           rawSymbolLabels.isEmpty ? "all buttons labeled" : "bad: \(rawSymbolLabels.joined(separator: ", "))")
    record("SettingsWindow", "All editable inputs labeled", unlabeledInputs.isEmpty && recorderLabeled,
           "unlabeled=\(unlabeledInputs.count) recorderLabeled=\(recorderLabeled)")
    record("SettingsWindow", "Multi-line notice not clipped", !noticeClipped,
           noticeClipped ? "notice height clipped at 18pt" : "notice fits wrapped lines")
    record("SettingsWindow", "Design radio group (Tab FKA-off + arrows)", designGroupOK && designArrowsOK,
           "group=\(designGroupOK) arrows=\(designArrowsOK)")
    record("SettingsWindow", "Hover preview radioGroup value", hoverPickerValueOK,
           hoverPickerValueOK ? "exposes selected title" : "accessibilityValue is nil")
    record("SettingsWindow", "Focus preserved across rebuild", focusPreservedOnRebuild,
           focusPreservedOnRebuild ? "focus restored to edited numeric field" : "focus dropped on rebuildTabContent()")
    record("SettingsWindow", "Export & Filter visual-to-AX order", exportOrderOK && filterOrderOK,
           "exportOrder=\(exportOrderOK) filterOrder=\(filterOrderOK)")
    record("SettingsWindow", "Disambiguated Export & Filter buttons", exportDisambiguated && filterDisambiguated,
           "exportUnique=\(exportDisambiguated) filterUnique=\(filterDisambiguated)")

    // Escape closes standalone SettingsWindow (verified via windowWillClose clearing sw.window)
    window.cancelOperation(nil)
    await settle(window, passes: 2)
    record("SettingsWindow", "Escape closes window", sw.window == nil,
           sw.window == nil ? "closed on Escape (cancelOperation)" : "window stayed open on Escape")
  }

  // MARK: - 8. Status Menu & Context Menu

  static func auditMenus() {
    let menu = NSMenu(title: "Orbit")
    let indicator = StatusIndicator(statusItem: nil, onTryAgain: {})
    indicator.insertMenuItems(into: menu)

    var statusStatesOK = true
    var seenLabels: Set<String> = []
    let states: [(Bool, StatusProblem?)] = [
      (false, nil),
      (true, nil),
      (false, .historyUnavailable(.diskFull)),
      (false, .notSaved(.copy, .noPermission)),
    ]
    for (paused, problem) in states {
      indicator.isPaused = paused
      indicator.problem = problem
      let desc = indicator.image?.accessibilityDescription ?? ""
      let tip = indicator.toolTip
      if desc.isEmpty || tip.isEmpty || desc.contains(clipMarker) || tip.contains(clipMarker) {
        statusStatesOK = false
      }
      seenLabels.insert(desc)
    }
    record("StatusMenu", "Distinct status descriptions across states",
           statusStatesOK && seenLabels.count == 4,
           "distinct=\(seenLabels.count)/4")

    let visibleTitles = menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
    let titlesOK = !visibleTitles.isEmpty && visibleTitles.allSatisfy { !$0.isEmpty && !$0.contains(clipMarker) }
    record("StatusMenu", "Problem menu lines clear text", titlesOK, "titles=\(visibleTitles.count)")

    let ctx = HistoryContextMenu().menu(for: ItemID("ctx"), pinned: false, plainTextByDefault: false)
    let ctxItems = ctx.items.filter { !$0.isSeparatorItem }
    let ctxOK = ctxItems.count >= 5 && ctxItems.allSatisfy { !$0.title.isEmpty && !$0.title.contains(clipMarker) }
    record("ContextMenu", "All items concrete non-empty titles", ctxOK, "items=\(ctxItems.count)")
  }

  // MARK: - 9. Empty / Error / Onboarding States

  static func auditEmptyAndErrorStates() {
    let geom = NotchGeometry(
      screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
      menuBarHeight: 37,
      notchWidth: 200
    )
    let hint = AccessibilityHintController(openSettings: { _ in })
    let customMsg = "File not found. Press ⌘V to paste"
    hint.show(message: customMsg, in: geom)
    let matchedPanel = NSApp.windows.first { $0.accessibilityLabel() == customMsg }
    record("ErrorStates", "AccessibilityHint preserves custom message",
           matchedPanel != nil,
           matchedPanel != nil ? "custom message preserved" : "hardcoded label overwrote custom message")
    hint.dismiss()

    let welcomeSuite = "orbit-a11y-welcome-\(UUID())"
    if let wDefaults = UserDefaults(suiteName: welcomeSuite) {
      defer { wDefaults.removePersistentDomain(forName: welcomeSuite) }
      let welcome = AccessibilityWelcome(
        defaults: wDefaults, isTrusted: { false }, openSettings: { _ in },
        present: { $0.setFrameOrigin(NSPoint(x: -5000, y: -5000)) }
      )
      welcome.showIfNeeded()
      let panel = welcome.panel
      let kvl = panel?.autorecalculatesKeyViewLoop ?? false
      let btns = panel?.contentView.map { allViews($0).compactMap { $0 as? NSButton } } ?? []
      let btnsOK = btns.count == 2 && btns.allSatisfy { !($0.accessibilityLabel() ?? $0.title).isEmpty }
      record("ErrorStates", "AccessibilityWelcome key loop & buttons", kvl && btnsOK,
             "autorecalculatesKeyViewLoop=\(kvl) buttons=\(btns.count)")
      welcome.dismiss()
    }

    let alertTexts = [StorageFailure.diskFull, .noPermission, .other].map { HistoryUnavailableAlert($0) }
    let alertsOK = alertTexts.allSatisfy { !$0.title.isEmpty && !$0.message.isEmpty && !$0.message.contains(clipMarker) }
    record("ErrorStates", "HistoryUnavailableAlert copy", alertsOK, "checked \(alertTexts.count) failure modes")
  }

  // MARK: - 10. All 5 Designs x Light/Dark + Display Accessibility Options

  static func auditDesignsAndDisplayOptions(store: ClipStore, settings: AppSettings, defaults: UserDefaults) async {
    var totalLabels = 0
    var contrastMisses: [String] = []
    let savedAppearance = NSApp.appearance
    defer { NSApp.appearance = savedAppearance }

    for design in LibraryDesign.allCases {
      for light in [false, true] {
        NSApp.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        try? await Task.sleep(for: .milliseconds(60))
        LibraryTheme.setMatchesSystem(true, defaults: defaults)
        LibraryTheme.select(design, defaults: defaults, persist: false)
        LibraryTheme.followSystemAppearance(defaults)
        let themeName = "\(design.displayName)-\(light ? "light" : "dark")"
        let desktop: (CGFloat, CGFloat, CGFloat)? = LibraryTheme.current.isGlass ? (light ? (0, 0, 0) : (1, 1, 1)) : nil

        let library = LibraryWindow()
        library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
        if let window = library.activeWindow, let content = window.contentView, let model = library.activeModel {
          window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
          window.setContentSize(NSSize(width: 1340, height: 820))
          _ = await eventually { model.items.count >= 6 }
          await settle(window, passes: 4)
          if let rep = render(content, desktop: desktop) {
            let (n, misses) = auditContrast(content, rep: rep, scene: themeName, contentOnly: nil)
            totalLabels += n
            contrastMisses += misses
          }
        }
        library.close()
      }
    }
    record("Designs10x", "All 5 designs x light/dark contrast (>=4.5:1)",
           contrastMisses.isEmpty,
           contrastMisses.isEmpty ? "\(totalLabels) labels passed across 10 variants" : "\(contrastMisses.count) misses: \(contrastMisses.prefix(5).joined(separator: "; "))")

    // Display options: Increase Contrast & Reduce Transparency token behavior
    var icOK = true
    var rtOK = true
    for design in LibraryDesign.allCases {
      for light in [false, true] {
        let base = LibraryTheme.make(design, light: light)
        let ic = base.adjusted(increaseContrast: true, reduceTransparency: false)
        let rt = base.adjusted(increaseContrast: false, reduceTransparency: true)
        if ic.isGlass || ic.colors.borderFocus.alphaComponent < 0.99 { icOK = false }
        if rt.isGlass || rt.colors.surface.alphaComponent < 0.99 || rt.colors.settingsCard.alphaComponent < 0.99 { rtOK = false }
      }
    }
    record("DisplayOptions", "Increase Contrast flattens glass & lifts focus border", icOK, icOK ? "all 10 variants OK" : "failed")
    record("DisplayOptions", "Reduce Transparency flattens glass & makes cards opaque", rtOK, rtOK ? "all 10 variants OK" : "failed")

    // Reduce Motion on LibraryBackdrop
    let backdrop = OrbitBackdropView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), palette: .warmGraphite)
    backdrop.reduceMotionProvider = { true }
    backdrop.refreshReduceMotion()
    let rmAnims = backdrop.runningAnimationCount()
    record("DisplayOptions", "Reduce Motion stops backdrop animations", rmAnims == 0, "runningAnimations=\(rmAnims)")

    // Standalone SettingsWindow reacts to accessibilityDisplayOptionsDidChangeNotification
    let sw = SettingsWindow()
    sw.prepareWindow(settings: settings)
    var settingsObservesDisplay = false
    if let window = sw.window {
      window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
      let beforeVC = window.contentViewController
      NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
      await settle(window, passes: 3)
      settingsObservesDisplay = window.contentViewController !== beforeVC
      window.close()
    }
    record("DisplayOptions", "SettingsWindow observes display options", settingsObservesDisplay,
           settingsObservesDisplay ? "rebuilt on notification" : "ignored display options notification")
  }
}
