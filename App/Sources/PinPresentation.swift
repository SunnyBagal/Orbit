import AppKit
import Carbon.HIToolbox
import ClipCore

extension NSEvent {
  /// What the key types while ⌘ is held, in small letters: macOS and its menus go by this too. A Russian or
  /// Hindi layout then gives Latin letters, and Dvorak - QWERTY ⌘ gives QWERTY's.
  var commandKey: String? {
    // With Caps Lock, Russian - PC types its own letters under ⌘ too, so the key is asked for ⌘ alone.
    let typed = modifierFlags.contains(.capsLock) ? characters(byApplyingModifiers: .command) ?? characters : characters
    return typed?.lowercased()
  }
}

enum PinShortcuts {
  enum Action: Equatable { case slot(Int), toggle, move(Int), delete, queue }

  private static let numberKeys = [
    kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
    kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
  ]
  private static let keypadKeys = [
    kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
    kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
  ]

  /// 1 to 9 by the place of the key: French needs Shift for its digits, and Hindi has digits of its own.
  static func number(_ key: Int) -> Int? {
    (numberKeys.firstIndex(of: key) ?? keypadKeys.firstIndex(of: key)).map { $0 + 1 }
  }

  static func action(_ key: Int, _ characters: String?, _ modifiers: NSEvent.ModifierFlags) -> Action? {
    let flags = modifiers.intersection([.shift, .control, .option, .command])
    if flags == [.command, .option] {
      if key == kVK_UpArrow { return .move(-1) }
      if key == kVK_DownArrow { return .move(1) }
    }
    guard flags == .command else { return nil }
    if let number = number(key) { return .slot(number) }
    if key == kVK_Delete { return .delete }
    if characters?.lowercased() == "p" { return .toggle }
    if characters?.lowercased() == "e" { return .queue }
    return nil
  }
}

struct QuickSlots: Sendable {
  private var ids: [ItemID] = []

  init() {}

  init(store: ClipStore) throws { ids = try store.quickSlots().map(\.id) }

  func item(at slot: Int) -> ItemID? {
    guard slot > 0, slot <= ids.count else { return nil }
    return ids[slot - 1]
  }

  func badge(for id: ItemID) -> String? { ids.firstIndex(of: id).map { "⌘\($0 + 1)" } }
}

