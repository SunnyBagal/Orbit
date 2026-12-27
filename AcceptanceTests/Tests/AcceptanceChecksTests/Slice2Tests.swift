import AcceptanceChecks
import CoreGraphics
import Testing

/// A small simulation of Orbit for slice 2's checks: two screens, hover with a dwell and a
/// leave delay, keyboard mode, a query, the preview, pins and selection. It behaves as the
/// spec says unless one of the fault switches is on.
@MainActor
private final class Sim: Slice2Harness {
  struct Item {
    let id: String
    let panel: Panel
    var stamp: Int
    let size: Int
    let label: String
  }

  // Faults.
  var saved: [Bool: Bool] = [:]
  var hoverEverywhere = false
  var dwellSeconds = 0.2
  var leaveDelay = 0.3
  var gapCloses = false
  var hotkeyActivates = false
  var hotkeyOpensHover = false
  var hoverTakesKeys = false
  var hotkeyClosesHover = false
  var hotkeyAgainCloses = false
  var spaceTypes = false
  var escapeClosesAtOnce = false
  var noMatchReturnCopies = false
  var arrowsIgnored = false
  var queryIgnored = false
  var menuEntries: [MenuEntry]?
  var deleteTakesNeighbour = false
  var panelShift: CGFloat = 0
  var fullScreenWorks = true
  var secondSpace = true
  var accessibilityDeniedRun = false
  var denied = DeniedObservation(markerMatches: true, targetDelta: 0, orbitPasteKeyDowns: 0, hintShown: true,
                                 explanationShown: true, targetStayedFrontmost: true)
  var ownerGrants = true

