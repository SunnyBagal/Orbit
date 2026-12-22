import AcceptanceChecks
import DriverCore
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// One driver run against the test copy (`TestCopy`): the event guard, the panels, synthetic copies,
/// pins and observed writes. `Slice1Driver.swift` makes it the harness for slice 1's checks.
@MainActor
final class Session {
  let options: Options
  /// The running Orbit. Slice 3 quits it and launches it again (A024, A025).
  var orbit: NSRunningApplication { didSet { outbox.target = orbit.processIdentifier } }
  /// Everything the driver sends, writes or opens goes through here, proven first.
  let outbox: Outbox
  /// The process the run started with (`orbitProcessUnchanged`).
  let initialOrbitPID: pid_t
  let store: StoreProbe
  let targets: Targets
  var tokens: TokenFactory
  let board = NSPasteboard.general
  /// The shape behind the panels, hints and the paused mark. The panels are one level above it.
  let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

  private var eventTap: CFMachPort?
  private var activationObserver: NSObjectProtocol?
  private var armed: (window: ScratchWindow, changeCount: Int, app: AXUIElement, field: AXUIElement, item: String)?
  private var orbitPasteKeyDowns = 0
  private var vetoed = false
  private var activations = 0
  /// Run-wide counts, for checks that watch across several steps (slice 2).
  private(set) var totalActivations = 0
  private(set) var totalOrbitPasteKeyDowns = 0
  private var imageCount = 0
  /// Synthetic items stored by this run (left in history; pins are removed).
  var created: Set<String> = []
  /// Each synthetic item's safe label (synthetic), for its search key and the leftover-pin summary.
  private(set) var labels: [String: String] = [:]
  /// The images among `created`.
  var createdImages: Set<String> = []
  /// When the run began and which pasteboard is its own (`ClipGuard`).
  var ledger = RunLedger()
  var ownChange: Int {
    get { ledger.ownChange }
    set { ledger.ownChange = newValue }
  }
  let place: TestCopy.Place
  /// The copy's saved history limit, read with its settings.
  private(set) var historyLimit = 0
  /// Someone else's copy was seen: no check goes on, and the run must be repeated.
  var outsideCopy = false
  /// What the driver typed into Orbit's query since the panels opened or Esc.
  var typed = ""
  /// Whether the history panels have been open since nothing was (`panels()`).
  var historyWasOpen = false
  /// A027: the colour each large image's thumbnail averages, by item ID.
  var imageColours: [String: TileColour.RGB] = [:]
  /// A025: Orbit's saved settings held to put back, by snapshot token. Never printed.
  var settingsSnapshots: [Int: SavedSettingsState] = [:]
  /// A025: one line per changed setting, restored or not, for the run summary.
  var settingsReport: [String] = []

  init(options: Options, orbit: NSRunningApplication, copy: TestCopy.Confirmed, store: StoreProbe, targets: Targets, tokens: TokenFactory) {
    self.options = options
    place = copy.place
    outbox = Outbox(copy, settings: { Session.readOrbitSettings() }, marker: { Session.markerID(on: $0) })
    self.orbit = orbit
    initialOrbitPID = orbit.processIdentifier
    self.store = store
    self.targets = targets
    self.tokens = tokens
  }

  // MARK: - The test copy

  /// Throws unless Orbit's process is the test copy right now. `Input` and `OrbitMenus` ask before every event.
  func requireTestCopy() throws {
    if let reason = TestCopy.refusal(TestCopy.facts(of: orbit.processIdentifier), place: place) { throw DriverError(reason) }
  }

  /// Before every write to the pasteboard: the copy is there, and stores the driver's clips only.
  func requireClosedCopy() throws {
    try requireTestCopy()
    let settings = decodedOrbitSettings()
    if let reason = TestCopy.settingsRefusal(settings) { throw DriverError(reason) }
    historyLimit = settings?["historyLimit"] as? Int ?? 1_000
  }

  /// Marks a made-up clip as the driver's, the one source the copy stores.
  func nameSource(_ item: NSPasteboardItem) -> Bool {
    item.setData(Data(TestCopy.clipSource.utf8), forType: NSPasteboard.PasteboardType(CopyMarking.sourceType))
  }

  /// Empties the pasteboard if it still holds the run's clip, so the real Orbit finds nothing to save when it's opened again.
  func clearOwnClip() {
    guard ledger.holdsOwnClip(created: created, change: { board.changeCount }, marker: currentMarkerID) else { return }
    ownChange = board.clearContents()
  }

