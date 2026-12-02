import AppKit
import ClipCore

/// The notch rect and the two panel frames hanging either side of it.
/// Screens without a notch use a notch-sized area at the top centre.
struct NotchGeometry {
  let notchRect: NSRect
  let leftPanelRect: NSRect
  let rightPanelRect: NSRect
  let gapRect: NSRect

  @MainActor
  init(screen: NSScreen, panelSize: NSSize = NSSize(width: 440, height: 360)) {
    let frame = screen.frame
    let menuBarHeight = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY,
                            NSStatusBar.system.thickness)
    let notchWidth: CGFloat
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      notchWidth = right.minX - left.maxX
    } else {
      notchWidth = 200
    }
    self.init(screenFrame: frame, menuBarHeight: menuBarHeight, notchWidth: notchWidth, panelSize: panelSize)
  }

  init(screenFrame frame: NSRect, menuBarHeight: CGFloat, notchWidth: CGFloat,
       panelSize: NSSize = NSSize(width: 440, height: 360)) {
    let top = frame.maxY - menuBarHeight
    notchRect = NSRect(x: frame.midX - notchWidth / 2, y: top, width: notchWidth, height: menuBarHeight)
    leftPanelRect = NSRect(x: notchRect.minX - panelSize.width, y: top - panelSize.height, width: panelSize.width, height: panelSize.height)
    rightPanelRect = NSRect(x: notchRect.maxX, y: top - panelSize.height, width: panelSize.width, height: panelSize.height)
    gapRect = NSRect(x: notchRect.minX, y: top - panelSize.height, width: notchWidth, height: panelSize.height)
  }

  func containsHoverPoint(_ point: NSPoint) -> Bool {
    notchRect.contains(point) || leftPanelRect.contains(point) ||
      rightPanelRect.contains(point) || gapRect.contains(point)
  }
}

/// A non-activating panel that can still become key (keyboard mode), so the
/// previous app stays frontmost while Orbit takes the keystrokes.
final class OrbitPanel: NSPanel {
  var onResignKey: (() -> Void)?
  var acceptsKeyboard = false
  override var canBecomeKey: Bool { acceptsKeyboard }
  override var canBecomeMain: Bool { false }
  override func resignKey() {
    super.resignKey()
    onResignKey?()
  }

  static func make(frame: NSRect, color: NSColor, grain: UInt8) -> OrbitPanel {
    let panel = overlay(frame: frame)
    let content = PanelSurface(frame: NSRect(origin: .zero, size: frame.size), fill: color, grain: grain)
    content.wantsLayer = true
    content.layer?.cornerRadius = 20
    content.layer?.cornerCurve = .continuous
    content.layer?.masksToBounds = true
    panel.contentView = content
    return panel
  }

  static func trackingWindow(frame: NSRect) -> OrbitPanel {
    let panel = overlay(frame: frame)
    panel.contentView = HoverTrackingView(frame: NSRect(origin: .zero, size: frame.size))
    return panel
  }

  private static func overlay(frame: NSRect) -> OrbitPanel {
    let panel = OrbitPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.hasShadow = false
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isMovable = false
    return panel
  }
}

/// A tiny deterministic tile drawn over an opaque fill, shared by light and dark appearance.
private final class PanelSurface: NSView {
  private let fill: NSColor
  private let pattern: NSColor?

  init(frame: NSRect, fill: NSColor, grain: UInt8) {
    self.fill = fill
    pattern = Self.noiseTile(grain: grain).map { NSColor(patternImage: $0) }
    super.init(frame: frame)
  }

  required init?(coder: NSCoder) { nil }

  override func draw(_ dirtyRect: NSRect) {
    fill.setFill()
    dirtyRect.fill()
    pattern?.setFill()
    if pattern != nil { dirtyRect.fill() }
  }

  private static func noiseTile(grain: UInt8) -> NSImage? {
    let side = 64
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    var state: UInt32 = 0x1585B2D3
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      state = state &* 1_664_525 &+ 1_013_904_223
      let alpha = UInt8((state >> 24) % UInt32(grain + 1))
      let channel = state & 0x8000 == 0 ? alpha : 0
      pixels[offset] = channel
      pixels[offset + 1] = channel
      pixels[offset + 2] = channel
      pixels[offset + 3] = alpha
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: side, height: side))
  }
}