  var screenList = [
    ScreenInfo(frame: CGRect(x: 0, y: 0, width: 1512, height: 982), hasNotch: true, menuBarHeight: 37,
               hoverArea: CGRect(x: 656, y: 0, width: 200, height: 37)),
    ScreenInfo(frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080), hasNotch: false, menuBarHeight: 25,
               hoverArea: CGRect(x: 2372, y: 0, width: 200, height: 25)),
  ]

  // State.
  var counts = TrialCounts(trialsPerApp: 50, clickTrials: 50, latencyTrials: 10)
  var interrupted = false
  private(set) var clock = 0.0
  private var pointer = CGPoint(x: 700, y: 500)
  private var state: PanelState = .closed
  private var openScreen: ScreenInfo?
  private var query = ""
  private var preview = false
  private var activePanel: Panel = .text
  private var selected: [Panel: String] = [:]
  private var items: [Item] = []
  private var pins: [String] = []
  private var stamp = 0
  private var dwellStart: Double?
  private var leftAt: Double?
  private(set) var activationCount = 0
  private(set) var orbitPasteCount = 0
  private(set) var pasteboardChangeCount = 0
  private var sizes: [TargetApp: Int] = [:]
  private var prepared: Set<TargetApp> = []

  // MARK: Simulation

  private func screen(at point: CGPoint) -> ScreenInfo? { screenList.first { $0.frame.contains(point) } }

  private func hoverEnabled(_ screen: ScreenInfo) -> Bool {
    hoverEverywhere || (saved[screen.hasNotch] ?? screen.hasNotch)
  }

  private func frames(on screen: ScreenInfo) -> (images: CGRect, text: CGRect) {
    let top = screen.frame.minY + screen.menuBarHeight
    return (CGRect(x: screen.hoverArea.minX - 440 + panelShift, y: top, width: 440, height: 360),
            CGRect(x: screen.hoverArea.maxX + panelShift, y: top, width: 440, height: 360))
  }

  private func inUnion(_ point: CGPoint) -> Bool {
    guard let openScreen else { return false }
    let (images, text) = frames(on: openScreen)
    let gap = CGRect(x: images.maxX, y: images.minY, width: text.minX - images.maxX, height: images.height)
    return openScreen.hoverArea.contains(point) || images.contains(point) || text.contains(point)
      || (!gapCloses && gap.contains(point))
  }

  private func update() {
    switch state {
    case .closed:
      if let screen = screen(at: pointer), hoverEnabled(screen), screen.hoverArea.contains(pointer) {
        let start = dwellStart ?? clock
        dwellStart = start
        if clock - start >= dwellSeconds { open(.hover, on: screen) }
      } else {
        dwellStart = nil
      }
    case .hover:
      if inUnion(pointer) {
        leftAt = nil
      } else {
        let left = leftAt ?? clock
        leftAt = left
        if clock - left >= leaveDelay { closeNow() }
      }
    default: break
    }
  }

  private func unpinned(_ panel: Panel) -> [String] {
    items.filter { $0.panel == panel && !pins.contains($0.id) }.sorted { $0.stamp > $1.stamp }.map(\.id)
  }

  private func pinned(_ panel: Panel) -> [String] {
    pins.filter { id in items.first { $0.id == id }?.panel == panel }
  }

  private func textRows() -> [String?] {
    let pinsHere = pinned(.text)
    let history = unpinned(.text).map { Optional($0) }
    return pinsHere.isEmpty ? history : [nil] + pinsHere.map { Optional($0) } + [nil] + history
  }

  private func open(_ mode: PanelState, on screen: ScreenInfo) {
    state = mode
    openScreen = screen
    query = ""
    preview = false
    dwellStart = nil
    leftAt = nil
    let newest = items.filter { !pins.contains($0.id) }.max { $0.stamp < $1.stamp }
    activePanel = newest?.panel ?? .text
    selected[.text] = unpinned(.text).first
    selected[.images] = unpinned(.images).first
    if mode == .keyboard && hotkeyActivates { activationCount += 1 }
  }

  private func closeNow() {
    state = .closed
    openScreen = nil
    query = ""
    preview = false
    leftAt = nil
  }

  private func move(_ offset: Int) {
    guard !arrowsIgnored else { return }
    if activePanel == .images {
      let list = unpinned(.images)
      guard let index = list.firstIndex(where: { $0 == selected[.images] }) else { return }
      selected[.images] = list[min(max(0, index + offset), list.count - 1)]
      return
    }
    let rows = textRows()
    guard var row = rows.firstIndex(where: { $0 == selected[.text] }) else { return }
    row += offset
    while rows.indices.contains(row), rows[row] == nil { row += offset }
    if rows.indices.contains(row) { selected[.text] = rows[row] }
  }

  private func ownWrite(_ id: String?) {
    pasteboardChangeCount += 1
    guard let id, let index = items.firstIndex(where: { $0.id == id }) else { return }
    stamp += 1
    items[index].stamp = stamp
  }

  private func remove(_ id: String) {
    items.removeAll { $0.id == id }
    pins.removeAll { $0 == id }
  }

  private func add(_ label: String, panel: Panel) -> SyntheticItem {
    stamp += 1
    pasteboardChangeCount += 1
    let id = "item\(stamp)"
    let size = panel == .images ? 0 : 100 + stamp
    items.append(Item(id: id, panel: panel, stamp: stamp, size: size, label: label))
    return SyntheticItem(id: id, label: label, size: size, isImage: panel == .images)
  }

  // MARK: Slice 1

  func pause(_ seconds: Double) {
    clock += seconds
    update()
  }

  func prepare(_ target: TargetApp) throws { prepared.insert(target) }
  func close(_ target: TargetApp) throws { prepared.remove(target) }
  func copyText(_ label: String) throws -> SyntheticItem { add(label, panel: .text) }
  func copyImage() throws -> SyntheticItem { add("image", panel: .images) }

  func pin(_ item: SyntheticItem) throws {
    guard try quickSlotIDs().first == item.id else { throw HarnessError("not the newest") }
    pins.append(item.id)
  }

  func unpin(_ item: SyntheticItem) throws { pins.removeAll { $0 == item.id } }
  func pinCount(_ panel: Panel) throws -> Int { pinned(panel).count }

  func quickSlotIDs() throws -> [String] {
    Array(items.filter { !pins.contains($0.id) }.sorted { $0.stamp > $1.stamp }.map(\.id).prefix(9))
  }

  func openPanels() throws {
    guard state == .closed else { throw HarnessError("panels were already open before the hotkey") }
    try pressHotkey()
    guard state.isOpen else { throw HarnessError("hotkey did not open the panels") }
  }

  func closePanels() throws { closeNow() }
  func selectedTextRows() -> Int? { 1 }
  func badgeLayout() throws -> BadgeLayout { BadgeLayout(expected: [:], visible: [], badges: []) }

  func write(_ item: SyntheticItem, path: WritePath, into target: TargetApp,
             trigger: () throws -> Trigger) throws -> PasteObservation {
    guard prepared.contains(target) else { throw HarnessError("target not prepared") }
    try openPanels()
    defer { closeNow() }
    _ = try trigger()
    let chosen = selected[activePanel]
    let size = items.first { $0.id == chosen }.map { $0.panel == .images ? 1 : $0.size } ?? 0
    if path.pastes {
      orbitPasteCount += 1
      sizes[target, default: 0] += size
    }
    ownWrite(chosen)
    return PasteObservation(
      path: path, expectedDelta: item.pasteDelta, actualDelta: path.pastes ? size : 0,
      orbitPasteKeyDowns: path.pastes ? 1 : 0, vetoed: false, markerMatches: chosen == item.id, markedItems: 1,
      typesMatch: true, targetStayedFrontmost: true, activationsDuringTrial: 0, panelsClosed: true,
      ownWriteTouched: true, itemCountUnchanged: true, copiesUnchanged: true)
  }

  func nudgePointer() -> Double { 0 }
  func timeCapture(_ label: String, from source: CopySource) throws -> Double? { 100 }

  // MARK: Slice 2

  func screens() -> [ScreenInfo] { screenList }
  func screenIndex(of target: TargetApp) -> Int? { 0 }
  func savedOpenOnHover(notchScreens: Bool) -> Bool? { saved[notchScreens] }
  func savedHoverDwellMs() -> Int? { nil }

  func movePointer(to point: CGPoint) {
    pointer = point
    update()
  }

  func sweepPointer(from start: CGPoint, to end: CGPoint, seconds: Double) {
    let steps = 30
    for step in 1...steps {
      let fraction = CGFloat(step) / CGFloat(steps)
      pointer = CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
      pause(seconds / Double(steps))
    }
  }

  func pressHotkey() throws {
    switch state {
    case .hover:
      if hotkeyClosesHover { closeNow() } else { state = .keyboard }
    case .keyboard, .openUnknownMode:
      if hotkeyAgainCloses { closeNow() } else { move(1) }
    case .closed:
      open(hotkeyOpensHover ? .hover : .keyboard, on: screen(at: pointer) ?? screenList[0])
    }
  }

  func sendKey(_ key: PanelKey, _ modifiers: KeyModifiers) throws {
    guard state == .keyboard else { return }  // hover panels don't take keys
    switch key {
    case .escape:
      if escapeClosesAtOnce || (query.isEmpty && !preview) { closeNow() }
      else if !query.isEmpty { query = "" }
      else { preview = false }
    case .space:
      if query.isEmpty && !spaceTypes { preview.toggle() } else { query += " " }
    case .y where modifiers == .command:
      preview.toggle()
    case .returnKey:
      let matches = query.isEmpty || items.contains { searchQuery(for: $0) == query }
      if !matches {
        if noMatchReturnCopies { pasteboardChangeCount += 1 }
        return
      }
      if modifiers.contains(.command) {
        ownWrite(selected[activePanel])
        closeNow()
      }
    case .left: if !arrowsIgnored { activePanel = .images }
    case .right: if !arrowsIgnored { activePanel = .text }
    case .up, .down:
      let offset = key == .up ? -1 : 1
      guard modifiers == [.option, .command] else { return move(offset) }
      guard let id = selected[.text], let index = pins.firstIndex(of: id), pins.indices.contains(index + offset) else {
        return
      }
      pins.swapAt(index, index + offset)
    case .p where modifiers == .command:
      guard let id = selected[activePanel] else { return }
      if pins.contains(id) { pins.removeAll { $0 == id } } else { pins.append(id) }
    case .delete where modifiers == .command:
      guard let id = selected[activePanel] else { return }
      let rows = unpinned(.text)
      remove(id)
      if deleteTakesNeighbour, let index = rows.firstIndex(of: id), rows.indices.contains(index + 1) {
        remove(rows[index + 1])
      }
      selected[.text] = unpinned(.text).first
    default: break
    }
  }

  private func searchQuery(for item: Item) -> String { "key-" + item.label }
  func searchQuery(for item: SyntheticItem) -> String { "key-" + item.label }

  func typeQuery(_ text: String) throws {
    for character in text {
      if character == " " { try sendKey(.space, []) } else if state == .keyboard { query.append(character) }
    }
    guard !queryIgnored, let match = items.first(where: { searchQuery(for: $0) == query }) else { return }
    activePanel = match.panel
    selected[match.panel] = match.id
  }

  func typeThroughSystem(_ text: String, expecting target: TargetApp) throws {
    guard isFrontmost(target) else { throw HarnessError("target not frontmost") }
    if state == .keyboard || (state == .hover && hoverTakesKeys) { query += text } else { sizes[target, default: 0] += text.count }
  }

  func panels() -> PanelsObservation {
    guard state.isOpen, let openScreen else { return PanelsObservation(state: .closed) }
    let (images, text) = frames(on: openScreen)
    return PanelsObservation(state: state, images: images, text: text)
  }

  func queryLength() -> Int? { state.isOpen ? query.count : nil }
  func previewOpen() -> Bool { state.isOpen && preview }
  func inputSize(_ target: TargetApp) throws -> Int { sizes[target] ?? 0 }
  func isFrontmost(_ target: TargetApp) -> Bool { prepared.contains(target) }
  var orbitProcessUnchanged: Bool { true }

  func unpinnedIDs(_ panel: Panel) throws -> [String] { unpinned(panel) }
  func pinnedIDs(_ panel: Panel) throws -> [String] { pinned(panel) }
  func itemExists(_ id: String) throws -> Bool { items.contains { $0.id == id } }

  func copySelectedItem() throws -> String? {
    guard state == .keyboard else { return nil }
    let id = selected[activePanel]
    ownWrite(id)
    closeNow()
    return id
  }

  func selectedTextRow() -> Int? {
    guard state.isOpen, let id = selected[.text] else { return nil }
    return textRows().firstIndex(of: id)
  }

  func contextMenu(on spot: Trigger.Spot, choose: MenuEntry?) throws -> [MenuEntry] {
    guard state.isOpen else { throw HarnessError("panels closed") }
    let id: String
    switch spot {
    case .newestRow(let item):
      guard unpinned(.text).first == item.id else { throw HarnessError("not the newest row") }
      id = item.id
    case .newestTile(let item):
      guard unpinned(.images).first == item.id else { throw HarnessError("not the newest tile") }
      id = item.id
    }
    let entries = menuEntries ?? MenuEntry.expected(pinned: pins.contains(id))
    switch choose {
    case .preview: preview = true
    case .pin: pins.append(id)
    case .delete: remove(id)
    default: break
    }
    return entries
  }

  func setFullScreen(_ on: Bool, _ target: TargetApp) throws -> Bool { on ? fullScreenWorks : true }
  func switchDesktopSpace(forward: Bool) throws -> Bool { secondSpace }

  func returnWithoutAccessibility(_ item: SyntheticItem, into target: TargetApp) throws -> DeniedObservation { denied }
  func waitForOwnerToGrantAccessibility() -> Bool { ownerGrants }

  /// The driver's pins left behind.
  var pinTotal: Int { pins.count }
}

