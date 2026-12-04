import AcceptanceCore
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A synthetic item the driver copied and Orbit stored. Only its ID, size and kind are kept.
struct Copied {
  let id: String
  let label: String
  /// UTF-8 bytes of the token (text), or 0 (image).
  let size: Int
  let isImage: Bool

  /// Characters the target gains when this item is pasted: the ASCII token's length, or
  /// one attachment character for an image pasted into TextEdit's rich document.
  var pasteDelta: Int { isImage ? 1 : size }
}

/// What makes Orbit write: a key sent to Orbit's panels or a click on a row or tile.
enum Trigger {
  case key(Int, CGEventFlags)
  case click(CGPoint, CGVector, CGEventFlags)
}

@MainActor
final class Session {
  let options: Options
  let orbit: NSRunningApplication
  let store: StoreProbe
  let targets: Targets
  var tokens: TokenFactory
  let board = NSPasteboard.general
  let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

  private var eventTap: CFMachPort?
  private var activationObserver: NSObjectProtocol?
  private var armed: (window: ScratchWindow, changeCount: Int, app: AXUIElement, field: AXUIElement)?
  private var orbitPasteKeyDowns = 0
  private var vetoed = false
  private var activations = 0
  private var imageCount = 0
  /// Synthetic items stored by this run (left in history; pins are removed).
  var created: Set<String> = []

  init(options: Options, orbit: NSRunningApplication, store: StoreProbe, targets: Targets, tokens: TokenFactory) {
    self.options = options
    self.orbit = orbit
    self.store = store
    self.targets = targets
    self.tokens = tokens
  }

  // MARK: - Event guard

