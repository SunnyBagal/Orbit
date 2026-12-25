import AppKit
import ClipCore
import KeyboardShortcuts

/// The logo's ten colours: Dusk without a choice and for a broken value, contrast, what follows the
/// choice at once, the menu bar switch, and the picker in Settings with mouse, keyboard and VoiceOver.
/// Offscreen only. Leaves pictures in its temporary folder.
@main @MainActor
enum LogoColoursAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  private static var checks = 0
  private static func require(_ ok: Bool, _ message: String) throws {
    checks += 1
    guard ok else { throw Failure(description: message) }
  }

  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let saved = [LogoColour.key, LogoColour.menuBarKey].map { ($0, UserDefaults.standard.object(forKey: $0)) }
    func restore() { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
    do {
      for (key, _) in saved { UserDefaults.standard.removeObject(forKey: key) }
      try pictures()
      try choice()
      try contrast()
      try menuBar()
      try menuBarSize()
      try appIcon()
      try badge()
      try picker()
      restore()
      print("Logo colours probe passed, \(checks) checks")
    } catch {
      restore()
      print("Logo colours probe failed: \(error)")
      exit(1)
    }
  }

  // MARK: The choice

  private static func choice() throws {
    let suite = "orbit-logo-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No disposable defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    try require(LogoColour.allCases.map(\.title) == ["Dusk", "Ember", "Night tide", "Moss", "Iris", "Ink and paper",
                                                     "Sorbet", "Lipstick", "Taxi", "Lagoon"], "Not the ten colours")
    try require(LogoColour.saved(in: defaults) == .dusk, "Without a choice it isn't Dusk")
    for broken: Any in ["", "Dusk ", "soot", 7, Data([1, 2]), ["dusk"]] {
      defaults.set(broken, forKey: LogoColour.key)
      try require(LogoColour.saved(in: defaults) == .dusk, "A broken value isn't Dusk")
    }
    try require(LogoColour.current == .dusk && !LogoColour.showsInMenuBar, "A new user doesn't start with Dusk and a plain menu bar")
    var told = 0
    let observer = NotificationCenter.default.addObserver(forName: LogoColour.didChange, object: nil, queue: nil) { _ in told += 1 }
    defer { NotificationCenter.default.removeObserver(observer) }
    // The names that are saved. A renamed one would lose people's choice.
    let raw = ["dusk", "ember", "nightTide", "moss", "iris", "inkAndPaper", "sorbet", "lipstick", "taxi", "lagoon"]
    for (colour, name) in zip(LogoColour.allCases, raw).reversed() {
      LogoColour.current = colour
      // What the next launch reads.
      let stored = UserDefaults.standard.string(forKey: LogoColour.key)
      try require(stored == name && LogoColour.saved(in: .standard) == colour, "\(colour) isn't saved as \(name)")
    }
    try require(told == 10, "10 changes were told \(told) times")
    LogoColour.current = .dusk
    try require(told == 10, "The same choice again was told as a change")
  }

  // MARK: Contrast

  private static func light(_ hex: LogoColour.Hex) -> Double {
    func line(_ v: UInt32) -> Double {
      let c = Double(v & 0xFF) / 255
      return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * line(hex.value >> 16) + 0.7152 * line(hex.value >> 8) + 0.0722 * line(hex.value)
  }
  private static func ratio(_ a: LogoColour.Hex, _ b: LogoColour.Hex) -> Double {
    (max(light(a), light(b)) + 0.05) / (min(light(a), light(b)) + 0.05)
  }

  private static func contrast() throws {
    var lowest = 99.0
    for colour in LogoColour.allCases {
      for (inks, ground, place) in [(colour.onDark, colour.ground, "icon"), (colour.onDark, 0x1E1E1E, "dark menu bar"),
                                    (colour.onLight, 0xF6F6F6, "light menu bar")] as [(LogoColour.Inks, LogoColour.Hex, String)] {
        for ink in [inks.top, inks.bottom, inks.ring] {
          lowest = min(lowest, ratio(ink, ground))
          try require(ratio(ink, ground) >= 3, "\(colour.title) on its \(place): \(ratio(ink, ground))")
        }
      }
    }
    print("NOTE lowest contrast \((lowest * 100).rounded() / 100)")
  }

  // MARK: What follows

  private static func bitmap(_ image: NSImage?, _ pixels: Int, dark: Bool = true) throws -> NSBitmapImageRep {
    guard let image, let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
      .retagging(with: .sRGB) else { throw Failure(description: "No picture") }
    let old = NSGraphicsContext.current
    defer { NSGraphicsContext.current = old }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSAppearance(named: dark ? .vibrantDark : .vibrantLight)!.performAsCurrentDrawingAppearance {
      image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    }
    return rep
  }

  /// Whether a colour is in the picture, unmixed.
  private static func has(_ hex: LogoColour.Hex, _ rep: NSBitmapImageRep) -> Bool {
    let want = [hex.value >> 16 & 0xFF, hex.value >> 8 & 0xFF, hex.value & 0xFF].map(Int.init)
    var pixel = [Int](repeating: 0, count: 4)
    for y in 0..<rep.pixelsHigh {
      for x in 0..<rep.pixelsWide {
        rep.getPixel(&pixel, atX: x, y: y)
        if pixel[3] == 255, zip(pixel, want).allSatisfy({ abs($0 - $1) <= 2 }) { return true }
      }
    }
    return false
  }

  /// Where the ink is, in points from the top left, and how opaque each pixel is.
  private static func ink(_ image: NSImage?, _ scale: Int) throws -> (box: CGRect, alpha: (Int, Int) -> Int) {
    let side = 18 * scale, rep = try bitmap(image, side)
    func alpha(_ x: Int, _ y: Int) -> Int {
      var pixel = [Int](repeating: 0, count: 4)
      rep.getPixel(&pixel, atX: x, y: y)
      return pixel[3]
    }
    var box = CGRect.null
    for y in 0..<side { for x in 0..<side where alpha(x, y) > 40 {
      box = box.union(CGRect(x: x, y: y, width: 1, height: 1))
    } }
    let s = 1 / CGFloat(scale)
    return (box.applying(CGAffineTransform(scaleX: s, y: s)), alpha)
  }

  private static func menuBarSize() throws {
    let indicator = StatusIndicator(statusItem: nil, onTryAgain: {})
    for scale in [1, 2] {
      let (box, alpha) = try ink(indicator.image, scale), slack = 1 / CGFloat(scale)
      try require(abs(box.width - 16) <= slack && abs(box.height - 12) <= slack, "At \(scale)x the planet is \(box.width) x \(box.height) pt")
      try require(abs(box.midX - 9) <= slack / 2 && abs(box.midY - 9) <= slack / 2, "At \(scale)x the planet's middle is \(box.midX), \(box.midY)")
      // From the top down through the middle: planet, gap, ring, gap, planet.
      for x in [6, 8, 10] {
        var seen: [Bool] = []
        for y in 0..<18 * scale {
          let a = alpha(x * scale, y)
          if a > 200, seen.last != true { seen.append(true) } else if a < 20, seen.last == true { seen.append(false) }
        }
        try require(seen.starts(with: [true, false, true]), "At \(scale)x the gap above the ring is grey at \(x)")
      }
    }
    // Other states: the same box, so nothing beside it moves, and the same middle.
    let rest = try bitmap(indicator.image, 36).tiffRepresentation
    let failure = StorageFailure.other
    for (name, enter, leave) in [
      ("Paused", { indicator.isPaused = true }, { indicator.isPaused = false }),
      ("Not saved", { indicator.problem = .notSaved(.copy, failure) }, { indicator.problem = nil }),
      ("Unavailable", { indicator.problem = .historyUnavailable(failure) }, { indicator.problem = nil }),
      ("Queue", { indicator.queueLeft = 3 }, { indicator.queueLeft = 0 }),
    ] as [(String, () -> Void, () -> Void)] {
      enter()
      let (box, _) = try ink(indicator.image, 2)
      try require(indicator.image?.size == NSSize(width: 18, height: 18) && indicator.image?.isTemplate == true, "\(name) has another size or isn't a template")
      try require(box.height >= 12 && abs(box.midX - 9) <= 0.75 && abs(box.midY - 9) <= 1, "\(name) sits elsewhere: \(box)")
      leave()
      try require(try bitmap(indicator.image, 36).tiffRepresentation == rest, "After \(name) the icon isn't the same")
    }
  }

  private static func menuBar() throws {
    let indicator = StatusIndicator(statusItem: nil, onTryAgain: {})
    for colour in LogoColour.allCases {
      LogoColour.current = colour
      try require(indicator.image?.isTemplate == true, "The menu bar icon isn't a template with the switch off")
    }
    LogoColour.showsInMenuBar = true
    for colour in LogoColour.allCases {
      LogoColour.current = colour
      try require(indicator.image?.isTemplate == false, "The switch doesn't colour the menu bar icon at once")
      try require(indicator.image?.size == NSSize(width: 18, height: 18), "The menu bar icon isn't 18 pt")
      try require(indicator.image?.accessibilityDescription == "Soltro", "The menu bar icon lost its name")
      try require(has(colour.onDark.ring, try bitmap(indicator.image, 72)), "\(colour.title) isn't in a dark menu bar")
      try require(has(colour.onLight.ring, try bitmap(indicator.image, 72, dark: false)), "\(colour.title) isn't in a light menu bar")
    }
    indicator.isPaused = true
    try require(indicator.image?.accessibilityDescription == "Soltro (Paused)", "Paused lost its own symbol")
    indicator.isPaused = false
    LogoColour.showsInMenuBar = false
    try require(indicator.image?.isTemplate == true, "Switched off, the menu bar icon stays coloured")
  }

  private static func appIcon() throws {
    LogoColour.current = .dusk
    try require(AboutPanel.options()[.applicationIcon] == nil, "In Dusk About doesn't use the bundle's own icon")
    let own = try bitmap(NSApp.applicationIconImage, 128).tiffRepresentation
    for colour in LogoColour.allCases where colour != .dusk {
      LogoColour.current = colour
      for (image, place) in [(NSApp.applicationIconImage, "The Dock"), (AboutPanel.options()[.applicationIcon] as? NSImage, "About")] {
        let rep = try bitmap(image, 256)
        try require(has(colour.ground, rep) && has(colour.onDark.ring, rep), "\(place) doesn't show \(colour.title)")
      }
      let widest = colour.appIcon()?.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width ?? 0
      try require(widest <= 256, "The icon is kept \(widest) pixels wide")
    }
    LogoColour.current = .dusk
    try require(!has(LogoColour.lagoon.ground, try bitmap(NSApp.applicationIconImage, 256)), "Back to Dusk, the Dock keeps the last colour")
    try require(try bitmap(NSApp.applicationIconImage, 128).tiffRepresentation == own, "Dusk isn't the bundle's own icon again")
  }

  /// Without a window a view forgets that it needs drawing, so this counts who asks.
  private final class CountingBadge: LogoBadge {
    var asked = 0
    override var needsDisplay: Bool { didSet { asked += 1 } }
  }

  private static func badge() throws {
    let badge = CountingBadge(frame: NSRect(x: 0, y: 0, width: 35, height: 35))
    try require(!badge.isAccessibilityElement(), "VoiceOver reads the decorative badge")
    for colour in LogoColour.allCases.reversed() {
      let asked = badge.asked
      LogoColour.current = colour
      try require(badge.asked == asked + 1, "The Library's badge isn't drawn again")
      guard let rep = badge.bitmapImageRepForCachingDisplay(in: badge.bounds) else { throw Failure(description: "No picture") }
      badge.cacheDisplay(in: badge.bounds, to: rep)
      guard let flat = rep.converting(to: .sRGB, renderingIntent: .absoluteColorimetric) else { throw Failure(description: "No sRGB") }
      try require(has(colour.ground, flat), "The Library's badge doesn't show \(colour.title)")
    }
  }

  // MARK: Settings

  private static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { all($0) } }
  private static func press(_ window: NSWindow, _ code: UInt16) {
    window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: "",
                                      charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
  }

  /// The real Appearance page.
  private static func page(_ width: CGFloat = 760, _ body: @MainActor (NSWindow, LogoColourPicker) throws -> Void) throws {
    let id = "orbit-logo-probe-\(UUID())", name = KeyboardShortcuts.Name(id)
    guard let defaults = UserDefaults(suiteName: id) else { throw Failure(description: "No disposable defaults") }
    defer { defaults.removePersistentDomain(forName: id); KeyboardShortcuts.reset(name) }
    OrbitSettingsViewController.lastSelectedTab = .appearance
    let controller = OrbitSettingsViewController(
      settings: AppSettings(defaults: defaults, shortcutName: name), onRevealFolder: { _ in },
      directPaste: DirectPasteAccess(isTrusted: { false }, openSettings: { _ in }))
    let window = OrbitCueWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 900),
                                styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setContentSize(NSSize(width: width, height: 900))
    defer { window.contentViewController = nil }
    controller.view.layoutSubtreeIfNeeded()
    guard let picker = all(controller.view).compactMap({ $0 as? LogoColourPicker }).first else {
      throw Failure(description: "Settings, Appearance has no Icon colour row")
    }
    try body(window, picker)
  }

  private static func picker() throws {
    LogoColour.current = .dusk
    try page { window, picker in
      @MainActor func radios() -> [NSView] { all(picker).filter { $0.accessibilityRole() == .radioButton } }
      @MainActor func chosen() -> [String] { radios().filter { $0.accessibilityValue() as? Int == 1 }.compactMap { $0.accessibilityLabel() } }
      @MainActor func checked() -> [String] {
        radios().filter { $0.subviews.contains { $0 is NSImageView && !$0.isHidden } }.compactMap { $0.accessibilityLabel() }
      }
      @MainActor func words() -> [String] { picker.subviews.compactMap { ($0 as? NSTextField)?.stringValue } }

      try require(picker.accessibilityRole() == .radioGroup && picker.accessibilityLabel() == "Icon colour", "VoiceOver has no group")
      try require(radios().map { $0.accessibilityLabel() } == LogoColour.allCases.map(\.title), "VoiceOver doesn't have the ten names")
      try require(radios().allSatisfy { $0.isAccessibilityElement() && $0.toolTip == $0.accessibilityLabel() }, "A colour has no name")
      for (tile, colour) in zip(radios(), LogoColour.allCases).reversed() {
        try require(tile.accessibilityPerformPress() && LogoColour.current == colour, "VoiceOver can't choose \(colour.title)")
        try require(chosen() == [colour.title] && picker.accessibilityValue() as? String == colour.title, "VoiceOver doesn't hear \(colour.title)")
        try require(checked() == [colour.title], "The check mark isn't on \(colour.title)")
        try require(words() == ["Icon colour", colour.title], "The name of \(colour.title) isn't shown")
      }

      // The mouse.
      let moss = radios()[3], spot = moss.convert(NSPoint(x: 18, y: 18), to: nil)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: spot, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        type == .leftMouseDown ? moss.mouseDown(with: event) : moss.mouseUp(with: event)
      }
      try require(LogoColour.current == .moss, "A click doesn't choose")

      // The keyboard: one stop, Full Keyboard Access or not.
      window.makeFirstResponder(nil)
      window.recalculateKeyViewLoop()
      var view = window.contentView, reached = false
      for _ in 0..<150 where !reached { view = view?.nextValidKeyView; reached = view === picker }
      try require(reached && window.makeFirstResponder(picker), "Tab doesn't reach the colours")
      try require(radios().allSatisfy { !$0.acceptsFirstResponder }, "Each colour is a stop of its own")
      LogoColour.current = .dusk
      press(window, 123); try require(LogoColour.current == .dusk, "Left goes past the first")
      press(window, 124); try require(LogoColour.current == .ember, "Right doesn't choose the next")
      press(window, 125); try require(LogoColour.current == .nightTide, "Down doesn't choose the next")
      press(window, 49); press(window, 36); try require(LogoColour.current == .nightTide, "Space or Return changes the choice")
      press(window, 126); press(window, 123); try require(LogoColour.current == .dusk, "Up and Left don't go back")
      LogoColour.current = .lagoon
      press(window, 124); try require(LogoColour.current == .lagoon, "Right goes past the last")
      picker.userInterfaceLayoutDirection = .rightToLeft
      picker.needsLayout = true
      picker.layoutSubtreeIfNeeded()
      try require(radios()[0].frame.minX > radios()[9].frame.minX, "Right to left, the order isn't mirrored")
      press(window, 124); try require(LogoColour.current == .taxi, "Right to left, Right doesn't go back")

      guard let toggle = all(window.contentView!).first(where: { $0.accessibilityLabel() == "Colour in the menu bar" }) as? NSSwitch else {
        throw Failure(description: "No switch for the menu bar")
      }
      try require(toggle.state == .off, "The menu bar switch starts on")
      toggle.state = .on
      _ = toggle.sendAction(toggle.action, to: toggle.target)
      try require(LogoColour.showsInMenuBar, "The switch doesn't switch")
      LogoColour.showsInMenuBar = false
    }
    // Everything fits, also in the narrowest window.
    for width: CGFloat in [540, 400, 760] {
      try page(width) { _, picker in
        for part in picker.subviews {
          try require(picker.bounds.contains(part.frame), "At \(Int(width)) pt \(part.accessibilityLabel() ?? "a label") is cut")
        }
        let tiles = picker.subviews.filter { $0.accessibilityRole() == .radioButton }
        for (i, a) in tiles.enumerated() {
          for b in tiles[..<i] { try require(!a.frame.insetBy(dx: -4, dy: -4).intersects(b.frame.insetBy(dx: -4, dy: -4)), "Colours overlap at \(Int(width)) pt") }
        }
      }
    }
    // Drawing the ten, first time and again.
    var times: [Double] = []
    for _ in 0..<9 {
      let start = DispatchTime.now().uptimeNanoseconds
      let picker = LogoColourPicker(width: 700)
      picker.layoutSubtreeIfNeeded()
      if let rep = picker.bitmapImageRepForCachingDisplay(in: picker.bounds) { picker.cacheDisplay(in: picker.bounds, to: rep) }
      times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }
    let middle = times.sorted()[4]
    print("NOTE the ten colours: median \((middle * 10).rounded() / 10) ms, first \((times[0] * 10).rounded() / 10) ms")
    try require(middle < 30, "The ten colours take \(middle) ms")
  }

  // MARK: Pictures

  private static func save(_ rep: NSBitmapImageRep, _ name: String) throws {
    try rep.representation(using: .png, properties: [:])?
      .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("logo-\(name).png"))
  }

  private static func pictures() throws {
    LibraryTheme.setMatchesSystem(false)
    defer { LogoColour.current = .dusk; LogoColour.showsInMenuBar = false }
    for (colour, design, look) in [(LogoColour.dusk, LibraryDesign.graphite, "dark"), (.dusk, .paper, "light"),
                                   (.nightTide, .graphite, "dark"), (.nightTide, .paper, "light"),
                                   (.lagoon, .graphite, "dark"), (.lagoon, .paper, "light")] {
      LogoColour.current = colour
      LogoColour.showsInMenuBar = false
      LibraryTheme.select(design)
      NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
      try page { _, picker in
        guard let card = picker.superview, let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds) else { return }
        card.cacheDisplay(in: card.bounds, to: rep)
        try save(rep, "settings-\(colour.rawValue)-\(look)")
        // The whole page, on the window's own ground.
        guard let whole = card.superview, let layer = whole.bitmapImageRepForCachingDisplay(in: whole.bounds) else { return }
        whole.cacheDisplay(in: whole.bounds, to: layer)
        let flat = NSImage(size: whole.bounds.size, flipped: false) { rect in
          LibraryPalette.canvas.setFill()
          rect.fill()
          return layer.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        guard let tiff = flat.tiffRepresentation, let page = NSBitmapImageRep(data: tiff) else { return }
        try save(page, "page-\(colour.rawValue)-\(look)")
      }
      // Stand-ins for the menu bar, the Dock and About, which the guard keeps off the screen: Orbit's
      // real images on plain grounds, in points at 2x.
      guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 340, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
      rep.size = NSSize(width: 400, height: 170)
      let old = NSGraphicsContext.current
      defer { NSGraphicsContext.current = old }
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
      let dark = look == "dark"
      NSAppearance(named: dark ? .vibrantDark : .vibrantLight)!.performAsCurrentDrawingAppearance {
        NSColor(white: dark ? 0.16 : 0.9, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 400, height: 170).fill()
        NSColor(white: dark ? 0.1 : 0.97, alpha: 1).setFill()
        NSRect(x: 0, y: 146, width: 400, height: 24).fill()
        for (x, coloured) in [(16.0, false), (56, true)] {
          LogoColour.showsInMenuBar = coloured
          guard let icon = BrandIcons.menuBar(accessibilityDescription: "Orbit") else { continue }
          let shown = coloured ? icon : NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect)
            (dark ? NSColor.white : .black).setFill()
            rect.fill(using: .sourceAtop)
            return true
          }
          shown.draw(in: NSRect(x: x, y: 149, width: 18, height: 18))
        }
        // In Dusk both are the bundle's icon, which this host doesn't have.
        let dock = colour == .dusk ? colour.appIcon() : NSApp.applicationIconImage
        let about = colour == .dusk ? colour.appIcon() : AboutPanel.options()[.applicationIcon] as? NSImage
        dock?.draw(in: NSRect(x: 16, y: 10, width: 128, height: 128))
        about?.draw(in: NSRect(x: 170, y: 40, width: 64, height: 64))
        dock?.draw(in: NSRect(x: 250, y: 56, width: 32, height: 32))
      }
      try save(rep, "places-\(colour.rawValue)-\(look)")
    }
  }
}