@MainActor
private func run(_ id: String, _ sim: Sim) throws -> CheckResult {
  let check = try #require(Slice2.checks.first { $0.id == id })
  return try check.run(on: sim)
}

@MainActor
private func status(_ id: String, _ configure: (Sim) -> Void = { _ in }) throws -> Status {
  let sim = Sim()
  configure(sim)
  return try run(id, sim).status
}

@Suite("Slice 2 checks")
@MainActor
struct Slice2Tests {
  @Test("Slice 2 builds A002 and A009–A022 with their hardware needs, alongside slice 1")
  func registers() {
    let ids = Slice2.checks.map(\.id)
    #expect(ids == ["A002"] + (9...22).map { String(format: "A%03d", $0) })
    let needs = Dictionary(uniqueKeysWithValues: Slice2.checks.map { ($0.id, $0.requirements) })
    #expect(needs["A009"] == [.notch] && needs["A012"] == [.notch, .screenWithoutNotch])
    #expect(needs["A021"] == [.fullScreenApp] && needs["A022"] == [.screenWithoutNotch])
    #expect(needs["A010"] == [] && needs["A020"] == [])
    #expect(Registry.slices().contains { $0 == Slice2.self } && Registry.slices().contains { $0 == Slice1.self })
    let resolved = Registry.resolveLinked()
    #expect(resolved.conflicts.isEmpty && ids.allSatisfy { resolved.checks[$0] != nil })
  }