  // MARK: - Event guard

  /// Counts every ⌘V Orbit posts and blocks it unless a trial is armed for the scratch
  /// window, which is frontmost with its input focused, and the pasteboard holds exactly
  /// Orbit's write of the item under test. A paste can never land anywhere but a scratch window.
  func start() throws {
    try requireClosedCopy()
    Input.outbox = outbox
    try ledger.begin(store, change: board.changeCount)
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
      MainActor.assumeIsolated {
        self?.activations += 1
        self?.totalActivations += 1
      }
    }
    // `ClipGuard` takes a grid without tiles for one it couldn't read, so there is always one.
    _ = try copyImage()
  }

  func stop() {
    Input.outbox = nil
    if let eventTap { CFMachPortInvalidate(eventTap) }
    eventTap = nil
    if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    activationObserver = nil
  }

  private func allows(_ type: CGEventType, event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput, let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    return PasteTap.allows(type, event, orbit: orbit.processIdentifier, pasteKey: kVK_ANSI_V, pasted: { type in
      if type == .keyDown { orbitPasteKeyDowns += 1 }
      if type == .keyDown { totalOrbitPasteKeyDowns += 1 }
    }, mayPaste: { mayPaste(event) }, blocked: { vetoed = true })
  }

  /// Orbit's ⌘V is the one the running trial waits for, and would land in its scratch window.
  private func mayPaste(_ event: CGEvent) -> Bool {
    guard !stopRequested, let armed, event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(armed.window.pid),
          targets.isFront(armed.window),
          let focused: AXUIElement = axAttribute(armed.app, kAXFocusedUIElementAttribute),
          CFEqual(focused, armed.field) else { return false }
    return ClipGuard.allowsPaste(of: armed.item, expectedChange: armed.changeCount,
                                 change: { board.changeCount }, marker: currentMarkerID)
  }

  // MARK: - Panels

  func panelFrames() -> PanelFrames? {
    let windows = onScreenWindows(orbit.processIdentifier)
      .map { WindowInfo(number: Int($0.number), layer: $0.layer, bounds: $0.bounds) }
    return PanelFrames.find(in: windows, statusLayer: ClassicPanel.layer(statusLayer: statusLayer))
  }

  /// Opens and closes the panels with the hotkey, so the next hover shows Clipboard and not a
  /// Workspace section left open before the run.
  func primeClipboard() throws {
    guard panelFrames() == nil else { return }
    _ = try showPanels()
    try closePanels()
  }

  /// Presses the hotkey and waits for both panels (keyboard mode).
  func showPanels() throws -> PanelFrames {
    guard panelFrames() == nil else { throw DriverError("panels were already open before the hotkey") }
    typed = ""
    try act(.noClip) { try Input.chord(options.hotkey) }
    var frames: PanelFrames?
    guard wait(1.5, until: { frames = panelFrames(); return frames != nil }), let frames else {
      throw DriverError("hotkey did not open the panels")
    }
    runLoopPause(0.45)  // history and pins load asynchronously after the panels appear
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
    guard item.setString(token, forType: .string), item.setData(rich, forType: .rtf), nameSource(item) else {
      throw DriverError("could not build the synthetic copy")
    }
    try requireClosedCopy()
    let started = now
    ownChange = board.clearContents()
    guard board.writeObjects([item]) else { throw DriverError("could not write the synthetic copy") }
    return started
  }

  /// Waits until Orbit's newest item is the copy just made: copied at or after `start`,
  /// in the right panel, with the expected size (text) or the blob of these exact bytes (`image`).
  /// Then everything captured since the run began must be the run's, or it throws. Returns the
  /// item, now in `created`, and when the driver saw it.
  func waitForCapture(size: Int, image: Data? = nil, after start: Double,
                      timeout: TimeInterval = 3) throws -> (item: StoreProbe.Item, seenAt: Double) {
    let blob = image.map(MarkedCopies.blobName)
    var found: StoreProbe.Item?
    var seenAt = 0.0
    let ok = try wait(timeout, every: 0.01) {
      guard let newest = try store.newestItem(), newest.lastCopiedAt >= start else { return false }
      if let blob {
        guard newest.panel == "images", try store.representations(newest.id, type: "public.png") > 0,
              store.blobExists(blob) else { return false }
      } else {
        guard newest.panel == "text", try store.plainTextBytes(newest.id) == size else { return false }
      }
      seenAt = now
      found = newest
      return true
    }
    guard ok, let found else { throw DriverError("Orbit did not capture the synthetic copy") }
    if image != nil { createdImages.insert(found.id) }
    guard try adoptOwnCaptures() else {
      createdImages.remove(found.id)
      throw refused(.outsideCopy)
    }
    return (found, seenAt)
  }

  func copyText(_ label: String) throws -> SyntheticItem {
    let token = tokens.make(label)
    let started = try writeToken(token)
    let (item, _) = try waitForCapture(size: token.utf8.count, after: started - 0.05)
    labels[item.id] = TokenFactory.safeLabel(label)
    return SyntheticItem(id: item.id, label: TokenFactory.safeLabel(label), size: token.utf8.count, isImage: false)
  }

  /// A small synthetic PNG with a run-unique colour, so each is a new item.
  func copyImage() throws -> SyntheticItem {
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
    let item = NSPasteboardItem()
    guard item.setData(png, forType: .png), nameSource(item) else { throw DriverError("could not build the synthetic image") }
    try requireClosedCopy()
    let started = now
    ownChange = board.clearContents()
    guard board.writeObjects([item]) else { throw DriverError("could not write the synthetic image") }
    let (stored, _) = try waitForCapture(size: 0, image: png, after: started - 0.05)
    return SyntheticItem(id: stored.id, label: "image\(imageCount)", size: 0, isImage: true)
  }

  // MARK: - Pins

  /// Opens the panels and pins the driver's newest text item with ⌘P, pressed only once the
  /// AX-selected row is confirmed to be that item (`PinKeyGuard`).
  func pinNewest(_ item: SyntheticItem) throws {
    guard !item.isImage, created.contains(item.id) else { throw DriverError("only the driver's own text items are pinned") }
    guard try store.quickSlots().first?.id == item.id, try store.unpinnedIDs(panel: "text").first == item.id else {
      throw DriverError("the new item is not the newest unpinned")
    }
    let before = try store.pinnedIDs()
    _ = try showPanels()
    defer { try? closePanels() }
    try pressPinKey(on: item)
    guard wait(1.5, until: { (try? store.pinnedIDs()) == before.union([item.id]) }) else {
      // Undo only the driver's own pin if it landed late; nothing else is toggled.
      if (try? store.pinnedIDs().contains(item.id)) == true { try? pressPinKey(on: item) }
      throw DriverError("⌘P did not pin the new item")
    }
  }

  /// Unpins one of the driver's pins with ⌘P, pressed only once the AX-selected row is
  /// confirmed to be that pin (`PinKeyGuard`).
  func unpin(_ item: SyntheticItem) throws {
    let before = try store.pinnedIDs()
    guard before.contains(item.id) else { return }
    _ = try showPanels()
    defer { try? closePanels() }
    try pressPinKey(on: item)
    guard wait(1.5, until: { (try? store.pinnedIDs()) == before.subtracting([item.id]) }) else {
      throw DriverError("⌘P did not unpin the driver's pin")
    }
  }

  /// Set when `PinKeyGuard` refused a ⌘P; `main.swift` fails the running check and clears it.
  var pinKeyRefused = false
  /// Set when a row action was not sent because a panel has more pins than Orbit shows;
  /// `main.swift` reports the running check as skipped with this reason and clears it.
  var overPinLimit: String?

  /// Throws, sending nothing, when either panel has more than `PinKeyGuard.pinLimit` pins:
  /// past that, Orbit shows the extra pins in history and the driver's row model is off.
  /// Called before every pin, unpin, menu, delete or row click.
  func requireModelledRows() throws {
    let reason = PinKeyGuard.overPinLimit(textPins: try store.pinCount(panel: Panel.text.rawValue),
                                          imagePins: try store.pinCount(panel: Panel.images.rawValue))
    guard let reason else { return }
    overPinLimit = reason
    throw DriverError(reason)
  }

  /// → makes the text list active (⌘P acts on the active panel), ↑/↓ move its selection to
  /// `item`, and ⌘P is sent only when the selected row's store ID is `item`, one of the
  /// driver's own. Otherwise nothing more is pressed and the run records the refusal.
  private func pressPinKey(on item: SyntheticItem) throws {
    let pid = orbit.processIdentifier
    let outcome = try PinKeyGuard.press(
      item: item.id, driverItems: created, maxMoves: (try store.pinnedIDs(panel: "text").count) + 4,
      pinCounts: { (try store.pinCount(panel: Panel.text.rawValue), try store.pinCount(panel: Panel.images.rawValue)) },
      activateTextList: { try sendKey(.right, []) },
      rows: { PinKeyGuard.TextRows(pins: try store.pinnedIDs(panel: "text"), unpinned: try store.unpinnedIDs(panel: "text")) },
      selectedRow: {
        var row: Int?
        _ = wait(0.5, until: { row = selectedTextRow(); return row != nil })
        return row
      },
      move: { up in
        let from = selectedTextRow()
        try sendKey(up ? .up : .down, [])
        _ = wait(0.5, until: { selectedTextRow() != from })
      },
      guarded: { send in try act(.selected(item.id), send: send) },
      pressPinKey: { try Input.key(kVK_ANSI_P, flags: .maskCommand, to: pid) })
    switch outcome {
    case .pressed: return
    case .overPinLimit(let reason):
      overPinLimit = reason
      throw DriverError(reason)
    case .refused:
      pinKeyRefused = true
      throw DriverError(PinKeyGuard.refusal)
    }
  }

  /// The driver's synthetic items still pinned in Orbit, with the search key that finds each.
  func leftoverPins() -> [(label: String, searchKey: String)] {
    guard let pinned = try? store.pinnedIDs() else { return [] }
    return pinned.intersection(created).map { id in
      let label = labels[id] ?? "item"
      return (label, TokenFactory.searchKey(runTag: tokens.runTag, label: label))
    }
  }

  // MARK: - The item-id marker

  private static let marker = NSPasteboard.PasteboardType(PasteboardShape.marker)

  /// The item ID in the marker on the pasteboard's first item (Orbit's random ID, not content).
  func currentMarkerID() -> String? { Session.markerID(on: board) }
  static func markerID(on board: NSPasteboard) -> String? {
    board.pasteboardItems?.first?.data(forType: marker).flatMap { String(data: $0, encoding: .utf8) }
  }

  func markedItemCount() -> Int { (board.pasteboardItems ?? []).filter { $0.types.contains(Session.marker) }.count }

  // MARK: - One write

  /// Opens the panels, makes Orbit write `item` by `trigger`, and observes the outcome:
  /// what reached the target (size only), the ⌘V events Orbit posted, focus, the pasteboard's
  /// type list and item-id marker, and whether Orbit treated the write as its own.
  func write(_ item: SyntheticItem, path: WritePath, into target: TargetApp,
             trigger: () throws -> Trigger) throws -> PasteObservation {
    defer {
      armed = nil
      try? closePanels()
    }
    let window = try targets.windows[target] ?? targets.window(target)
    guard targets.isFront(window) else { throw DriverError("target was not frontmost before the trial") }
    let app = AXUIElementCreateApplication(window.pid)
    AXUIElementSetMessagingTimeout(app, 0.3)
    guard let field: AXUIElement = axAttribute(app, kAXFocusedUIElementAttribute) else {
      throw DriverError("target input focus unknown")
    }
    let sizeBefore = try targets.inputSize(window)
    let countBefore = try store.itemCount()
    guard let stored = try store.item(item.id) else { throw DriverError("item missing from Orbit's store") }

    let frames = try showPanels()
    let action = try trigger()
    var clickAim: Aim?
    if case .click(let spot, _, _) = action { clickAim = try point(for: spot, in: frames) }
    let changeBefore = board.changeCount
    orbitPasteKeyDowns = 0
    vetoed = false
    activations = 0
    armed = path.pastes ? (window, changeBefore + 1, app, field, item.id) : nil
    guard eventTap.map({ CGEvent.tapIsEnabled(tap: $0) }) == true else { throw DriverError("event guard stopped") }
    let pointer = Input.pointer
    defer { if clickAim != nil { Input.movePointer(to: pointer) } }

    switch action {
    case .key(let key, let modifiers):
      let event: ClipGuard.Event = switch key {
      case .returnKey: .returnKey(item.id)
      case .digit(let digit): .quickSlot(digit, item.id)
      }
      try act(event) {
        try Input.key(try key.keyCode, flags: modifiers.cgFlags, to: orbit.processIdentifier)
      }
    case .click(_, let movement, let modifiers):
      guard let clickAim, clickAim.place.id == item.id else { throw DriverError("the click had no target") }
      try confirm(clickAim, flags: modifiers.cgFlags)
      try act(.click(clickAim.place)) {
        try Input.click(at: clickAim.point, movement: movement, flags: modifiers.cgFlags)
      }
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
    let markedItems = markedItemCount()
    let markerID = currentMarkerID()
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
}