final class HistoryCell: NSTableCellView {
  var itemID: ItemID?
}

/// Captures a click's item ID and modifiers before AppKit enters its tracking loop.
final class HistoryTableView: NSTableView {
  fileprivate private(set) var pressedItem: (id: ItemID, flags: NSEvent.ModifierFlags)?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let row = row(at: point)
    if row >= 0,
       let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell,
       let id = cell.itemID {
      // AppKit's tracking loop can run a capture refresh before dispatching the action.
      pressedItem = (id, event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }
    defer { pressedItem = nil }
    super.mouseDown(with: event)
  }

}

/// Fixed-height rows backed by one display window around the viewport.
@MainActor
final class TextListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  let table = HistoryTableView()
  let scrollView = NSScrollView()
  private let store: ClipStore
  private var displayWindow: PanelDisplayWindow?
  private var searchRows: [SearchDisplayRow]?
  private let noMatches = NSTextField(labelWithString: "No text matches")
  private var rowCount = 0
  private var selectedID: ItemID?
  /// The user chose a row (arrow keys, hotkey again, click) since the panel opened.
  private(set) var userHasMoved = false
  private var applyingSnapshot = false
  private var scrollRefreshScheduled = false
  /// Click on a row: an explicit choice, activated at once.
  var onActivate: ((ItemID, NSEvent.ModifierFlags) -> Void)?
  init(store: ClipStore) {
    self.store = store
    super.init()
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
    table.addTableColumn(column)
    table.headerView = nil
    table.rowHeight = 32
    table.usesAutomaticRowHeights = false
    table.allowsMultipleSelection = false  // ⌘/⇧-click keep their meaning (review fix 6)
    table.allowsEmptySelection = false
    table.backgroundColor = .clear
    table.style = .plain
    table.intercellSpacing = NSSize(width: 0, height: 0)
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.action = #selector(clicked)
    scrollView.documentView = table
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.autohidesScrollers = true
    noMatches.isHidden = true
    noMatches.textColor = NSColor.black.withAlphaComponent(0.8)
    noMatches.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(noMatches)
    NSLayoutConstraint.activate([
      noMatches.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      noMatches.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
    ])
    scrollView.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(boundsDidChange), name: NSView.boundsDidChangeNotification,
      object: scrollView.contentView
    )
  }

  func reload() {
    userHasMoved = false
    let state = PanelReloadState(selection: nil, firstVisible: nil, userHasMoved: false, viewportAtTop: true)
    guard let snapshot = try? store.panelDisplaySnapshot(.text, firstVisibleRow: 0, restoring: state) else {
      releaseWindow()
      return
    }
    apply(snapshot, offset: 0)
  }

  func reloadAfterCapture(keepSelection: Bool = false) {
    guard let displayWindow else { return }
    let visible = scrollView.contentView.documentVisibleRect
    let firstRow = visibleRows()?.lowerBound ?? 0
    let anchor = displayWindow[firstRow]?.id
    let state = PanelReloadState(
      selection: selectedID, firstVisible: anchor, userHasMoved: userHasMoved || keepSelection,
      viewportAtTop: visible.minY <= 0
    )
    let offset = rowCount == 0 ? 0 : visible.minY - table.rect(ofRow: firstRow).minY
    guard let snapshot = try? store.panelDisplaySnapshot(
      .text, firstVisibleRow: firstRow, restoring: state, selectedRowHint: table.selectedRow
    ) else {
      return
    }
    apply(snapshot, offset: offset)
  }

  func showSearch(_ page: SearchResultPage, loading: Bool = false) {
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    displayWindow = nil
    let rows = page.rows
    searchRows = rows
    rowCount = rows.count
    selectedID = page.preferred?.id
    noMatches.isHidden = loading || !rows.isEmpty
    table.reloadData()
    table.deselectAll(nil)
    if let selectedID, let row = rows.firstIndex(where: { $0.match?.id == selectedID }) {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      table.scrollRowToVisible(row)
    }
  }

  private func apply(_ snapshot: PanelDisplaySnapshot, offset: CGFloat) {
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    displayWindow = snapshot.window
    searchRows = nil
    noMatches.isHidden = true
    rowCount = snapshot.totalRows
    selectedID = snapshot.selectedID

    table.reloadData()
    if let row = snapshot.selectedRow {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }
    table.layoutSubtreeIfNeeded()

    let clip = scrollView.contentView
    var bounds = clip.bounds
    bounds.origin.y = rowCount == 0 ? 0 : table.rect(ofRow: snapshot.firstVisibleRow).minY + offset
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scrollView.reflectScrolledClipView(clip)
  }

  func releaseWindow() {
    guard displayWindow != nil || searchRows != nil else { return }
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    displayWindow = nil
    searchRows = nil
    noMatches.isHidden = true
    rowCount = 0
    selectedID = nil
    table.reloadData()
  }

  func moveSelection(by offset: Int) {
    guard rowCount > 0 else { return }
    var row = min(max(table.selectedRow + offset, 0), rowCount - 1)
    if let searchRows {
      while searchRows.indices.contains(row), searchRows[row].match == nil { row += offset }
      guard searchRows.indices.contains(row) else { return }
    }
    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    table.scrollRowToVisible(row)
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    guard !applyingSnapshot, (0..<rowCount).contains(table.selectedRow) else { return }
    userHasMoved = true
    let row = table.selectedRow
    if let searchRows { selectedID = searchRows[row].match?.id }
    else { selectedID = displayWindow?[row]?.id ?? (try? store.panelDisplayID(.text, at: row)) }
  }

  @objc private func boundsDidChange(_ notification: Notification) {
    guard !applyingSnapshot, displayWindow != nil, !scrollRefreshScheduled else { return }
    scrollRefreshScheduled = true
    // A bounds notification can arrive during table layout. Refresh on the next
    // run-loop turn, including while a scrollbar is tracking.
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated { self?.refreshVisibleWindow() }
    }
  }

  private func visibleRows() -> Range<Int>? {
    let range = table.rows(in: scrollView.contentView.documentVisibleRect)
    guard range.length > 0, (0..<rowCount).contains(range.location) else { return nil }
    return range.location..<min(NSMaxRange(range), rowCount)
  }

  private func refreshVisibleWindow() {
    scrollRefreshScheduled = false
    guard let current = displayWindow, let visible = visibleRows(),
          !current.covers(visible, totalRows: rowCount) else { return }
    let start = PanelDisplayWindow.start(near: visible.lowerBound)
    guard let updated = try? store.panelDisplayRows(.text, startingAt: start, neighboring: current) else { return }
    displayWindow = updated
    let end = min(updated.range.upperBound, rowCount)
    guard start < end else { return }
    table.reloadData(forRowIndexes: IndexSet(integersIn: start..<end), columnIndexes: IndexSet(integer: 0))
  }

  @objc private func clicked() {
    guard table.clickedRow >= 0, let pressed = table.pressedItem else { return }
    onActivate?(pressed.id, pressed.flags)
  }

  /// The selected item now. A waiting Return reads it when it runs, not when it was pressed.
  var selectedItemID: ItemID? { selectedID }

  func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
    searchRows.map { $0.indices.contains(row) && $0[row].match != nil } ?? true
  }

  func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
    searchRows.map { $0.indices.contains(row) && $0[row].match == nil } ?? false
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let itemID: ItemID?
    let title: String
    if let searchRows {
      switch searchRows[row] {
      case .heading(let heading): itemID = nil; title = heading
      case .item(let item): itemID = item.id; title = item.title
      }
    } else if let item = displayWindow?[row] {
      itemID = item.id
      title = item.title
    } else { return nil }
    let id = NSUserInterfaceItemIdentifier("row")
    let cell = tableView.makeView(withIdentifier: id, owner: nil) as? HistoryCell ?? {
      let cell = HistoryCell()
      cell.identifier = id
      let field = NSTextField(labelWithString: "")
      field.lineBreakMode = .byTruncatingTail
      field.maximumNumberOfLines = 1
      field.textColor = .black
      field.font = .systemFont(ofSize: 13, weight: .medium)
      field.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(field)
      cell.textField = field
      NSLayoutConstraint.activate([
        field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14),
        field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -14),
        field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
      ])
      return cell
    }()
    cell.itemID = itemID
    cell.textField?.font = .systemFont(ofSize: 13, weight: itemID == nil ? .semibold : .medium)
    // One line: collapse newlines and tabs so rows stay fixed-height.
    cell.textField?.stringValue = title
      .replacingOccurrences(of: "\n", with: " ⏎ ")
      .replacingOccurrences(of: "\t", with: " ")
    return cell
  }
}
