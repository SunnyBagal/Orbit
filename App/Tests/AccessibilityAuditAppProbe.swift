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
/// - keyboard navigation (Tab and Shift-Tab with FKA off and on through a process-local stand-in
///   for the setting, Escape keeps the Library and Settings windows open as on main while a
///   non-empty Library search still clears, Return/Space activates, arrows in lists/groups,
///   focus preservation across rebuilds);
/// - focus/subview order matching visual order;
/// - all 7 designs in light and dark appearances (>= 4.5:1 normal, >= 3.0:1 large);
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
  /// Set once the summary is printed, and read as the process exits.
  nonisolated(unsafe) private static var finished = false

  static func record(_ surface: String, _ check: String, _ ok: Bool, _ detail: String) {
    results.append(CheckResult(surface: surface, check: check, passed: ok, detail: detail))
    // Also to stderr as it happens, so a crash later in the run still leaves the earlier rows.
    FileHandle.standardError.write(Data("RESULT | \(surface) | \(check) | \(ok ? "PASS" : "FAIL") | \(detail)\n".utf8))
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    switch ProcessInfo.processInfo.environment["ORBIT_A11Y_ISOLATED"] {
    case "textLastRow": runLastRowChild()
    case "libraryLastRowNative": await runLibraryLastRowChild(native: true)
    case "libraryLastRowDirect": await runLibraryLastRowChild(native: false)
    case "offMainText": await runTextOffMainChild()
    case "offMainImage": await runImageOffMainChild()
    case "offMainTilePress": await runTileViewOffMainChild(children: false)
    case "offMainTileChildren": await runTileViewOffMainChild(children: true)
    case let name? where name.hasPrefix(viewMethodPrefix): runViewMethodOffMainChild(String(name.dropFirst(viewMethodPrefix.count)))
    case "offMainLibrary": await runLibraryOffMainChild(frame: false)
    case "offMainLibraryFrame": await runLibraryOffMainChild(frame: true)
    case "selfTestSilent": exit(0)
    case "selfTestWrongLine": print("LASTROW found=true rowGone=true activations=1"); fflush(stdout); exit(0)
    case "selfTestGood": print("LASTROW found=true rowGone=true activations=0"); fflush(stdout); exit(0)
    default: break
    }

    // AppKit can stop the main run loop, which ends the process with exit code 0. Without the summary
    // that is a failure, not a pass.
    atexit { if !AccessibilityAuditAppProbe.finished { _exit(70) } }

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
    fflush(stdout) // piped output is block-buffered; the offscreen guard can end the process without flushing
    finished = true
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
      for case let e as NSAccessibilityElement in v.accessibilityChildren() ?? [] where (e.accessibilityLabel() ?? "").contains(clipMarker) {
        leaks.append("\(type(of: e)):label")
      }
    }
    return leaks
  }

  // MARK: Keyboard helpers (Escape and Tab, issue 332)

  /// Every `NSWindow.willCloseNotification` while installed, by window identity. A close is
  /// counted from the notification itself, never inferred from `isVisible`.
  @MainActor final class CloseLog {
    private(set) var closed: [ObjectIdentifier] = []
    private var token: NSObjectProtocol?
    init() {
      token = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: nil, queue: nil
      ) { [weak self] note in
        guard let window = note.object as? NSWindow else { return }
        let id = ObjectIdentifier(window)
        MainActor.assumeIsolated { self?.closed.append(id) }
      }
    }
    func count(_ window: NSWindow) -> Int { closed.filter { $0 == ObjectIdentifier(window) }.count }
    func stop() {
      if let token { NotificationCenter.default.removeObserver(token) }
      token = nil
    }
  }

  /// Runs `body` with `NSApp.isFullKeyboardAccessEnabled` answering `on`, for this process only:
  /// the getter's implementation is swapped and then restored. No system setting is read for the
  /// result or changed. Nil when the getter can't be found (a setup failure, never a pass).
  static func withFullKeyboardAccess<T>(_ on: Bool, _ body: () -> T) -> T? {
    guard let method = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isFullKeyboardAccessEnabled"))
    else { return nil }
    let stand: @convention(block) (AnyObject) -> Bool = { _ in on }
    let original = method_setImplementation(method, imp_implementationWithBlock(stand))
    defer { method_setImplementation(method, original) }
    return body()
  }

  /// What a responder is, for the logs: the search field (through its field editor), the feed
  /// table, or the view's type.
  static func responderKind(_ responder: NSResponder?) -> String {
    guard let responder else { return "nil" }
    if let editor = responder as? NSTextView, editor.isFieldEditor {
      return "fieldEditor(\((editor.delegate as? NSView)?.accessibilityLabel() ?? "?"))"
    }
    if responder is NSTableView { return "feedTable" }
    return String(describing: type(of: responder))
  }

  /// The view that has keyboard focus: a field editor stands for the field it edits.
  static func focusedView(_ window: NSWindow) -> NSView? {
    if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor { return editor.delegate as? NSView }
    return window.firstResponder as? NSView
  }

  /// One Tab (forward) or Shift-Tab: a field editor runs insertTab:/insertBacktab: through its
  /// delegate; otherwise the window selects the next or previous key view, as it does for a Tab
  /// no view consumed.
  static func tabStep(_ window: NSWindow, forward: Bool) {
    if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
      editor.doCommand(by: forward ? #selector(NSResponder.insertTab(_:)) : #selector(NSResponder.insertBacktab(_:)))
    } else if forward {
      window.selectNextKeyView(nil)
    } else {
      window.selectPreviousKeyView(nil)
    }
  }

  /// Tab or Shift-Tab from `start` until focus comes back to it. `looped` is false when focus
  /// stuck, cycled without returning, or the walk ran out of steps.
  static func tabWalk(_ window: NSWindow, from start: NSView, forward: Bool, limit: Int = 150) -> (views: [NSView], looped: Bool) {
    guard window.makeFirstResponder(start), focusedView(window) === start else { return ([], false) }
    var seen: [NSView] = []
    for _ in 0..<limit {
      tabStep(window, forward: forward)
      guard let view = focusedView(window) else { return (seen, false) }
      if view === start { return (seen, true) }
      if seen.contains(where: { $0 === view }) { return (seen, false) }
      seen.append(view)
    }
    return (seen, false)
  }

  static func typeName(_ view: NSView) -> String { String(describing: type(of: view)) }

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

    auditIsolatedRunner()
    auditTextPanelStalePress()
    auditTextPanelLastRowIsolated()
    auditOffMainThread()
    auditTextPanel(store: store)
    auditImagePanel(store: store, imageIDs: imageIDs)
    auditImagePanelStalePress()
    auditImageOffMainThread()
    auditViewMethodsOffMainThread()
    auditSearchBar()
    auditNotchDropAndPaused(store: store, defaults: defaults)
    await auditHoverPreview(store: store, textID: textIDs.last!, imageID: imageIDs.first!)
    await auditLibrary(store: store, settings: settings, textID: textIDs.last!, imageID: imageIDs.first!)
    await auditLibraryClicksKeepFocus(settings: settings)
    await auditLibraryFeedStale(settings: settings)
    await auditLibraryFeedMetadataReload(settings: settings)
    runIsolated("libraryLastRowNative", expected: "LIBLASTROW-NATIVE found=true rowGone=true calls=0",
                surface: "LibraryFeedStale", check: "Held native press after the last row is deleted (isolated)")
    runIsolated("libraryLastRowDirect",
                expected: "LIBLASTROW-DIRECT found=true rowGone=true calls=0 heldMore=true [fresh=true cellAlive=true "
                  + "ownsButton=true detached=true calls=0 heldClipChecks=0 otherClipChecks=0 copiesOrMenus=0]",
                surface: "LibraryFeedStale",
                check: "Held direct Copy, and More button with its cell kept alive, after the last row is deleted (isolated)")
    await auditSettingsWindow(settings: settings)
    auditMenus()
    auditEmptyAndErrorStates()
    await auditDesignsAndDisplayOptions(store: store, settings: settings, defaults: defaults)
    await auditDisplayOptionsWhileTyping(store: store, settings: settings)
    await auditShortcutRecordingEnds(store: store)
    await auditFocusAfterSettingsRebuild(store: store)
    auditTextPanelMouse(store: store)
  }

  // MARK: - 1. Text Panel

  static func auditTextPanel(store: ClipStore) {
    let auditPanelFrame = NSRect(x: -5000, y: -5000, width: 440, height: 420)
    let panel = OrbitPanel.make(frame: auditPanelFrame, background: .defaultStyle, edge: .right)
    panel.setAccessibilityLabel("Soltro Text History")
    let controller = TextListController(store: store)
    var activations: [(id: ItemID, flags: NSEvent.ModifierFlags)] = []
    controller.onActivate = { id, flags in activations.append((id, flags)) }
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
    let pinnedForHeadings = reloadWithPinnedHeading(controller, store: store)

    // T127: a bare table action (no item captured on mouseDown) must never activate, even with
    // a selected clip. This is the synthetic path AppKit takes for a click on blank space.
    let selectedBefore = controller.selectedItemID
    activations.removeAll()
    if let action = controller.table.action, let target = controller.table.target {
      _ = NSApp.sendAction(action, to: target, from: controller.table)
    }
    record("TextPanel", "Bare table action never activates", selectedBefore != nil && activations.isEmpty,
           "selected=\(selectedBefore != nil) activations=\(activations.count)")

    let table = controller.table
    let rowCount = table.numberOfRows
    func isHeadingRow(_ row: Int) -> Bool { table.delegate?.tableView?(table, isGroupRow: row) ?? false }
    let headingRow = (0..<rowCount).first(where: isHeadingRow)
    let itemRows = (0..<rowCount).filter { !isHeadingRow($0) }

    // VoiceOver press, found the way an AX client finds it: walk the table's accessibility
    // children (rows, then the row's descendants) and press the element offering AXPress.
    let selectedNow = controller.selectedItemID
    let discovered = axPressTargets(table)
    let pressRow = discovered.first { $0.target != nil && cellID(table, $0.index) != nil && cellID(table, $0.index) != selectedNow }
    let pressID = pressRow.flatMap { cellID(table, $0.index) }
    activations.removeAll()
    pressRow?.target?.accessibilityPerformAction(.press)
    let pressOK = pressID != nil && activations.count == 1 && activations.first?.id == pressID
      && activations.first?.flags.isEmpty == true
    record("TextPanel", "AX press activates the cell's clip exactly once", pressOK,
           "discoveredRows=\(discovered.count) nonselected=\(pressID != nil) activations=\(activations.count)")

    let headingRows = discovered.filter { cellID(table, $0.index) == nil }
    activations.removeAll()
    for row in headingRows { pressAll(row.row) }
    record("TextPanel", "AX press on a heading never activates",
           !headingRows.isEmpty && headingRows.allSatisfy { $0.target == nil } && activations.isEmpty,
           "headings=\(headingRows.count) withPress=\(headingRows.filter { $0.target != nil }.count) activations=\(activations.count)")

    let pinnedRow = discovered.first { $0.target != nil && cellID(table, $0.index) == pinnedForHeadings }
    activations.removeAll()
    pinnedRow?.target?.accessibilityPerformAction(.press)
    record("TextPanel", "AX press activates a pinned clip exactly once",
           pinnedForHeadings != nil && activations.count == 1 && activations.first?.id == pinnedForHeadings,
           "pinnedFound=\(pinnedRow != nil) activations=\(activations.count)")

    let heldTarget = pressRow?.target
    controller.showSearch(SearchResultPage(unpinned: []))
    activations.removeAll()
    heldTarget?.accessibilityPerformAction(.press)
    let emptyTargets = axPressTargets(controller.table).filter { $0.target != nil }
    if let action = table.action, let target = table.target { _ = NSApp.sendAction(action, to: target, from: table) }
    record("TextPanel", "Empty results and stale cells never activate", heldTarget != nil && emptyTargets.isEmpty && activations.isEmpty,
           "held=\(heldTarget != nil) emptyTargets=\(emptyTargets.count) activations=\(activations.count)")

    controller.purgeIdleViews()
    let replaced = controller.table !== table
    controller.reload(pins: (try? PinHistoryProjection(store: store, panel: .text)) ?? PinHistoryProjection())
    panel.contentView?.layoutSubtreeIfNeeded()
    let freshTable = controller.table
    let fresh = axPressTargets(freshTable).first { $0.target != nil }
    let freshID = fresh.flatMap { cellID(freshTable, $0.index) }
    activations.removeAll()
    heldTarget?.accessibilityPerformAction(.press)
    let oldActivations = activations.count
    fresh?.target?.accessibilityPerformAction(.press)
    record("TextPanel", "AX press after table replacement", replaced && oldActivations == 0 && freshID != nil
             && activations.count == 1 && activations.first?.id == freshID,
           "replaced=\(replaced) old=\(oldActivations) fresh=\(freshID != nil) activations=\(activations.count)")

    // Empty search state
    controller.showSearch(SearchResultPage(unpinned: []))
    let emptyVisible = allViews(panel.contentView!).contains {
      ($0 as? NSTextField)?.stringValue == "No text matches" && !$0.isHidden
    }
    record("TextPanel", "Empty search state", emptyVisible, emptyVisible ? "'No text matches' shown" : "missing empty label")

    if let pinnedForHeadings { try? store.unpin(pinnedForHeadings) }
    controller.releaseWindow()
    panel.close()
  }



  /// Pins one synthetic text clip and reloads, so the list has "Pinned"/"History" heading rows.
  /// Returns the pinned ID for the caller to unpin.
  static func reloadWithPinnedHeading(_ controller: TextListController, store: ClipStore) -> ItemID? {
    let table = controller.table
    let id = (0..<table.numberOfRows).lazy
      .compactMap { (table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? HistoryCell)?.itemID }.first
    guard let id, (try? store.pin(id)) != nil else { return nil }
    controller.reload(pins: (try? PinHistoryProjection(store: store, panel: .text)) ?? PinHistoryProjection())
    controller.table.superview?.layoutSubtreeIfNeeded()
    return id
  }


  // MARK: - AX discovery helpers (public attribute API, as an AX client sees the tree)

  static func axKids(_ o: NSObject) -> [NSObject] {
    ((o.accessibilityAttributeValue(.children) as? [Any]) ?? []).compactMap { $0 as? NSObject }
  }

  static func axRole(_ o: NSObject) -> String { (o.accessibilityAttributeValue(.role) as? String) ?? "" }

  /// The table's AX rows, each with its row index and the first descendant that offers AXPress.
  static func axPressTargets(_ table: NSTableView) -> [(index: Int, row: NSObject, target: NSObject?)] {
    var result: [(index: Int, row: NSObject, target: NSObject?)] = []
    for row in axKids(table) where axRole(row) == NSAccessibility.Role.row.rawValue {
      guard let index = row.accessibilityAttributeValue(.index) as? Int else { continue }
      var found: NSObject? = row.accessibilityActionNames().contains(.press) ? row : nil
      var queue = axKids(row)
      var steps = 0
      while found == nil, !queue.isEmpty, steps < 64 {
        let k = queue.removeFirst()
        steps += 1
        if k.accessibilityActionNames().contains(.press) { found = k } else { queue += axKids(k) }
      }
      result.append((index, row, found))
    }
    return result
  }

  /// Presses a row and every descendant, whatever they advertise.
  static func pressAll(_ o: NSObject) {
    o.accessibilityPerformAction(.press)
    for k in axKids(o) { pressAll(k) }
  }

  /// Test oracle only: the clip a row shows now.
  static func cellID(_ table: NSTableView, _ row: Int) -> ItemID? {
    guard row >= 0, row < table.numberOfRows else { return nil }
    return (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell)?.itemID
  }

  // MARK: - 1a. Text Panel stale VoiceOver presses (T129)

  /// A synthetic store and panel of its own: clips are deleted here.
  static func makeStalePressFixture(count: Int) -> (ClipStore, URL, NSPanel, TextListController, [ItemID])? {
    guard let folder = try? makeTemporaryStoreDirectory("a11y-stale-press"),
          let store = try? ClipStore(directory: folder) else { return nil }
    var ids: [ItemID] = []
    for i in 0..<count {
      let snap = RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Stale fixture \(clipMarker) \(i)"))])
      if case .stored(let id)? = try? store.ingest(snap, context: CaptureContext(now: Date(timeIntervalSince1970: 1_765_500_000 + Double(i) * 60))) {
        ids.append(id)
      }
    }
    let auditPanelFrame = NSRect(x: -5000, y: -5000, width: 440, height: 420)
    let panel = OrbitPanel.make(frame: auditPanelFrame, background: .defaultStyle, edge: .right)
    let controller = TextListController(store: store)
    controller.scrollView.frame = panel.contentView!.bounds
    panel.contentView!.addSubview(controller.scrollView)
    controller.reload()
    panel.contentView?.layoutSubtreeIfNeeded()
    return (store, folder, panel, controller, ids)
  }

  static func reloadPanel(_ controller: TextListController, _ store: ClipStore, _ panel: NSPanel) {
    controller.reload(pins: (try? PinHistoryProjection(store: store, panel: .text)) ?? PinHistoryProjection())
    panel.contentView?.layoutSubtreeIfNeeded()
  }

  static func auditTextPanelStalePress() {
    guard let fixture = makeStalePressFixture(count: 6), fixture.4.count == 6 else {
      record("TextPanelStale", "Fixture", false, "could not build the synthetic store")
      return
    }
    let (store, folder, panel, controller, ids) = fixture
    defer { controller.releaseWindow(); panel.close(); try? FileManager.default.removeItem(at: folder) }
    var activations: [ItemID] = []
    controller.onActivate = { id, _ in activations.append(id) }
    try? store.pin(ids[0])
    reloadPanel(controller, store, panel)

    // App element identity: the same clip's target is one object until the list reloads;
    // AppKit's own row and cell elements are made anew on every query and carry no press.
    let first = axPressTargets(controller.table)
    let second = axPressTargets(controller.table)
    let firstItem = first.first { $0.target != nil }
    let sameAgain = second.first { $0.index == firstItem?.index }?.target
    let mockCells = first.flatMap { axKids($0.row) }
    let mockAgain = second.flatMap { axKids($0.row) }
    let mockRecreated = !mockCells.isEmpty && zip(mockCells, mockAgain).allSatisfy { $0 !== $1 }
    let mockPress = mockCells.contains { $0.accessibilityActionNames().contains(.press) }
    reloadPanel(controller, store, panel)
    let afterReload = axPressTargets(controller.table).first { $0.index == firstItem?.index }?.target
    record("TextPanelStale", "Press target is stable until reload, then replaced",
           firstItem?.target != nil && sameAgain === firstItem?.target && afterReload != nil && afterReload !== firstItem?.target,
           "stable=\(sameAgain === firstItem?.target) replacedOnReload=\(afterReload !== firstItem?.target)")
    record("TextPanelStale", "AppKit cell elements: re-created per query, no press of their own",
           mockRecreated && !mockPress, "recreated=\(mockRecreated) mockPress=\(mockPress)")

    // A held target, its clip deleted, the list reloaded: the row now shows another clip.
    let rows = axPressTargets(controller.table)
    let unpinnedRows = rows.filter { $0.target != nil && cellID(controller.table, $0.index) != nil && cellID(controller.table, $0.index) != ids[0] }
    let mid = unpinnedRows.count > 2 ? unpinnedRows[1] : nil
    let midID = mid.flatMap { cellID(controller.table, $0.index) }
    if let midID { try? store.delete(midID) }
    reloadPanel(controller, store, panel)
    let nowAtRow = mid.flatMap { cellID(controller.table, $0.index) }
    activations.removeAll()
    mid?.target?.accessibilityPerformAction(.press)
    record("TextPanelStale", "Held press after delete: row now holds another clip, zero activations",
           midID != nil && nowAtRow != nil && nowAtRow != midID && activations.isEmpty,
           "rowReoccupied=\(nowAtRow != nil && nowAtRow != midID) activations=\(activations.count)")

    // The same for the pinned clip.
    let pinned = axPressTargets(controller.table).first { $0.target != nil && cellID(controller.table, $0.index) == ids[0] }
    try? store.delete(ids[0])
    reloadPanel(controller, store, panel)
    activations.removeAll()
    pinned?.target?.accessibilityPerformAction(.press)
    record("TextPanelStale", "Held press after delete: pinned clip, zero activations",
           pinned?.target != nil && activations.isEmpty, "found=\(pinned?.target != nil) activations=\(activations.count)")

    // A freshly found target, not the selected row, activates only its own clip, once.
    let selected = controller.selectedItemID
    let freshRow = axPressTargets(controller.table).first {
      $0.target != nil && cellID(controller.table, $0.index) != nil && cellID(controller.table, $0.index) != selected
    }
    let freshID = freshRow.flatMap { cellID(controller.table, $0.index) }
    activations.removeAll()
    freshRow?.target?.accessibilityPerformAction(.press)
    record("TextPanelStale", "Fresh target after reload activates its own clip once",
           freshID != nil && activations == [freshID!], "activations=\(activations.count) own=\(activations.first == freshID)")
  }

  /// The last-row case runs in a child process: AppKit may raise inside its own element code
  /// when a held row index no longer exists, and a crash there must not read as a pass.
  static func runLastRowChild() -> Never {
    guard let fixture = makeStalePressFixture(count: 4), fixture.4.count == 4 else {
      print("LASTROW fixture=false"); exit(2)
    }
    let (store, folder, panel, controller, _) = fixture
    var activations = 0
    controller.onActivate = { _, _ in activations += 1 }
    let rows = axPressTargets(controller.table)
    let last = rows.last { $0.target != nil }
    let lastID = last.flatMap { cellID(controller.table, $0.index) }
    if let lastID { try? store.delete(lastID) }
    reloadPanel(controller, store, panel)
    let rowGone = last.map { $0.index >= controller.table.numberOfRows } ?? false
    last?.target?.accessibilityPerformAction(.press)
    print("LASTROW found=\(last?.target != nil) rowGone=\(rowGone) activations=\(activations)")
    fflush(stdout)
    controller.releaseWindow(); panel.close(); try? FileManager.default.removeItem(at: folder)
    exit(last?.target != nil && rowGone && activations == 0 ? 0 : 1)
  }

  static func auditTextPanelLastRowIsolated() {
    runIsolated("textLastRow", expected: "LASTROW found=true rowGone=true activations=0",
                surface: "TextPanelStale", check: "Held press after the last row is deleted (isolated)")
  }



  // MARK: - 1c. VoiceOver elements asked off the main thread (T175)

  /// What one element answered and did on the calling thread. Label, value, parent and selection
  /// are asked twice (directly and through the attribute API), so 2 means both routes answered.
  struct ThreadAnswers: Sendable, CustomStringConvertible {
    var label = 0, value = 0, parent = 0, frame = 0, selected = 0
    /// Presses and custom actions that reported success.
    var press = 0, custom = 0
    var description: String {
      "label=\(label) value=\(value) parent=\(parent) frame=\(frame) selected=\(selected) press=\(press) custom=\(custom)"
    }
  }

  /// Asks and presses `e` through every route on whatever thread this runs on: the custom actions
  /// it lists here, and `held` ones read from it earlier.
  nonisolated static func askAndPress(_ e: NSAccessibilityElement, held: [NSAccessibilityCustomAction] = [],
                                      frame: Bool = true) -> ThreadAnswers {
    var a = ThreadAnswers()
    a.label = [e.accessibilityLabel(), e.accessibilityAttributeValue(.description) as? String].compactMap { $0 }.count
    a.value = [e.accessibilityValue(), e.accessibilityAttributeValue(.value)].compactMap { $0 }.count
    a.parent = [e.accessibilityParent(), e.accessibilityAttributeValue(.parent)].compactMap { $0 }.count
    if frame { a.frame = e.accessibilityFrame() == .zero ? 0 : 1 }
    a.selected = [e.isAccessibilitySelected(), e.accessibilityAttributeValue(.selected) as? Bool ?? false].filter { $0 }.count
    a.press = e.accessibilityPerformPress() ? 1 : 0
    e.accessibilityPerformAction(.press)
    a.custom = (held + (e.accessibilityCustomActions() ?? [])).filter { $0.handler?() ?? false }.count
    return a
  }

  /// `askAndPress` on a new background thread while the main thread waits. Nil if it never returned.
  static func askAndPressInBackground(_ e: NSAccessibilityElement, held: [NSAccessibilityCustomAction] = [],
                                      frame: Bool = true) -> ThreadAnswers? {
    // Handing a main-thread element to another thread is the case under test; the main thread
    // only waits meanwhile, so nothing here is touched by two threads at once.
    nonisolated(unsafe) let element = e
    nonisolated(unsafe) let actions = held
    nonisolated(unsafe) var answers: ThreadAnswers?
    let done = DispatchSemaphore(value: 0)
    Thread {
      if !Thread.isMainThread { answers = askAndPress(element, held: actions, frame: frame) }
      done.signal()
    }.start()
    return done.wait(timeout: .now() + 20) == .success ? answers : nil
  }

  static func screenFrame(_ view: NSView) -> NSRect {
    view.window?.convertToScreen(view.convert(view.bounds, to: nil)) ?? .zero
  }

  /// Main thread, background thread, then main again on one element: the last round shows the
  /// element was still current, so the background silence isn't a stale element's.
  static func runTextOffMainChild() async -> Never {
    guard let fixture = makeStalePressFixture(count: 4), fixture.4.count == 4 else {
      print("OFFMAIN-TEXT fixture=false"); fflush(stdout); exit(2)
    }
    let (_, folder, panel, controller, _) = fixture
    var activations: [ItemID] = []
    controller.onActivate = { id, _ in activations.append(id) }
    let pick = axPressTargets(controller.table).first { cellID(controller.table, $0.index) != nil }
    guard let pick, let element = pick.target as? HistoryPressTarget, let id = cellID(controller.table, pick.index),
          let cell = controller.table.view(atColumn: 0, row: pick.index, makeIfNecessary: false) else {
      print("OFFMAIN-TEXT found=false"); fflush(stdout); exit(2)
    }
    let exact = element.accessibilityLabel() == "Use clip" && element.accessibilityParent() as? NSView === cell
      && element.accessibilityFrame() == screenFrame(cell)
    func round(_ ask: () -> ThreadAnswers?) async -> String {
      activations.removeAll()
      let answers = ask()
      try? await Task.sleep(for: .milliseconds(100)) // work handed back to the main thread counts too
      return "[\(answers?.description ?? "none") activations=\(activations.filter { $0 == id }.count)/\(activations.count)]"
    }
    let main = await round { askAndPress(element) }
    let background = await round { askAndPressInBackground(element) }
    let again = await round { askAndPress(element) }
    print("OFFMAIN-TEXT exact=\(exact) main=\(main) background=\(background) again=\(again)")
    fflush(stdout)
    controller.releaseWindow(); panel.close(); try? FileManager.default.removeItem(at: folder)
    exit(0)
  }

  /// `frame`: also ask for the frame. Unguarded, that one read ends the process off the main
  /// thread, which would hide whether Copy and More ran, so it has a case of its own.
  static func runLibraryOffMainChild(frame: Bool) async -> Never {
    let suite = "orbit-a11y-offmain-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { print("OFFMAIN-LIBRARY fixture=false"); fflush(stdout); exit(2) }
    let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-a11y-offmain-\(UUID())"))
    guard let fx = await openStaleLibrary(count: 4, settings: settings),
          let content = fx.window.contentView, let table = libraryFeedTable(content) else {
      print("OFFMAIN-LIBRARY fixture=false"); fflush(stdout); exit(2)
    }
    let calls = fx.calls
    // The selected row, so that selection has an answer to withhold.
    guard let pick = feedTargets(table).first(where: { $0.selected }), let element = pick.element as? NSAccessibilityElement,
          fx.model.items.indices.contains(pick.index),
          let cell = table.view(atColumn: 0, row: pick.index, makeIfNecessary: false) else {
      print("OFFMAIN-LIBRARY found=false"); fflush(stdout); exit(2)
    }
    let id = fx.model.items[pick.index].id
    let held = element.accessibilityCustomActions() ?? []
    let exact = !pick.label.isEmpty && !pick.label.contains(clipMarker) && pick.value.contains(clipMarker)
      && element.accessibilityParent() as? NSView === cell && element.accessibilityFrame() == screenFrame(cell)
      && held.map(\.name) == ["Copy text clip", "More actions for text clip"]
    func round(_ ask: () -> ThreadAnswers?) async -> String {
      calls.reset()
      let answers = ask()
      try? await Task.sleep(for: .milliseconds(100))
      return "[\(answers?.description ?? "none") copies=\(calls.copies.filter { $0 == id }.count)/\(calls.copies.count) "
        + "menus=\(calls.menus.filter { $0 == id }.count)/\(calls.menus.count)]"
    }
    let main = await round { askAndPress(element, frame: frame) }
    let background = await round { askAndPressInBackground(element, held: held, frame: frame) }
    let again = await round { askAndPress(element, frame: frame) }
    print("OFFMAIN-LIBRARY exact=\(exact) main=\(main) background=\(background) again=\(again)")
    fflush(stdout)
    fx.library.close()
    defaults.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: fx.folder)
    exit(0)
  }

  /// In child processes: without the guard, the background round runs AppKit code off the main
  /// thread, which may crash, and a crash must read as a failure.
  static func auditOffMainThread() {
    let silent = "label=0 value=0 parent=0 frame=0 selected=0 press=0 custom=0"
    let text = "[label=2 value=0 parent=2 frame=1 selected=0 press=1 custom=0 activations=2/2]"
    runIsolated("offMainText",
                expected: "OFFMAIN-TEXT exact=true main=\(text) background=[\(silent) activations=0/0] again=\(text)",
                surface: "TextPanelThread", check: "Use clip answers on the main thread; nothing is read or run off it (isolated)")
    for (name, frame, check) in [
      ("offMainLibrary", 0, "A feed row answers on the main thread; nothing is read or run off it (isolated)"),
      ("offMainLibraryFrame", 1, "The same with its frame, which off the main thread is zero (isolated)"),
    ] {
      let row = "[label=2 value=2 parent=2 frame=\(frame) selected=2 press=1 custom=2 copies=3/3 menus=1/1]"
      runIsolated(name, expected: "OFFMAIN-LIBRARY exact=true main=\(row) background=[\(silent) copies=0/0 menus=0/0] again=\(row)",
                  surface: "LibraryFeedThread", check: check)
    }
  }

  // MARK: - 6y. Library feed: the app-metadata forced reload (T146)

  /// A Library on its own synthetic store whose clips carry synthetic source-app IDs, so the
  /// model's real app lookup runs. The T139 stale fixture (no source IDs) is left as it is.
  static func openSourcedLibrary(count: Int, sources: [String], settings: AppSettings) async
    -> (library: LibraryWindow, store: ClipStore, folder: URL, window: NSWindow, model: LibraryViewModel, calls: StaleCalls)? {
    guard let folder = try? makeTemporaryStoreDirectory("a11y-library-metadata"),
          let store = try? ClipStore(directory: folder) else { return nil }
    for i in 0..<count {
      let snap = RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Library metadata \(clipMarker) \(i)"))])
      _ = try? store.ingest(snap, context: CaptureContext(frontmostAppBundleID: sources[i % sources.count],
                                                          now: Date(timeIntervalSince1970: 1_765_700_000 + Double(i) * 60)))
    }
    let calls = StaleCalls()
    LibraryWindow.probeMoreMenu = { id in calls.menus.append(id) }
    let library = LibraryWindow()
    library.show(store: store, settings: settings, onCopy: { id, _, _ in calls.copies.append(id) }, onStoreMutated: {}, onOpenSettings: {})
    guard let window = library.activeWindow, let model = library.activeModel else { library.close(); return nil }
    calls.model = model
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    window.setContentSize(NSSize(width: 1340, height: 820))
    _ = await eventually { model.items.count >= count }
    await settle(window)
    return (library, store, folder, window, model, calls)
  }

  /// What the forced reload saw: every visible row held (cell and buttons strongly, its AX
  /// target) at the moment the app-metadata change arrived, before and after it was forwarded.
  @MainActor final class MetadataCapture {
    var held: [(row: Int, id: ItemID, hold: HeldMore, target: FeedTarget?, label: String)] = []
    var rowsBefore = 0, rowsAfter = 0
    var preCells: [ObjectIdentifier?] = []
    var preIDs: [ItemID] = [], postIDs: [ItemID] = []
    var resolvedAtEvent = 0
    var forwardCalls = 0
  }

  /// The fresh Copy and More presses each row makes once, on `idAt(row)`, through the cell's
  /// Swift buttons and its AX target separately.
  static func freshRowsActOnce(_ table: NSTableView, _ model: LibraryViewModel, _ calls: StaleCalls) -> (ok: Bool, detail: String) {
    let targets = feedTargets(table)
    var checked = 0, bad: [String] = []
    for row in 0..<min(table.numberOfRows, model.items.count) {
      let id = model.items[row].id
      guard let held = holdMore(row: row, id: id, in: table, calls: calls) else { bad.append("row\(row):noCell"); continue }
      guard let t = targets.first(where: { $0.index == row }), t.element != nil else { bad.append("row\(row):noAX"); continue }
      calls.reset()
      _ = t.directCopy?()
      let axCopy = calls.copies == [id] && calls.menus.isEmpty
      calls.reset()
      _ = t.directMore?.handler?()
      let axMore = calls.menus == [id] && calls.copies.isEmpty
      calls.reset()
      if held.freshOnce && held.freshCopyOnce && held.freshAX == 0 && axCopy && axMore { checked += 1 } else {
        bad.append("row\(row):swift=\(held.freshOnce)/\(held.freshCopyOnce) ax=\(axCopy)/\(axMore)")
      }
    }
    return (checked > 0 && bad.isEmpty, "rows=\(checked) bad=[\(bad.joined(separator: ","))]")
  }

  static func auditLibraryFeedMetadataReload(settings: AppSettings) async {
    let firstSources = ["org.example.orbit.synthetic.alpha", "org.example.orbit.synthetic.beta"]
    let newSources = ["org.example.orbit.synthetic.gamma", "org.example.orbit.synthetic.delta"]
    guard let fx = await openSourcedLibrary(count: 6, sources: firstSources, settings: settings),
          let content = fx.window.contentView, let table = libraryFeedTable(content) else {
      record("LibraryFeedMetadata", "Fixture", false, "could not open the synthetic sourced Library")
      return
    }
    let (library, store, folder, window, model, calls) = fx
    defer { library.close(); LibraryWindow.probeMoreMenu = nil; try? FileManager.default.removeItem(at: folder) }
    // The first page's own lookups finish before anything is held.
    let firstResolved = await eventually(.seconds(5)) { firstSources.allSatisfy { model.appInfos[$0] != nil } }
    await settle(window)

    // Wrap the controller's own callback and forward every change to it unchanged. At the first
    // app-metadata change after the fresh load, hold every visible row, then forward.
    guard let original = model.onChange else {
      record("LibraryFeedMetadata", "Fixture", false, "the controller installed no model callback")
      return
    }
    var metadataEvents = 0
    var armedFor = 0
    var captures: [MetadataCapture] = []
    model.onChange = { kind in
      guard case .feedAppMetadata = kind else { original(kind); return }
      metadataEvents += 1
      guard captures.count < armedFor else { original(kind); return }
      let c = MetadataCapture()
      c.rowsBefore = table.numberOfRows
      c.preIDs = model.items.map(\.id)
      c.resolvedAtEvent = newSources.filter { model.appInfos[$0] != nil }.count
      let targets = feedTargets(table)
      for row in 0..<min(c.rowsBefore, model.items.count) {
        let id = model.items[row].id
        if let hold = holdMore(row: row, id: id, in: table, calls: calls) {
          let t = targets.first { $0.index == row }
          c.held.append((row, id, hold, t, t?.label ?? ""))
        }
      }
      c.preCells = (0..<c.rowsBefore).map { table.view(atColumn: 0, row: $0, makeIfNecessary: false).map(ObjectIdentifier.init) }
      calls.reset()
      original(kind)
      c.forwardCalls = calls.total
      calls.reset()
      captures.append(c)
    }
    defer { model.onChange = original }

    // A fresh load bringing clips from two source apps the model hasn't looked up yet.
    for (i, source) in newSources.enumerated() {
      let snap = RecordingSnapshot(changeCount: 100 + i, [(PasteboardTypes.plainText, .text("Library metadata \(clipMarker) new \(i)"))])
      _ = try? store.ingest(snap, context: CaptureContext(frontmostAppBundleID: source,
                                                          now: Date(timeIntervalSince1970: 1_765_800_000 + Double(i) * 60)))
    }
    let unresolvedBefore = newSources.filter { model.appInfos[$0] == nil }.count
    let eventsBefore = metadataEvents
    armedFor = 1
    model.reloadAll()
    let fired = await eventually(.seconds(5)) { !captures.isEmpty }
    await settle(window)

    guard let c = captures.first else {
      record("LibraryFeedMetadata", "The fresh load's app lookup reached the controller as one forced reload", false,
             "setup: no app-metadata change after the fresh load (firstResolved=\(firstResolved) unresolvedBefore=\(unresolvedBefore) events=\(metadataEvents - eventsBefore) fired=\(fired))")
      return
    }
    c.rowsAfter = table.numberOfRows
    c.postIDs = model.items.map(\.id)
    let postCells = (0..<c.rowsAfter).map { table.view(atColumn: 0, row: $0, makeIfNecessary: false).map(ObjectIdentifier.init) }
    let sameCellAtRow = zip(c.preCells, postCells).filter { $0 != nil && $0 == $1 }.count
    let newRowsListed = model.items.filter { item in newSources.contains(item.sourceApp ?? "") }.count
    let resolvedAfter = newSources.filter { model.appInfos[$0] != nil }.count
    let freshTargets = feedTargets(table)
    let labelsKept = c.held.filter { h in freshTargets.first { $0.index == h.row && c.postIDs.indices.contains(h.row) && c.postIDs[h.row] == h.id }?.label == h.label }.count
    let exercised = firstResolved && unresolvedBefore == newSources.count && c.held.count >= 4
      && c.rowsBefore == c.rowsAfter && c.preIDs == c.postIDs && newRowsListed == newSources.count
      && resolvedAfter == newSources.count && c.forwardCalls == 0
    record("LibraryFeedMetadata", "The fresh load's app lookup reached the controller as one forced reload", exercised,
           "unresolvedBefore=\(unresolvedBefore) events=\(metadataEvents - eventsBefore) resolvedAtEvent=\(c.resolvedAtEvent) resolvedAfter=\(resolvedAfter) "
             + "held=\(c.held.count) rows=\(c.rowsBefore)->\(c.rowsAfter) sameIDs=\(c.preIDs == c.postIDs) sameCellAtRow=\(sameCellAtRow)/\(c.rowsBefore) "
             + "labelsUnchanged=\(labelsKept)/\(c.held.count) forwardCalls=\(c.forwardCalls)")

    // Each held row, after a forced reload: Swift buttons and the button AX route first, then the
    // held AX target on its own (press, named actions, direct custom actions). Classified by where
    // the held cell actually is now: physically detached (in no row, not in the table) or attached
    // to a row, where it must act once on that row's current clip.
    typealias Held = (row: Int, id: ItemID, hold: HeldMore, target: FeedTarget?, label: String)
    var detachedN = 0, reusedN = 0, sameBindingN = 0
    var detachedBad: [String] = [], reusedBad: [String] = [], phases: [String] = []
    func classify(_ held: [Held], phase: String) {
      var d = 0, r = 0
      for h in held {
        let p = pressHeld(h.hold, element: nil, table: table, calls: calls)
        calls.reset()
        if let t = h.target {
          t.element?.accessibilityPerformAction(.press)
          performNamed(t, "Copy")
          performNamed(t, "More")
          _ = t.directCopy?()
          _ = t.directMore?.handler?()
        }
        let elementIDs = calls.copies + calls.menus
        calls.reset()
        guard let p, h.target?.element != nil else {
          reusedBad.append("\(phase) row\(h.row):notPressed")
          continue
        }
        let base = heldBaseOK(h.hold, p)
        if !p.inTable && p.row == nil {
          d += 1
          if !(base && p.swiftMore.isEmpty && p.swiftCopy.isEmpty && elementIDs.isEmpty) {
            detachedBad.append("\(phase) row\(h.row): \(heldDetail(h.hold, p)) elementCalls=\(elementIDs.count)")
          }
        } else if let row = p.row, p.inTable, model.items.indices.contains(row) {
          r += 1
          let current = model.items[row].id
          let changed = current != h.id
          if !changed { sameBindingN += 1 }
          let elementOK = changed ? elementIDs.isEmpty : elementIDs.allSatisfy { $0 == h.id }
          if !(base && p.swiftMore == [current] && p.swiftCopy == [current] && elementOK) {
            reusedBad.append("\(phase) row\(h.row)->\(row) changed=\(changed): \(heldDetail(h.hold, p, current: current)) elementCalls=\(elementIDs.count)")
          }
        } else {
          reusedBad.append("\(phase) row\(h.row): inTable=\(p.inTable) row=\(p.row.map(String.init) ?? "none") (unclassified)")
        }
      }
      detachedN += d
      reusedN += r
      phases.append("\(phase):held=\(held.count),detached=\(d),attached=\(r)")
    }
    classify(c.held, phase: "reload1")

    // A second fresh load (one more new source app) and its forced reload. Cells the first reload
    // set aside can come back from the table's reuse pool attached to new rows, so the first held
    // set is checked again, and the set held at the second reload too.
    let thirdSource = "org.example.orbit.synthetic.epsilon"
    let third = RecordingSnapshot(changeCount: 200, [(PasteboardTypes.plainText, .text("Library metadata \(clipMarker) third"))])
    _ = try? store.ingest(third, context: CaptureContext(frontmostAppBundleID: thirdSource,
                                                         now: Date(timeIntervalSince1970: 1_765_900_000)))
    let thirdUnresolved = model.appInfos[thirdSource] == nil
    armedFor = 2
    model.reloadAll()
    let fired2 = await eventually(.seconds(5)) { captures.count >= 2 }
    await settle(window)
    if fired2, captures.count >= 2 {
      classify(c.held, phase: "reload2-first-set")
      classify(captures[1].held, phase: "reload2-second-set")
    }
    let secondOK = fired2 && thirdUnresolved && captures.count >= 2 && captures[1].forwardCalls == 0
      && model.appInfos[thirdSource] != nil && captures[1].held.count >= 4
    record("LibraryFeedMetadata", "A second fresh load's lookup also reached the controller as a forced reload", secondOK,
           "fired=\(fired2) thirdUnresolved=\(thirdUnresolved) heldAtSecond=\(captures.count >= 2 ? captures[1].held.count : 0) "
             + "rows=\(table.numberOfRows) events=\(metadataEvents - eventsBefore)")
    if detachedN > 0 {
      record("LibraryFeedMetadata", "Held buttons physically detached by a forced reload do nothing, on any route",
             detachedBad.isEmpty, "detached=\(detachedN) \(phases.joined(separator: " ")) bad=[\(detachedBad.joined(separator: "; "))]")
    } else {
      FileHandle.standardError.write(Data("NOTE | LibraryFeedMetadata | no held cell was physically detached (\(phases.joined(separator: " "))); that case is not exercised here\n".utf8))
    }
    if reusedN > 0 {
      record("LibraryFeedMetadata", "Held buttons attached to a row after a forced reload act once on that row's current clip; old AX targets of changed bindings are inert",
             reusedBad.isEmpty, "attached=\(reusedN) sameBinding=\(sameBindingN) \(phases.joined(separator: " ")) bad=[\(reusedBad.joined(separator: "; "))]")
    } else {
      FileHandle.standardError.write(Data("NOTE | LibraryFeedMetadata | no held cell was attached to a row after either forced reload (\(phases.joined(separator: " "))); the reused case is not exercised here; unclassified=[\(reusedBad.joined(separator: "; "))]\n".utf8))
      if !reusedBad.isEmpty {
        record("LibraryFeedMetadata", "Every held row could be pressed and classified", false, reusedBad.joined(separator: "; "))
      }
    }
    let fresh = freshRowsActOnce(table, model, calls)
    record("LibraryFeedMetadata", "Fresh rows after the forced reload act once on their own clip (Swift and AX)", fresh.ok, fresh.detail)

    // Matched reopen: the same store in a new window; the reopened model looks the apps up again.
    model.onChange = original
    library.close()
    await settle(nil, passes: 3)
    library.show(store: store, settings: settings, onCopy: { id, _, _ in calls.copies.append(id) }, onStoreMutated: {}, onOpenSettings: {})
    calls.model = library.activeModel
    guard let window2 = library.activeWindow, let model2 = library.activeModel, let original2 = model2.onChange else {
      record("LibraryFeedMetadata", "Matched reopen: lookups run again and fresh rows act once", false, "setup: the Library did not reopen")
      return
    }
    window2.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    window2.setContentSize(NSSize(width: 1340, height: 820))
    var reopenEvents = 0
    let resolvedAtOpen = (firstSources + newSources).filter { model2.appInfos[$0] != nil }.count
    model2.onChange = { kind in
      if case .feedAppMetadata = kind { reopenEvents += 1 }
      original2(kind)
    }
    let reopened = await eventually(.seconds(5)) { model2.items.count >= 8 && reopenEvents > 0 }
    await settle(window2)
    model2.onChange = original2
    let resolvedReopen = (firstSources + newSources).filter { model2.appInfos[$0] != nil }.count
    guard let content2 = window2.contentView, let table2 = libraryFeedTable(content2) else {
      record("LibraryFeedMetadata", "Matched reopen: lookups run again and fresh rows act once", false, "setup: no feed table after reopen")
      return
    }
    let fresh2 = freshRowsActOnce(table2, model2, calls)
    record("LibraryFeedMetadata", "Matched reopen: lookups run again and fresh rows act once",
           reopened && reopenEvents > 0 && fresh2.ok,
           "items=\(model2.items.count) resolvedAtOpen=\(resolvedAtOpen) metadataEvents=\(reopenEvents) resolvedAfter=\(resolvedReopen) \(fresh2.detail)")
  }

  // MARK: - 6x. Library feed: held VoiceOver targets after row reuse (T130)

  /// The Library feed table (the table whose rows hold an AX cell view).
  static func libraryFeedTable(_ content: NSView) -> NSTableView? {
    allViews(content).compactMap { $0 as? NSTableView }.first { t in
      t.numberOfRows > 0 && feedTargets(t).contains { $0.element != nil && $0.directMore != nil }
    }
  }

  /// One feed row as an AX client finds it: the AppKit cell element offering AXPress (native
  /// route, with Copy/More as named actions) and the app's own cell view below it (direct
  /// custom actions).
  @MainActor struct FeedTarget {
    let index: Int
    let element: NSObject?
    let copyName: NSAccessibility.Action?
    let moreName: NSAccessibility.Action?
    let cellView: NSView?
    /// Custom actions as an AX client reads them: from the press element if it has its own,
    /// otherwise from the cell view.
    var customActions: [NSAccessibilityCustomAction] {
      if let own = (element as? NSAccessibilityElement)?.accessibilityCustomActions(), !own.isEmpty { return own }
      return cellView?.accessibilityCustomActions() ?? []
    }
    var directMore: NSAccessibilityCustomAction? { customActions.first { $0.name.hasPrefix("More") } }
    private var stop: NSAccessibilityProtocol? { (element as? NSAccessibilityElement) ?? cellView }
    var label: String { stop?.accessibilityLabel() ?? "" }
    var value: String { stop?.accessibilityValue() as? String ?? "" }
    var selected: Bool { stop?.isAccessibilitySelected() ?? false }
    /// Copy called directly: the cell's Copy custom action if it has one, else the press element's
    /// own press method (not through AppKit's attribute route).
    var directCopy: (() -> Bool)? {
      if let action = customActions.first(where: { $0.name.hasPrefix("Copy") }) { return { action.handler?() ?? false } }
      if let element = element as? NSAccessibilityElement { return { element.accessibilityPerformPress() } }
      return nil
    }
  }

  /// A named Copy/More action through the AX route: AppKit's advertised action name when the
  /// element offers one, else the element's custom action looked up by name at the moment of use.
  static func performNamed(_ t: FeedTarget?, _ prefix: String) {
    guard let t, let element = t.element else { return }
    if let name = (prefix == "Copy" ? t.copyName : t.moreName) { element.accessibilityPerformAction(name); return }
    if let e = element as? NSAccessibilityElement,
       let action = e.accessibilityCustomActions()?.first(where: { $0.name.hasPrefix(prefix) }) {
      _ = action.handler?()
    }
  }

  static func feedTargets(_ table: NSTableView) -> [FeedTarget] {
    var result: [FeedTarget] = []
    for row in axKids(table) where axRole(row) == NSAccessibility.Role.row.rawValue {
      guard let index = row.accessibilityAttributeValue(.index) as? Int else { continue }
      var element: NSObject?
      var queue = [row]
      var steps = 0
      while element == nil, !queue.isEmpty, steps < 64 {
        let k = queue.removeFirst()
        steps += 1
        if k.accessibilityActionNames().contains(.press) { element = k } else { queue += axKids(k) }
      }
      let names = element?.accessibilityActionNames() ?? []
      let cellView = element.flatMap { e in ([e] + axKids(e)).compactMap { $0 as? NSView }.first { $0.accessibilityRole() == .cell } }
      result.append(FeedTarget(index: index, element: element,
                               copyName: names.first { $0.rawValue.hasPrefix("Name:Copy") },
                               moreName: names.first { $0.rawValue.hasPrefix("Name:More") },
                               cellView: cellView))
    }
    return result
  }

  /// A Library window on its own synthetic store; copies and More menus are counted, never shown.
  static func openStaleLibrary(count: Int, settings: AppSettings) async
    -> (library: LibraryWindow, store: ClipStore, folder: URL, window: NSWindow, model: LibraryViewModel, calls: StaleCalls)? {
    guard let folder = try? makeTemporaryStoreDirectory("a11y-library-stale"),
          let store = try? ClipStore(directory: folder) else { return nil }
    for i in 0..<count {
      let snap = RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Library stale \(clipMarker) \(i)"))])
      _ = try? store.ingest(snap, context: CaptureContext(now: Date(timeIntervalSince1970: 1_765_600_000 + Double(i) * 60)))
    }
    let calls = StaleCalls()
    LibraryWindow.probeMoreMenu = { id in calls.menus.append(id) }
    let library = LibraryWindow()
    library.show(store: store, settings: settings, onCopy: { id, _, _ in calls.copies.append(id) }, onStoreMutated: {}, onOpenSettings: {})
    guard let window = library.activeWindow, let model = library.activeModel else { library.close(); return nil }
    calls.model = model
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    window.setContentSize(NSSize(width: 1340, height: 820))
    _ = await eventually { model.items.count >= count }
    await settle(window)
    return (library, store, folder, window, model, calls)
  }

  @MainActor final class StaleCalls {
    var copies: [ItemID] = []
    var menus: [ItemID] = []
    weak var model: LibraryViewModel?
    /// Which clips `press` checked, with every check taken back after it.
    func checks(_ press: () -> Void) -> [ItemID] {
      model?.marks.clear()
      press()
      defer { model?.marks.clear() }
      return model?.marks.ids ?? []
    }
    var total: Int { copies.count + menus.count }
    func reset() { copies.removeAll(); menus.removeAll() }
  }

  static func deleteAndReload(_ id: ItemID, _ store: ClipStore, _ model: LibraryViewModel, _ window: NSWindow) async {
    let before = model.items.count
    try? store.delete(id)
    model.reloadAll()
    _ = await eventually { model.items.count == before - 1 && !model.items.contains { $0.id == id } }
    await settle(window)
  }

  static func auditLibraryFeedStale(settings: AppSettings) async {
    guard let fx = await openStaleLibrary(count: 8, settings: settings),
          let content = fx.window.contentView, let table = libraryFeedTable(content) else {
      record("LibraryFeedStale", "Fixture", false, "could not open the synthetic Library")
      return
    }
    let (library, store, folder, window, model, calls) = fx
    defer { library.close(); LibraryWindow.probeMoreMenu = nil; try? FileManager.default.removeItem(at: folder) }
    func idAt(_ row: Int) -> ItemID? { model.items.indices.contains(row) ? model.items[row].id : nil }

    // Fresh discovery: Copy/More advertised; privacy-safe label, value, selection; a nonselected
    // row's press and Copy action copy exactly that clip once.
    let fresh = feedTargets(table)
    let selected = model.selectedID
    let pick = fresh.first { $0.element != nil && idAt($0.index) != nil && idAt($0.index) != selected && $0.index >= 1 }
    let pickID = pick.flatMap { idAt($0.index) }
    let label = pick?.label ?? ""
    let value = pick?.value ?? ""
    let selectedMatches = fresh.allSatisfy { t in t.element == nil || t.selected == (idAt(t.index) == selected) }
    record("LibraryFeedStale", "Fresh row: Copy and More discoverable, safe label, value, selection",
           pick?.element != nil && (pick?.moreName != nil || pick?.directMore != nil) && pick?.directCopy != nil
             && !label.isEmpty && !label.contains(clipMarker) && !value.isEmpty && selectedMatches,
           "press=\(pick?.element != nil) more=\(pick?.moreName != nil || pick?.directMore != nil) direct=\(pick?.directCopy != nil) labelSafe=\(!label.contains(clipMarker)) value=\(!value.isEmpty) selection=\(selectedMatches)")
    calls.reset()
    pick?.element?.accessibilityPerformAction(.press)
    let pressOnce = calls.copies == [pickID].compactMap { $0 } && calls.menus.isEmpty
    calls.reset()
    performNamed(pick, "Copy")
    let namedOnce = calls.copies == [pickID].compactMap { $0 } && calls.menus.isEmpty
    calls.reset()
    _ = pick?.directCopy?()
    let directOnce = calls.copies == [pickID].compactMap { $0 } && calls.menus.isEmpty
    calls.reset()
    performNamed(pick, "More")
    let namedMore = calls.menus == [pickID].compactMap { $0 } && calls.copies.isEmpty
    calls.reset()
    _ = pick?.directMore?.handler?()
    let directMore = calls.menus == [pickID].compactMap { $0 } && calls.copies.isEmpty
    record("LibraryFeedStale", "Fresh nonselected row: More opens for its own clip once (menu stubbed)",
           pickID != nil && namedMore && directMore, "namedMore=\(namedMore) directMore=\(directMore)")
    record("LibraryFeedStale", "Fresh nonselected row copies exactly its own clip once",
           pickID != nil && pressOnce && namedOnce && directOnce, "press=\(pressOnce) namedCopy=\(namedOnce) directCopy=\(directOnce)")

    // Held targets, then the clip is deleted and the list reloads: another clip takes the row.
    let held = feedTargets(table).first { $0.index == 2 }
    let heldID = idAt(2)
    let heldDirectCopy = held?.directCopy
    let heldDirectMore = held?.directMore
    let deleteHeld = holdMore(row: 2, id: heldID, in: table, calls: calls)
    // Row 7, the last of 8: deleting row 2 removes the table's last row, so this cell must leave
    // the table while its clip stays listed (one row up).
    let tailDel = feedTargets(table).first { $0.index == 7 }
    let tailDelID = idAt(7)
    let tailDelHeld = holdMore(row: 7, id: tailDelID, in: table, calls: calls)
    if let heldID { await deleteAndReload(heldID, store, model, window) }
    let reoccupied = heldID != nil && idAt(2) != nil && idAt(2) != heldID
    calls.reset()
    held?.element?.accessibilityPerformAction(.press)
    performNamed(held, "Copy")
    performNamed(held, "More")
    let nativeCalls = calls.total
    record("LibraryFeedStale", "Held native press, Copy and More after delete: zero calls (row reoccupied)",
           held?.element != nil && reoccupied && nativeCalls == 0, "reoccupied=\(reoccupied) calls=\(nativeCalls)")
    calls.reset()
    _ = heldDirectCopy?()
    _ = heldDirectMore?.handler?()
    record("LibraryFeedStale", "Held direct Copy and More actions after delete: zero calls",
           heldDirectCopy != nil && heldDirectMore != nil && calls.total == 0, "calls=\(calls.total)")
    // Live control: the held row-2 cell is rebound in place to the clip that took row 2. Its
    // buttons act once on that clip, never on the deleted one; the held element does nothing.
    let liveDel = liveRebind(deleteHeld, pressHeld(deleteHeld, element: held, table: table, calls: calls),
                             row: 2, current: idAt(2))
    record("LibraryFeedStale", "Held row-2 buttons after delete, cell rebound in place: act once on the row's new clip only",
           reoccupied && liveDel.ok, "reoccupied=\(reoccupied) \(liveDel.detail)")
    let tailDelListed = tailDelID.map { id in model.items.contains { $0.id == id } } ?? false
    let tailDelPress = pressHeld(tailDelHeld, element: tailDel, table: table, calls: calls)
    let tailDelOK = detachedOK(tailDelHeld, tailDelPress)
    record("LibraryFeedStale", "Held tail row after a middle delete, cell detached, clip still listed: More, AX and element make no call",
           tailDelListed && tailDelOK.ok, "listed=\(tailDelListed) \(tailDelOK.detail)")
    // T137 C1: the detached cell's Copy button, pressed directly in Swift while its clip is still
    // listed, must copy nothing. Judged apart from More, so a More failure alone doesn't fail it.
    let tailCopy = tailDelPress?.swiftCopy ?? []
    let tailCopyBase = detachedBase(tailDelHeld, tailDelPress)
    record("LibraryFeedStale", "Held detached tail Copy button, clip still listed: direct Swift press copies nothing",
           tailDelID != nil && tailDelListed && tailDelPress != nil && tailCopyBase && tailCopy.isEmpty,
           "listed=\(tailDelListed) state=\(tailCopyBase) swiftCopy=\(tailCopy.count) heldClip=\(tailCopy.filter { $0 == tailDelID }.count) swiftMore=\(tailDelPress?.swiftMore.count ?? -1)")

    // Cell rebind by filtering: a query that leaves one other clip in row 0.
    let held0 = feedTargets(table).first { $0.index == 0 }
    let held0ID = idAt(0)
    let filterHeld = holdMore(row: 0, id: held0ID, in: table, calls: calls)
    let held0Direct = held0?.directCopy
    let held0DirectMore = held0?.directMore
    let captured = held0ID != nil && held0?.element != nil && held0Direct != nil && held0DirectMore != nil
    // Row 6, the last of 7: the filter keeps one clip from row 3, so rows 1-6 leave the table.
    let tailFilter = feedTargets(table).first { $0.index == 6 }
    let tailFilterID = idAt(6)
    let tailFilterHeld = holdMore(row: 6, id: tailFilterID, in: table, calls: calls)
    let other = model.items.count == 7 ? model.items[3] : nil
    if let other {
      model.updateQuery(String(other.title.suffix(14)))
      _ = await eventually { model.items.first?.id == other.id && model.items.count == 1 }
      await settle(window)
    }
    let rebound = model.items.count == 1 && idAt(0) == other?.id && idAt(0) != held0ID
    let tailFilterPress = pressHeld(tailFilterHeld, element: tailFilter, table: table, calls: calls)
    calls.reset()
    held0?.element?.accessibilityPerformAction(.press)
    performNamed(held0, "Copy")
    performNamed(held0, "More")
    let filteredNative = calls.total
    calls.reset()
    _ = held0Direct?()
    _ = held0DirectMore?.handler?()
    let filteredDirect = calls.total
    let tailGone = rebound && tailFilterID != nil && tailFilterID != other?.id
    let tailFilterOK = detachedOK(tailFilterHeld, tailFilterPress)
    record("LibraryFeedStale", "Held tail row after filtering, cell detached, clip filtered out: no call on any route",
           tailGone && tailFilterOK.ok && tailFilterPress?.swiftCopy.isEmpty == true,
           "filteredOut=\(tailGone) \(tailFilterOK.detail) swiftCopy=\(tailFilterPress?.swiftCopy.count ?? -1)")
    let liveFilter = liveRebind(filterHeld, pressHeld(filterHeld, element: nil, table: table, calls: calls),
                                row: 0, current: idAt(0))
    record("LibraryFeedStale", "Held row-0 buttons after filtering, cell rebound in place: act once on the row's new clip only",
           rebound && liveFilter.ok, "rebound=\(rebound) \(liveFilter.detail)")
    record("LibraryFeedStale", "Held native and direct Copy/More after a filter rebinds the row: zero calls",
           captured && rebound && filteredNative == 0 && filteredDirect == 0,
           "captured=\(captured) rebound=\(rebound) native=\(filteredNative) direct=\(filteredDirect)")
    model.updateQuery("")
    _ = await eventually { model.items.count >= 7 }
    await settle(window)
  }

  /// A row's checkbox held together with a strong reference to its own row cell. A subview
  /// doesn't retain its superview, so holding only the button lets the cell, and with it the
  /// button's weak handler, go away: a stale press then makes zero calls whether or not the
  /// product guards it, and proves nothing (T132 finding 1).
  @MainActor final class HeldMore {
    let cell: NSView
    let button: StudyCheckbox
    /// The checkbox as VoiceOver holds it: bound to one clip, unlike the view it stands for.
    let check: NSAccessibilityElement?
    let itemID: ItemID
    /// The fresh click checked exactly this row's own clip, and copied or opened nothing.
    let freshOnce: Bool
    /// The fresh VoiceOver press on the checkbox did the same.
    let freshCopyOnce: Bool
    /// Reused views the row offers to VoiceOver as controls. Must be none: only bound elements.
    let freshAX: Int
    /// Watches the cell without keeping it; nil means the cell was released.
    weak var watch: NSView?
    init(cell: NSView, button: StudyCheckbox, check: NSAccessibilityElement?, itemID: ItemID,
         freshOnce: Bool, freshCopyOnce: Bool, freshAX: Int) {
      self.cell = cell; self.button = button; self.check = check; self.itemID = itemID
      self.freshOnce = freshOnce; self.freshCopyOnce = freshCopyOnce; self.freshAX = freshAX; watch = cell
    }
  }

  /// What a click does once it lands: the next state, then the button's own action. Not
  /// `performClick`, whose flash runs a nested event loop that can end this process's main loop.
  static func click(_ button: NSButton) {
    button.setNextState()
    _ = button.sendAction(button.action, to: button.target)
  }

  /// Holds row `row`'s cell and its checkbox, then presses it once while the row is fresh.
  /// Nil when the row, its cell or its checkbox is missing.
  static func holdMore(row: Int, id: ItemID?, in table: NSTableView, calls: StaleCalls) -> HeldMore? {
    guard let id, row >= 0, row < table.numberOfRows,
          let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false),
          let button = allViews(cell).compactMap({ $0 as? StudyCheckbox }).first else { return nil }
    let check = (cell.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.first { $0.accessibilityRole() == .checkBox }
    calls.reset()
    let clicked = calls.checks { click(button) }
    let fresh = clicked == [id] && calls.total == 0
    calls.reset()
    let pressed = calls.checks { _ = check?.accessibilityPerformPress() }
    let freshCheck = check != nil && pressed == [id] && calls.total == 0
    calls.reset()
    let offered = (cell.accessibilityChildren() ?? []).filter { $0 is NSButton || $0 is OrbitPillButton }.count
      + (button.isAccessibilityElement() ? 1 : 0)
    return HeldMore(cell: cell, button: button, check: check, itemID: id,
                    freshOnce: fresh, freshCopyOnce: freshCheck, freshAX: offered)
  }

  /// One held row pressed now, each route counted on its own, with the cell's lifetime extended:
  /// the checkbox view clicked (`swiftMore`) and pressed (`swiftCopy`), the held checkbox element,
  /// then the held clip element (press, named and custom actions).
  struct HeldPress {
    var alive = false, owns = false, inTable = false
    /// The table row whose view is this cell; nil when it is in no row.
    var row: Int?
    var swiftMore: [ItemID] = [], swiftCopy: [ItemID] = []
    /// Anything else those presses did: a copy or a menu.
    var swiftCross = 0
    var axButtons = 0, element = 0
  }

  static func pressHeld(_ held: HeldMore?, element t: FeedTarget?, table: NSTableView, calls: StaleCalls) -> HeldPress? {
    guard let held else { return nil }
    return withExtendedLifetime(held.cell) {
      var p = HeldPress()
      p.alive = held.watch != nil && held.watch === held.cell
      p.owns = held.button.isDescendant(of: held.cell) && held.check != nil
      p.inTable = held.cell.isDescendant(of: table)
      p.row = (0..<table.numberOfRows).first { table.view(atColumn: 0, row: $0, makeIfNecessary: false) === held.cell }
      calls.reset()
      p.swiftMore = calls.checks { click(held.button) }
      p.swiftCopy = calls.checks { _ = held.button.accessibilityPerformPress() }
      p.swiftCross = calls.total
      calls.reset()
      p.axButtons = calls.checks {
        _ = held.check?.accessibilityPerformPress()
        held.check?.accessibilityPerformAction(.press)
      }.count + calls.total
      calls.reset()
      if let t {
        t.element?.accessibilityPerformAction(.press)
        performNamed(t, "Copy")
        performNamed(t, "More")
        _ = t.directCopy?()
        _ = t.directMore?.handler?()
      }
      p.element = calls.total
      calls.reset()
      return p
    }
  }

  static func heldDetail(_ held: HeldMore?, _ p: HeldPress?, current: ItemID? = nil) -> String {
    guard let held, let p else { return "held=\(held != nil) pressed=\(p != nil)" }
    func split(_ ids: [ItemID]) -> String {
      let h = ids.filter { $0 == held.itemID }.count, c = current.map { cur in ids.filter { $0 == cur }.count } ?? 0
      return "\(ids.count)(heldClip=\(h) current=\(c) other=\(ids.count - h - c))"
    }
    return "fresh=\(held.freshOnce)/\(held.freshCopyOnce) freshAX=\(held.freshAX) cellAlive=\(p.alive) ownsButtons=\(p.owns) "
      + "inTable=\(p.inTable) row=\(p.row.map { "\($0)" } ?? "none") swiftMore=\(split(p.swiftMore)) "
      + "swiftCopy=\(split(p.swiftCopy)) swiftCross=\(p.swiftCross) axButtons=\(p.axButtons) element=\(p.element)"
  }

  /// Captured, fresh once on both buttons, alive and owning its buttons, the held element and
  /// the advertised AX route inert.
  static func heldBaseOK(_ held: HeldMore, _ p: HeldPress) -> Bool {
    held.freshOnce && held.freshCopyOnce && held.freshAX == 0 && p.alive && p.owns
      && p.swiftCross == 0 && p.axButtons == 0 && p.element == 0
  }

  /// Live control: the held cell is still `row`'s view, now bound to `current`, a different clip.
  /// Both buttons act exactly once, on `current`.
  static func liveRebind(_ held: HeldMore?, _ p: HeldPress?, row: Int, current: ItemID?) -> (ok: Bool, detail: String) {
    let detail = heldDetail(held, p, current: current)
    guard let held, let p, let current else { return (false, "current=\(current != nil) " + detail) }
    let ok = heldBaseOK(held, p) && p.inTable && p.row == row && current != held.itemID
      && p.swiftMore == [current] && p.swiftCopy == [current]
    return (ok, detail)
  }

  /// Detached: the held cell is alive but in no row and not in the table, and its More button
  /// opens nothing. Copy is checked by the caller.
  static func detachedOK(_ held: HeldMore?, _ p: HeldPress?) -> (ok: Bool, detail: String) {
    (detachedBase(held, p) && p?.swiftMore.isEmpty == true, heldDetail(held, p))
  }

  /// The detached state alone, whatever More and Copy did: captured and pressed, fresh once on
  /// both buttons, alive and owning its buttons, in no row and not in the table, no cross call,
  /// the advertised AX route and the held element inert.
  static func detachedBase(_ held: HeldMore?, _ p: HeldPress?) -> Bool {
    guard let held, let p else { return false }
    return heldBaseOK(held, p) && !p.inTable && p.row == nil
  }

  /// Presses a held More button after its row changed, through the Swift press (the click path)
  /// and the AX press route, with the cell's lifetime explicitly extended over the presses.
  /// Passes only when the button and cell were captured, the fresh press acted once for its own
  /// clip, the cell is still alive, owns the button and is detached from the table (in no row),
  /// and the stale presses made no call. The detail names any wrong call: More for the held
  /// (deleted or filtered-out) clip, More for another clip, or a copy.
  static func pressStaleMore(_ held: HeldMore?, table: NSTableView, calls: StaleCalls) -> (ok: Bool, calls: Int, detail: String) {
    guard let held else { return (false, 0, "held=false (no row, cell or checkbox captured)") }
    return withExtendedLifetime(held.cell) {
      let alive = held.watch != nil && held.watch === held.cell
      let owns = held.button.isDescendant(of: held.cell)
      let inRow = (0..<table.numberOfRows).contains { table.view(atColumn: 0, row: $0, makeIfNecessary: false) === held.cell }
      let detached = !held.cell.isDescendant(of: table) && !inRow
      calls.reset()
      let menus = calls.checks { click(held.button); _ = held.check?.accessibilityPerformPress() }, copies = calls.copies + calls.menus
      calls.reset()
      let heldClip = menus.filter { $0 == held.itemID }.count
      let ok = held.freshOnce && alive && owns && detached && menus.isEmpty && copies.isEmpty
      return (ok, menus.count + copies.count, "fresh=\(held.freshOnce) cellAlive=\(alive) ownsButton=\(owns) detached=\(detached) "
        + "calls=\(menus.count + copies.count) heldClipChecks=\(heldClip) otherClipChecks=\(menus.count - heldClip) copiesOrMenus=\(copies.count)")
    }
  }

  /// Child-process case: hold the last feed row, delete its clip, press. `native` presses the
  /// AppKit element; otherwise the cell's own Copy action is called directly.
  static func runLibraryLastRowChild(native: Bool) async -> Never {
    let tag = native ? "LIBLASTROW-NATIVE" : "LIBLASTROW-DIRECT"
    let suite = "orbit-a11y-isolated-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { print("\(tag) fixture=false"); exit(2) }
    defer { defaults.removePersistentDomain(forName: suite) }
    let shortcut = KeyboardShortcuts.Name("orbit-a11y-isolated-\(UUID())")
    let settings = AppSettings(defaults: defaults, shortcutName: shortcut)
    guard let fx = await openStaleLibrary(count: 4, settings: settings),
          let content = fx.window.contentView, let table = libraryFeedTable(content) else {
      print("\(tag) fixture=false"); fflush(stdout); exit(2)
    }
    let lastIndex = fx.model.items.count - 1
    let last = feedTargets(table).first { $0.index == lastIndex }
    let direct = last?.directCopy
    let directMore = last?.directMore
    let moreHeld = native ? nil : holdMore(row: lastIndex, id: fx.model.items[lastIndex].id, in: table, calls: fx.calls)
    let found = native ? last?.element != nil : (direct != nil && directMore != nil && moreHeld?.freshOnce == true)
    await deleteAndReload(fx.model.items[lastIndex].id, fx.store, fx.model, fx.window)
    let rowGone = lastIndex >= fx.model.items.count
    fx.calls.reset()
    var heldMore = ""
    var heldOK = true
    var staleCalls = 0
    if native {
      last?.element?.accessibilityPerformAction(.press)
      performNamed(last, "Copy")
      performNamed(last, "More")
    } else {
      _ = direct?()
      _ = directMore?.handler?()
      // The held More button, its cell kept alive: its calls are added to the count.
      staleCalls = fx.calls.total
      let stale = pressStaleMore(moreHeld, table: table, calls: fx.calls)
      staleCalls += stale.calls
      heldOK = stale.ok
      heldMore = " heldMore=\(stale.ok) [\(stale.detail)]"
    }
    let total = native ? fx.calls.total : staleCalls
    print("\(tag) found=\(found) rowGone=\(rowGone) calls=\(total)\(heldMore)")
    fflush(stdout)
    fx.library.close()
    try? FileManager.default.removeItem(at: fx.folder)
    exit(found && rowGone && heldOK && total == 0 ? 0 : 1)
  }

  /// Runs one case in a child process of this probe. Passes only when the child exits normally
  /// with status 0 and prints exactly `expected`; a crash, a timeout or any other line fails.
  static func runIsolated(_ caseName: String, expected: String, surface: String, check: String) {
    let (ok, detail) = isolatedOutcome(caseName, expected: expected)
    record(surface, check, ok, detail)
  }

  static func isolatedOutcome(_ caseName: String, expected: String) -> (Bool, String) {
    guard let exe = Bundle.main.executableURL else { return (false, "no executable URL") }
    let child = Process()
    child.executableURL = exe
    var env = ProcessInfo.processInfo.environment
    env["ORBIT_A11Y_ISOLATED"] = caseName
    child.environment = env
    let out = Pipe()
    child.standardOutput = out
    child.standardError = FileHandle.nullDevice
    do { try child.run() } catch { return (false, "launch failed") }
    let deadline = Date().addingTimeInterval(60)
    while child.isRunning, Date() < deadline { usleep(20_000) }
    if child.isRunning { child.terminate(); child.waitUntilExit(); return (false, "timeout") }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    let reason = child.terminationReason == .exit ? "exit" : "signal"
    let status = child.terminationStatus
    let tag = expected.split(separator: " ").first.map(String.init) ?? expected
    let tagged = lines.filter { $0.split(separator: " ").first.map(String.init) == tag }
    let ok = reason == "exit" && status == 0 && tagged == [expected]
    let line = tagged.count == 1 ? tagged[0] : "result count=\(tagged.count)"
    // Include the three intentional harness controls, even the silent child.
    FileHandle.standardError.write(Data("ISOLATED case=\(caseName) stage=run\n".utf8))
    return (ok, "\(reason)=\(status) \(line)")
  }

  /// The isolated runner itself: a child that exits 0 without the exact evidence line, or with
  /// a different one, must not pass.
  static func auditIsolatedRunner() {
    let silent = isolatedOutcome("selfTestSilent", expected: "LASTROW found=true rowGone=true activations=0")
    let wrong = isolatedOutcome("selfTestWrongLine", expected: "LASTROW found=true rowGone=true activations=0")
    let good = isolatedOutcome("selfTestGood", expected: "LASTROW found=true rowGone=true activations=0")
    record("Harness", "Isolated runner requires exit 0 and the exact evidence line",
           !silent.0 && !wrong.0 && good.0, "silent=\(silent.0) wrongLine=\(wrong.0) exact=\(good.0)")
  }


  // MARK: - 1b. Text Panel mouse reproduction (T127)

  /// Runs last: synthetic mouse events through the offscreen panel. AppKit's tracking loop
  /// leaves state behind that can end the process early, so nothing else runs after it.
  static func auditTextPanelMouse(store: ClipStore) {
    let auditPanelFrame = NSRect(x: -5000, y: -5000, width: 440, height: 420)
    let panel = OrbitPanel.make(frame: auditPanelFrame, background: .defaultStyle, edge: .right)
    let controller = TextListController(store: store)
    var activations: [(id: ItemID, flags: NSEvent.ModifierFlags)] = []
    controller.onActivate = { id, flags in activations.append((id, flags)) }
    controller.scrollView.frame = panel.contentView!.bounds
    panel.contentView!.addSubview(controller.scrollView)
    controller.reload()
    panel.contentView?.layoutSubtreeIfNeeded()
    let pinnedForHeadings = reloadWithPinnedHeading(controller, store: store)
    defer { if let pinnedForHeadings { try? store.unpin(pinnedForHeadings) } }
    let table = controller.table
    let rowCount = table.numberOfRows
    func isHeadingRow(_ row: Int) -> Bool { table.delegate?.tableView?(table, isGroupRow: row) ?? false }
    let headingRow = (0..<rowCount).first(where: isHeadingRow)
    let itemRows = (0..<rowCount).filter { !isHeadingRow($0) }
    controller.moveSelection(by: 1) // a selected clip, so a fallback would have something to paste

    // Real mouse reproduction through the window: blank space, a heading, then a valid row
    // (plain and with Option). The mouse-up is queued first so the table's tracking loop ends.
    func click(_ local: NSPoint, flags: NSEvent.ModifierFlags = []) {
      let point = table.convert(local, to: nil)
      let make = { (type: NSEvent.EventType) in
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                           pressure: type == .leftMouseDown ? 1 : 0)!
      }
      panel.postEvent(make(.leftMouseUp), atStart: false)
      table.mouseDown(with: make(.leftMouseDown)) // the panel is never ordered in, so dispatch straight to the table
      // Never leave a synthetic mouse-up queued for a later surface.
      while NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {}
    }
    let lastRect = rowCount > 0 ? table.rect(ofRow: rowCount - 1) : .zero
    let blank = NSPoint(x: lastRect.midX, y: lastRect.maxY + 40)
    let blankIsBlank = rowCount > 0 && table.bounds.contains(blank) && table.row(at: blank) == -1
    activations.removeAll()
    if blankIsBlank { click(blank) }
    record("TextPanel", "Mouse click on blank space never activates", blankIsBlank && activations.isEmpty,
           "blankReachable=\(blankIsBlank) activations=\(activations.count)")

    activations.removeAll()
    if let headingRow { click(NSPoint(x: table.rect(ofRow: headingRow).midX, y: table.rect(ofRow: headingRow).midY)) }
    record("TextPanel", "Mouse click on a heading never activates", headingRow != nil && activations.isEmpty,
           "heading=\(headingRow != nil) activations=\(activations.count)")

    func cellID(_ row: Int) -> ItemID? { (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell)?.itemID }
    let target = itemRows.count > 1 ? itemRows[1] : nil
    let targetID = target.flatMap(cellID)
    activations.removeAll()
    if let target { click(NSPoint(x: table.rect(ofRow: target).midX, y: table.rect(ofRow: target).midY)) }
    let plainOK = targetID != nil && activations.count == 1 && activations.first?.id == targetID && activations.first?.flags.contains(.option) == false
    activations.removeAll()
    if let target { click(NSPoint(x: table.rect(ofRow: target).midX, y: table.rect(ofRow: target).midY), flags: .option) }
    let optionOK = targetID != nil && activations.count == 1 && activations.first?.id == targetID && activations.first?.flags.contains(.option) == true
    record("TextPanel", "Mouse click on a row activates that clip once, with modifiers", plainOK && optionOK,
           "plain=\(plainOK) option=\(optionOK)")

    controller.releaseWindow()
    panel.close()
  }

  // MARK: - 2. Image Panel

  static func auditImagePanel(store: ClipStore, imageIDs: [ItemID]) {
    let auditPanelFrame = NSRect(x: -5000, y: -5000, width: 440, height: 420)
    let panel = OrbitPanel.make(frame: auditPanelFrame, background: .defaultStyle, edge: .left)
    panel.setAccessibilityLabel("Soltro Image History")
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

  // MARK: - 2a. Image Panel: held VoiceOver tiles (T177)

  @MainActor struct ImageFixture {
    let store: ClipStore, folder: URL, panel: NSPanel, grid: ImageGridController
    func reload() {
      grid.reload()
      settleNow()
    }
    func settleNow() {
      panel.contentView?.layoutSubtreeIfNeeded()
      grid.collectionView.layoutSubtreeIfNeeded()
    }
    func close() { grid.panelDidClose(); panel.close(); try? FileManager.default.removeItem(at: folder) }
  }

  static func addImage(_ store: ClipStore, _ i: Int) {
    let png = Synthetic.image(width: 60 + i, height: 40, format: .png, seed: UInt64(i + 7))
    _ = try? store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.png, .bytes(png))]),
                          context: CaptureContext(now: Date(timeIntervalSince1970: 1_765_600_000 + Double(i) * 60)))
  }

  static func makeImageFixture(count: Int) -> ImageFixture? {
    guard let folder = try? makeTemporaryStoreDirectory("a11y-stale-image"),
          let store = try? ClipStore(directory: folder) else { return nil }
    for i in 0..<count { addImage(store, i) }
    let auditPanelFrame = NSRect(x: -5000, y: -5000, width: 440, height: 420)
    let panel = OrbitPanel.make(frame: auditPanelFrame, background: .defaultStyle, edge: .left)
    let grid = ImageGridController(store: store, thumbnailEvictionDelay: 60)
    grid.scrollView.frame = panel.contentView!.bounds
    panel.contentView!.addSubview(grid.scrollView)
    let fx = ImageFixture(store: store, folder: folder, panel: panel, grid: grid)
    fx.reload()
    return fx
  }

  /// What AppKit lists under `o`. A collection view item answers this without declaring it.
  static func listed(_ o: NSObject) -> [NSObject] {
    let ask = NSSelectorFromString("accessibilityChildren")
    guard o.responds(to: ask) else { return [] }
    return ((o.perform(ask)?.takeUnretainedValue() as? [Any]) ?? []).compactMap { $0 as? NSObject }
  }

  /// One tile on screen: the clip it shows, and every way a client can come to hold its button.
  @MainActor struct HeldTile {
    let id: ItemID, item: ImageGridItem, label: String
    let hit: NSObject?, list: [NSObject]
    var view: NSView { item.view }
    /// The hit-tested and listed buttons, then the reused view itself.
    var all: [NSObject] { [hit].compactMap { $0 } + list + [item.view] }
  }

  static func heldTiles(_ fx: ImageFixture) -> [HeldTile] {
    var listedButtons: [ObjectIdentifier: [NSObject]] = [:] // by the item AppKit lists
    func buttons(_ o: NSObject) -> [NSObject] {
      (o as? NSAccessibilityProtocol)?.accessibilityRole() == .button ? [o] : listed(o).flatMap(buttons)
    }
    for item in listed(fx.grid.collectionView).flatMap(listed) { listedButtons[ObjectIdentifier(item)] = buttons(item) }
    let visible = fx.grid.collectionView.visibleRect
    return fx.grid.collectionView.indexPathsForVisibleItems().sorted().compactMap { path in
      guard let item = fx.grid.collectionView.item(at: path) as? ImageGridItem, let id = item.itemID,
            item.view.frame.intersects(visible) else { return nil }
      let shown = item.view.frame.intersection(visible)
      let center = item.view.superview!.convert(NSPoint(x: shown.midX, y: shown.midY), to: nil)
      return HeldTile(id: id, item: item, label: item.view.accessibilityLabel() ?? "",
                      hit: fx.panel.accessibilityHitTest(fx.panel.convertPoint(toScreen: center)) as? NSObject,
                      list: listedButtons[ObjectIdentifier(item)] ?? [])
    }
  }

  /// Presses one held object by every route it offers; true if any reported success.
  static func pressTile(_ o: NSObject) -> Bool {
    let direct = (o as? NSAccessibilityProtocol)?.accessibilityPerformPress() ?? false
    if let element = o as? NSAccessibilityElement { element.accessibilityPerformAction(.press) }
    return direct
  }

  static func auditImagePanelStalePress() {
    guard let fx = makeImageFixture(count: 40) else {
      record("ImagePanelStale", "Fixture", false, "could not build the synthetic store")
      return
    }
    defer { fx.close() }
    var activations: [ItemID] = []
    fx.grid.collectionView.onActivate = { id, _ in activations.append(id) }
    fx.grid.setSelectionActive(true)
    fx.settleNow()

    let first = heldTiles(fx)
    let bound = first.filter { tile in
      guard let hit = tile.hit, tile.list.count == 1, tile.list[0] === hit, !(hit is NSView),
            let button = hit as? NSAccessibilityElement else { return false }
      return button.accessibilityRole() == .button && button.accessibilityLabel() == tile.label && !tile.label.isEmpty
        && button.accessibilityFrame() == screenFrame(tile.view) && button.accessibilityParent() as? NSObject === tile.item
        && button.isAccessibilitySelected() == tile.item.isSelected
    }
    let selected = first.filter { ($0.hit as? NSAccessibilityProtocol)?.isAccessibilitySelected() == true }
    record("ImagePanelStale", "Hit test and tile list offer one button per clip, never the reused view",
           first.count >= 9 && bound.count == first.count && selected.count == 1 && selected.first?.id == fx.grid.selectedItemID,
           "tiles=\(first.count) bound=\(bound.count) offeredViews=\(first.filter { $0.hit is NSView || $0.list.contains { $0 is NSView } }.count) selected=\(selected.count)")

    /// Holds every tile, changes the grid, then presses: nothing may activate. `reoccupied` counts
    /// the held tiles whose view now shows another clip, so a pass is not an unchanged grid.
    func stale(_ check: String, emptied: Bool = false, change: ([HeldTile]) -> Void) {
      fx.reload()
      let held = heldTiles(fx)
      change(held)
      fx.settleNow()
      let moved = held.filter { $0.item.itemID != $0.id && (emptied || $0.item.itemID != nil) }.count
      activations.removeAll()
      let said = held.flatMap(\.all).filter(pressTile).count
      let held3 = held.allSatisfy { $0.all.count >= 3 }
      record("ImagePanelStale", check, held.count >= 9 && held3 && moved > 0 && activations.isEmpty && said == 0,
             "held=\(held.count) reoccupied=\(moved) activations=\(activations.count) saidPressed=\(said)")
    }
    stale("Held tiles after a delete and reload: nothing activates") { held in
      if let id = held.first?.id { try? fx.store.delete(id) }
      fx.grid.reload()
    }
    stale("Held tiles after a new image arrives: nothing activates") { _ in
      addImage(fx.store, 100)
      fx.grid.reloadAfterCapture(keepSelection: true)
    }
    stale("Held tiles after scrolling: nothing activates") { _ in
      for row in stride(from: 10, through: 35, by: 5) {
        fx.grid.collectionView.scrollToItems(at: [IndexPath(item: row, section: 0)], scrollPosition: .bottom)
        fx.settleNow()
      }
    }
    stale("Held tiles after a search: nothing activates") { held in
      let ids = Set(held.map(\.id))
      let found = ((try? fx.store.page(.images, limit: 100))?.items ?? []).filter { !ids.contains($0.id) }.suffix(12)
      fx.grid.showSearch(SearchResultPage(unpinned: found.map { SearchMatch(id: $0.id, title: $0.title, copiedAt: $0.lastCopiedAt) }))
    }
    let searched = heldTiles(fx)
    activations.removeAll()
    let searchedOwn = searched.filter { tile in
      activations.removeAll()
      return (tile.hit as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true && activations == [tile.id]
    }
    record("ImagePanelStale", "A fresh tile in search results activates its own clip once",
           !searched.isEmpty && searchedOwn.count == searched.count, "tiles=\(searched.count) own=\(searchedOwn.count)")
    stale("Held tiles after the panel closes: nothing activates", emptied: true) { _ in fx.grid.panelDidClose() }

    // After all of that, a tile found now still works, by either route.
    fx.reload()
    let fresh = heldTiles(fx)
    let ownOnce = fresh.filter { tile in
      ([tile.hit].compactMap { $0 } + tile.list).allSatisfy { button in
        activations.removeAll()
        guard (button as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true, activations == [tile.id] else { return false }
        activations.removeAll()
        guard let element = button as? NSAccessibilityElement else { return false }
        element.accessibilityPerformAction(.press)
        return activations == [tile.id]
      }
    }
    record("ImagePanelStale", "A fresh tile on a reused view activates its own clip once",
           fresh.count >= 9 && ownOnce.count == fresh.count, "tiles=\(fresh.count) own=\(ownOnce.count)")
  }

  static func runImageOffMainChild() async -> Never {
    guard let fx = makeImageFixture(count: 9) else { print("OFFMAIN-IMAGE fixture=false"); fflush(stdout); exit(2) }
    var activations: [ItemID] = []
    fx.grid.collectionView.onActivate = { id, _ in activations.append(id) }
    fx.grid.setSelectionActive(true)
    fx.settleNow()
    // The selected tile, so that selection has an answer to withhold.
    guard let tile = heldTiles(fx).first(where: { $0.id == fx.grid.selectedItemID }),
          let element = tile.hit as? NSAccessibilityElement else {
      print("OFFMAIN-IMAGE found=false"); fflush(stdout); exit(2)
    }
    let exact = element.accessibilityLabel() == tile.label && element.accessibilityFrame() == screenFrame(tile.view)
      && element.accessibilityParent() as? NSObject === tile.item
    func round(_ ask: () -> ThreadAnswers?) async -> String {
      activations.removeAll()
      let answers = ask()
      try? await Task.sleep(for: .milliseconds(100))
      return "[\(answers?.description ?? "none") activations=\(activations.filter { $0 == tile.id }.count)/\(activations.count)]"
    }
    let main = await round { askAndPress(element) }
    let background = await round { askAndPressInBackground(element) }
    let again = await round { askAndPress(element) }
    print("OFFMAIN-IMAGE exact=\(exact) main=\(main) background=\(background) again=\(again)")
    fflush(stdout)
    fx.close()
    exit(0)
  }

  static func auditImageOffMainThread() {
    let on = "[label=2 value=0 parent=2 frame=1 selected=2 press=1 custom=0 activations=2/2]"
    let off = "[label=0 value=0 parent=0 frame=0 selected=0 press=0 custom=0 activations=0/0]"
    runIsolated("offMainImage", expected: "OFFMAIN-IMAGE exact=true main=\(on) background=\(off) again=\(on)",
                surface: "ImagePanelThread", check: "An image tile answers on the main thread; nothing is read or run off it (isolated)")
    runIsolated("offMainTilePress", expected: "TILEVIEW-PRESS main=[yes activations=1/1] background=[no activations=0/0] again=[yes activations=1/1]",
                surface: "ImagePanelThread", check: "Pressing the tile's view off the main thread does nothing and doesn't stop the process (isolated)")
    runIsolated("offMainTileChildren", expected: "TILEVIEW-CHILDREN main=[yes activations=0/0] background=[no activations=0/0] again=[yes activations=0/0]",
                surface: "ImagePanelThread", check: "Listing a tile's children off the main thread answers nothing and doesn't stop the process (isolated)")
  }

  /// Asks one tile the two questions its own classes answer: a press on its view, or the children of
  /// its item. Called through the Objective-C runtime, as an accessibility client's request arrives.
  static func runTileViewOffMainChild(children: Bool) async -> Never {
    let tag = children ? "TILEVIEW-CHILDREN" : "TILEVIEW-PRESS"
    guard let fx = makeImageFixture(count: 9), let tile = heldTiles(fx).first else {
      print("\(tag) fixture=false"); fflush(stdout); exit(2)
    }
    var activations: [ItemID] = []
    fx.grid.collectionView.onActivate = { id, _ in activations.append(id) }
    // Off the main thread the main thread only waits, so nothing is touched by two threads at once.
    nonisolated(unsafe) let object: NSObject = children ? tile.item : tile.view
    let selector = NSSelectorFromString(children ? "accessibilityChildren" : "accessibilityPerformPress")
    guard let found = class_getMethodImplementation(type(of: object), selector) else { exit(2) }
    nonisolated(unsafe) let imp = found
    let ask: @Sendable () -> Bool = {
      if children {
        let list = unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?).self)(object, selector)
        return !((list?.takeUnretainedValue() as? [Any]) ?? []).isEmpty
      }
      return unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector)
    }
    func askInBackground() -> Bool {
      nonisolated(unsafe) var answered = false
      let done = DispatchSemaphore(value: 0)
      Thread.detachNewThread { answered = ask(); done.signal() }
      if done.wait(timeout: .now() + 10) == .timedOut { exit(3) }
      return answered
    }
    func round(background: Bool) async -> String {
      activations.removeAll()
      let answered = background ? askInBackground() : ask()
      try? await Task.sleep(for: .milliseconds(100))
      return "[\(answered ? "yes" : "no") activations=\(activations.filter { $0 == tile.id }.count)/\(activations.count)]"
    }
    let main = await round(background: false), background = await round(background: true), again = await round(background: false)
    print("\(tag) main=\(main) background=\(background) again=\(again)")
    fflush(stdout)
    fx.close()
    exit(0)
  }

  // MARK: - 2b. Views' own accessibility answers, off the main thread (T179)

  static let viewMethodPrefix = "viewMethod:"

  /// The methods the accessibility pass added to views that AppKit answers on any thread. Off the main
  /// thread each gives the empty answer; unguarded, it stops the process. One child process per method.
  static func auditViewMethodsOffMainThread() {
    let expected: [(method: String, answer: String, empty: String)] = [
      ("tile isAccessibilityElement", "true", "false"),
      ("tile accessibilityRole", "AXButton", "nil"),
      ("tile isAccessibilitySelected", "true", "false"),
      ("tile accessibilityLabel", "the clip's label", "nil"),
      ("previewImage isAccessibilityElement", "true", "false"),
      ("previewImage accessibilityRole", "AXImage", "nil"),
      ("historyCell accessibilityChildren", "children with its button", "nil"),
      ("settingsPill accessibilityValue", "the chosen title", "nil"),
    ]
    for e in expected {
      runIsolated(viewMethodPrefix + e.method, expected: "VIEWMETHOD \(e.method): main=\(e.answer) background=\(e.empty) again=\(e.answer)",
                  surface: "ViewThread", check: "\(e.method) answers on the main thread, and off it gives the empty answer (isolated)")
    }
  }

  static func runViewMethodOffMainChild(_ method: String) -> Never {
    let parts = method.split(separator: " ").map(String.init)
    var keep: [Any] = [] // what the view needs to stay alive
    var view: NSView?, button: NSObject?, text: String?
    switch parts.first {
    case "tile":
      guard let fx = makeImageFixture(count: 9) else { break }
      fx.grid.setSelectionActive(true)
      fx.settleNow()
      let tile = heldTiles(fx).first { $0.id == fx.grid.selectedItemID } // so that selection has an answer
      keep.append(fx)
      (view, text) = (tile?.view, tile?.label)
    case "previewImage":
      let preview = PreviewContentController()
      keep.append(preview)
      view = allViews(preview.view).first { typeName($0) == "ZoomableImageView" }
    case "historyCell":
      guard let fx = makeStalePressFixture(count: 4) else { break }
      keep.append(fx)
      let table = fx.3.table
      let cell = (0..<table.numberOfRows).lazy
        .compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? HistoryCell }.first { $0.pressTarget != nil }
      (view, button) = (cell, cell?.pressTarget)
    case "settingsPill":
      let suite = "orbit-a11y-viewmethod-\(UUID())"
      guard let defaults = UserDefaults(suiteName: suite) else { break }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
      defaults.removePersistentDomain(forName: suite)
      let sw = SettingsWindow()
      OrbitSettingsViewController.lastSelectedTab = .appearance
      sw.prepareWindow(settings: settings)
      sw.window?.setFrameOrigin(NSPoint(x: -5000, y: -5000))
      keep.append(sw)
      view = sw.window?.contentView.map(allViews)?.first { typeName($0) == "PillSegmentedControl" }
      text = HoverPreviewMode.current.title
    default: break
    }
    guard let view, parts.count == 2, let found = class_getMethodImplementation(type(of: view), NSSelectorFromString(parts[1])) else {
      print("VIEWMETHOD \(method): found=false"); fflush(stdout); exit(2)
    }
    // Called through the Objective-C runtime, as a client's request arrives. While the background thread
    // asks, the main thread only waits, so nothing is touched by two threads at once.
    nonisolated(unsafe) let object: NSObject = view, imp = found, ownButton = button
    let selector = NSSelectorFromString(parts[1]), returnsBool = parts[1].hasPrefix("is"), label = text
    let ask: @Sendable () -> String = {
      if returnsBool { return "\(unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector))" }
      let answer = unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?).self)(object, selector)?.takeUnretainedValue()
      switch answer {
      case nil: return "nil"
      case let string as String where string == label: return selector.description.hasSuffix("Label") ? "the clip's label" : "the chosen title"
      case let string as String where string.hasPrefix("AX"): return string
      case let list as [AnyObject] where list.count > 1 && list.last === ownButton: return "children with its button"
      default: return "something else"
      }
    }
    let main = ask()
    nonisolated(unsafe) var background = "timeout"
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread { background = ask(); done.signal() }
    _ = done.wait(timeout: .now() + 10)
    print("VIEWMETHOD \(method): main=\(main) background=\(background) again=\(ask())")
    fflush(stdout)
    withExtendedLifetime(keep) {}
    exit(0)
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
    let pausedPanel = NSApp.windows.first { $0.contentView?.accessibilityLabel() == "Soltro capture paused" }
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
    vc.show(PreviewPopover.Loaded(contents: .text("Synthetic preview \(clipMarker)"), metadata: meta, app: nil), app: nil)
    vc.view.layoutSubtreeIfNeeded()
    let textLeaks = markerLeakLabels(in: vc.view)
    record("HoverPreview", "No clip marker in AX labels (text)", textLeaks.isEmpty,
           textLeaks.isEmpty ? "0 leaks" : "leaks: \(textLeaks.joined(separator: ", "))")

    let imgBytes = Synthetic.image(width: 64, height: 48, format: .png, seed: 42)
    let cgImg = NSImage(data: imgBytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    if let cgImg {
      vc.show(PreviewPopover.Loaded(contents: .image(cgImg), metadata: meta, app: nil), app: nil)
      vc.view.layoutSubtreeIfNeeded()
      let imgLeaks = markerLeakLabels(in: vc.view)
      record("HoverPreview", "No clip marker in AX labels (image)", imgLeaks.isEmpty,
             imgLeaks.isEmpty ? "0 leaks" : "leaks: \(imgLeaks.joined(separator: ", "))")
    }
    vc.show(PreviewPopover.Loaded(contents: .unavailable, metadata: nil, app: nil), app: nil)
    let unavailableShown = allViews(vc.view).contains {
      ($0 as? NSTextField)?.stringValue == "Preview unavailable" && !$0.isHidden
    }
    record("HoverPreview", "Unavailable state", unavailableShown, unavailableShown ? "'Preview unavailable' shown" : "hidden")
  }

  // MARK: - 6. Orbit Library (Sidebar, Feed, Preview, Toast, Embedded Settings, Empty States)

  static func auditLibrary(store: ClipStore, settings: AppSettings, textID: ItemID, imageID: ItemID) async {
    let library = LibraryWindow()
    var copiedCount = 0, rowCopies: [ItemID] = []
    library.show(store: store, settings: settings, onCopy: { id, _, _ in copiedCount += 1; rowCopies.append(id) }, onStoreMutated: {}, onOpenSettings: {})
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
    // Since T130 the clip's VoiceOver stop is an element bound to the clip (role cell), the child
    // of the row's cell view; the same intent: role, safe label, value and a press that copies.
    let feedCells: [NSAccessibilityProtocol] = allViews(content).flatMap { v -> [NSAccessibilityProtocol] in
      if v.accessibilityRole() == .cell && v.isAccessibilityElement() { return [v] }
      return (v.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }.filter { $0.accessibilityRole() == .cell }
    }
    let firstCell = feedCells.first
    let cellLabel = firstCell?.accessibilityLabel() ?? ""
    let cellVal = firstCell?.accessibilityValue() as? String ?? ""
    let beforeCopy = copiedCount
    let cellPress = firstCell?.accessibilityPerformPress() ?? false
    // Every visible row: a checkbox with a name, role, value and press, and Copy and More bound to its own clip.
    var rowFaults: [String] = [], rowKinds: Set<String> = [], rowsChecked = 0
    var rowMenus: [ItemID] = []
    LibraryWindow.probeMoreMenu = { rowMenus.append($0) }
    let rowTable = allViews(content).compactMap { $0 as? NSTableView }.first { typeName($0) == "LibraryFeedTableView" }
    for row in 0..<min(rowTable?.numberOfRows ?? 0, model.items.count) {
      guard let cell = rowTable?.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
      let item = model.items[row], kind = item.panel == .images ? "image clip" : "text clip"
      let stops = (cell.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
      let clip = stops.first { $0.accessibilityRole() == .cell }, check = stops.first { $0.accessibilityRole() == .checkBox }
      let actions = clip?.accessibilityCustomActions() ?? []
      let name = check?.accessibilityLabel() ?? ""
      model.resetMarks(); rowCopies = []; rowMenus = []
      let off = check?.accessibilityValue() as? Int, pressed = check?.accessibilityPerformPress() ?? false
      let on = check?.accessibilityValue() as? Int, marked = model.marks.ids
      _ = actions.first { $0.name == "Copy \(kind)" }?.handler?()
      let copyAlone = rowCopies == [item.id] && rowMenus.isEmpty
      _ = actions.first { $0.name == "More actions for \(kind)" }?.handler?()
      let spoken = [name, clip?.accessibilityLabel() ?? ""] + actions.map(\.name)
      let ok = name.hasPrefix("Select \(kind)") && off == 0 && pressed && on == 1 && marked == [item.id]
        && copyAlone && rowCopies == [item.id] && rowMenus == [item.id] && !spoken.contains { $0.contains(clipMarker) }
      if !ok { rowFaults.append("row\(row):name=\(!name.isEmpty) value=\(off ?? -1)/\(on ?? -1) checked=\(marked.count) copy=\(rowCopies.count) more=\(rowMenus.count)") }
      rowKinds.insert(kind); rowsChecked += 1
    }
    model.resetMarks()
    LibraryWindow.probeMoreMenu = nil
    let hasKindButtons = rowFaults.isEmpty && rowsChecked >= 6 && rowKinds == ["text clip", "image clip"]
    let rowButtons = allViews(content).compactMap { $0 as? OrbitPillButton }.compactMap { $0.accessibilityLabel() }
    record("LibraryFeed", "Cell role, metadata label, value & press",
           firstCell != nil && !cellLabel.isEmpty && !cellLabel.contains(clipMarker) && !cellVal.isEmpty && cellPress && copiedCount > beforeCopy,
           "cells=\(feedCells.count) labelSafe=\(!cellLabel.contains(clipMarker)) hasValue=\(!cellVal.isEmpty) press=\(cellPress) copied=\(copiedCount > beforeCopy)")
    record("LibraryFeed", "Row checkbox, Copy and More (clip-kind, own clip, no content)",
           hasKindButtons && !rowButtons.contains(where: { $0.contains(clipMarker) }),
           "rows=\(rowsChecked) kinds=\(rowKinds.count) faults=[\(rowFaults.joined(separator: ", "))]")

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

    // Tab eligibility of the details badge and detail rows (issue 332, T140): a Tab stop only when
    // actionable and Full Keyboard Access is on, like the Library's other buttons. Clicking still
    // focuses an actionable one (first-responder support unchanged); an inert row never does.
    let catBadge = allViews(content).first {
      typeName($0) == "CategoryBadgeView" && !$0.isHiddenOrHasHiddenAncestor
        && ($0.accessibilityLabel() ?? "").contains("Show this category")
    }
    let actionDetailRow = allViews(content).first {
      typeName($0) == "PreviewDetailRowView" && !$0.isHiddenOrHasHiddenAncestor
        && $0.accessibilityRole() == .button
        && (($0.accessibilityLabel() ?? "").hasPrefix("Source URL") || ($0.accessibilityLabel() ?? "").hasPrefix("Where"))
    }
    let inertDetailRow = allViews(content).first {
      typeName($0) == "PreviewDetailRowView" && !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityRole() == .staticText
    }
    let searchBox = allViews(content).first {
      ($0 as? NSTextField)?.isEditable == true && $0.accessibilityLabel() == "Search clips"
    }
    let realFKA = NSApp.isFullKeyboardAccessEnabled
    if let badge = catBadge, let row = actionDetailRow, let inert = inertDetailRow, let search = searchBox {
      var eligible = true, walked = true, double = true
      var eligibleDetail: [String] = [], walkDetail: [String] = []
      for on in [false, true] {
        let outcome = withFullKeyboardAccess(on) { () -> (Bool, Bool, String, String) in
          let effective = NSApp.isFullKeyboardAccessEnabled
          window.recalculateKeyViewLoop()
          let can = (badge.canBecomeKeyView, row.canBecomeKeyView, inert.canBecomeKeyView)
          let accepts = (badge.acceptsFirstResponder, row.acceptsFirstResponder, inert.acceptsFirstResponder)
          let fwd = tabWalk(window, from: search, forward: true)
          let back = tabWalk(window, from: search, forward: false)
          func has(_ walk: (views: [NSView], looped: Bool), _ v: NSView) -> Bool { walk.views.contains { $0 === v } }
          let sameStops = Set(fwd.views.map(ObjectIdentifier.init)) == Set(back.views.map(ObjectIdentifier.init))
          let okEligible = effective == on && can.0 == on && can.1 == on && !can.2
            && accepts.0 && accepts.1 && !accepts.2
          let okWalk = fwd.looped && back.looped
            && has(fwd, badge) == on && has(fwd, row) == on && has(back, badge) == on && has(back, row) == on
            && !has(fwd, inert) && !has(back, inert)
          return (okEligible, okWalk,
                  "fka=\(on) effective=\(effective) badge=\(can.0) row=\(can.1) inert=\(can.2) "
                    + "accepts=\(accepts.0)/\(accepts.1)/\(accepts.2)",
                  "fka=\(on) tab=\(fwd.views.count)\(fwd.looped ? "" : "!loop") badge=\(has(fwd, badge)) row=\(has(fwd, row)) "
                    + "inert=\(has(fwd, inert)) shiftTab=\(back.views.count)\(back.looped ? "" : "!loop") "
                    + "badge=\(has(back, badge)) row=\(has(back, row)) inert=\(has(back, inert)) sameStops=\(sameStops)")
        }
        guard let outcome else { double = false; eligible = false; walked = false; break }
        eligible = eligible && outcome.0
        walked = walked && outcome.1
        eligibleDetail.append(outcome.2)
        walkDetail.append(outcome.3)
      }
      let restored = NSApp.isFullKeyboardAccessEnabled == realFKA
      record("LibraryPreview", "FKA stand-in is process-local, effective and restored", double && restored,
             "getterFound=\(double) restored=\(restored)")
      record("LibraryPreview", "Badge and detail rows are Tab stops only when actionable and FKA is on", eligible,
             eligibleDetail.joined(separator: "; "))
      record("LibraryPreview", "Tab and Shift-Tab reach the actionable badge and detail row only with FKA on", walked,
             walkDetail.joined(separator: "; "))
    } else {
      let missing = [("badge", catBadge), ("actionableRow", actionDetailRow), ("inertRow", inertDetailRow), ("search", searchBox)]
        .filter { $0.1 == nil }.map(\.0)
      record("LibraryPreview", "FKA stand-in is process-local, effective and restored", false,
             "setup: missing \(missing.joined(separator: ","))")
      record("LibraryPreview", "Badge and detail rows are Tab stops only when actionable and FKA is on", false,
             "setup: missing \(missing.joined(separator: ","))")
      record("LibraryPreview", "Tab and Shift-Tab reach the actionable badge and detail row only with FKA on", false,
             "setup: missing \(missing.joined(separator: ","))")
    }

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
      // The study's inspector: path bar, picture, details, then the actions in a row at the bottom.
      let detailsIdx = card.subviews.firstIndex(where: { sub in sub.subviews.contains(where: { typeName($0) == "CategoryBadgeView" }) })
      let copyIdx = card.subviews.firstIndex(where: { ($0 as? NSButton)?.title == "Copy" })
      if let p = pathIdx, let d = detailsIdx, let c = copyIdx {
        pathBeforeDetails = p < d && d < c
        let actionBtns = card.subviews.compactMap { $0 as? StudyButton }.filter { !$0.isHidden }
        let xs = actionBtns.map(\.frame.minX), row = actionBtns.map(\.frame.midY)
        actionsOrdered = actionBtns.count >= 6 && xs == xs.sorted() && (row.max() ?? 0) - (row.min() ?? 0) <= 3
          && ["Copy", "Save As…"].allSatisfy { title in actionBtns.contains { $0.title == title } }
      }
    }
    record("LibraryPreview", "Visual-to-AX subview order",
           pathBeforeDetails && actionsOrdered,
           "pathBeforeDetails=\(pathBeforeDetails) actionButtonsLR=\(actionsOrdered)")

    // Keyboard activation is unchanged: with FKA on, Tab reaches the badge (looked up again, so
    // the live instance) and Space on it shows its category. The detail row's action reveals a
    // file in Finder or opens a page, so it is never pressed here.
    let freshBadge = allViews(content).first {
      typeName($0) == "CategoryBadgeView" && !$0.isHiddenOrHasHiddenAncestor
        && ($0.accessibilityLabel() ?? "").contains("Show this category")
    }
    let scopeBefore = model.scope
    var badgeFocused = false
    if let badge = freshBadge, let search = searchBox {
      badgeFocused = withFullKeyboardAccess(true) { () -> Bool in
        guard window.makeFirstResponder(search) else { return false }
        for _ in 0..<150 {
          tabStep(window, forward: true)
          if focusedView(window) === badge { break }
          if focusedView(window) === search { return false }
        }
        guard window.firstResponder === badge else { return false }
        sendKey(window, code: 49, chars: " ")
        return true
      } ?? false
    }
    let activated = badgeFocused ? await eventually { model.scope != scopeBefore } : false
    record("LibraryPreview", "Space on the badge reached by Tab (FKA on) shows its category",
           freshBadge != nil && badgeFocused && activated,
           "badgeFound=\(freshBadge != nil) focusedByTab=\(badgeFocused) scopeChanged=\(activated)")
    model.selectScope(.all)
    _ = await eventually { model.scope == .all && model.items.count >= 6 }
    await settle(window, passes: 2)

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

    // 6h. Escape keeps the Library open, as on main (issue 332 keeps behavior; T140). Each case
    // focuses a real start responder, proves a key sent the same way reaches it (an arrow that
    // visibly moves something), then sends Escape as an in-process key event and compares the
    // active window's identity and its close notifications. A non-empty search still clears.
    // A missing target or an input with no effect fails the case as a setup failure.
    await auditLibraryEscape(library: library, store: store, settings: settings)
  }

  static func auditLibraryEscape(library: LibraryWindow, store: ClipStore, settings: AppSettings) async {
    FileHandle.standardError.write(Data(("NOTE | LibraryEscape | offscreen: no window becomes key (the guard makes makeKeyWindow a no-op); "
      + "keys go to window.sendEvent or the field editor in-process, not through NSApp's event dispatch, so app-level "
      + "monitors (the shortcut recorder) and a real keypress are not exercised\n").utf8))
    let closes = CloseLog()
    defer { closes.stop() }

    /// The Library open in its current window, reopened if a case closed it (a red run).
    func current() async -> (window: NSWindow, content: NSView, model: LibraryViewModel)? {
      if library.activeWindow == nil {
        library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
        guard let w = library.activeWindow, let m = library.activeModel else { return nil }
        w.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        w.setContentSize(NSSize(width: 1340, height: 820))
        guard await eventually(.seconds(3), { m.items.count >= 6 }) else { return nil }
        await settle(w)
      }
      guard let w = library.activeWindow, let c = w.contentView, let m = library.activeModel else { return nil }
      return (w, c, m)
    }
    func sectionBar(_ content: NSView) -> NSView? {
      allViews(content).first {
        $0.accessibilityRole() == .tabGroup && $0.accessibilityLabel() == "Settings sections" && !$0.isHiddenOrHasHiddenAncestor
      }
    }
    func escapeCase(_ check: String, prepare: (NSWindow, NSView, LibraryViewModel) async -> (exercised: Bool, detail: String)?) async {
      guard let lib = await current() else {
        record("LibraryEscape", check, false, "setup: the Library could not be (re)opened")
        return
      }
      guard let prepared = await prepare(lib.window, lib.content, lib.model) else {
        record("LibraryEscape", check, false, "setup: start target missing or would not take focus")
        return
      }
      let start = responderKind(lib.window.firstResponder)
      guard prepared.exercised else {
        record("LibraryEscape", check, false, "setup: start=\(start) a key sent the same way had no effect (\(prepared.detail))")
        return
      }
      let before = closes.count(lib.window)
      sendKey(lib.window, code: 53, chars: "\u{1b}")
      await settle(lib.window, passes: 3)
      let same = library.activeWindow === lib.window
      let closed = closes.count(lib.window) - before
      record("LibraryEscape", check, same && closed == 0,
             "start=\(start) \(prepared.detail) sameWindow=\(same) closeNotifications=\(closed)")
    }

    // Embedded Settings: the section bar. Right arrow moves to the next section, Left comes back.
    await escapeCase("Escape on the embedded Settings section bar keeps the Library open") { window, content, model in
      OrbitSettingsViewController.lastSelectedTab = .general
      model.openSettingsSection()
      _ = await eventually { sectionBar(content) != nil }
      await settle(window, passes: 3)
      guard let bar = sectionBar(content), window.makeFirstResponder(bar), window.firstResponder === bar else { return nil }
      let before = OrbitSettingsViewController.lastSelectedTab
      sendKey(window, code: 124, chars: "\u{F703}")
      await settle(window, passes: 3)
      let moved = OrbitSettingsViewController.lastSelectedTab != before
      guard let barAgain = sectionBar(content), window.makeFirstResponder(barAgain) else { return nil }
      sendKey(window, code: 123, chars: "\u{F702}")
      await settle(window, passes: 3)
      let back = OrbitSettingsViewController.lastSelectedTab == before
      guard let barFinal = sectionBar(content), window.makeFirstResponder(barFinal), window.firstResponder === barFinal else { return nil }
      return (moved && back, "rightArrowMoved=\(moved) leftArrowRestored=\(back)")
    }

    // The feed. Down arrow moves the selection.
    await escapeCase("Escape in the feed keeps the Library open") { window, content, model in
      model.selectSection(.library)
      _ = await eventually { model.activeSection == .library && model.items.count >= 6 }
      await settle(window, passes: 3)
      guard let feed = allViews(content).compactMap({ $0 as? NSTableView }).first(where: {
        typeName($0) == "LibraryFeedTableView" && !$0.isHiddenOrHasHiddenAncestor && $0.numberOfRows > 1
      }), window.makeFirstResponder(feed), window.firstResponder === feed else { return nil }
      if model.selectedID == nil, let first = model.items.first { model.selectItem(first) }
      let before = model.selectedID
      sendKey(window, code: 125, chars: "\u{F701}")
      let moved = await eventually { model.selectedID != before }
      guard window.firstResponder === feed else { return nil }
      return (moved, "downArrowMovedSelection=\(moved)")
    }

    // The search field, through its field editor's command (what Escape is bound to).
    for nonEmpty in [true, false] {
      let check = nonEmpty
        ? "Escape in a non-empty search clears it and keeps the Library open"
        : "Escape in an empty search keeps the Library open"
      guard let lib = await current() else {
        record("LibraryEscape", check, false, "setup: the Library could not be (re)opened")
        continue
      }
      let (window, content, model) = lib
      guard let search = allViews(content).first(where: {
        ($0 as? NSTextField)?.isEditable == true && $0.accessibilityLabel() == "Search clips"
      }) as? NSTextField, window.makeFirstResponder(search),
        let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.delegate === search
      else {
        record("LibraryEscape", check, false, "setup: search field or its field editor missing")
        continue
      }
      var typed = true
      if nonEmpty {
        editor.insertText("zz", replacementRange: NSRange(location: NSNotFound, length: 0))
        typed = await eventually { model.query == "zz" && search.stringValue == "zz" }
      } else {
        typed = search.stringValue.isEmpty && model.query.isEmpty
      }
      guard typed else {
        record("LibraryEscape", check, false,
               "setup: start=\(responderKind(editor)) query not as prepared (field=\(search.stringValue.count) chars)")
        continue
      }
      let startKind = responderKind(editor)
      let before = closes.count(window)
      editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
      await settle(window, passes: 3)
      let cleared = await eventually { search.stringValue.isEmpty && model.query.isEmpty }
      let same = library.activeWindow === window
      let closed = closes.count(window) - before
      record("LibraryEscape", check, cleared && same && closed == 0,
             "start=\(startKind) typed=\(nonEmpty) cleared=\(cleared) sameWindow=\(same) closeNotifications=\(closed)")
    }

    // Positive control: an explicit close is seen by the same observer.
    guard let lib = await current() else {
      record("LibraryEscape", "Positive control: an explicit close is observed", false, "setup: the Library could not be (re)opened")
      return
    }
    let before = closes.count(lib.window)
    lib.window.close()
    let closed = closes.count(lib.window) - before
    record("LibraryEscape", "Positive control: an explicit close is observed",
           closed == 1 && library.activeWindow == nil,
           "closeNotifications=\(closed) activeWindowNil=\(library.activeWindow == nil)")
  }

  // MARK: - 6z. Clicking a detail row or the badge leaves the keyboard with the list (T177)

  /// Puts `block` in place of an instance method, for this process only, until the result is called.
  static func standIn(_ type: AnyClass, _ selector: String, _ block: Any) -> (() -> Void)? {
    guard let method = class_getInstanceMethod(type, NSSelectorFromString(selector)) else { return nil }
    let original = method_setImplementation(method, imp_implementationWithBlock(block))
    return { method_setImplementation(method, original) }
  }

  static func auditLibraryClicksKeepFocus(settings: AppSettings) async {
    // The window says it is key, so a press is delivered as in real use. Opening a page is only counted.
    let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
    var opened = 0
    let open: @convention(block) (AnyObject, NSURL) -> Bool = { _, _ in opened += 1; return true }
    let restores = [standIn(NSWindow.self, "isKeyWindow", yes), standIn(NSWindow.self, "isMainWindow", yes),
                    standIn(NSApplication.self, "isActive", yes), standIn(NSWorkspace.self, "openURL:", open)]
    defer { restores.forEach { $0?() } }
    guard restores.allSatisfy({ $0 != nil }), let fx = await openStaleLibrary(count: 8, settings: settings),
          let content = fx.window.contentView, let table = libraryFeedTable(content) else {
      record("LibraryClicks", "Fixture", false, "setup failed")
      return
    }
    defer { fx.library.close(); try? FileManager.default.removeItem(at: fx.folder) }
    let (window, model, calls) = (fx.window, fx.model, fx.calls)
    _ = try? fx.store.ingest(
      RecordingSnapshot(changeCount: 50, [(PasteboardTypes.plainText, .text("From a page \(clipMarker)")), ("org.chromium.source-url", .text("https://example.com/page"))]),
      context: CaptureContext(frontmostAppBundleID: "com.apple.Safari", now: Date(timeIntervalSince1970: 1_765_690_000)))
    fx.library.refreshIfOpen()
    _ = await eventually { model.items.count == 9 }
    await settle(window)

    func button(_ type: String, _ label: String) -> NSView? {
      allViews(content).first {
        typeName($0) == type && !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityRole() == .button
          && ($0.accessibilityLabel() ?? "").contains(label)
      }
    }
    func mouse(_ type: NSEvent.EventType, _ point: NSPoint) {
      window.sendEvent(NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!)
    }
    /// The clip with a source page selected and the list focused, as after clicking its row.
    func start() async -> Bool {
      model.selectScope(.all)
      _ = await eventually { model.items.count == 9 }
      guard let first = model.items.first else { return false }
      model.selectItem(first)
      _ = await eventually { button("PreviewDetailRowView", "Source URL") != nil && button("CategoryBadgeView", "Show this category") != nil }
      await settle(window, passes: 6)
      calls.reset()
      opened = 0
      return window.makeFirstResponder(table) && window.firstResponder === table
    }
    // The window takes its first press as the one that activates it, so spend that on an inert row.
    _ = await start()
    if let inert = allViews(content).first(where: {
      typeName($0) == "PreviewDetailRowView" && !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityRole() == .staticText
    }) {
      let point = inert.convert(NSPoint(x: inert.bounds.midX, y: inert.bounds.midY), to: nil)
      mouse(.leftMouseDown, point)
      mouse(.leftMouseUp, point)
    }
    for (name, type, label) in [("detail row", "PreviewDetailRowView", "Source URL"), ("category badge", "CategoryBadgeView", "Show this category")] {
      for fka in [false, true] {
        let ready = await start()
        var onTarget = false, focusKept = false
        if ready, let view = button(type, label) {
          // The badge's icon covers it; without the icon the press lands on the badge itself.
          let covers = type == "CategoryBadgeView" ? view.subviews.filter { !$0.isHidden } : []
          covers.forEach { $0.isHidden = true }
          let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
          onTarget = content.superview?.hitTest(content.superview!.convert(center, from: nil)) === view
          _ = withFullKeyboardAccess(fka) {
            mouse(.leftMouseDown, center)
            mouse(.leftMouseUp, center)
          }
          focusKept = window.firstResponder === table
          covers.forEach { $0.isHidden = false }
        }
        await settle(window, passes: 8)
        let acted = type == "CategoryBadgeView" ? model.scope != .all : opened == 1
        let before = model.items.firstIndex { $0.id == model.selectedID }
        sendKey(window, code: 125)
        await settle(window, passes: 3)
        let after = model.items.firstIndex { $0.id == model.selectedID }
        let moved = before != nil && after == before! + 1
        sendKey(window, code: 36, chars: "\r")
        await settle(window, passes: 3)
        let copied = calls.copies.count == 1 && calls.copies.first == model.selectedID
        record("LibraryClicks", "A click on the \(name) keeps the list's Down and Return (FKA \(fka ? "on" : "off"))",
               ready && onTarget && acted && focusKept && moved && copied && opened <= 1,
               "ready=\(ready) onTarget=\(onTarget) clickActed=\(acted) focusKept=\(focusKept) downMoved=\(moved) "
                 + "returnCopiedOwnClip=\(copied) pagesOpened=\(opened)")
      }
    }

    // Keyboard use is unchanged: with FKA on, Tab reaches both, and Space and Return work there.
    var worked: [String] = []
    for (type, label) in [("PreviewDetailRowView", "Source URL"), ("CategoryBadgeView", "Show this category")] {
      for (key, code) in [("Space", UInt16(49)), ("Return", 36)] {
        guard await start(), let view = button(type, label) else { continue }
        withFullKeyboardAccess(true) {
          window.recalculateKeyViewLoop()
          for _ in 0..<150 where focusedView(window) !== view { tabStep(window, forward: true) }
          if window.firstResponder === view { sendKey(window, code: code, chars: code == 49 ? " " : "\r") }
        }
        await settle(window, passes: 4)
        if type == "CategoryBadgeView" ? model.scope != .all : opened == 1 { worked.append("\(key) on \(label)") }
      }
    }
    record("LibraryClicks", "With FKA on, Tab still reaches the row and the badge, and Space and Return work", worked.count == 4,
           "worked=\(worked.count)/4")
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
        await auditDesignTiles(window)
        if let liveRoot = window.contentView,
           let picker = allViews(liveRoot).first(where: { $0.accessibilityRole() == .radioGroup && $0.accessibilityLabel() == "Hover preview" }) {
          hoverPickerValueOK = !((picker.accessibilityValue() as? String) ?? "").isEmpty
        }
      case .history:
        // Test focus preservation across rebuildTabContent() when committing a NumericField edit.
        if let liveRoot = window.contentView,
           let field = allViews(liveRoot).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.accessibilityLabel() == "Clips to keep, without pinned (100 to 100,000)" }) {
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
            focusPreservedOnRebuild = afterField?.accessibilityLabel() == "Clips to keep, without pinned (100 to 100,000)"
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
    record("SettingsWindow", "Hover preview radioGroup value", hoverPickerValueOK,
           hoverPickerValueOK ? "exposes selected title" : "accessibilityValue is nil")
    record("SettingsWindow", "Focus preserved across rebuild", focusPreservedOnRebuild,
           focusPreservedOnRebuild ? "focus restored to edited numeric field" : "focus dropped on rebuildTabContent()")
    record("SettingsWindow", "Export & Filter visual-to-AX order", exportOrderOK && filterOrderOK,
           "exportOrder=\(exportOrderOK) filterOrder=\(filterOrderOK)")
    record("SettingsWindow", "Disambiguated Export & Filter buttons", exportDisambiguated && filterDisambiguated,
           "exportUnique=\(exportDisambiguated) filterUnique=\(filterDisambiguated)")

    // Escape keeps the standalone Settings window open, as on main (issue 332; T140). Start on the
    // Appearance section's Hover preview group: Right arrow changes its choice and Left restores it,
    // which proves keys sent this way reach it. Then an in-process Escape, compared by the
    // window's identity and its close notifications. An explicit close is the positive control.
    let closes = CloseLog()
    defer { closes.stop() }
    func hoverPicker() -> NSView? {
      guard let root = sw.window?.contentView else { return nil }
      return allViews(root).first {
        $0.accessibilityRole() == .radioGroup && $0.accessibilityLabel() == "Hover preview" && !$0.isHiddenOrHasHiddenAncestor
      }
    }
    (window.contentViewController as? OrbitSettingsViewController)?.select(.appearance)
    await settle(window, passes: 4)
    var escapeOK = false
    var escapeDetail = "setup: Hover preview group missing or would not take focus"
    if let picker = hoverPicker(), window.makeFirstResponder(picker), window.firstResponder === picker {
      let before = picker.accessibilityValue() as? String
      sendKey(window, code: 124, chars: "\u{F703}")
      await settle(window, passes: 3)
      let changed = (hoverPicker()?.accessibilityValue() as? String) != before
      if let again = hoverPicker(), window.makeFirstResponder(again) { sendKey(window, code: 123, chars: "\u{F702}") }
      await settle(window, passes: 3)
      let restored = (hoverPicker()?.accessibilityValue() as? String) == before
      if let start = hoverPicker(), window.makeFirstResponder(start), window.firstResponder === start, changed, restored {
        let startKind = responderKind(window.firstResponder)
        let count = closes.count(window)
        sendKey(window, code: 53, chars: "\u{1b}")
        await settle(window, passes: 3)
        let same = sw.window === window
        let closed = closes.count(window) - count
        escapeOK = same && closed == 0
        escapeDetail = "start=\(startKind) rightArrowChanged=\(changed) leftArrowRestored=\(restored) "
          + "sameWindow=\(same) closeNotifications=\(closed)"
      } else {
        escapeDetail = "setup: a key sent the same way had no effect (changed=\(changed) restored=\(restored))"
      }
    }
    record("SettingsWindow", "Escape on the Hover preview group keeps the window open", escapeOK, escapeDetail)

    // Independent of the Escape result: a window a red run closed is prepared again first.
    let reopened = sw.window == nil
    if reopened {
      sw.prepareWindow(settings: settings)
      sw.window?.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    }
    if let open = sw.window {
      let count = closes.count(open)
      open.close()
      let closed = closes.count(open) - count
      record("SettingsWindow", "Positive control: an explicit close is observed", closed == 1 && sw.window == nil,
             "closeNotifications=\(closed) windowNil=\(sw.window == nil) reopenedFirst=\(reopened)")
    } else {
      record("SettingsWindow", "Positive control: an explicit close is observed", false,
             "setup: the window could not be prepared again")
    }
  }

  // MARK: - 7a. Design tiles keep main's keyboard behaviour (owner decision, T177)

  /// Full Keyboard Access off: Tab skips the tiles. On: each of the seven is a stop. Space or Return
  /// picks the focused one and arrows do nothing. The group around them is for VoiceOver only.
  static func auditDesignTiles(_ window: NSWindow) async {
    func shown() -> [NSView] { window.contentView.map(allViews)?.filter { !$0.isHiddenOrHasHiddenAncestor } ?? [] }
    func tiles() -> [NSView] { shown().filter { typeName($0) == "DesignTileView" } }
    func group() -> NSView? { shown().first { $0.accessibilityRole() == .radioGroup && $0.accessibilityLabel() == "Design" } }
    func hoverPicker() -> NSView? { shown().first { $0.accessibilityRole() == .radioGroup && $0.accessibilityLabel() == "Hover preview" } }
    func tile(_ design: LibraryDesign) -> NSView? {
      tiles().first { ($0.accessibilityLabel() ?? "").hasPrefix("\(design.displayName) design,") }
    }
    func stops(fka: Bool) -> (tiles: Int, group: Bool, looped: Bool, inOrder: Bool) {
      withFullKeyboardAccess(fka) {
        window.recalculateKeyViewLoop()
        guard let start = hoverPicker() else { return (-1, false, false, false) }
        let walk = tabWalk(window, from: start, forward: true)
        let reached = walk.views.filter { typeName($0) == "DesignTileView" }
        return (reached.count, walk.views.contains { $0 === group() }, walk.looped, reached == tiles())
      } ?? (-1, false, false, false)
    }
    let startDesign = LibraryTheme.current.design
    LibraryTheme.select(.graphite, persist: false)
    await settle(window, passes: 3)
    let off = stops(fka: false), on = stops(fka: true)
    record("SettingsDesign", "Tab skips the Design tiles with FKA off",
           off.tiles == 0 && !off.group && off.looped, "tiles=\(off.tiles) group=\(off.group) looped=\(off.looped)")
    let names = Set(LibraryDesign.allCases.map(\.displayName))
    let wanted: Set = ["Classic", "Graphite", "Paper", "Slate", "Harbor", "Frosted", "macOS"]
    let named = names == wanted && wanted.allSatisfy { name in tiles().contains { ($0.accessibilityLabel() ?? "").hasPrefix("\(name) design,") } }
    record("SettingsDesign", "Tab stops on each of the seven Design tiles with FKA on",
           on.tiles == 7 && named && !on.group && on.looped && on.inOrder,
           "tiles=\(on.tiles) named=\(named) group=\(on.group) looped=\(on.looped) visualOrder=\(on.inOrder)")

    var arrowsStill = 0
    for design in LibraryDesign.allCases {
      guard let view = tile(design), window.makeFirstResponder(view), window.firstResponder === view else { continue }
      for code: UInt16 in [123, 124, 125, 126] { sendKey(window, code: code) }
      if LibraryTheme.current.design == .graphite, window.firstResponder === view { arrowsStill += 1 }
    }
    var switched = 0
    for code: UInt16 in [123, 124, 125, 126] {
      LibraryTheme.select(.slate, persist: false)
      await settle(window, passes: 2)
      if let group = group(), window.makeFirstResponder(group) { sendKey(window, code: code) }
      if LibraryTheme.current.design != .slate { switched += 1 }
    }
    LibraryTheme.select(.graphite, persist: false)
    await settle(window, passes: 2)
    record("SettingsDesign", "Arrow keys do nothing on the Design tiles or their group",
           arrowsStill == 7 && switched == 0, "unchangedTiles=\(arrowsStill)/7 arrowsThatSwitchedInGroup=\(switched)")

    var picked: [String] = []
    for (design, code) in [(LibraryDesign.paper, UInt16(49)), (.slate, 36), (.harbor, 76)] {
      // Reached by Tab, as a user would.
      withFullKeyboardAccess(true) {
        window.recalculateKeyViewLoop()
        guard let view = tile(design), let start = hoverPicker(), window.makeFirstResponder(start) else { return }
        for _ in 0..<40 where focusedView(window) !== view { tabStep(window, forward: true) }
        if window.firstResponder === view { sendKey(window, code: code, chars: code == 49 ? " " : "\r") }
      }
      await settle(window, passes: 3)
      if LibraryTheme.current.design == design { picked.append(design.displayName) }
    }
    record("SettingsDesign", "Space, Return and Enter pick the Design tile reached by Tab", picked.count == 3, "picked=\(picked)")

    LibraryTheme.select(.graphite, persist: false)
    await settle(window, passes: 3)
    let navigating = KeyboardFocusCue.isKeyboardNavigating
    KeyboardFocusCue.setNavigating(true)
    let ringed = tiles().filter { $0.focusRingMaskBounds == $0.bounds && !$0.bounds.isEmpty }.count
    KeyboardFocusCue.setNavigating(false)
    let bare = tiles().filter { $0.focusRingMaskBounds == .zero }.count
    KeyboardFocusCue.setNavigating(navigating)
    record("SettingsDesign", "Each Design tile draws its own focus ring, only during keyboard navigation",
           ringed == 7 && bare == 7, "ringed=\(ringed) bareAfterMouse=\(bare)")
    record("SettingsDesign", "The Design group names itself to VoiceOver and takes no focus",
           group()?.accessibilityValue() as? String == LibraryDesign.graphite.displayName
             && group()?.acceptsFirstResponder == false && group()?.canBecomeKeyView == false,
           "value=\(group()?.accessibilityValue() as? String ?? "nil") focusable=\(group()?.acceptsFirstResponder ?? true)")
    LibraryTheme.select(startDesign, persist: false)
    await settle(window, passes: 2)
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

  // MARK: - 9a. The shortcut recorder stops recording once its shortcut changes (T179)

  /// Stands in for NSEvent's local monitors, which is how the recorder listens, so that a key can be
  /// handed to the live ones first, as NSApplication does. Nothing is installed in the real event stream.
  @MainActor final class KeyMonitors {
    private final class Monitor: NSObject {
      let handle: (NSEvent) -> NSEvent?
      init(_ handle: @escaping (NSEvent) -> NSEvent?) { self.handle = handle }
    }
    private var live: [Monitor] = []
    private var restore: [() -> Void] = []

    init?() {
      let add: @convention(block) (AnyObject, UInt64, @escaping @convention(block) (NSEvent) -> NSEvent?) -> AnyObject = {
        [weak self] _, _, handle in
        let monitor = Monitor(handle)
        MainActor.assumeIsolated { self?.live.append(monitor) }
        return monitor
      }
      let remove: @convention(block) (AnyObject, AnyObject) -> Void = { [weak self] _, token in
        let id = ObjectIdentifier(token)
        MainActor.assumeIsolated { self?.live.removeAll { ObjectIdentifier($0) == id } }
      }
      for (name, block) in [("addLocalMonitorForEventsMatchingMask:handler:", add as Any), ("removeMonitor:", remove as Any)] {
        guard let method = class_getClassMethod(NSEvent.self, NSSelectorFromString(name)) else { stop(); return nil }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        restore.append { method_setImplementation(method, original) }
      }
      // Delete clicks the recorder's clear button, and NSButtonCell then waits for a real event. Once
      // AppKit has read real events, the next one can end this probe early with exit code 0.
      let noEvent: @convention(block) (AnyObject, UInt64, AnyObject?, AnyObject?, Bool) -> AnyObject? = { _, _, _, _, _ in nil }
      guard let undo = standIn(NSApplication.self, "nextEventMatchingMask:untilDate:inMode:dequeue:", noEvent) else { stop(); return nil }
      restore.append(undo)
    }
    func stop() {
      restore.forEach { $0() }
      restore = []
    }

    /// Sends one key to `window`. True when a monitor kept it, so the window never saw it.
    func swallows(_ window: NSWindow, _ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
      var event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
        isARepeat: false, keyCode: code)
      for monitor in live { event = event.flatMap(monitor.handle) }
      guard let event else { return true }
      if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
      return false
    }
  }

  /// A new shortcut, Delete and a rejected shortcut each end recording at once, so Orbit's global
  /// shortcuts work again and the next keys do their normal job. Uses a shortcut name and
  /// preferences made for this check only.
  static func auditShortcutRecordingEnds(store: ClipStore) async {
    guard let keys = KeyMonitors() else {
      record("ShortcutRecording", "Fixture", false, "NSEvent's monitor methods were not found")
      return
    }
    defer { keys.stop() }
    // The recorder says when it starts and stops; Orbit's global shortcuts are paused in between.
    var recording = false
    let token = NotificationCenter.default.addObserver(
      forName: Notification.Name("KeyboardShortcuts_recorderActiveStatusDidChange"), object: nil, queue: nil
    ) { note in
      let on = note.userInfo?["isActive"] as? Bool ?? false
      MainActor.assumeIsolated { recording = on }
    }
    defer { NotificationCenter.default.removeObserver(token) }
    let savedTab = OrbitSettingsViewController.lastSelectedTab
    defer { OrbitSettingsViewController.lastSelectedTab = savedTab }

    typealias Shortcut = KeyboardShortcuts.Shortcut
    let combo: NSEvent.ModifierFlags = [.control, .option, .command]
    let j = Shortcut(.j, modifiers: combo), k = Shortcut(.k, modifiers: combo)
    let cases: [(name: String, code: UInt16, chars: String, flags: NSEvent.ModifierFlags, saved: Shortcut?, notice: Bool)] = [
      ("a new shortcut", 38, "j", combo, j, false),
      ("Delete", 51, "\u{7f}", [], nil, false),
      ("a rejected shortcut", 106, "\u{F713}", .function, k, true), // F16 alone: Orbit needs Command or Control
    ]
    for embedded in [false, true] {
      for c in cases {
        let place = embedded ? "Library's Settings page" : "Settings window"
        let check = "Recording ends after \(c.name), and the next keys do their normal job (\(place))"
        let suite = "orbit-a11y-recorder-\(UUID())"
        let name = KeyboardShortcuts.Name("orbit-a11y-recorder-\(UUID())")
        guard let defaults = UserDefaults(suiteName: suite) else { continue }
        KeyboardShortcuts.setShortcut(k, for: name)
        defer {
          defaults.removePersistentDomain(forName: suite)
          KeyboardShortcuts.reset(name)
        }
        let settings = AppSettings(defaults: defaults, shortcutName: name)
        OrbitSettingsViewController.lastSelectedTab = .general
        let sw = SettingsWindow(), library = LibraryWindow()
        if embedded {
          library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
          library.activeModel?.openSettingsSection()
        } else {
          sw.prepareWindow(settings: settings)
        }
        guard let window = embedded ? library.activeWindow : sw.window else {
          record("ShortcutRecording", check, false, "no window")
          continue
        }
        defer { embedded ? library.close() : window.close() }
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        await settle(window, passes: 3)
        recording = false
        guard let content = window.contentView,
              let recorder = allViews(content).first(where: { typeName($0) == "RecorderCocoa" }),
              window.makeFirstResponder(recorder) else {
          record("ShortcutRecording", check, false, "no recorder to focus")
          continue
        }
        await settle(window, passes: 2)
        let started = recording
        let heard = keys.swallows(window, c.code, c.chars, c.flags)
        let endedAtOnce = !recording
        await settle(window, passes: 3)
        let saved = KeyboardShortcuts.getShortcut(for: name)
        let notice = settings.shortcutNotice != nil
        let againKept = keys.swallows(window, 38, "j", combo)
        await settle(window, passes: 3)
        let commandTwoKept = keys.swallows(window, 19, "2", .command)
        await settle(window, passes: 3)
        let unchanged = KeyboardShortcuts.getShortcut(for: name) == saved
        let appearance = OrbitSettingsViewController.lastSelectedTab == .appearance
        record("ShortcutRecording", check,
               started && heard && endedAtOnce && saved == c.saved && notice == c.notice && !againKept && !commandTwoKept
                 && !recording && unchanged && appearance,
               "started=\(started) heard=\(heard) endedAtOnce=\(endedAtOnce) savedRight=\(saved == c.saved) notice=\(notice) "
                 + "nextShortcutKept=\(againKept) commandTwoKept=\(commandTwoKept) recordingAfter=\(recording) "
                 + "savedUnchanged=\(unchanged) appearanceOpened=\(appearance)")
      }
    }
  }

  // MARK: - 9b. Where focus goes when a Settings page is built again (T179)

  /// As on main, a switch or button used by keyboard gives up focus when its page is built again, so
  /// the next Space does nothing; so does a field when the window is resized. A field keeps its focus
  /// when a switch is clicked (an accepted difference from main).
  static func auditFocusAfterSettingsRebuild(store: ClipStore) async {
    let savedTab = OrbitSettingsViewController.lastSelectedTab, savedDesign = LibraryTheme.current.design
    defer {
      OrbitSettingsViewController.lastSelectedTab = savedTab
      LibraryTheme.select(savedDesign, persist: false)
    }
    for embedded in [false, true] {
      let place = embedded ? "Library's Settings page" : "Settings window"
      let suite = "orbit-a11y-focus-\(UUID())"
      let name = KeyboardShortcuts.Name("orbit-a11y-focus-\(UUID())")
      guard let defaults = UserDefaults(suiteName: suite) else { continue }
      defer {
        defaults.removePersistentDomain(forName: suite)
        KeyboardShortcuts.reset(name)
      }
      let settings = AppSettings(defaults: defaults, shortcutName: name)
      let sw = SettingsWindow(), library = LibraryWindow()
      /// The page opened afresh at `tab` with one control focused, or none.
      func open(_ tab: OrbitSettingsViewController.Tab, focus label: String?) async -> (window: NSWindow, control: NSView?)? {
        embedded ? library.close() : sw.window?.close()
        OrbitSettingsViewController.lastSelectedTab = tab
        if embedded {
          library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
          library.activeModel?.openSettingsSection()
        } else {
          sw.prepareWindow(settings: settings)
        }
        guard let window = embedded ? library.activeWindow : sw.window else { return nil }
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.setContentSize(embedded ? NSSize(width: 1340, height: 820) : NSSize(width: 640, height: 560))
        await settle(window, passes: 3)
        window.makeFirstResponder(nil)
        guard let label else { return (window, nil) }
        guard let found = control(label, in: window), window.makeFirstResponder(found), focusedView(window) === found else { return nil }
        return (window, found)
      }
      func control(_ label: String, in window: NSWindow) -> NSView? {
        (window.contentView.map(allViews) ?? []).first {
          $0.accessibilityLabel() == label && $0.acceptsFirstResponder && !$0.isHiddenOrHasHiddenAncestor
        }
      }
      let expiry = "Expire older unpinned items", add = "Add ignore regex rule", number = "Clips to keep, without pinned (100 to 100,000)"

      settings.values.expireAfterDays = nil
      var switchOK = false, switchDetail = "setup: no switch to focus"
      // The sheet counts in the store of these settings: one of their own, so the other audits' store keeps its limits.
      let counted = try? ClipStore(directory: makeTemporaryStoreDirectory("a11y-expiry")), hover = HoverInteraction(onLeave: {})
      if let counted { settings.connect(store: counted, hover: hover) }
      defer { withExtendedLifetime((counted, hover)) {} }
      var said = "nothing"
      var asking: NSPanel?, answered: (() -> Void)?
      let begin = ExpirySheet.begin, finish = ExpirySheet.finish
      ExpirySheet.begin = { _, panel, done in asking = panel; answered = done }
      ExpirySheet.finish = { _, panel in
        guard panel === asking else { return }
        let done = answered
        (asking, answered) = (nil, nil)
        done?()
      }
      defer { (ExpirySheet.begin, ExpirySheet.finish) = (begin, finish) }
      if let (window, toggle) = await open(.history, focus: expiry) {
        /// The sheet that asks for the days, once it has counted; nil if a part has no name or role.
        func sheet() async -> (cancel: NSView, turnOn: NSView)? {
          for _ in 0..<40 {
            await settle(window, passes: 1)
            let parts = (asking?.contentView.map(allViews) ?? []).filter { !$0.isHiddenOrHasHiddenAncestor }
            said = parts.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " / ")
            func part(_ role: NSAccessibility.Role, _ fits: (NSView) -> Bool) -> NSView? {
              // VoiceOver meets a text field as its cell.
              parts.first { (($0 as? NSTextField)?.cell?.accessibilityRole() ?? $0.accessibilityRole()) == role && fits($0) }
            }
            guard let field = part(.textField, { ($0 as? NSTextField)?.cell?.accessibilityLabel() == "Keep items for (days)" }), field.accessibilityValue() as? String == "30",
                  part(.staticText, { ($0.accessibilityValue() as? String)?.contains("older than that") == true }) != nil,
                  let cancel = part(.button, { $0.accessibilityLabel() == "Cancel" }),
                  let turnOn = part(.button, { $0.accessibilityLabel() == "Turn On" && $0.isAccessibilityEnabled() }) else {
              try? await Task.sleep(for: .milliseconds(25))
              continue
            }
            return (cancel, turnOn)
          }
          return nil
        }
        (toggle as? NSSwitch)?.performClick(nil) // what Space does on a focused switch
        let first = await sheet()
        let waits = settings.values.expireAfterDays == nil
        _ = first?.cancel.accessibilityPerformPress()
        await settle(window, passes: 2)
        let cancelled = asking == nil && settings.values.expireAfterDays == nil
        let again = control(expiry, in: window) as? NSSwitch
        let shownOff = again?.state == .off
        if let again { window.makeFirstResponder(again) }
        again?.performClick(nil)
        let second = await sheet()
        _ = second?.turnOn.accessibilityPerformPress()
        await settle(window, passes: 2)
        let asked = first != nil && waits && cancelled && shownOff && second != nil && asking == nil
        let on = settings.values.expireAfterDays != nil, loose = window.firstResponder === window
        (focusedView(window) as? NSSwitch)?.performClick(nil)
        await settle(window, passes: 2)
        switchOK = asked && on && loose && settings.values.expireAfterDays != nil
        switchDetail = "sheet=\(first != nil) said=\(said) waits=\(waits) cancelLeavesOff=\(cancelled && shownOff) sheetAgain=\(second != nil) turnedOn=\(on) focus=\(responderKind(window.firstResponder)) stillOnAfterNextSpace=\(settings.values.expireAfterDays != nil)"
      }
      record("SettingsFocus", "A switch used by keyboard isn't flipped back by the next Space (\(place))", switchOK, switchDetail)

      var buttonOK = false, buttonDetail = "setup: no button to focus"
      if let (window, _) = await open(.filters, focus: add),
         let field = control("Ignore regex rule", in: window) as? NSTextField {
        field.stringValue = "synthetic-rule"
        sendKey(window, code: 49, chars: " ")
        await settle(window, passes: 2)
        let added = settings.values.regexRules == ["synthetic-rule"]
        buttonOK = added && window.firstResponder === window
        buttonDetail = "added=\(added) focus=\(responderKind(window.firstResponder))"
      }
      record("SettingsFocus", "A button used by keyboard gives up focus with its page (\(place))", buttonOK, buttonDetail)

      var resizeOK = false, resizeDetail = "setup: no field to focus"
      if let (window, field) = await open(.history, focus: number) {
        window.setContentSize(embedded ? NSSize(width: 1000, height: 820) : NSSize(width: 560, height: 560))
        await settle(window, passes: 2)
        let rebuilt = field?.window == nil
        resizeOK = rebuilt && window.firstResponder === window
        resizeDetail = "rebuilt=\(rebuilt) focus=\(responderKind(window.firstResponder))"
      }
      record("SettingsFocus", "Resizing the window ends editing in a field (\(place))", resizeOK, resizeDetail)

      var fieldOK = false, fieldDetail = "setup: no field to focus"
      if let (window, field) = await open(.history, focus: number) {
        (control(expiry, in: window) as? NSSwitch)?.performClick(nil)
        await settle(window, passes: 2)
        fieldOK = field?.window == nil && focusedView(window)?.accessibilityLabel() == number
        fieldDetail = "rebuilt=\(field?.window == nil) focus=\(responderKind(window.firstResponder))"
      }
      record("SettingsFocus", "A field keeps its focus when a switch is clicked (\(place))", fieldOK, fieldDetail)

      if !embedded { // the Library focuses its sidebar then, as on main
        LibraryTheme.select(.slate, persist: false)
        var lookOK = false, lookDetail = "setup: no window"
        // AppKit focuses a first control only in a key window, which no offscreen window is. In a window
        // at its first size main keeps that focus; once resized, building the page again drops it.
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        let restoreKey = standIn(NSWindow.self, "isKeyWindow", yes)
        defer { restoreKey?() }
        if let (window, _) = await open(.appearance, focus: nil) {
          window.orderFront(nil)
          window.setContentSize(NSSize(width: 640, height: 900))
          await settle(window, passes: 2)
          window.makeFirstResponder(nil)
          let old = window.contentViewController
          LibraryTheme.select(.harbor, persist: false)
          await settle(window, passes: 3)
          let rebuilt = window.contentViewController !== old
          lookOK = rebuilt && window.firstResponder === window
          lookDetail = "rebuilt=\(rebuilt) focus=\(responderKind(window.firstResponder))"
        }
        record("SettingsFocus", "In a resized window with nothing focused, a new look focuses nothing (\(place))", lookOK, lookDetail)
      }
      embedded ? library.close() : sw.window?.close()
    }
  }

  // MARK: - 10. All 7 Designs in Light and Dark Appearances + Display Accessibility Options

  /// A display option changes while someone is typing in Settings (T177): every field keeps its
  /// text, cursor and focus, nothing half-typed is saved, and the window still shows the new look.
  static func auditDisplayOptionsWhileTyping(store: ClipStore, settings: AppSettings) async {
    func change() {
      NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    func field(_ window: NSWindow, _ label: String) -> NSTextField? {
      (window.contentView.map(allViews) ?? []).compactMap { $0 as? NSTextField }
        .first { $0.isEditable && $0.accessibilityLabel() == label && !$0.isHiddenOrHasHiddenAncestor }
    }
    func settingsPage(_ window: NSWindow) -> OrbitSettingsViewController? {
      func find(_ c: NSViewController?) -> OrbitSettingsViewController? {
        guard let c else { return nil }
        return c as? OrbitSettingsViewController ?? c.children.lazy.compactMap(find).first
      }
      return find(window.contentViewController)
    }
    func insert(_ window: NSWindow, _ text: String) {
      (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
    /// The card under a field paints the theme's input fill: proof that the new look is shown.
    func showsFill(_ field: NSTextField?, _ color: NSColor) -> Bool {
      guard let fill = field?.superview?.layer?.backgroundColor else { return false }
      return fill == color.cgColor
    }
    settings.values.expireAfterDays = 45
    let savedDesign = LibraryTheme.current.design
    defer { LibraryTheme.select(savedDesign, persist: false) }

    let typed: [(OrbitSettingsViewController.Tab, [String])] = [
      (.general, ["Hover dwell (ms)"]),
      (.history, ["Clips to keep, without pinned (100 to 100,000)", "Space on disk in MB (100 or more)", "Keep items for (days)"]),
      (.filters, [settings.values.ignoreAllAppsExceptListed ? "Allowed app bundle identifier" : "Ignored app bundle identifier",
                  "Ignored pasteboard type", "Ignore regex rule"]),
    ]
    let expected = typed.flatMap(\.1).count

    for embedded in [false, true] {
      let place = embedded ? "Library's Settings page" : "Settings window"
      let sw = SettingsWindow(), library = LibraryWindow()
      if embedded {
        library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
        library.activeModel?.openSettingsSection()
      } else {
        sw.prepareWindow(settings: settings)
      }
      guard let window = embedded ? library.activeWindow : sw.window else {
        record("DisplayOptionsTyping", "Fixture (\(place))", false, "no window")
        continue
      }
      window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
      window.setContentSize(embedded ? NSSize(width: 1340, height: 820) : NSSize(width: 640, height: 560))
      await settle(window)

      let before = settings.values
      var kept: [String] = [], failed: [String] = []
      for (tab, labels) in typed {
        for label in labels {
          settingsPage(window)?.select(tab)
          await settle(window, passes: 2)
          guard let old = field(window, label), window.makeFirstResponder(old) else { failed.append("\(label): not found"); continue }
          let numeric = Int(old.stringValue) != nil
          insert(window, numeric ? "7" : "half.typed") // replaces the selected number
          (window.firstResponder as? NSTextView)?.setSelectedRange(NSRange(location: numeric ? 0 : 4, length: numeric ? 0 : 2))
          change()
          await settle(window, passes: 3)
          let now = field(window, label), editor = window.firstResponder as? NSTextView
          let ok = (now !== old, now != nil && focusedView(window) === now, editor?.string == (numeric ? "7" : "half.typed"),
                    editor?.selectedRange() == NSRange(location: numeric ? 0 : 4, length: numeric ? 0 : 2), settings.values == before)
          if ok == (true, true, true, true, true) { kept.append(label) }
          else { failed.append("\(label): rebuilt=\(ok.0) focus=\(ok.1) text=\(ok.2) cursor=\(ok.3) nothingSaved=\(ok.4)") }
          // Put the field back without saving: clear a rule, or type the number it had.
          if let editor {
            editor.selectAll(nil)
            if numeric { insert(window, old.stringValue == "7" ? "\(label)" : old.stringValue) } else { editor.delete(nil) }
          }
          window.makeFirstResponder(nil)
          settings.values = before
        }
      }
      record("DisplayOptionsTyping", "Every field keeps its text, cursor and focus (\(place))", kept.count == expected,
             "kept=\(kept.count)/\(expected) \(failed.joined(separator: "; "))")

      // The shortcut recorder has no text to keep, only its focus.
      settingsPage(window)?.select(.general)
      await settle(window, passes: 2)
      var recorderKept = false
      if let recorder = field(window, "Open history shortcut"), window.makeFirstResponder(recorder) {
        change()
        await settle(window, passes: 3)
        let now = field(window, "Open history shortcut")
        recorderKept = now != nil && now !== recorder && focusedView(window) === now
        window.makeFirstResponder(nil)
      }
      record("DisplayOptionsTyping", "The shortcut recorder keeps its focus (\(place))", recorderKept && settings.values == before,
             "focusKept=\(recorderKept)")

      // Text left in one field while typing in another, and a number typed on after the change.
      settingsPage(window)?.select(.filters)
      await settle(window, passes: 2)
      var both = false
      if let first = field(window, "Ignored pasteboard type"), window.makeFirstResponder(first) {
        insert(window, "left.here")
        if let second = field(window, "Ignore regex rule"), window.makeFirstResponder(second) {
          insert(window, "abc")
          change()
          await settle(window, passes: 3)
          insert(window, "d")
          both = field(window, "Ignored pasteboard type")?.stringValue == "left.here"
            && (window.firstResponder as? NSTextView)?.string == "abcd"
        }
      }
      settingsPage(window)?.select(.history)
      await settle(window, passes: 2)
      var savedOnce = false
      if let number = field(window, "Space on disk in MB (100 or more)"), window.makeFirstResponder(number) {
        insert(window, "3")
        change()
        await settle(window, passes: 3)
        insert(window, "21")
        let waited = settings.values == before
        window.makeFirstResponder(nil)
        savedOnce = waited && settings.values.diskBudgetMB == 321
        settings.values = before
      }
      record("DisplayOptionsTyping", "Typing goes on after the change, and a number is saved only when finished (\(place))",
             both && savedOnce, "otherFieldAndTyping=\(both) savedWhenFinished=\(savedOnce)")

      // The new look: the theme the windows were built with no longer matches the options.
      settingsPage(window)?.select(.filters)
      await settle(window, passes: 2)
      LibraryTheme.select(.slate, persist: false)
      await settle(window, passes: 2)
      let slate = LibraryPalette.inputFill
      let wasSlate = showsFill(field(window, "Ignore regex rule"), slate)
      if let rule = field(window, "Ignore regex rule"), window.makeFirstResponder(rule) { insert(window, "half") }
      LibraryTheme.select(.harbor, persist: false)
      await settle(window, passes: 3)
      let nowHarbor = showsFill(field(window, "Ignore regex rule"), LibraryPalette.inputFill) && slate.cgColor != LibraryPalette.inputFill.cgColor
      let text = (window.firstResponder as? NSTextView)?.string
      record("DisplayOptionsTyping", "The new look is shown around the text being typed (\(place))",
             wasSlate && nowHarbor && text == "half", "oldLook=\(wasSlate) newLook=\(nowHarbor) textKept=\(text == "half")")
      embedded ? library.close() : window.close()
      settings.values = before
    }

    // One change rebuilds each open window once, whichever are open.
    var notes = 0
    let token = NotificationCenter.default.addObserver(forName: LibraryDesign.didChangeNotification, object: nil, queue: nil) { _ in
      MainActor.assumeIsolated { notes += 1 }
    }
    defer { NotificationCenter.default.removeObserver(token) }
    let sw = SettingsWindow(), library = LibraryWindow()
    func rebuilds() async -> (notes: Int, library: Int, settings: Int) {
      var swaps = (0, 0)
      let watchers = [library.activeWindow, sw.window].enumerated().compactMap { index, window in
        window?.observe(\.contentViewController) { _, _ in
          MainActor.assumeIsolated { if index == 0 { swaps.0 += 1 } else { swaps.1 += 1 } }
        }
      }
      notes = 0
      change()
      await settle(nil, passes: 2)
      watchers.forEach { $0.invalidate() }
      return (notes, swaps.0, swaps.1)
    }
    library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    library.activeWindow?.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    let libraryOnly = await rebuilds()
    sw.prepareWindow(settings: settings)
    sw.prepareWindow(settings: settings) // showing an open window again must not add to it
    sw.window?.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    let both = await rebuilds()
    library.close()
    let settingsOnly = await rebuilds()
    sw.window?.close()
    let none = await rebuilds()
    record("DisplayOptionsTyping", "One change rebuilds each open window once",
           libraryOnly == (1, 1, 0) && both == (1, 1, 1) && settingsOnly == (1, 0, 1) && none == (0, 0, 0),
           "notifications/Library/Settings: LibraryOnly=\(libraryOnly) both=\(both) settingsOnly=\(settingsOnly) closed=\(none)")
  }

  static func auditDesignsAndDisplayOptions(store: ClipStore, settings: AppSettings, defaults: UserDefaults) async {
    var labelCounts: [String] = []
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
        defer { library.close() }
        guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel else {
          contrastMisses.append("\(themeName) missing Library window, content or model")
          continue
        }
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.setContentSize(NSSize(width: 1340, height: 820))
        let loaded = await eventually { model.items.count >= 6 }
        await settle(window, passes: 4)
        guard loaded, model.items.count >= 6, LibraryTheme.systemIsLight == light,
              LibraryTheme.current.design == design,
              LibraryTheme.current.variant == LibraryTheme.make(design, light: light).variant,
              let rep = render(content, desktop: desktop) else {
          contrastMisses.append("\(themeName) missing populated render in the requested appearance")
          continue
        }
        let (count, misses) = auditContrast(content, rep: rep, scene: themeName, contentOnly: nil)
        guard count > 0 else {
          contrastMisses.append("\(themeName) no labels checked")
          continue
        }
        labelCounts.append("\(themeName)=\(count)")
        contrastMisses += misses
      }
    }
    let complete = labelCounts.count == 14 && contrastMisses.isEmpty
    record("Designs14x", "7 designs in light and dark (normal >=4.5:1, large >=3:1)", complete,
           complete ? labelCounts.joined(separator: " ") :
             "\(labelCounts.count)/14 populated, \(contrastMisses.count) misses. \(contrastMisses.prefix(5).joined(separator: ", "))")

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
    record("DisplayOptions", "Increase Contrast flattens glass & lifts focus border", icOK, icOK ? "all 14 configurations OK" : "failed")
    record("DisplayOptions", "Reduce Transparency flattens glass & makes cards opaque", rtOK, rtOK ? "all 14 configurations OK" : "failed")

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