final class PinSlotBadge: NSView {
  static let badgeSize = NSSize(width: 27, height: 18)
  private let label = NSTextField(labelWithString: "")

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.cornerRadius = 4
    layer?.backgroundColor = NSColor(PanelPalette.pinBadgeBackdrop).cgColor
    label.textColor = NSColor(PanelPalette.primaryText)
    label.font = .systemFont(ofSize: 11, weight: .semibold)
    label.alignment = .center
    label.usesSingleLineMode = true
    addSubview(label)
    isHidden = true
  }

  required init?(coder: NSCoder) { nil }

  override var intrinsicContentSize: NSSize {
    isHidden ? NSSize(width: 0, height: Self.badgeSize.height) : Self.badgeSize
  }

  override func layout() {
    super.layout()
    let size = label.fittingSize
    let h = min(bounds.height, ceil(size.height))
    let w = min(bounds.width, ceil(size.width))
    label.frame = NSRect(
      x: floor((bounds.width - w) / 2),
      y: floor((bounds.height - h) / 2),
      width: w,
      height: h
    )
  }

  func show(_ title: String?) {
    label.stringValue = title ?? ""
    isHidden = title == nil
    needsLayout = true
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The dedicated pins prefix projected over ClipCore's existing fixed-size
/// recency windows. Only the pinned items and their raw ranks are kept here.
struct PinHistoryProjection: Sendable {
  struct Pin: Sendable {
    let id: ItemID
    let title: String
  }

  enum Changed: Error { case duringRead }

  private(set) var pins: [Pin] = []
  private var rawPins: [Int] = []
  private var rankHints: [ItemID: Int] = [:]

  var firstHistoryRow: Int { pins.isEmpty ? 0 : pins.count + 2 }

  init() {}

  init(store: ClipStore, panel: Panel, previous: Self = Self()) throws {
    let rows = try store.pins(panel)
    guard !rows.isEmpty else { return }
    let reference = try store.panelDisplayRows(panel, startingAt: 0)
    for row in rows {
      try Task.checkCancellation()
      let state = PanelReloadState(selection: row.id, firstVisible: nil, userHasMoved: true, viewportAtTop: true)
      let snapshot = try store.panelDisplaySnapshot(panel, firstVisibleRow: 0, restoring: state,
                                                    selectedRowHint: previous.rankHints[row.id])
      guard snapshot.window == reference, snapshot.selectedID == row.id, let index = snapshot.selectedRow else {
        throw Changed.duringRead
      }
      pins.append(Pin(id: row.id, title: String(row.title.prefix(120))))
      rankHints[row.id] = index
      rawPins.append(index)
    }
    rawPins.sort()
  }

  func visibleCount(rawCount: Int) -> Int {
    rawCount + headings(rawCount: rawCount).count
  }

  func headings(rawCount: Int) -> [Int] {
    guard !pins.isEmpty else { return [] }
    return rawCount > pins.count ? [0, pins.count + 1] : [0]
  }

  func heading(at display: Int, rawCount: Int) -> String? {
    let indices = headings(rawCount: rawCount)
    guard let index = indices.firstIndex(of: display) else { return nil }
    return index == 0 ? "Pins" : "History"
  }

  func pinnedItem(at display: Int) -> Pin? {
    guard display > 0, display <= pins.count else { return nil }
    return pins[display - 1]
  }

  func pinIndex(for id: ItemID) -> Int? { pins.firstIndex { $0.id == id }.map { $0 + 1 } }

  func rawIndex(for display: Int) -> Int? {
    guard display >= firstHistoryRow else { return nil }
    var raw = display - firstHistoryRow
    for hidden in rawPins {
      if hidden > raw { break }
      raw += 1
    }
    return raw
  }

  func displayIndex(forRaw raw: Int) -> Int? {
    guard !pins.isEmpty else { return raw }
    let earlier = rawPins.firstIndex { $0 >= raw } ?? rawPins.count
    guard !rawPins.indices.contains(earlier) || rawPins[earlier] != raw else { return nil }
    return firstHistoryRow + raw - earlier
  }
}

struct PinsPanelSnapshot: Sendable {
  let text: PinHistoryProjection
  let images: PinHistoryProjection
  let slots: QuickSlots
  let initialPanel: Panel?

  init(store: ClipStore, previous: Self?) throws {
    try Task.checkCancellation()
    text = try PinHistoryProjection(store: store, panel: .text, previous: previous?.text ?? PinHistoryProjection())
    try Task.checkCancellation()
    images = try PinHistoryProjection(store: store, panel: .images, previous: previous?.images ?? PinHistoryProjection())
    try Task.checkCancellation()
    slots = try QuickSlots(store: store)
    initialPanel = try store.initialSelection()?.panel
  }
}

/// Presents a pins prefix and a moving window of recent history without retaining
/// the whole history or changing the core window's raw indexes.
@MainActor
final class HistoryPanelRows {
  struct Restoration {
    let selectedID: ItemID?
    let selectedRow: Int?
    let firstVisibleRow: Int
  }

  struct Row {
    let id: ItemID?
    let title: String
  }

  private let store: ClipStore
  private let panel: Panel
  private var rawCount = 0
  private var compactWindows: [CompactRowBuffer] = []
  private var anchorWindow: PanelDisplayWindow?
  private(set) var projection = PinHistoryProjection()

  init(store: ClipStore, panel: Panel) {
    self.store = store
    self.panel = panel
  }

  var count: Int { projection.visibleCount(rawCount: rawCount) }
  var headings: [Int] { projection.headings(rawCount: rawCount) }

  func row(at display: Int) -> Row? {
    guard (0..<count).contains(display) else { return nil }
    if let heading = projection.heading(at: display, rawCount: rawCount) { return Row(id: nil, title: heading) }
    if let pin = projection.pinnedItem(at: display) { return Row(id: pin.id, title: pin.title) }
    guard let raw = projection.rawIndex(for: display) else { return nil }
    for buffer in compactWindows {
      if let found = buffer.row(at: raw) { return Row(id: found.id, title: found.title) }
    }
    return nil
  }

  func itemID(at display: Int) -> ItemID? {
    guard (0..<count).contains(display) else { return nil }
    if projection.heading(at: display, rawCount: rawCount) != nil { return nil }
    if let pin = projection.pinnedItem(at: display) { return pin.id }
    guard let raw = projection.rawIndex(for: display) else { return nil }
    for buffer in compactWindows {
      if let id = buffer.itemID(at: raw) { return id }
    }
    return try? store.panelDisplayID(panel, at: raw)
  }

  func reset() {
    projection = PinHistoryProjection()
    compactWindows.removeAll(keepingCapacity: false)
    anchorWindow = nil
    rawCount = 0
  }

  func reload(
    using updated: PinHistoryProjection,
    firstVisible: Int = 0,
    atTop: Bool = true,
    preserving selection: ItemID? = nil,
    selectedRowHint: Int? = nil
  ) throws -> Restoration {
    let previous = projection
    let anchor = row(at: firstVisible)?.id
    let firstRaw = previous.rawIndex(for: firstVisible)
    let state = PanelReloadState(selection: selection,
      firstVisible: firstRaw == nil ? nil : anchor,
      userHasMoved: selection != nil, viewportAtTop: atTop)
    let snapshot = try store.panelDisplaySnapshot(panel, firstVisibleRow: firstRaw ?? 0, restoring: state,
      selectedRowHint: selectedRowHint.flatMap(previous.rawIndex(for:)))
    rawCount = snapshot.totalRows
    anchorWindow = snapshot.window
    compactWindows = [CompactRowBuffer(from: snapshot.window)]
    projection = updated

    let selectedRow: Int?
    if let selection, selection == snapshot.selectedID,
       let preserved = updated.pinIndex(for: selection) ?? snapshot.selectedRow.flatMap(updated.displayIndex(forRaw:)) {
      selectedRow = preserved
    } else if updated.firstHistoryRow < count {
      selectedRow = updated.firstHistoryRow
    } else {
      selectedRow = nil
    }

    let anchoredRow: Int
    if atTop { anchoredRow = 0 }
    else if let anchor, let pin = updated.pinIndex(for: anchor) { anchoredRow = pin }
    else if firstRaw != nil {
      anchoredRow = updated.displayIndex(forRaw: snapshot.firstVisibleRow) ?? firstVisible
    } else { anchoredRow = firstVisible }

    return Restoration(selectedID: selectedRow.flatMap(itemID(at:)), selectedRow: selectedRow,
                       firstVisibleRow: min(max(0, anchoredRow), max(0, count - 1)))
  }

  /// Refresh just the window around the viewport. A dense run of interleaved pins can
  /// make the raw span wider than one window, so load another only for a visible miss.
  func refreshVisible(_ displayed: Range<Int>) -> Bool {
    guard let previous = anchorWindow else { return false }
    let requested = displayed.compactMap(projection.rawIndex(for:))
    guard let first = requested.first, let last = requested.last else { return false }
    if compactWindows.count == 1, compactWindows[0].covers(first..<(last + 1), totalRows: rawCount) { return false }
    if compactWindows.count > 1, requested.allSatisfy({ raw in compactWindows.contains { $0.range.contains(raw) } }) {
      return false
    }
    var updatedBuffers: [CompactRowBuffer] = []
    var lastLoaded = previous
    for raw in requested where !updatedBuffers.contains(where: { $0.range.contains(raw) }) {
      let start = PanelDisplayWindow.start(near: raw)
      guard let page = try? store.panelDisplayRows(panel, startingAt: start, neighboring: lastLoaded),
            page.range.contains(raw) else { return false }
      lastLoaded = page
      updatedBuffers.append(CompactRowBuffer(from: page))
    }
    anchorWindow = lastLoaded
    compactWindows = updatedBuffers
    return true
  }
}