  @Test("A002: keyboard mode without activation; activating or opening in hover mode fails")
  func a002() throws {
    #expect(try status("A002") == .pass)
    #expect(try status("A002") { $0.hotkeyActivates = true } == .fail)
    #expect(try status("A002") { $0.hotkeyOpensHover = true } == .fail)
  }

  @Test("A009: a dwell opens and a fast pass doesn't; no dwell at all fails; hover off is skipped")
  func a009() throws {
    let sim = Sim()
    let result = try run("A009", sim)
    #expect(result.status == .pass && result.details["dwellsPassed"] == .int(5) && result.details["passesPassed"] == .int(5))
    #expect(try status("A009") { $0.dwellSeconds = 0 } == .fail)
    #expect(try status("A009") { $0.saved[true] = false } == .skipped)
    #expect(try status("A009") { $0.screenList.removeFirst() } == .skipped)
  }

  @Test("A010: typing reaches TextEdit with hover panels open; keys taken by Orbit fail")
  func a010() throws {
    #expect(try status("A010") == .pass)
    #expect(try status("A010") { $0.hoverTakesKeys = true } == .fail)
    #expect(try status("A010") { $0.saved = [true: false, false: false] } == .skipped)
  }

  @Test("A011: the gap keeps panels open, leaving closes them after ~300 ms, the hotkey switches mode")
  func a011() throws {
    let sim = Sim()
    let result = try run("A011", sim)
    #expect(result.status == .pass)
    #expect(try status("A011") { $0.gapCloses = true } == .fail)
    #expect(try status("A011") { $0.leaveDelay = 0 } == .fail)
    #expect(try status("A011") { $0.leaveDelay = 1.2 } == .fail)
    #expect(try status("A011") { $0.hotkeyClosesHover = true } == .fail)
  }

