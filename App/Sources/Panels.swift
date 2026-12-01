import AppKit
import ClipCore

/// The notch rect and the two panel frames hanging either side of it.
/// Screens without a notch use a notch-sized area at the top centre.
struct NotchGeometry {
  let notchRect: NSRect
  let leftPanelRect: NSRect
  let rightPanelRect: NSRect

  @MainActor
  init(screen: NSScreen, panelSize: NSSize = NSSize(width: 440, height: 360)) {
    let frame = screen.frame
    let menuBarHeight = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY)
    let notchWidth: CGFloat
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      notchWidth = right.minX - left.maxX
    } else {
      notchWidth = 200
    }
    notchRect = NSRect(x: frame.midX - notchWidth / 2, y: frame.maxY - menuBarHeight, width: notchWidth, height: menuBarHeight)
    let top = frame.maxY - menuBarHeight
    leftPanelRect = NSRect(x: notchRect.minX - panelSize.width, y: top - panelSize.height, width: panelSize.width, height: panelSize.height)
    rightPanelRect = NSRect(x: notchRect.maxX, y: top - panelSize.height, width: panelSize.width, height: panelSize.height)
  }
}

/// A non-activating panel that can still become key (keyboard mode), so the
/// previous app stays frontmost while Orbit takes the keystrokes.
final class OrbitPanel: NSPanel {
  var onResignKey: (() -> Void)?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func resignKey() {
    super.resignKey()
    onResignKey?()
  }

  static func make(frame: NSRect, color: NSColor) -> OrbitPanel {
    let panel = OrbitPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isMovable = false
    let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
    content.wantsLayer = true
    content.layer?.backgroundColor = color.cgColor
    content.layer?.cornerRadius = 20
    content.layer?.cornerCurve = .continuous
    content.layer?.masksToBounds = true
    panel.contentView = content
    return panel
  }
}

final class HistoryCell: NSTableCellView {
  var itemID: ItemID?
}

/// Table that turns Return / Esc into actions and leaves arrows to NSTableView.
final class HistoryTableView: NSTableView {
  var onActivate: ((NSEvent.ModifierFlags) -> Void)?
  var onCancel: (() -> Void)?
  fileprivate private(set) var pressedItem: (id: ItemID, flags: NSEvent.ModifierFlags)?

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

  override func keyDown(with event: NSEvent) {
    switch Int(event.keyCode) {
    case 36, 76: onActivate?(event.modifierFlags.intersection(.deviceIndependentFlagsMask))  // Return, Enter
    case 53: onCancel?()  // Esc
    default: super.keyDown(with: event)
    }
  }
}

/// Text panel list: fixed row height, view-based, one page at a time (DD-2, DD-10).
@MainActor
final class TextListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  let table = HistoryTableView()
  let scrollView = NSScrollView()
  private let store: ClipStore
  private let pageSize = 50
  private var items: [ItemSummary] = []
  private var next: PageCursor?
  private var loading = false
  var onActivate: ((ItemID, NSEvent.ModifierFlags) -> Void)?

  init(store: ClipStore) {
    self.store = store
    super.init()
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
    table.addTableColumn(column)
    table.headerView = nil
    table.rowHeight = 28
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
    table.onActivate = { [weak self] flags in self?.activateSelected(flags) }
    scrollView.documentView = table
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.autohidesScrollers = true
  }

  func reload() {
    let page = try? store.page(.text, limit: pageSize)
    items = page?.items ?? []
    next = page?.next
    table.reloadData()
    if !items.isEmpty {
      table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
      table.scrollRowToVisible(0)
    }
  }

  func reloadAfterCapture() {
    let clip = scrollView.contentView
    let visible = clip.documentVisibleRect
    let firstVisibleRow = table.rows(in: visible).location
    let selected = items.indices.contains(table.selectedRow) ? items[table.selectedRow].id : nil
    let firstVisible = items.indices.contains(firstVisibleRow) ? items[firstVisibleRow].id : nil
    let offset = firstVisible == nil ? 0 : visible.minY - table.rect(ofRow: firstVisibleRow).minY
    let state = PanelReloadState(selection: selected, firstVisible: firstVisible)

    guard let replacement = try? refreshedRows(retaining: state) else { return }
    items = replacement.items
    next = replacement.next
    let restored = state.restoring(in: items)

    loading = true
    defer { loading = false }
    table.reloadData()
    if let row = restored.selection {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }
    table.layoutSubtreeIfNeeded()

    let top = restored.firstVisible.map { table.rect(ofRow: $0).minY + offset } ?? visible.minY
    var bounds = clip.bounds
    bounds.origin.y = top
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scrollView.reflectScrolledClipView(clip)
  }

  private func refreshedRows(retaining state: PanelReloadState) throws
    -> (items: [ItemSummary], next: PageCursor?)? {
    var page = try store.page(.text, limit: pageSize)
    var rows = page.items
    var missing = Set([state.selection, state.firstVisible].compactMap { $0 })
    missing.subtract(page.items.map(\.id))

    // Refresh through the loaded range. Read past it only for an anchor that still
    // exists, such as a selected last row shifted below the page by the new copy.
    while let cursor = page.next {
      if rows.count >= items.count, try !missing.contains(where: stillInTextPanel) { break }
      page = try store.page(.text, after: cursor, limit: pageSize)
      rows += page.items
      missing.subtract(page.items.map(\.id))
    }
    // A concurrent store write can move an anchor above a page already read.
    // Keep the current selection until a later capture can refresh it.
    guard try !missing.contains(where: stillInTextPanel) else { return nil }
    return (rows, page.next)
  }

  private func stillInTextPanel(_ id: ItemID) throws -> Bool {
    do {
      return try store.summary(id).panel == .text
    } catch ClipCoreError.unknownItem {
      return false
    }
  }

  func moveSelectionDown() {
    guard !items.isEmpty else { return }
    let row = min(table.selectedRow + 1, items.count - 1)
    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    table.scrollRowToVisible(row)
  }

  private func loadMoreIfNeeded(row: Int) {
    guard row >= items.count - 10, let cursor = next, !loading else { return }
    loading = true
    if let page = try? store.page(.text, after: cursor, limit: pageSize) {
      let start = items.count
      items += page.items
      next = page.next
      table.insertRows(at: IndexSet(start..<items.count), withAnimation: [])
    }
    loading = false
  }

  @objc private func clicked() {
    guard table.clickedRow >= 0, let pressed = table.pressedItem else { return }
    onActivate?(pressed.id, pressed.flags)
  }

  private func activateSelected(_ flags: NSEvent.ModifierFlags) {
    guard table.selectedRow >= 0, table.selectedRow < items.count else { return }
    onActivate?(items[table.selectedRow].id, flags)
  }

  func numberOfRows(in tableView: NSTableView) -> Int { items.count }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    loadMoreIfNeeded(row: row)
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
    let item = items[row]
    cell.itemID = item.id
    // One line: collapse newlines and tabs so rows stay fixed-height.
    cell.textField?.stringValue = item.title
      .replacingOccurrences(of: "\n", with: " ⏎ ")
      .replacingOccurrences(of: "\t", with: " ")
    return cell
  }
}