  /// Counts every ⌘V Orbit posts and blocks it unless a trial is armed for the scratch
  /// window, which is frontmost with its input focused, and the pasteboard holds exactly
  /// Orbit's write. A paste can never land anywhere but a scratch window.
  func start() throws {
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
    let tap = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, data in
      guard let data else { return nil }
      nonisolated(unsafe) let event = event
      let allowed = MainActor.assumeIsolated {
        Unmanaged<Session>.fromOpaque(data).takeUnretainedValue().allows(type, event: event)
      }
      return allowed ? .passUnretained(event) : nil
    }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
      throw DriverError("could not install the event guard (Accessibility for the terminal)")
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    eventTap = tap
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.activations += 1 }
    }
  }

  func stop() {
    if let eventTap { CFMachPortInvalidate(eventTap) }
    eventTap = nil
    if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    activationObserver = nil
  }

  private func allows(_ type: CGEventType, event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      vetoed = true
      if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
      return false
    }
    guard event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(orbit.processIdentifier),
          event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_V),
          event.flags.contains(.maskCommand) else { return true }
    if type == .keyDown { orbitPasteKeyDowns += 1 }
    guard !interrupted, let armed, board.changeCount == armed.changeCount,
          event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(armed.window.pid),
          targets.isFront(armed.window),
          let focused: AXUIElement = axAttribute(armed.app, kAXFocusedUIElementAttribute),
          CFEqual(focused, armed.field) else {
      vetoed = true
      return false
    }
    return true
  }

  // MARK: - Panels

  func panelFrames() -> PanelFrames? {
    let windows = onScreenWindows(orbit.processIdentifier)
      .map { WindowInfo(number: Int($0.number), layer: $0.layer, bounds: $0.bounds) }
    return PanelFrames.find(in: windows, statusLayer: statusLayer)
  }

  /// Presses the hotkey and waits for both panels (keyboard mode).
  func openPanels() throws -> PanelFrames {
    guard panelFrames() == nil else { throw DriverError("panels were already open before the hotkey") }
    try Input.chord(options.hotkey)
    var frames: PanelFrames?
    guard wait(1.5, until: { frames = panelFrames(); return frames != nil }), let frames else {
      throw DriverError("hotkey did not open the panels")
    }
    pause(0.45)  // history and pins load asynchronously after the panels appear
    return frames
  }

  func closePanels() throws {
    guard panelFrames() != nil else { return }
    for _ in 0..<2 {
      try Input.key(kVK_Escape, to: orbit.processIdentifier)
      if wait(1.0, until: { panelFrames() == nil }) { return }
    }
    throw DriverError("panels did not close on Esc")
  }

  // MARK: - Copies

  private var now: Double { Date().timeIntervalSince1970 }

  /// Writes a synthetic rich-text token as the driver's own copy; returns when it started.
  @discardableResult
  func writeToken(_ token: String) throws -> Double {
    let item = NSPasteboardItem()
    let rich = Data("{\\rtf1\\ansi \\b \(token)}".utf8)
    guard item.setString(token, forType: .string), item.setData(rich, forType: .rtf) else {
      throw DriverError("could not build the synthetic copy")
    }
    let started = now
    board.clearContents()
    guard board.writeObjects([item]) else { throw DriverError("could not write the synthetic copy") }
    return started
  }

  /// Waits until Orbit's newest item is the copy just made: copied at or after `start`,
  /// in the right panel, with the expected size. Returns it and when the driver saw it.
  func waitForCapture(size: Int, image: Bool, after start: Double,
                      timeout: TimeInterval = 3) throws -> (item: StoreProbe.Item, seenAt: Double) {
    var found: StoreProbe.Item?
    var seenAt = 0.0
    let ok = try wait(timeout, every: 0.01) {
      guard let newest = try store.newestItem(), newest.lastCopiedAt >= start else { return false }
      if image {
        guard newest.panel == "images", try store.representations(newest.id, type: "public.png") > 0 else { return false }
      } else {
        guard newest.panel == "text", try store.plainTextBytes(newest.id) == size else { return false }
      }
      seenAt = now
      found = newest
      return true
    }
    guard ok, let found else { throw DriverError("Orbit did not capture the synthetic copy") }
    return (found, seenAt)
  }

  func copyText(_ label: String) throws -> Copied {
    let token = tokens.make(label)
    let started = try writeToken(token)
    let (item, _) = try waitForCapture(size: token.utf8.count, image: false, after: started - 0.05)
    created.insert(item.id)
    return Copied(id: item.id, label: TokenFactory.safeLabel(label), size: token.utf8.count, isImage: false)
  }

  /// A small synthetic PNG with a run-unique colour, so each is a new item.
  func copyImage() throws -> Copied {
    imageCount += 1
    let side = 48
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: side * 4, bitsPerPixel: 32), let pixels = rep.bitmapData else {
      throw DriverError("could not build the synthetic image")
    }
    var generator = SystemRandomNumberGenerator()
    let colour = (0..<3).map { _ in UInt8.random(in: 0...255, using: &generator) }
    for offset in stride(from: 0, to: side * side * 4, by: 4) {
      pixels[offset] = colour[0]
      pixels[offset + 1] = colour[1]
      pixels[offset + 2] = UInt8(truncatingIfNeeded: Int(colour[2]) + imageCount)
      pixels[offset + 3] = 255
    }
    guard let png = rep.representation(using: .png, properties: [:]) else {
      throw DriverError("could not encode the synthetic image")
    }
    let started = now
    board.clearContents()
    guard board.setData(png, forType: .png) else { throw DriverError("could not write the synthetic image") }
    let (item, _) = try waitForCapture(size: 0, image: true, after: started - 0.05)
    created.insert(item.id)
    return Copied(id: item.id, label: "image\(imageCount)", size: 0, isImage: true)
  }

  // MARK: - Pins

  /// Opens the panels on a freshly copied item (the initial selection) and pins it with ⌘P.
  func pinNewest(_ item: Copied) throws {
    guard try store.quickSlots().first?.id == item.id else { throw DriverError("the new item is not the newest unpinned") }
    let before = try store.pinnedIDs()
    _ = try openPanels()
    try Input.key(kVK_ANSI_P, flags: .maskCommand, to: orbit.processIdentifier)
    let wanted = before.union([item.id])
    if !wait(1.5, until: { (try? store.pinnedIDs()) == wanted }) {
      try restorePins(before)
      throw DriverError("⌘P did not pin the new item")
    }
    try closePanels()
  }

  /// Finds a pinned item by its search key and unpins it with ⌘P.
  func unpin(_ item: Copied) throws {
    let before = try store.pinnedIDs()
    guard before.contains(item.id) else { return }
    _ = try openPanels()
    try Input.type(TokenFactory.searchKey(runTag: tokens.runTag, label: item.label), to: orbit.processIdentifier)
    pause(0.8)  // search results load asynchronously
    try Input.key(kVK_ANSI_P, flags: .maskCommand, to: orbit.processIdentifier)
    let wanted = before.subtracting([item.id])
    if !wait(1.5, until: { (try? store.pinnedIDs()) == wanted }) {
      try restorePins(before)
      throw DriverError("⌘P did not unpin the driver's pin")
    }
    try closePanels()
  }

  /// If ⌘P toggled some other item, toggle it back (the selection hasn't moved), then close.
  private func restorePins(_ before: Set<String>) throws {
    defer { try? closePanels() }
    guard try store.pinnedIDs() != before, panelFrames() != nil else { return }
    try Input.key(kVK_ANSI_P, flags: .maskCommand, to: orbit.processIdentifier)
    _ = wait(1.5, until: { (try? store.pinnedIDs()) == before })
  }

  // MARK: - One write

  /// Opens the panels, makes Orbit write `item` by `trigger`, and observes the outcome:
  /// what reached the target (size only), the ⌘V events Orbit posted, focus, the pasteboard's
  /// type list and item-id marker, and whether Orbit treated the write as its own.
  func write(_ item: Copied, path: WritePath, into window: ScratchWindow,
             trigger: (PanelFrames) throws -> Trigger) throws -> PasteObservation {
    defer {
      armed = nil
      try? closePanels()
    }
    guard targets.isFront(window) else { throw DriverError("target was not frontmost before the trial") }
    let app = AXUIElementCreateApplication(window.pid)
    AXUIElementSetMessagingTimeout(app, 0.3)
    guard let field: AXUIElement = axAttribute(app, kAXFocusedUIElementAttribute) else {
      throw DriverError("target input focus unknown")
    }
    let sizeBefore = try targets.inputSize(window)
    let countBefore = try store.itemCount()
    guard let stored = try store.item(item.id) else { throw DriverError("item missing from Orbit's store") }

    let frames = try openPanels()
    let action = try trigger(frames)
    let changeBefore = board.changeCount
    orbitPasteKeyDowns = 0
    vetoed = false
    activations = 0
    armed = path.pastes ? (window, changeBefore + 1, app, field) : nil
    guard eventTap.map({ CGEvent.tapIsEnabled(tap: $0) }) == true else { throw DriverError("event guard stopped") }
    let pointer = Input.pointer

    switch action {
    case .key(let code, let flags): try Input.key(code, flags: flags, to: orbit.processIdentifier)
    case .click(let point, let movement, let flags): try Input.click(at: point, movement: movement, flags: flags)
    }

    let expectedDelta = path.pastes ? item.pasteDelta : 0
    var front = true
    _ = wait(2.0) {
      front = front && targets.isFront(window)
      guard board.changeCount != changeBefore else { return false }
      return (try? targets.inputSize(window)) == sizeBefore + expectedDelta
    }
    // Settle: a second ⌘V or a late focus change would show up here.
    _ = wait(0.35) {
      front = front && targets.isFront(window)
      return false
    }
    let sizeAfter = try? targets.inputSize(window)
    front = front && targets.isFront(window)
    if case .click = action { Input.movePointer(to: pointer) }

    let items = board.pasteboardItems ?? []
    let types = items.flatMap { $0.types.map(\.rawValue) }
    let marker = NSPasteboard.PasteboardType(PasteboardShape.marker)
    let markedItems = items.filter { $0.types.contains(marker) }.count
    let markerID = items.first?.data(forType: marker).flatMap { String(data: $0, encoding: .utf8) }
    let shape = PasteboardShape.expected(for: path, plainTextDefault: options.plainTextDefault, image: item.isImage)
    let panelsClosed = panelFrames() == nil

    let touched = wait(2.0) { ((try? store.item(item.id))?.lastCopiedAt ?? 0) > stored.lastCopiedAt }
    let countAfter = try store.itemCount()
    let copiesAfter = try store.item(item.id)?.copies

    return PasteObservation(
      path: path, expectedDelta: item.pasteDelta, actualDelta: sizeAfter.map { $0 - sizeBefore },
      orbitPasteKeyDowns: orbitPasteKeyDowns, vetoed: vetoed, markerMatches: markerID == item.id,
      markedItems: markedItems, typesMatch: PasteboardShape.matches(types, shape),
      targetStayedFrontmost: front, activationsDuringTrial: activations, panelsClosed: panelsClosed,
      ownWriteTouched: touched, itemCountUnchanged: countAfter == countBefore,
      copiesUnchanged: copiesAfter == stored.copies)
  }

  /// Runs `trials` writes, recording each; a trial that can't run counts as failed with
  /// its reason. Stops after three such errors in a row (something is broken, not flaky).
  func runTrials(_ trials: Int, tally: inout Tally, _ body: (Int) throws -> PasteObservation) {
    var errorsInARow = 0
    for trial in 0..<trials where !interrupted && errorsInARow < 3 {
      do {
        tally.record(try body(trial))
        errorsInARow = 0
      } catch {
        tally.record(["trial could not run: " + ((error as? DriverError)?.reason ?? "driver error")])
        errorsInARow += 1
      }
    }
  }
}