  @Test("A012: defaults per screen type; a changed setting is skipped; ignoring the setting fails")
  func a012() throws {
    let sim = Sim()
    let result = try run("A012", sim)
    #expect(result.status == .pass && result.details["notchHoverOn"] == .flag(true)
      && result.details["otherHoverOn"] == .flag(false))
    #expect(try status("A012") { $0.saved[false] = true } == .skipped)
    #expect(try status("A012") { $0.hoverEverywhere = true } == .fail)
  }

  @Test("A013: a query then Return pastes the queried item in every app; an ignored query fails")
  func a013() throws {
    let sim = Sim()
    let result = try run("A013", sim)
    #expect(result.status == .pass && result.details["passed"] == .int(15) && result.details["TerminalPassed"] == .int(5))
    #expect(try status("A013") { $0.queryIgnored = true } == .fail)
  }

  @Test("A014: Space previews only with an empty query, typed spaces reach it, ⌘Y toggles")
  func a014() throws {
    #expect(try status("A014") == .pass)
    #expect(try status("A014") { $0.spaceTypes = true } == .fail)
  }

  @Test("A015: Esc clears then closes; Return with no matches does nothing")
  func a015() throws {
    #expect(try status("A015") == .pass)
    #expect(try status("A015") { $0.escapeClosesAtOnce = true } == .fail)
    #expect(try status("A015") { $0.noMatchReturnCopies = true } == .fail)
  }

  @Test("A016: the hotkey again moves the selection down; closing on it fails")
  func a016() throws {
    #expect(try status("A016") == .pass)
    #expect(try status("A016") { $0.hotkeyAgainCloses = true } == .fail)
  }

  @Test("A017: arrows switch and move, the newest copy starts selected; ignored arrows fail")
  func a017() throws {
    let sim = Sim()
    let result = try run("A017", sim)
    #expect(result.status == .pass && result.details["passed"] == .int(6))
    #expect(try status("A017") { $0.arrowsIgnored = true } == .fail)
  }

  @Test("A018: seven menu entries on rows and tiles, menu actions work, the driver's pin is removed")
  func a018() throws {
    let sim = Sim()
    #expect(try run("A018", sim).status == .pass)
    #expect(sim.pinTotal == 0)
    #expect(try status("A018") { $0.menuEntries = [.paste, .pastePlainText, .pin, .preview] } == .fail)
  }

  @Test("A019: ⌘P, ⌥⌘↑/↓ and ⌘⌫ act on the selection only; the driver's pins are removed")
  func a019() throws {
    let sim = Sim()
    #expect(try run("A019", sim).status == .pass)
    #expect(sim.pinTotal == 0)
    #expect(try status("A019") { $0.deleteTakesNeighbour = true } == .fail)
  }

  @Test("A020: skipped unless the owner denied Accessibility; copy-only with hint, then paste after granting")
  func a020() throws {
    let plain = try run("A020", Sim())
    #expect(plain.status == .skipped && plain.reason.contains("--accessibility-denied"))
    #expect(try status("A020") { $0.accessibilityDeniedRun = true } == .pass)
    #expect(try status("A020") {
      $0.accessibilityDeniedRun = true
      $0.denied.hintShown = false
    } == .fail)
    #expect(try status("A020") {
      $0.accessibilityDeniedRun = true
      $0.denied.orbitPasteKeyDowns = 1
    } == .skipped)
    #expect(try status("A020") {
      $0.accessibilityDeniedRun = true
      $0.ownerGrants = false
    } == .skipped)
  }

  @Test("A021: full screen and a second Space; a missing part is skipped, never passed")
  func a021() throws {
    let sim = Sim()
    let result = try run("A021", sim)
    #expect(result.status == .pass && result.details["planned"] == .int(8))
    #expect(try status("A021") { $0.secondSpace = false } == .skipped)
    #expect(try status("A021") { $0.fullScreenWorks = false } == .skipped)
    #expect(try status("A021") { $0.dwellSeconds = 5 } == .fail)
  }

  @Test("A022: panels hang from the top centre of a screen without a notch; off-centre fails")
  func a022() throws {
    #expect(try status("A022") == .pass)
    #expect(try status("A022") { $0.panelShift = 30 } == .fail)
  }

  @Test("Placement allows 2 pt and checks screen, menu bar and centre")
  func placement() {
    let screen = ScreenInfo(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), hasNotch: false, menuBarHeight: 25,
                            hoverArea: CGRect(x: 860, y: 0, width: 200, height: 25))
    let images = CGRect(x: 420, y: 25, width: 440, height: 360)
    let text = CGRect(x: 1060, y: 25, width: 440, height: 360)
    #expect(PanelPlacement.failures(images: images, text: text, on: screen).isEmpty)
    #expect(PanelPlacement.failures(images: images.offsetBy(dx: 1, dy: 2), text: text.offsetBy(dx: 0, dy: 2),
                                    on: screen).isEmpty)
    #expect(PanelPlacement.failures(images: images.offsetBy(dx: 0, dy: 8), text: text.offsetBy(dx: 0, dy: 8), on: screen)
      == ["panels don't hang from the menu bar"])
    #expect(PanelPlacement.failures(images: images.offsetBy(dx: 40, dy: 0), text: text.offsetBy(dx: 40, dy: 0), on: screen)
      == ["panels not centred on the screen"])
    #expect(PanelPlacement.failures(images: images.offsetBy(dx: 2000, dy: 0), text: text.offsetBy(dx: 2000, dy: 0),
                                    on: screen).contains("panels not on the active screen"))
  }

  @Test("A fast pass spends at most a third of the dwell over the hover area and stays on screen")
  func passPlan() {
    let screen = Sim().screenList[0]
    for index in 0..<4 {
      let (start, end) = HoverPlan.pass(index, on: screen)
      #expect(screen.frame.contains(start) && screen.frame.contains(end))
      #expect(!screen.hoverArea.contains(start) && !screen.hoverArea.contains(end))
      let seconds = HoverPlan.passSeconds(index, on: screen, dwellMs: 200)
      let inside = seconds * Double(screen.hoverArea.width / abs(end.x - start.x))
      #expect(inside <= 0.2 / 3 + 0.001)
    }
    #expect(HoverPlan.pass(0, on: screen).start.x < HoverPlan.pass(1, on: screen).start.x)
    let away = HoverPlan.away(on: screen)
    #expect(screen.frame.contains(away) && away.y > screen.menuBarHeight + 360)
    #expect(HoverPlan.enabled(saved: nil, hasNotch: true) && !HoverPlan.enabled(saved: nil, hasNotch: false))
    #expect(HoverPlan.dwellMs(saved: nil) == 200 && HoverPlan.dwellMs(saved: 350) == 350)
  }

  @Test("The denied observation lists each unmet expectation")
  func deniedFailures() {
    let good = DeniedObservation(markerMatches: true, targetDelta: 0, orbitPasteKeyDowns: 0, hintShown: true,
                                 explanationShown: true, targetStayedFrontmost: true)
    #expect(good.failures.isEmpty)
    var bad = good
    bad.targetDelta = nil
    bad.explanationShown = false
    #expect(bad.failures == ["target input size unavailable", "no explanation offering System Settings"])
    #expect(MenuEntry.expected(pinned: true) == [.paste, .pastePlainText, .unpin, .preview, .delete, .addToShelf, .addToQueue])
  }
}
